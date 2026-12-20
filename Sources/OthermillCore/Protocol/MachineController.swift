import Foundation

/// Thread-safe JSON extraction of Int/Double/String fields.
enum J {
    static func number(_ obj: [String: Any], _ key: String) -> Double? {
        (obj[key] as? NSNumber)?.doubleValue
    }
    static func string(_ obj: [String: Any], _ key: String) -> String? {
        obj[key] as? String
    }
    static func object(_ obj: [String: Any], _ key: String) -> [String: Any]? {
        obj[key] as? [String: Any]
    }
}

/// High-level machine controller — clean-room reimplementation of the
/// OTinyG / OTinyGWriter / OMachineState trio (protocol spec §§4–7).
public final class MachineController: @unchecked Sendable {

    public let machine: DiscoveredMachine
    private let port: PosixSerialPort
    private let templates: NCTemplates
    private var flow: FlowController
    private let lock = NSLock()

    // State
    public private(set) var flags = MachineFlags()
    public private(set) var status = StatusReport()
    public private(set) var limits = MachineLimits()
    public private(set) var firmwareVersion: Double = 0
    public private(set) var toolOffset: Double?
    public private(set) var cachedToolUUID: String?
    private var estopWasActive = false
    private var initWasRunning = false

    // Streaming
    private var queue: [(String, LineType)] = []
    private var streaming = false
    private var streamFinished: ((Result<Void, Error>) -> Void)?
    private var initCompletion: (() -> Void)?
    private var probeCompletion: ((Result<MachinePosition, Error>) -> Void)?
    private var probeTarget: MachinePosition = MachinePosition()
    private var configReadCount = 0
    private var configReadCompletion: (() -> Void)?

    // Callbacks
    public var onEvent: ((String) -> Void)?
    public var onFlagsChanged: ((MachineFlags) -> Void)?
    public var onStatus: ((StatusReport) -> Void)?
    public var onLog: ((String, Bool) -> Void)?   // (line, isReceived)
    public var onStreamProgress: ((Int, Int) -> Void)?  // (sentLines, totalLines)
    private var totalStreamLines = 0
    private var sentStreamLines = 0

    public init(machine: DiscoveredMachine, templates: NCTemplates) {
        self.machine = machine
        self.templates = templates
        self.port = PosixSerialPort(path: machine.controlPort)
        self.flow = FlowController(arch: machine.type.arch)
        port.onLine = { [weak self] line in self?.handleLine(line) }
        port.onError = { [weak self] msg in self?.log(msg, received: false) }
    }

    private func log(_ line: String, received: Bool) { onLog?(line, received) }
    private func event(_ s: String) { onEvent?(s) }

    private func updateFlags(_ mutate: (inout MachineFlags) -> Void) {
        lock.lock()
        mutate(&flags)
        let f = flags
        lock.unlock()
        onFlagsChanged?(f)
    }

    // MARK: - Connection lifecycle (§4.1)

    @discardableResult
    public func connect() -> Bool {
        guard port.open() else { return false }
        flow = FlowController(arch: machine.type.arch)
        lock.lock(); flags = MachineFlags(); status = StatusReport(); lock.unlock()
        updateFlags { $0.connected = true }
        log("Opening connection to \(machine.type.label) device", received: false)
        if machine.type == .avrFTDI {
            sendInit("rx")
        }
        machineInit()
        return true
    }

    public func disconnect() {
        streaming = false
        port.close()
        updateFlags { $0.connected = false; $0.idle = true }
    }

    public var isConnected: Bool { port.isOpen }

    /// `sendInit` — transmits `{"<name>":""}\r` (§4.2).
    private func sendInit(_ name: String) {
        let line = "{\"" + name + "\":\"\"}\r"
        port.write(Array(line.utf8))
        lock.lock()
        flow.didSend(line, type: .request)
        lock.unlock()
        log(line, received: false)
    }

    /// machineInit (§4.3): render MachineInit.nc and enqueue with priority.
    public func machineInit() {
        updateFlags { $0.initializing = true; $0.idle = true }
        initWasRunning = true
        let g2 = machine.type == .armOpenMoko
        let lines = templates.machineInit(g2: g2)
        enqueue(lines.map { ($0, LineType.gcode) })
        // El Capitan quirk: a bare M30 after init (only on 10.11)
        if ProcessInfo.processInfo.isOperatingSystemAtLeast(
            OperatingSystemVersion(majorVersion: 10, minorVersion: 12, patchVersion: 0)) == false {
            enqueue([("M30", .gcode)])
        }
        // follow with a status refresh + settings read for limits
        enqueue(templates.refreshStatus.map { ($0, LineType.request) })
        enqueue(templates.requestSettings.map { ($0, LineType.request) })
    }

    // MARK: - Queue / streaming (§5.3)

    public func enqueue(_ lines: [(String, LineType)]) {
        lock.lock()
        queue.append(contentsOf: lines)
        lock.unlock()
        pump()
    }

    /// Stream a G-code program (lines already normalized).
    public func runProgram(_ lines: [String], completion: ((Result<Void, Error>) -> Void)? = nil) {
        guard isConnected else { completion?(.failure(CoreError.machineNotConnected)); return }
        do { try guardSafeToMove() } catch { completion?(.failure(error)); return }
        lock.lock()
        if streaming {
            lock.unlock()
            completion?(.failure(CoreError.unsupported("job already streaming")))
            return
        }
        streaming = true
        streamFinished = completion
        totalStreamLines = lines.count
        sentStreamLines = 0
        flow.killFlag = false
        queue.append(contentsOf: lines.map { ($0, Self.classify($0)) })
        lock.unlock()
        onStreamProgress?(0, lines.count)
        pump()
    }

    /// Classify a gcode line (comment vs motion vs other) per §5.3.
    public static func classify(_ line: String) -> LineType {
        let t = line.trimmingCharacters(in: .whitespaces)
        if t.isEmpty || t.hasPrefix("(") || t.hasPrefix(";") || t.hasPrefix("%") && t.count <= 1 {
            return .comment
        }
        let upper = t.uppercased()
        let motionWords = ["G0", "G1", "G2", "G3", "G00", "G01", "G02", "G03"]
        for mw in motionWords where upper.hasPrefix(mw) {
            // must carry an axis word to be "motion"
            if upper.contains("X") || upper.contains("Y") || upper.contains("Z") || upper.contains("A") {
                return .motion
            }
        }
        return .gcode
    }

    private func pump() {
        guard isConnected else { return }
        while true {
            lock.lock()
            // Abort immediately if a safety interlock trips mid-stream (§7.3)
            if streaming, flow.killFlag == false,
               flags.interlock || flags.estop || flags.escRebooting {
                lock.unlock()
                cancel(retractZ: false, reason: .safetyStop)
                return
            }
            guard !queue.isEmpty else {
                let wasStreaming = streaming
                let finished = streamFinished
                if wasStreaming && queue.isEmpty {
                    streaming = false
                    streamFinished = nil
                }
                lock.unlock()
                if wasStreaming, let finished { finished(.success(())) }
                return
            }
            let (line, type) = queue[0]
            let verdict = flow.canSend(line, type: type)
            if verdict == 0 {
                queue.removeFirst()
                if streaming, type != .comment {
                    sentStreamLines += 1
                    let sent = sentStreamLines, total = totalStreamLines
                    lock.unlock()
                    onStreamProgress?(sent, total)
                } else {
                    lock.unlock()
                }
                writeLine(line, type: type)
            } else if verdict == -5 {
                // consumed locally (comment)
                queue.removeFirst()
                lock.unlock()
                log(line, received: false)
            } else {
                lock.unlock()
                // blocked: retry shortly (app uses a QTimer pump)
                DispatchQueue.global().asyncAfter(deadline: .now() + 0.05) { [weak self] in
                    self?.pump()
                }
                return
            }
        }
    }

    private func writeLine(_ line: String, type: LineType) {
        var payload = line
        if type == .request || type == .feedholdRaw {
            if !payload.hasSuffix("\r") && type == .request { payload += "\n" }
        } else if !payload.hasSuffix("\n") {
            payload += "\n"
        }
        port.write(Array(payload.utf8))
        lock.lock()
        flow.didSend(payload, type: type)
        lock.unlock()
        log(payload, received: false)
        // `%` boundary: the original app dumps buffers, arms a kill-flag and
        // resumes (finishFlush) 1 s later (§5.3)
        if payload.contains("%") {
            DispatchQueue.global().asyncAfter(deadline: .now() + 1.0) { [weak self] in
                guard let self, self.isConnected else { return }
                self.lock.lock()
                self.flow.killFlag = false
                self.lock.unlock()
                self.pump()
            }
        }
    }

    // MARK: - Receive path (§5.2)

    private func handleLine(_ line: String) {
        log(line, received: true)
        guard let data = line.data(using: .utf8),
              let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              !obj.isEmpty else { return }

        if let r = J.object(obj, "r") {
            var statusCode = 0
            if let f = obj["f"] as? [Any], f.count >= 3 {
                let proto = (f[0] as? NSNumber)?.intValue ?? 1
                let st = (f[1] as? NSNumber)?.intValue ?? 0
                let linelen = (f[2] as? NSNumber)?.intValue ?? 0
                lock.lock()
                statusCode = flow.processFooter(protocolVersion: proto, status: st, processedLength: linelen)
                lock.unlock()
            }
            _ = processResponse(r, statusCode)
        }
        if let sr = J.object(obj, "sr") {
            processStatusResponse(sr)
        }
        if let prb = J.object(obj, "prb") {
            processProbe(prb)
        }
        if let qr = obj["qr"] as? NSNumber {
            lock.lock(); flow.processQueueReport(buffersAvailable: qr.intValue); lock.unlock()
        }
        if let er = J.object(obj, "er") {
            let st = J.number(er, "st").map { Int($0) } ?? 0
            let msg = J.string(er, "msg") ?? ""
            log("ER \(st) \(msg)", received: true)
        }
    }

    private func processResponse(_ r: [String: Any], _ code: Int) -> Int {
        var code = code
        // nested sr
        if let sr = J.object(r, "sr") { processStatusResponse(sr) }
        // msg + code 3 → suppress (spec §3.2)
        if J.string(r, "msg") != nil && code == 3 { code = 0 }
        // sys → firmware version
        if let sys = J.object(r, "sys"), let fb = J.number(sys, "fb") {
            lock.lock()
            firmwareVersion = fb
            lock.unlock()
        }
        // axis config → soft limits ({"x":{...,"max":110,"min":-110,...}})
        readAxisConfig(r, axisKey: "x", apply: { self.limits.min.x = $0; self.limits.max.x = $1 })
        readAxisConfig(r, axisKey: "y", apply: { self.limits.min.y = $0; self.limits.max.y = $1 })
        readAxisConfig(r, axisKey: "z", apply: { self.limits.min.z = $0; self.limits.max.z = $1 })
        // g55 → tool offset
        if let g55 = J.object(r, "g55"), let c = J.number(g55, "c") {
            toolOffset = c
        }
        // jid → cached job id (4 words) — joined as hex string
        if r.keys.contains(where: { $0.hasPrefix("jid") }) {
            let words = ["jida", "jidb", "jidc", "jidd"].compactMap { J.number(r, $0).map { String(UInt64(bitPattern: Int64($0)), radix: 16) } }
            if words.count == 4 { cachedToolUUID = words.joined(separator: "-") }
        }
        // settings read progress
        lock.lock()
        let count = configReadCount
        let completion = configReadCompletion
        lock.unlock()
        if count > 0 {
            lock.lock(); configReadCount -= 1; lock.unlock()
            if count == 1, let completion {
                configReadCompletion = nil
                DispatchQueue.global().async { completion() }
            }
        }
        // init completion: once the sr:null / fxa reads come back we consider init done
        lock.lock()
        let wasInit = initWasRunning
        initWasRunning = wasInit && false
        lock.unlock()
        if wasInit && (r.keys.contains("sr") || r.keys.contains("fxa") || r.keys.contains("udd")) {
            updateFlags { $0.initializing = false }
            event("initialized")
            fireOnce("initialized")
            if let cb = initCompletion {
                initCompletion = nil
                DispatchQueue.global().async { cb() }
            }
        }
        return code
    }

    private func readAxisConfig(_ r: [String: Any], axisKey: String,
                                apply: @escaping (Double, Double) -> Void) {
        guard let axis = J.object(r, axisKey) else { return }
        // g2core axis object: {"max":…,"min":…} (settings may nest under "max"/"min" directly)
        let minV = J.number(axis, "min")
        let maxV = J.number(axis, "max")
        if let mn = minV, let mx = maxV, mx != 0 || mn != 0 {
            apply(mn, mx)
        }
    }

    private func processStatusResponse(_ sr: [String: Any]) {
        lock.lock()
        var s = status
        if let stat = J.number(sr, "stat") {
            s.stat = CombinedState(rawValue: Int(stat)) ?? .initializing
            updateFlags { $0.idle = !(s.stat.isMoving) }
        }
        if let x = J.number(sr, "mpox") { s.mpos.x = x }
        if let y = J.number(sr, "mpoy") { s.mpos.y = y }
        if let z = J.number(sr, "mpoz") { s.mpos.z = z }
        if let x = J.number(sr, "posx") { s.pos.x = x }
        if let y = J.number(sr, "posy") { s.pos.y = y }
        if let z = J.number(sr, "posz") { s.pos.z = z }
        if let f = J.number(sr, "feed") { s.feed = f }
        if let sp = J.number(sr, "sps") { s.spindleSpeed = sp }
        if let h = J.number(sr, "home") { s.homedFlags = UInt(max(0, h)) }
        s.raw = sr.compactMapValues { ($0 as? NSNumber)?.doubleValue }
        status = s
        lock.unlock()
        onStatus?(s)

        // safety fields (§5.2) — abort any active stream the instant the
        // cover opens or the e-stop trips
        let wasStreaming = lock.withLock { streaming }
        var safetyTripped = false
        if let ilck = J.number(sr, "ilck") {
            let open = (ilck != 0)
            updateFlags { $0.interlock = open }
            safetyTripped = safetyTripped || (open && wasStreaming)
        }
        if sr["safe"] != nil, let safe = J.number(sr, "safe"), !safe.isNaN {
            let bits = Int(safe)
            let open = (bits & 0x1) != 0   // 0x1 = INTERLOCK OPEN
            updateFlags {
                $0.interlock = open
                $0.escRebooting = (bits & 0x2) != 0 // app maps ESC offline → rebooting
            }
            safetyTripped = safetyTripped || (open && wasStreaming)
        }
        if safetyTripped {
            cancel(retractZ: false, reason: .safetyStop)
        }
        if let estpRaw = sr["estp"], let estp = (estpRaw as? NSNumber)?.intValue {
            processEstop(estp)
        }
        if sr["estpc"] != nil {
            // ack response — re-read status
            requestSR()
        }
        if let home = J.number(sr, "home") {
            let homedNow = home != 0
            var wasHomed = false
            lock.lock()
            wasHomed = flags.homed
            flags.homed = homedNow
            lock.unlock()
            if homedNow && !wasHomed { fireOnce("homed") }
        }
    }

    private func fireOnce(_ name: String) {
        var handlers: [() -> Void] = []
        lock.lock()
        onceHandlers.removeAll { key, cb in
            if key == name { handlers.append(cb); return true }
            return false
        }
        lock.unlock()
        for h in handlers { DispatchQueue.global().async(execute: h) }
    }

    /// processEstop (§7.2).
    private func processEstop(_ estp: Int) {
        let wasActive = lock.withLock { estopWasActive }
        if estp == 0 {
            if wasActive {
                writeLine("M30", type: .gcode) // raw recovery
            }
        } else {
            if !wasActive {
                let wasInitializing = flags.initializing
                flushJobQueue()
                port.flushData()
                lock.lock()
                flow.clearFlowControlState()
                lock.unlock()
                if wasInitializing { machineInit() }
            }
            if (estp & 0x2) != 0 { // UNACKED
                sendLineRaw("{\"estpc\":\"\"}\n")
                requestSR()
            }
        }
        lock.lock()
        estopWasActive = (estp != 0)
        lock.unlock()
        updateFlags { $0.estop = (estp != 0) }
    }

    private func processProbe(_ prb: [String: Any]) {
        let e = J.number(prb, "e").map { Int($0) } ?? 0
        if let c = J.object(prb, "c") {
            var p = MachinePosition()
            p.x = J.number(c, "x") ?? probeTarget.x
            p.y = J.number(c, "y") ?? probeTarget.y
            p.z = J.number(c, "z") ?? probeTarget.z
            if let cb = probeCompletion {
                probeCompletion = nil
                if e == 0 { cb(.success(p)) } else { cb(.failure(CoreError.unsupported("probe error \(e)"))) }
            }
            updateFlags { $0.idle = true }
        }
    }

    // MARK: - Public command surface (§6, §8)

    public func requestSR() {
        sendInit("sr")
    }

    public func refreshStatus() {
        enqueue(templates.refreshStatus.map { ($0, LineType.request) })
    }

    public func readSettings(completion: (() -> Void)? = nil) {
        lock.lock()
        configReadCount = templates.requestSettings.count
        configReadCompletion = completion
        lock.unlock()
        enqueue(templates.requestSettings.map { ($0, LineType.request) })
    }

    /// Feedhold `!\n` (§5.3 / pause).
    public func pause() { sendLineRaw("!\n") }

    /// Cycle resume `~\n`.
    public func resume() { sendLineRaw("~\n") }

    /// PostCancel.nc (§4.5/§6): spindle off + optional retract, after queue flush.
    public func cancel(retractZ: Bool = true, reason: CoreError = .estopActive) {
        flushJobQueue(reason: reason)
        port.flushData()
        lock.lock(); flow.clearFlowControlState(); lock.unlock()
        enqueue(templates.postCancel(retractZ: retractZ).map { ($0, LineType.gcode) })
    }

    public func flushJobQueue(reason: CoreError = .estopActive) {
        lock.lock()
        queue.removeAll()
        let wasStreaming = streaming
        streaming = false
        let finished = streamFinished
        streamFinished = nil
        lock.unlock()
        if wasStreaming { finished?(.failure(reason)) }
    }

    private func sendLineRaw(_ line: String) {
        port.write(Array(line.utf8))
        lock.lock()
        flow.didSend(line, type: .feedholdRaw)
        lock.unlock()
        log(line, received: false)
    }

    /// Set work origin: G10 L2 P<coord> (§6.3).
    public func setWorkOrigin(coord: Int, x: Double?, y: Double?, z: Double?) {
        enqueue(templates.setWorkOrigin(coord: coord, x: x, y: y, z: z).map { ($0, LineType.gcode) })
    }

    /// Set cached tool offset (G55 C, §6.3).
    public func setToolOffset(_ offset: Double) {
        enqueue(templates.setCachedToolOffset(offset).map { ($0, LineType.gcode) })
    }

    /// Spindle (§6.1) — gated on the full safety state.
    public func spindleOn(rpm: Int) throws {
        try guardSafeToMove()
        enqueue([("M3 S\(rpm)", .gcode)])
    }
    public func spindleOff() {
        enqueue([("M5", .gcode)])
    }

    /// Jogging (§6.5): absolute machine-coordinate target.
    public func jog(axis: String, toTarget target: Double) throws {
        try guardSafeToMove()
        enqueue(templates.jog(axis: axis, pos: target).map { ($0, LineType.motion) })
    }

    public func jogIncremental(axis: String, delta: Double) throws {
        let m = lock.withLock { status.mpos }
        let cur: Double
        switch axis.lowercased() {
        case "x": cur = m.x
        case "y": cur = m.y
        case "z": cur = m.z
        default: throw CoreError.unsupported("axis \(axis)")
        }
        let lims = lock.withLock { limits }
        let target: Double
        switch axis.lowercased() {
        case "x": target = min(max(cur + delta, lims.min.x), lims.max.x)
        case "y": target = min(max(cur + delta, lims.min.y), lims.max.y)
        case "z": target = min(max(cur + delta, lims.min.z), lims.max.z)
        default: throw CoreError.unsupported("axis \(axis)")
        }
        try jog(axis: axis.lowercased(), toTarget: target)
    }

    /// Homing (§6.2): M30 / G28.3 staging / G28.2 seek / S1200 / M00.
    /// Allowed while unhomed (that is its purpose) but refused on estop/interlock.
    public func home(completion: (() -> Void)? = nil) throws {
        let f = lock.withLock { flags }
        guard f.connected else { throw CoreError.machineNotConnected }
        guard !f.estop else { throw CoreError.estopActive }
        guard !f.interlock else { throw CoreError.interlockOpen }
        guard !f.escRebooting else { throw CoreError.estopActive }
        let lims = lock.withLock { limits }
        var lines: [String] = []
        lines.append("(homing)")
        lines.append("M30")
        lines.append(String(format: "G28.3 X%.3f Y%.3f Z%.3f", lims.max.x + 1, lims.max.y + 1, lims.min.z - 1))
        lines.append("G28.2 Z0X0Y0")
        lines.append("S1200")
        lines.append("M00")
        // after homing, refresh status to pick up homed flags
        lines.append(contentsOf: templates.refreshStatus)
        enqueue(lines.map { classifyGcode($0) })
        if let completion {
            onEventOnce("homed", completion)
        }
    }

    private var onceHandlers: [(String, () -> Void)] = []
    private func onEventOnce(_ name: String, _ cb: @escaping () -> Void) {
        lock.lock(); onceHandlers.append((name, cb)); lock.unlock()
    }

    /// G38.2 Z-probe (§6.4): start + finish macros — full safety gating.
    public func probeZ(startZ: Double, distance: Double = -100, speed: Double = 100,
                       completion: ((Result<Double, Error>) -> Void)? = nil) {
        guard isConnected else { completion?(.failure(CoreError.machineNotConnected)); return }
        do { try guardSafeToMove() } catch { completion?(.failure(error)); return }
        var lines: [String] = []
        lines.append(String(format: "G53 G0 Z%.3f", startZ)) // setup rapid to probe height
        lines.append(contentsOf: templates.probeCycleStart(axis: "z", pos: distance, speed: speed))
        let finish = templates.probeCycleFinish(v1ReprobeRetract: machine.type == .avrFTDI ? 2 : nil,
                                                retract: 2)
        lines.append(contentsOf: finish)
        probeCompletion = { result in
            switch result {
            case .success(let p): completion?(.success(p.z))
            case .failure(let e): completion?(.failure(e))
            }
        }
        probeTarget = MachinePosition(x: 0, y: 0, z: startZ + distance)
        enqueue(lines.map { ($0, Self.classify($0)) })
    }

    private func guardSafeToMove() throws {
        let f = lock.withLock { flags }
        if !f.connected { throw CoreError.machineNotConnected }
        if f.estop { throw CoreError.estopActive }
        if f.interlock { throw CoreError.interlockOpen }
        if !f.homed { throw CoreError.notHomed }
    }

    private func classifyGcode(_ line: String) -> (String, LineType) {
        let t = Self.classify(line)
        return (line, t == .comment ? .comment : t)
    }
}

extension NSLock {
    fileprivate func withLock<T>(_ body: () -> T) -> T {
        lock(); defer { unlock() }
        return body()
    }
}
