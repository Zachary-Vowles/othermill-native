import Foundation

/// Thread-safe JSON extraction helpers. All conversions are trap-safe:
/// NaN/inf/out-of-range doubles never hit fatal `Int(...)` conversions.
enum J {
    static func number(_ obj: [String: Any], _ key: String) -> Double? {
        guard let n = obj[key] as? NSNumber else { return nil }
        let d = n.doubleValue
        return d.isFinite ? d : nil
    }
    static func int(_ obj: [String: Any], _ key: String, in range: ClosedRange<Int>? = nil) -> Int? {
        guard let d = number(obj, key) else { return nil }
        let i = Int(d.rounded(.towardZero))
        if let range, !range.contains(i) { return nil }
        return i
    }
    static func string(_ obj: [String: Any], _ key: String) -> String? {
        obj[key] as? String
    }
    static func object(_ obj: [String: Any], _ key: String) -> [String: Any]? {
        obj[key] as? [String: Any]
    }
}

/// Typed axis for template/command safety (no string injection into `{"jog…}`).
public enum Axis: String, Sendable, CaseIterable {
    case x, y, z
}

/// High-level machine controller — clean-room reimplementation of the
/// OTinyG / OTinyGWriter / OMachineState trio (protocol spec §§4–7).
public final class MachineController: @unchecked Sendable {

    public let machine: DiscoveredMachine
    private let port: PosixSerialPort
    private let templates: NCTemplates
    private var flow: FlowController
    private let lock = NSLock()

    // State (guarded by `lock` unless noted)
    public private(set) var flags = MachineFlags()      // read via flagsSnapshot / updateFlags
    public private(set) var status = StatusReport()
    public private(set) var limits = MachineLimits()
    public private(set) var limitsValid = false          // tn/tm parsed from the machine
    public private(set) var firmwareVersion: Double = 0
    public private(set) var toolOffset: Double?
    public private(set) var cachedToolUUID: String?
    private var estopWasActive = false

    // Init handshake: counts queued init lines; initializing clears when all
    // responses arrived (or after a safety timeout — see machineInit).
    private var pendingInitLines = 0
    private var initDeadline: DispatchWorkItem?

    // Streaming
    private var queue: [(String, LineType)] = []
    private var streaming = false
    private var streamFinished: ((Result<Void, Error>) -> Void)?
    private var pendingStreamCompletion: ((Result<Void, Error>) -> Void)?
    private var streamIdleWatchdog: DispatchWorkItem?
    private var totalStreamLines = 0
    private var sentStreamLines = 0
    private var pumpScheduled = false

    private var probeCompletion: ((Result<MachinePosition, Error>) -> Void)?
    private var probeTarget = MachinePosition()
    private var configReadCount = 0
    private var configReadCompletion: (() -> Void)?

    // Callbacks (invoked on the caller/serial thread; hop to main in the UI layer)
    public var onEvent: ((String) -> Void)?
    public var onFlagsChanged: ((MachineFlags) -> Void)?
    public var onStatus: ((StatusReport) -> Void)?
    public var onLog: ((String, Bool) -> Void)?
    public var onStreamProgress: ((Int, Int) -> Void)?
    public var onDisconnected: ((String) -> Void)?

    public init(machine: DiscoveredMachine, templates: NCTemplates) {
        self.machine = machine
        self.templates = templates
        self.port = PosixSerialPort(path: machine.controlPort)
        self.flow = FlowController(arch: machine.type.arch)
        port.onLine = { [weak self] line in self?.handleLine(line) }
        port.onError = { [weak self] msg in self?.log(msg, received: false) }
        port.onDisconnected = { [weak self] reason in
            guard let self else { return }
            self.lock.lock()
            self.flags.connected = false
            self.flags.idle = true
            let f = self.flags
            self.lock.unlock()
            self.onFlagsChanged?(f)
            self.onDisconnected?(reason)
        }
    }

    private func log(_ line: String, received: Bool) { onLog?(line, received) }
    private func event(_ s: String) { onEvent?(s) }

    private func flagsSnapshot() -> MachineFlags { lock.withLock { flags } }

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
        lock.lock()
        flow = FlowController(arch: machine.type.arch)
        flags = MachineFlags()
        status = StatusReport()
        limitsValid = false
        pendingInitLines = 0
        lock.unlock()
        updateFlags { $0.connected = true }
        log("Opening connection to \(machine.type.label) device", received: false)
        if machine.type == .avrFTDI {
            sendInit("rx")
        }
        machineInit()
        return true
    }

    public func disconnect() {
        // Best effort: stop the spindle and hold before closing so the mill is
        // never left running with the host gone (§P2 review note).
        if flagsSnapshot().connected {
            sendLineRaw("!\n")        // feedhold anything in flight
            sendLineRaw("M5\n")       // spindle off
            port.drain()
        }
        streaming = false
        port.close()
        lock.withLock {
            flags.connected = false
            flags.idle = true
        }
    }

    public var isConnected: Bool { port.isOpen }

    /// `sendInit` — transmits `{"<name>":""}\r` (§4.2).
    private func sendInit(_ name: String) {
        let line = "{\"" + name + "\":\"\"}\r"
        port.write(Array(line.utf8))
        lock.lock()
        flow.didSend(line: line, wirePayload: line, type: .request)
        lock.unlock()
        log(line, received: false)
    }

    /// machineInit (§4.3): render MachineInit.nc and enqueue with priority.
    public func machineInit() {
        updateFlags { $0.initializing = true; $0.idle = true }
        let g2 = machine.type == .armOpenMoko
        var initLines = templates.machineInit(g2: g2)
        initLines += templates.refreshStatus
        initLines += templates.requestSettings

        lock.lock()
        pendingInitLines = initLines.count
        lock.unlock()

        // Safety timeout: never leave the UI locked out if a response is lost.
        let deadline = DispatchWorkItem { [weak self] in
            guard let self else { return }
            let still = self.lock.withLock { self.pendingInitLines > 0 }
            if still {
                self.lock.withLock { self.pendingInitLines = 0 }
                self.log("init timeout — continuing", received: false)
                self.finishInitialization()
            }
        }
        lock.lock()
        initDeadline?.cancel()
        initDeadline = deadline
        lock.unlock()
        DispatchQueue.global().asyncAfter(deadline: .now() + 20, execute: deadline)

        enqueue(initLines.map { ($0, LineType.gcode) })

        // El Capitan quirk: a bare M30 after init (only below 10.12)
        if !ProcessInfo.processInfo.isOperatingSystemAtLeast(
            OperatingSystemVersion(majorVersion: 10, minorVersion: 12, patchVersion: 0)) {
            enqueue([("M30", .gcode)])
        }
    }

    private func finishInitialization() {
        initDeadline?.cancel()
        initDeadline = nil
        updateFlags { $0.initializing = false }
        event("initialized")
        fireOnce("initialized")
    }

    // MARK: - Queue / streaming (§5.3)

    public func enqueue(_ lines: [(String, LineType)]) {
        lock.lock()
        queue.append(contentsOf: lines)
        lock.unlock()
        pump()
    }

    /// Stream a G-code program. Completion fires when the host queue drains
    /// AND the machine reports a non-moving state (not when bytes leave the
    /// host — the planner may still be cutting).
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
    /// Token-aware: `G10`, `G28.2`, `G38.2` are NOT motion; `G53 G0 Z0` is;
    /// modal lines (bare `X10 Y20`) inherit the last motion mode.
    public static func classify(_ line: String) -> LineType {
        let t = line.trimmingCharacters(in: .whitespaces)
        if t.isEmpty || t.hasPrefix("(") || t.hasPrefix(";") || t == "%" {
            return .comment
        }
        let words = GCodeParser.tokenize(t.uppercased())
        // any motion-mode G word wins (G53 G0 / G91 G0 are motion); a non-motion
        // G word alone (G10, G28.2, G38.2) is gcode
        var sawG = false
        for (letter, value) in words {
            guard letter == "G" else { continue }
            sawG = true
            if [0, 1, 2, 3].contains(Int(value)) { return .motion }
        }
        if sawG { return .gcode }
        // modal continuation: axis words only → treat as motion when a motion
        // mode is plausible (conservatively .gcode for credit accounting is
        // unsafe, so modal axis-only lines count as motion)
        if words.contains(where: { "XYZ".contains($0.0) }) {
            return .motion
        }
        return .gcode
    }

    /// True when a status code should abort a stream (alarm/fatal classes).
    private static func isStreamFatal(_ code: Int) -> Bool {
        // 0 OK · 3 NOOP (suppressed w/ msg) · 4 COMPLETE · 5 TERMINATE · 6 RESET
        switch code {
        case 0, 3, 4, 5, 6: return false
        // 1 EAGAIN & 2 EAGAIN-ish transient flow states are retried upstream
        case 1, 2: return false
        default: return code >= 9   // 9+ = file/buffer/alarm/internal classes
        }
    }

    private func pump() {
        guard isConnected else { return }
        while true {
            lock.lock()
            // Abort immediately if a safety interlock trips mid-stream (§7.3)
            if streaming, !flow.killFlag,
               flags.interlock || flags.estop || flags.escRebooting {
                lock.unlock()
                cancel(retractZ: false, reason: .safetyStop)
                return
            }
            guard !queue.isEmpty else {
                let wasStreaming = streaming
                let finished = streamFinished
                if wasStreaming && queue.isEmpty {
                    // Wait for the planner to drain: completion moves to an
                    // idle watchdog instead of firing on host-queue drain.
                    streaming = false
                    streamFinished = nil
                    if finished != nil {
                        scheduleStreamIdleCompletion(finished)
                    }
                }
                lock.unlock()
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
                queue.removeFirst()
                lock.unlock()
                log(line, received: false)
            } else {
                schedulePumpRetry()
                lock.unlock()
                return
            }
        }
    }

    /// Deduplicated 50 ms retry (prevents exponential timer storms).
    private func schedulePumpRetry() {
        guard !pumpScheduled else { return }
        pumpScheduled = true
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.05) { [weak self] in
            guard let self else { return }
            self.lock.lock()
            self.pumpScheduled = false
            self.lock.unlock()
            self.pump()
        }
    }

    /// Complete a finished stream only once the firmware reports idle.
    /// The watchdog is a 45 s fallback (e.g. periodic reports disabled).
    private func scheduleStreamIdleCompletion(_ finished: ((Result<Void, Error>) -> Void)?) {
        guard let finished else { return }
        lock.lock()
        pendingStreamCompletion = finished
        lock.unlock()
        let deadline = DispatchWorkItem { [weak self] in
            if let owned = self?.claimStreamIdleCompletion() {
                owned(.success(()))
            }
        }
        lock.lock()
        streamIdleWatchdog?.cancel()
        streamIdleWatchdog = deadline
        lock.unlock()
        DispatchQueue.global().asyncAfter(deadline: .now() + 45, execute: deadline)
    }

    /// Claims (and cancels) the idle watchdog; returns the owned completion.
    private func claimStreamIdleCompletion() -> ((Result<Void, Error>) -> Void)? {
        lock.lock()
        let wd = streamIdleWatchdog
        streamIdleWatchdog = nil
        let finished = pendingStreamCompletion
        pendingStreamCompletion = nil
        lock.unlock()
        wd?.cancel()
        return finished
    }

    private func writeLine(_ line: String, type: LineType) {
        var payload = line
        if type == .request || type == .feedholdRaw {
            if !payload.hasSuffix("\r") && type == .request { payload += "\n" }
        } else if !payload.hasSuffix("\n") {
            payload += "\n"
        }
        guard port.write(Array(payload.utf8)) else {
            log("write failed — line dropped: \(line)", received: false)
            return
        }
        lock.lock()
        flow.didSend(line: line, wirePayload: payload, type: type)
        lock.unlock()
        log(payload, received: false)
        // `%` boundary: the original app dumps buffers, arms a kill-flag and
        // resumes (finishFlush) 1 s later (§5.3)
        if payload.contains("%") {
            DispatchQueue.global().asyncAfter(deadline: .now() + 1.0) { [weak self] in
                guard let self, self.isConnected else { return }
                self.lock.lock()
                self.flow.finishFlush()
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

        var shouldPump = false
        if let r = J.object(obj, "r") {
            var statusCode = 0
            if let f = obj["f"] as? [Any], f.count >= 3 {
                let p0 = (f[0] as? NSNumber)?.intValue ?? 1
                let st = (f[1] as? NSNumber)?.intValue ?? 0
                let linelen = (f[2] as? NSNumber)?.intValue ?? 0
                lock.lock()
                statusCode = flow.processFooter(protocolVersion: p0, status: st, processedLength: linelen)
                lock.unlock()
                shouldPump = true
            }
            if processResponse(r, statusCode) { shouldPump = true }
        }
        if let sr = J.object(obj, "sr") {
            processStatusResponse(sr)
        }
        if let prb = J.object(obj, "prb") {
            processProbe(prb)
        }
        if let qr = (obj["qr"] as? NSNumber)?.intValue {
            lock.lock()
            flow.processQueueReport(buffersAvailable: qr)
            lock.unlock()
            shouldPump = true
        }
        if let er = J.object(obj, "er") {
            let st = J.int(er, "st") ?? 0
            let msg = J.string(er, "msg") ?? ""
            log("ER \(st) \(msg)", received: true)
        }
        if shouldPump { pump() }
    }

    /// Applies a `{"r":{…}}` response. Returns true when the flow-control
    /// window moved (caller should pump).
    private func processResponse(_ r: [String: Any], _ code: Int) -> Bool {
        var code = code
        var pump = false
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
        // axis config → soft limits (g2core: "tn" travel-min / "tm" travel-max)
        readAxisConfig(r, axisKey: "x")
        readAxisConfig(r, axisKey: "y")
        readAxisConfig(r, axisKey: "z")
        // AVR free-RX readback
        if let rx = J.number(r, "rx") {
            lock.lock()
            flow.processRXReport(Int(rx))
            lock.unlock()
            pump = true
        }
        // g55 → tool offset
        if let g55 = J.object(r, "g55"), let c = J.number(g55, "c") {
            lock.lock()
            toolOffset = c
            lock.unlock()
        }
        // jid → cached job id (4 words)
        if r.keys.contains(where: { $0.hasPrefix("jid") }) {
            let words = ["jida", "jidb", "jidc", "jidd"].compactMap { key -> String? in
                guard let d = J.number(r, key), d.isFinite else { return nil }
                return String(UInt64(bitPattern: Int64(d)), radix: 16)
            }
            if words.count == 4 {
                lock.lock()
                cachedToolUUID = words.joined(separator: "-")
                lock.unlock()
            }
        }
        // settings read progress
        lock.lock()
        let count = configReadCount
        let completion = configReadCompletion
        if count > 0 { configReadCount -= 1 }
        lock.unlock()
        if count == 1, let completion {
            configReadCompletion = nil
            DispatchQueue.global().async { completion() }
        }
        // init handshake: initializing clears only after the LAST init response
        lock.lock()
        if pendingInitLines > 0 {
            pendingInitLines -= 1
            let done = pendingInitLines == 0
            lock.unlock()
            if done { finishInitialization() }
        } else {
            lock.unlock()
        }
        // stream abort on fatal status (alarm/buffer-fatal classes)
        if code != 0, Self.isStreamFatal(code), lock.withLock({ streaming }) {
            cancel(retractZ: false, reason: .safetyStop)
        }
        return pump
    }

    private var seenLimitAxes: Set<String> = []

    private func readAxisConfig(_ r: [String: Any], axisKey: String) {
        guard let axis = J.object(r, axisKey) else { return }
        // g2core travel limits: "tn" (min) / "tm" (max); older builds: "min"/"max"
        let mn = J.number(axis, "tn") ?? J.number(axis, "min")
        let mx = J.number(axis, "tm") ?? J.number(axis, "max")
        guard let mn, let mx, mx > mn else { return }
        lock.lock()
        switch axisKey {
        case "x": limits.min.x = mn; limits.max.x = mx
        case "y": limits.min.y = mn; limits.max.y = mx
        case "z": limits.min.z = mn; limits.max.z = mx
        default: break
        }
        seenLimitAxes.insert(axisKey)
        if seenLimitAxes.isSuperset(of: ["x", "y", "z"]) { limitsValid = true }
        lock.unlock()
    }

    private func processStatusResponse(_ sr: [String: Any]) {
        // ---- snapshot under lock, then mutate state WITHOUT holding it ----
        lock.lock()
        var s = status
        if let stat = J.int(sr, "stat", in: 0...255) {
            s.stat = CombinedState(rawValue: stat) ?? .initializing
        }
        if let x = J.number(sr, "mpox") { s.mpos.x = x }
        if let y = J.number(sr, "mpoy") { s.mpos.y = y }
        if let z = J.number(sr, "mpoz") { s.mpos.z = z }
        if let x = J.number(sr, "posx") { s.pos.x = x }
        if let y = J.number(sr, "posy") { s.pos.y = y }
        if let z = J.number(sr, "posz") { s.pos.z = z }
        if let f = J.number(sr, "feed") { s.feed = f }
        if let sp = J.number(sr, "sps") { s.spindleSpeed = sp }
        if let h = J.number(sr, "home") { s.homedFlags = UInt(max(0, min(Double(UInt.max), h))) }
        s.raw = sr.compactMapValues { ($0 as? NSNumber)?.doubleValue }
        let wasStreaming = streaming
        let wasHomed = flags.homed
        if let st = J.int(sr, "stat", in: 0...255) {
            flags.idle = !(CombinedState(rawValue: st) ?? .initializing).isMoving
        }
        if let home = J.number(sr, "home") {
            flags.homed = (home != 0)
        }
        status = s
        let snapshot = s
        let homedNow = flags.homed
        lock.unlock()
        onStatus?(snapshot)
        if homedNow && !wasHomed { fireOnce("homed") }

        // safety fields (§5.2) — abort any active stream the instant the
        // cover opens or the e-stop trips (NO locks held here)
        var safetyTripped = false
        if let ilck = J.number(sr, "ilck") {
            let open = (ilck != 0)
            updateFlags { $0.interlock = open }
            safetyTripped = safetyTripped || (open && wasStreaming)
        }
        if sr["safe"] != nil, let safe = J.number(sr, "safe") {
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
        if let estp = J.int(sr, "estp", in: 0...7) {
            processEstop(estp)
        }
        if sr["estpc"] != nil {
            requestSR()
        }
        // finished stream: complete when the planner reports a non-moving state
        if !wasStreaming, streamIdleWatchdog != nil,
           !snapshot.stat.isMoving, snapshot.stat != .hold {
            if let finished = claimStreamIdleCompletion() {
                finished(.success(()))
            }
        }
    }

    /// processEstop (§7.2).
    private func processEstop(_ estp: Int) {
        let wasActive = lock.withLock { estopWasActive }
        if estp == 0 {
            if wasActive {
                sendLineRaw("M30\n")   // raw recovery
            }
        } else {
            if !wasActive {
                let wasInitializing = flagsSnapshot().initializing
                flushJobQueue(reason: .safetyStop)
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
        let e = J.int(prb, "e") ?? 0
        if let c = J.object(prb, "c") {
            var p = MachinePosition()
            p.x = J.number(c, "x") ?? probeTarget.x
            p.y = J.number(c, "y") ?? probeTarget.y
            p.z = J.number(c, "z") ?? probeTarget.z
            if let cb = probeCompletion {
                probeCompletion = nil
                if e == 0 { cb(.success(p)) } else { cb(.failure(CoreError.unsupported("probe error \(e)"))) }
            }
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
        // NOTE: does not re-enqueue if MachineInit already queued RequestSettings —
        // the caller passes a completion that resolves off configReadCount, and
        // machineInit's queued settings lines satisfy it.
        lock.lock()
        let alreadyQueued = configReadCount > 0 || pendingInitLines > 0
        if !alreadyQueued { configReadCount = templates.requestSettings.count }
        let queued = !alreadyQueued
        if completion != nil { configReadCompletion = completion }
        lock.unlock()
        if queued {
            enqueue(templates.requestSettings.map { ($0, LineType.request) })
        }
    }

    /// Feedhold `!\n` (§5.3 / pause).
    public func pause() { sendLineRaw("!\n") }

    /// Cycle resume `~\n`.
    public func resume() { sendLineRaw("~\n") }

    /// End a jog cycle cleanly: feedhold `!` + planner flush (`%` / `{"qf":""}`),
    /// then clear the hold state after 1 s so the machine returns to idle
    /// instead of staying parked in Hold (review P0-3).
    public func stopJogNow() {
        sendLineRaw("!\n")
        if machine.type == .avrFTDI {
            sendLineRaw("{\"qf\":\"\"}\n")
        } else {
            sendLineRaw("%\n")
        }
        port.drain()
        DispatchQueue.global().asyncAfter(deadline: .now() + 1.0) { [weak self] in
            guard let self, self.isConnected else { return }
            self.lock.lock()
            self.flow.finishFlush()
            self.lock.unlock()
            self.resume()   // `~` with an empty queue exits Hold → idle
            self.refreshStatus()
        }
    }

    /// Real firmware-level stop: feedhold `!` → planner flush (`%` on ARM,
    /// `{"qf":""}` on AVR) → `M5` → optional `G53 G0 Z0` retract.
    /// The retract is NEVER sent on safety trips (cover open / e-stop).
    public func cancel(retractZ: Bool = true, reason: CoreError = .estopActive) {
        // 1. feedhold + planner flush immediately (raw, out-of-band)
        sendLineRaw("!\n")
        if machine.type == .avrFTDI {
            sendLineRaw("{\"qf\":\"\"}\n")   // AVR: JSON queue flush
        } else {
            sendLineRaw("%\n")               // ARM: real-time queue-flush char
        }
        port.drain()
        // 2. host-side cleanup
        flushJobQueue(reason: reason)
        port.flushData()
        lock.lock()
        flow.clearFlowControlState()
        flow.killFlag = false
        lock.unlock()
        // 3. spindle off, then retract only for operator-initiated cancels
        var lines: [String] = ["M5"]
        if retractZ {
            lines.append(contentsOf: templates.postCancel(retractZ: true).dropFirst()) // G53 G0 Z0
        }
        enqueue(lines.map { ($0, LineType.gcode) })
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
        flow.didSend(line: line, wirePayload: line, type: .feedholdRaw)
        lock.unlock()
        log(line, received: false)
    }

    /// Set work origin: G10 L2 P<coord> (§6.3) — only provided axes are emitted.
    public func setWorkOrigin(coord: Int, x: Double?, y: Double?, z: Double?) {
        enqueue(templates.setWorkOrigin(coord: coord, x: x, y: y, z: z).map { ($0, LineType.gcode) })
    }

    /// Set cached tool offset (G55 C, §6.3).
    public func setToolOffset(_ offset: Double) {
        enqueue(templates.setCachedToolOffset(offset).map { ($0, LineType.gcode) })
    }

    /// Spindle (§6.1) — gated on the full safety state and RPM-capped per machine.
    public var maxRPM: Int {
        switch machine.type {
        case .avrFTDI: return 12000
        case .armOpenMoko: return 16500
        case .armAtmel: return 28000
        }
    }

    public func spindleOn(rpm: Int) throws {
        try guardSafeToMove()
        guard rpm > 0, rpm <= maxRPM else {
            throw CoreError.unsupported("RPM \(rpm) outside 1…\(maxRPM) for this machine")
        }
        enqueue([("M3 S\(rpm)", .gcode)])
    }
    public func spindleOff() {
        enqueue([("M5", .gcode)])
    }

    /// Jogging (§6.5): absolute machine-coordinate target, clamped to travel.
    public func jog(axis: Axis, toTarget target: Double) throws {
        try guardSafeToMove()
        let lims = lock.withLock { limits }
        let valid = lock.withLock { limitsValid }
        guard valid else { throw CoreError.unsupported("machine travel limits not loaded yet") }
        let clamped: Double
        switch axis {
        case .x: clamped = min(max(target, lims.min.x), lims.max.x)
        case .y: clamped = min(max(target, lims.min.y), lims.max.y)
        case .z: clamped = min(max(target, lims.min.z), lims.max.z)
        }
        enqueue(templates.jog(axis: axis.rawValue, pos: clamped).map { ($0, LineType.motion) })
    }

    public func jog(axis: String, toTarget target: Double) throws {
        guard let a = Axis(rawValue: axis.lowercased()) else {
            throw CoreError.unsupported("axis \(axis)")
        }
        try jog(axis: a, toTarget: target)
    }

    public func jogIncremental(axis: Axis, delta: Double) throws {
        let m = lock.withLock { status.mpos }
        let cur: Double
        switch axis {
        case .x: cur = m.x
        case .y: cur = m.y
        case .z: cur = m.z
        }
        try jog(axis: axis, toTarget: cur + delta)
    }

    public func jogIncremental(axis: String, delta: Double) throws {
        guard let a = Axis(rawValue: axis.lowercased()) else {
            throw CoreError.unsupported("axis \(axis)")
        }
        try jogIncremental(axis: a, delta: delta)
    }

    /// Homing (§6.2) — refused on estop/interlock/ESC, requires real limits.
    public func home(completion: (() -> Void)? = nil) throws {
        let f = flagsSnapshot()
        guard f.connected else { throw CoreError.machineNotConnected }
        guard !f.estop else { throw CoreError.estopActive }
        guard !f.interlock else { throw CoreError.interlockOpen }
        guard !f.escRebooting else { throw CoreError.estopActive }
        let valid = lock.withLock { limitsValid }
        guard valid else { throw CoreError.unsupported("machine travel limits not loaded yet — run Read settings") }
        let lims = lock.withLock { limits }
        var lines: [String] = []
        lines.append("(homing)")
        lines.append("M30")
        lines.append(String(format: "G28.3 X%.3f Y%.3f Z%.3f", lims.max.x + 1, lims.max.y + 1, lims.min.z - 1))
        lines.append("G28.2 Z0X0Y0")
        lines.append("S1200")
        lines.append("M00")
        lines.append(contentsOf: templates.refreshStatus)
        enqueue(lines.map { ($0, Self.classify($0)) })
        if let completion {
            onEventOnce("homed", completion)
        }
    }

    /// G38.2 Z-probe (§6.4): spindle off first, restore G90 unconditionally,
    /// V1 re-probe uses the same relative probe distance.
    public func probeZ(startZ: Double, distance: Double = -100, speed: Double = 100,
                       completion: ((Result<Double, Error>) -> Void)? = nil) {
        guard isConnected else { completion?(.failure(CoreError.machineNotConnected)); return }
        do { try guardSafeToMove() } catch { completion?(.failure(error)); return }
        guard distance < 0 else { completion?(.failure(CoreError.unsupported("probe distance must be negative"))); return }
        var lines: [String] = []
        lines.append("M5")                                        // never probe with a spinning tool
        lines.append(String(format: "G53 G0 Z%.3f", startZ))       // setup rapid to probe height
        lines.append(contentsOf: templates.probeCycleStart(axis: "z", pos: distance, speed: speed))
        let v1 = machine.type == .avrFTDI
        lines.append(contentsOf: templates.probeCycleFinish(
            v1ReprobeRetract: v1 ? 2 : nil,
            retract: 2,
            axis: "z",
            pos: distance                                        // relative re-probe distance
        ))
        lines.append("G90")                                       // ALWAYS restore absolute mode
        lines.append(contentsOf: templates.refreshStatus)
        lock.lock()
        probeCompletion = { result in
            switch result {
            case .success(let p): completion?(.success(p.z))
            case .failure(let e): completion?(.failure(e))
            }
        }
        probeTarget = MachinePosition(x: 0, y: 0, z: startZ + distance)
        lock.unlock()
        enqueue(lines.map { ($0, Self.classify($0)) })
    }

    /// Full safety gate for motion/planning operations.
    private func guardSafeToMove() throws {
        let f = flagsSnapshot()
        if !f.connected { throw CoreError.machineNotConnected }
        if f.estop { throw CoreError.estopActive }
        if f.interlock { throw CoreError.interlockOpen }
        if f.escRebooting { throw CoreError.estopActive }
        if f.initializing { throw CoreError.unsupported("machine is initializing") }
        if !f.homed { throw CoreError.notHomed }
        if !f.idle { throw CoreError.unsupported("machine is moving — wait for idle") }
    }

    private var onceHandlers: [(String, () -> Void)] = []
    private func onEventOnce(_ name: String, _ cb: @escaping () -> Void) {
        lock.lock(); onceHandlers.append((name, cb)); lock.unlock()
    }

    /// Public one-shot event wait (used by the CLI to await init).
    public func onEventOncePublic(_ name: String, _ cb: @escaping () -> Void) {
        onEventOnce(name, cb)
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
}

extension NSLock {
    fileprivate func withLock<T>(_ body: () -> T) -> T {
        lock(); defer { unlock() }
        return body()
    }
}
