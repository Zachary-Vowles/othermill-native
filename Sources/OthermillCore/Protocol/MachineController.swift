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
        // Int(exactly:) never traps — a fuzzed 1e20 simply yields nil (P0-6)
        guard let i = Int(exactly: d.rounded(.towardZero)) else { return nil }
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
///
/// Locking discipline: `lock` guards all mutable state. Public methods take a
/// snapshot under the lock, act, then mutate under the lock again. No method
/// that acquires `lock` is ever called while it is held.
public final class MachineController: @unchecked Sendable {

    public let machine: DiscoveredMachine
    private let port: PosixSerialPort
    private let templates: NCTemplates
    private var flow: FlowController
    private let lock = NSLock()

    // State (guarded by `lock`). Round 10 P1-2: stored backing vars are
    // private; the public names are LOCKING computed accessors — before,
    // cross-thread readers (CLI send, AppModel) read them unlocked while the
    // serial thread mutated them (Swift Dictionary data race).
    private var _flags = MachineFlags()
    private var _status = StatusReport()
    private var _limits = MachineLimits()
    private var _limitsValid = false                     // tn/tm parsed from the machine
    private var _firmwareVersion: Double = 0
    private var _identityConfirmed = false   // valid fb seen before mutating init
    private var _initFailed = false
    private var _safetyTelemetrySeen = false             // sr carried ilck/safe/estp
    private var _toolOffset: Double?
    private var _cachedToolUUID: String?

    public var identityConfirmed: Bool { lock.withLock { _identityConfirmed } }
    public var initFailed: Bool { lock.withLock { _initFailed } }
    public var toolOffset: Double? { lock.withLock { _toolOffset } }
    public var cachedToolUUID: String? { lock.withLock { _cachedToolUUID } }

    public var flags: MachineFlags { lock.withLock { _flags } }
    public var status: StatusReport { lock.withLock { _status } }
    public var limits: MachineLimits { lock.withLock { _limits } }
    public var limitsValid: Bool { lock.withLock { _limitsValid } }
    public var firmwareVersion: Double { lock.withLock { _firmwareVersion } }
    public var safetyTelemetrySeen: Bool { lock.withLock { _safetyTelemetrySeen } }
    private var estopWasActive = false
    /// Round 12 P1-2: latched by every safety event (trip, e-stop, alarm,
    /// clear-alarm, forced-sleep halt) — sr.home == 1 from firmware state
    /// that predates the event must NOT re-arm motion; only a fresh
    /// two-edge homing cycle clears it.
    private var _requireRehome = false
    private var seenLimitAxes: Set<String> = []
    /// Round 9 P0-2: bumped ONLY when a real {"qr":N} frame arrives. The
    /// halt planner-empty check requires a FRESH qr (epoch advance) —
    /// clearFlowControlState() resets lineCredits to 28, so a bare
    /// credits>=28 test passed instantly with no machine confirmation and
    /// sent `~` into unflushed motion.
    private var qrResponseEpoch = 0
    /// Round 10 P0-2: the highest qr count observed since connect — planner
    /// pools vary (24/28/32) across firmware builds; the empty-planner test
    /// uses min(plannerCredits, observedMaxQR) instead of a hard-coded 28.
    /// Round 11 P0-1: updated ONLY while the machine is quiescent (an idle
    /// qr reading IS the pool size; a qr read mid-cut is just free slots)
    /// and never lets a bootstrap reading of 1-2 declare "empty".
    private var observedMaxQR = 0
    /// True while disconnect() is tearing the session down — pump() must
    /// not admit any queued line after this point (Round 11 P0-2).
    private var sessionClosing = false
    /// Round 11 P1-4: bumped on every parsed sr — the probe settle requires
    /// a FRESH status report (post-retract) before declaring quiescence.
    private var srEpoch = 0

    /// Round 11 P0-3: the single empty-planner threshold used by EVERY
    /// Hold-exit path (runHaltSteps, disconnect, emergencyHaltSync,
    /// stopJogNow). A hard-coded 28 deadlocks Hold exit on 24-slot
    /// firmware; a bootstrapped max(1, observedMaxQR) declared "empty" on
    /// any qr >= 1 and resumed into buffered motion.
    private var lastRawQR = 0
    /// Round 11 P1-2: the pool size comes from the UNCLAMPED qr (FlowController
    /// caps lineCredits at 28 — a 32-slot build reporting 28 free with 4
    /// buffered moves must NOT read as "empty").
    private func plannerEmptyThreshold() -> Int {
        lock.withLock {
            observedMaxQR >= 16 ? observedMaxQR : FlowController.plannerCredits
        }
    }

    // Init handshake — explicit phases so `initialized` can never fire before
    // the configuration cascade finishes (review P1-2)
    enum InitPhase: Equatable { case idle, awaitingIdentity, runningCascade, complete, failed }
    private var initPhase: InitPhase = .idle
    private var pendingInitLines = 0
    private var initDeadline: DispatchWorkItem?
    private var queuedSettingsLines = false

    // Streaming
    private var queue: [(String, LineType)] = []
    private var streaming = false
    private var streamFinished: ((Result<Void, Error>) -> Void)?
    private var pendingStreamCompletion: ((Result<Void, Error>) -> Void)?
    private var streamIdleWatchdog: DispatchWorkItem?
    /// One status request per job, once the mill has answered every line.
    private var tailStatusRequested = false
    /// The `(MSG@mark:…)` token the current job is waiting to see again.
    private var completionMark: String?
    private var jobsMarked = 0
    /// How long a finished job waits without any report before it fails.
    public var reportSilenceLimit: TimeInterval = 45
    private var totalStreamLines = 0
    private var sentStreamLines = 0
    private var pumpScheduled = false
    private var lastQRRequest = Date.distantPast
    /// Serializes the pump critical section (dequeue → port.write → didSend).
    /// Without it, two threads can both observe canSend==0 and write lines out
    /// of order / double-admit past the RX window (round-5 P0-1).
    private let pumpLock = NSLock()

    private var probeCompletion: ((Result<MachinePosition, Error>) -> Void)?
    private var probeTimeoutWork: DispatchWorkItem?
    /// Round 8 P0-3: after `prb` lands, the G91 retract + G90 restore are
    /// still executing — the completion moves HERE and .probing stays held
    /// until the machine is quiescent again (probeSettleWork).
    private var probeSettleWork: DispatchWorkItem?
    private var probeSettleCompletion: ((Result<MachinePosition, Error>) -> Void)?
    /// Bumped by probeZ / resetSessionState — a settle from a superseded
    /// probe must never complete or release a newer probe's claim.
    private var probeGeneration = 0
    private var probeTarget = MachinePosition()
    /// Round 10 P1-4: the requested start height — no-contact recovery
    /// retracts back here (machine coords) after a failed probe.
    private var probeStartHeight = 0.0
    /// Host-side operation lock (issue 18): claimed SYNCHRONOUSLY with the
    /// safety gate so two rapid calls can never both pass before telemetry
    /// catches up (e.g. spindle-on while a probe is descending).
    enum ActiveOperation: Equatable { case none, jogging, homing, probing }
    private var activeOperation: ActiveOperation = .none
    private var sawOperationMotion = false
    /// Round 7 P1-1: a claim that is never released by a _status edge must
    /// self-expire — a missed `stat == .jog` edge (tiny step that completes
    /// between two sr reports) can no longer wedge the controller.
    private var opWatchdog: DispatchWorkItem?
    private var opWatchdogStarted = Date.distantPast
    /// Two-edge homing completion (issue 17): require the MCU to actually
    /// START homing before a stale `sr.home == 1` may complete the cycle.
    private var homingInProgress = false
    private var sawHomingStart = false
    private var configReadCount = 0
    private var configReadCompletion: (() -> Void)?

    // Jog resume timer (cancellable — must die on cancel/pause/disconnect)
    private var jogResumeWork: DispatchWorkItem?
    /// Round 8 P1-3: monotonic generation for jogResumeWork — a work item
    /// from a previous jog cycle must never fire mid-jog even if some path
    /// misses cancelJogResumeTimer().
    private var jogResumeEpoch = 0
    // Delayed halt sequence from cancel() — must die on connect/disconnect/
    // new cancel (review round 2 P0-1: a stale halt could kill a NEW job's
    // spindle). `haltEpoch` invalidates queued M5/verify/retract steps.
    private var haltWork: DispatchWorkItem?
    private var haltEpoch = 0
    /// Private serial queue for delayed halt steps — NEVER the serial read
    /// thread (a sleep there would starve telemetry / E-Stop delivery).
    private let haltQueue = DispatchQueue(label: "othermill.halt", qos: .userInitiated)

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
            self.failAllPending(reason: .machineNotConnected)
            self.resetSessionState()          // never resume an old job (issue 10)
            self.lock.lock()
            self._flags.connected = false
            self._flags.idle = true
            let f = self._flags
            self.lock.unlock()
            self.onFlagsChanged?(f)
            self.onDisconnected?(reason)
        }
    }

    private func log(_ line: String, received: Bool) { onLog?(line, received) }
    private func event(_ s: String) { onEvent?(s) }

    private func flagsSnapshot() -> MachineFlags { lock.withLock { _flags } }

    private func updateFlags(_ mutate: (inout MachineFlags) -> Void) {
        lock.lock()
        mutate(&_flags)
        let f = _flags
        lock.unlock()
        onFlagsChanged?(f)
    }

    // MARK: - Connection lifecycle (§4.1)

    @discardableResult
    public func connect() -> Bool {
        resetSessionState()
        guard port.open() else { return false }
        lock.lock()
        flow = FlowController(arch: machine.type.arch)
        _flags = MachineFlags()
        _status = StatusReport()
        _limitsValid = false
        pendingInitLines = 0
        _identityConfirmed = false
        _initFailed = false
        _safetyTelemetrySeen = false
        initPhase = .idle
        seenLimitAxes.removeAll()
        lock.unlock()
        lock.withLock { _requireRehome = false }   // Round 12 P1-2: fresh session
        updateFlags { $0.connected = true }
        log("Opening connection to \(machine.type.label) device", received: false)
        if machine.type == .avrFTDI {
            sendInit("rx")
        }
        machineInit()
        return true
    }

    /// Drops every piece of per-connection session state: queued lines, the
    /// streaming flag, timers, one-shot handlers and the e-stop latch. A
    /// reconnect must never resume a previous job's remaining lines (issue 10).
    private func resetSessionState() {
        lock.lock()
        queue.removeAll()
        streaming = false
        sessionClosing = false   // Round 11 P0-2: a fresh connect re-opens the pump
        observedMaxQR = 0        // Round 11 P2-3: per-session planner baseline
        qrResponseEpoch = 0
        streamFinished = nil
        pendingStreamCompletion = nil
        streamIdleWatchdog?.cancel()
        streamIdleWatchdog = nil
        totalStreamLines = 0
        sentStreamLines = 0
        pumpScheduled = false
        lastQRRequest = .distantPast
        probeCompletion = nil
        probeTimeoutWork?.cancel()
        probeTimeoutWork = nil
        probeSettleWork?.cancel()
        probeSettleWork = nil
        probeSettleCompletion = nil
        probeGeneration &+= 1            // Round 8 P0-3: stale settles can never fire
        jogResumeWork?.cancel()
        jogResumeWork = nil
        haltWork?.cancel()
        haltWork = nil
        haltEpoch &+= 1
        estopWasActive = false
        onceHandlers.removeAll()
        activeOperation = .none
        sawOperationMotion = false
        opWatchdog?.cancel()
        opWatchdog = nil
        opWatchdogStarted = .distantPast
        homingInProgress = false
        sawHomingStart = false
        configReadCompletion = nil
        configReadCount = 0
        queuedSettingsLines = false
        initDeadline?.cancel()
        initDeadline = nil
        lock.unlock()
    }

    /// The SINGLE halt path on quit / Ctrl-C / disconnect: feedhold + planner
    /// flush, wait for deceleration, raw M5, then a BOUNDED drain-and-close
    /// so the final M5 actually leaves the port (issue 3). No TCOFLUSH: the
    /// kernel TX queue holds only complete lines and a flush can leave a
    /// half-line that the next M5 would splice onto (issue 7).
    public func disconnect() {
        let wasConnected = lock.withLock { _flags.connected }
        guard wasConnected else {
            resetSessionState()
            port.close()
            return
        }
        // Round 11 P0-2: tear the HOST session down FIRST and gate pump() —
        // otherwise the qr poll during the halt sequence lets pump() stream
        // fresh cutting moves right before `~` + port close.
        lock.withLock { sessionClosing = true }
        flushJobQueue(reason: .machineNotConnected)
        invalidateHalt()
        sendLineRaw("!\n")
        // Wait (bounded, ≤2.5 s) for feedhold deceleration to finish BEFORE
        // the planner flush: an M5 sent while the machine is still in Hold
        // is either queued (won't run) or swept away by the `%` flush — the
        // spindle keeps spinning after quit/Ctrl-C (issue 8).
        settleForHalt(timeout: 2.5)
        if machine.type == .avrFTDI {
            sendLineRaw("{\"qf\":\"\"}\n")
        } else {
            sendLineRaw("%\n")
        }
        Thread.sleep(forTimeInterval: 0.15)   // let the planner flush land
        // Round 10 P0-2: quit/Ctrl-C get the SAME Hold-exit + M5 + spindle
        // verification as cancel() — otherwise the port closes with M5
        // sitting unexecuted in a paused planner and the spindle spins on.
        let epoch = lock.withLock { haltEpoch &+= 1; return haltEpoch }
        var inHold = false
        for _ in 0..<6 {
            let st = lock.withLock { _status.stat }
            if st == .hold { inHold = true; break }
            if !st.isMoving && st != .run { break }
            Thread.sleep(forTimeInterval: 0.1)
        }
        if inHold {
            let startQr = lock.withLock {
                flow.lineCredits = 0
                return qrResponseEpoch
            }
            for _ in 0..<4 {
                sendInit("qr")
                Thread.sleep(forTimeInterval: 0.12)
                let threshold = plannerEmptyThreshold()
                let empty = lock.withLock { qrResponseEpoch > startQr &&
                                            lastRawQR >= threshold }
                if empty { sendLineRaw("~\n"); break }
            }
        }
        sendLineRaw("M5\n")
        if machine.type == .avrFTDI { sendInit("rx") }
        for _ in 0..<2 {                      // bounded verify (≤0.6 s)
            if spindleConfirmedOff { break }
            sendLineRaw("M5\n")
            requestSR()
            Thread.sleep(forTimeInterval: 0.3)
        }
        _ = epoch                              // haltWork already invalidated
        failAllPending(reason: .machineNotConnected)
        resetSessionState()
        port.drainAndClose(timeout: 0.5)      // TIOCOUTQ poll, then close
        lock.withLock {
            _flags.connected = false
            _flags.idle = true
        }
    }

    /// Invalidates every pending/delayed halt step.
    private func invalidateHalt() {
        lock.lock()
        haltEpoch &+= 1
        let w = haltWork
        haltWork = nil
        lock.unlock()
        w?.cancel()
    }

    public var isConnected: Bool { port.isOpen }

    /// `sendInit` — transmits `{"<name>":""}\r` (§4.2).
    private func sendInit(_ name: String) {
        let line = "{\"" + name + "\":\"\"}\r"
        if !port.write(Array(line.utf8)) {
            log("write failed for request \(name) — link may be down", received: false)
            return
        }
        lock.lock()
        flow.didSend(line: line, wirePayload: line, type: .request)
        lock.unlock()
        log(line, received: false)
    }

    /// machineInit (§4.3), identity-gated: phase 1 sends a read-only
    /// `{"sys":null}` and waits for a firmware build (`fb`) before any
    /// mutating command reaches the device (review P1-8). Non-TinyG devices
    /// fail init and stay locked out instead of receiving configuration writes.
    public func machineInit() {
        // Re-prove identity on EVERY init: after an e-stop mid-cascade the
        // cascade must run again, not skip straight past it (issue 5).
        lock.withLock {
            _safetyTelemetrySeen = false      // profile may change mid-session (round-4 P1-4)
            _identityConfirmed = false
            _initFailed = false
            initPhase = .idle
            pendingInitLines = 0
        }
        updateFlags { $0.initializing = true; $0.idle = true }

        // Phase 1: read-only identity interrogation
        lock.lock()
        pendingInitLines = 1
        initPhase = .awaitingIdentity
        lock.unlock()
        enqueue([("{\"sys\":null}", .request)])

        // Identity timeout: a device that never reports `fb` is not a mill.
        let deadline = DispatchWorkItem { [weak self] in
            guard let self else { return }
            let confirmed = self.lock.withLock { self._identityConfirmed }
            guard !confirmed else { return }
            self.lock.withLock {
                self.pendingInitLines = 0
                self._initFailed = true
                self.initPhase = .failed
            }
            self.log("init failed: no firmware identity (fb) — refusing to configure", received: false)
            self.finishInitialization(failed: true)
        }
        lock.lock()
        initDeadline?.cancel()
        initDeadline = deadline
        lock.unlock()
        DispatchQueue.global().asyncAfter(deadline: .now() + 8, execute: deadline)
    }

    /// Phase 2 — the full configuration cascade, only after identity is proven.
    private func runConfigurationCascade() {
        // Vendor binary ground truth (§1): the g2 template branch is used for
        // tinyGType 2 ONLY; Type 3 takes the TinyG-classic branch. Any Type-3
        // deviation must be confirmed on hardware first (issue 19).
        let g2 = machine.type == .armOpenMoko
        var initLines = templates.machineInit(g2: g2)
        // Round 9 P1-7: NEVER write Bantam kinematics (ja=1000000, mt=600)
        // to a board whose firmware build is outside the known Othermill
        // range — the shared VID/PIDs make stock TinyG v2 / Arduino Due
        // collisions real. The rest of the cascade (read-only profile
        // setup + _status requests) still runs.
        // Round 10 P2-3: {"mt":600} sits OUTSIDE the {{#g2}} block in
        // MachineInit.nc, so Type 3 (.armAtmel — shares 03EB:6124 with the
        // Arduino Due) received it even after the Round-9 gate. Any
        // non-AVR device with an unrecognized build skips BOTH writes.
        if machine.type != .avrFTDI {
            let fb = lock.withLock { _firmwareVersion }
            if fb > 0, !(100..<200).contains(fb) {
                initLines.removeAll { line in
                    line.contains("\"ja\"") || line.contains("\"mt\"")
                }
                event("WARNING: unrecognized firmware build \(String(format: "%.2f", fb)) — kinematics writes SKIPPED; verify this device before running jobs")
            }
        }
        initLines.append("{\"qv\":1}")            // queue reports → planner credits
        // Round 12 P2-1: refreshLines LAST — the {"qr":""} probe lands when
        // the host queue is empty, so observedMaxQR calibrates the real
        // planner pool size during init (24/28/32-slot builds).
        initLines.append("G21 G90")              // Round 9 P0-6: assert metric+absolute at connect
        initLines += templates.requestSettings
        initLines += refreshLines
        // Round 11 P1-1 / Round 12 P1-1: {"qr":""} REQUEST lines are poll
        // probes, not cascade steps — their responses are excluded from the
        // pendingInitLines countdown, so the count must exclude the requests
        // too. Computed AFTER refreshLines is appended (that is the only
        // source of {"qr":""}).
        let qrProbeCount = initLines.filter { $0.contains("\"qr\"") }.count

        lock.lock()
        pendingInitLines = initLines.count - qrProbeCount
        queuedSettingsLines = true
        initPhase = .runningCascade
        lock.unlock()

        // Safety timeout: never leave the UI locked out if a response is lost.
        let deadline = DispatchWorkItem { [weak self] in
            guard let self else { return }
            let still = self.lock.withLock { self.pendingInitLines > 0 }
            if still {
                self.lock.withLock { self.pendingInitLines = 0 }
                self.log("init timeout — continuing", received: false)
                self.finishInitialization(failed: false)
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

    private func finishInitialization(failed: Bool) {
        lock.lock()
        initDeadline?.cancel()
        initDeadline = nil
        lock.unlock()
        lock.withLock { initPhase = failed ? .failed : .complete }
        updateFlags {
            $0.initializing = false
            if failed { $0.idle = true }
        }
        lock.lock()
        let settingsDone = queuedSettingsLines
        let completion = configReadCompletion
        configReadCompletion = nil
        queuedSettingsLines = false
        lock.unlock()
        if !failed {
            event("initialized")
            fireOnce("initialized")
        }
        if settingsDone, let completion {
            DispatchQueue.global().async { completion() }
        }
    }

    /// Fails every pending completion (stream/probe/settings) — used on
    /// disconnect, estop flush, and safety trips (review P0-3.5).
    private func failAllPending(reason: CoreError) {
        lock.lock()
        let wd = streamIdleWatchdog
        streamIdleWatchdog = nil
        let streamDone = pendingStreamCompletion
        pendingStreamCompletion = nil
        let streamNow = streamFinished
        streamFinished = nil
        let probeDone = probeCompletion
        probeCompletion = nil
        // Round 8 P0-3: a probe whose prb already landed holds its completion
        // in the settle slot — cancel/estop/disconnect must still fail it.
        let probeSettleDone = probeSettleCompletion
        probeSettleCompletion = nil
        let jogResume = jogResumeWork
        jogResumeWork = nil
        // Round 7 P0-1: these four mutations USED to run between two
        // unmatched lock.unlock() calls — every e-stop / Ctrl-C / disconnect
        // double-unlocked the NSLock (ownership fault) and raced the
        // operation/homing state. Reset them inside the critical section.
        activeOperation = .none
        sawOperationMotion = false
        opWatchdog?.cancel()
        opWatchdog = nil
        opWatchdogStarted = .distantPast
        homingInProgress = false
        sawHomingStart = false
        lock.unlock()
        wd?.cancel()
        jogResume?.cancel()
        // Round 10 P1-5: completions fire ASYNCHRONOUSLY — failAllPending
        // runs on the pump thread (pumpLock held); a synchronous completion
        // that touched enqueue()/refreshStatus() would self-deadlock.
        if let streamDone { DispatchQueue.global().async { streamDone(.failure(reason)) } }
        if let streamNow { DispatchQueue.global().async { streamNow(.failure(reason)) } }
        if let probeDone { DispatchQueue.global().async { probeDone(.failure(reason)) } }
        if let probeSettleDone { DispatchQueue.global().async { probeSettleDone(.failure(reason)) } }
    }

    // MARK: - Queue / streaming (§5.3)

    public func enqueue(_ lines: [(String, LineType)]) {
        // A line larger than the RX window can never be admitted. Silently
        // dropping it mid-job would skip a move, so abort instead (issue 4).
        var filtered: [(String, LineType)] = []
        var oversize = false
        for (line, type) in lines {
            if type != .comment, line.utf8.count + 1 > FlowController.pendingBytesMax {
                log("refused: line exceeds the \(FlowController.pendingBytesMax)-byte RX window (\(line.utf8.count) bytes)", received: false)
                oversize = true
                continue
            }
            filtered.append((line, type))
        }
        if oversize {
            cancel(retractZ: false, reason: .unsupported("line exceeds RX buffer"))
            return
        }
        guard !filtered.isEmpty else { return }
        lock.lock()
        queue.append(contentsOf: filtered)
        lock.unlock()
        pump()
    }

    /// Stream a G-code program. Completion fires when the host queue drains
    /// AND the machine reports a non-moving state (not when bytes leave the
    /// host — the planner may still be cutting).
    public func runProgram(_ lines: [String], completion: ((Result<Void, Error>) -> Void)? = nil) {
        guard isConnected else { completion?(.failure(CoreError.machineNotConnected)); return }
        // a canonical line over the RX window can never be streamed safely
        // (issue 4) — refuse the whole job up front
        if lines.contains(where: { $0.utf8.count + 1 > FlowController.pendingBytesMax }) {
            completion?(.failure(CoreError.unsupported("line exceeds RX buffer")))
            return
        }
        do { try guardSafeToMove() } catch { completion?(.failure(error)); return }
        lock.lock()
        if streaming || activeOperation != .none {
            lock.unlock()
            completion?(.failure(CoreError.unsupported(
                activeOperation == .none ? "job already streaming" : "operation \(activeOperation) is active")))
            return
        }
        // Modal enforcement: ALWAYS start in metric + absolute with canned
        // cycles cancelled — the preview parser starts mm/absolute with no
        // motion mode, so hardware and preview stay consistent (Round 11
        // P1-3: the parser rejects bare axis words with no motion mode).
        var program: [String] = ["G21 G90 G80"]
        program += lines
        program.append("M5")   // never leave the spindle spinning after a job
        program.append("G90")
        program.append("G21")

        streaming = true
        streamFinished = completion
        totalStreamLines = program.count
        sentStreamLines = 0
        flow.killFlag = false
        haltWork?.cancel()   // a stale delayed M5 must never fire mid-cut (round-3 P0-1)
        haltWork = nil
        haltEpoch &+= 1
        queue.removeAll()
        queue.append(contentsOf: program.map { ($0, Self.classify($0)) })
        lock.unlock()
        onStreamProgress?(0, program.count)
        pump()
    }

    /// Classify a gcode line (comment vs motion vs other) per §5.3.
    /// Token-aware and trap-safe: `G10`, `G28.2`, `G38.2` are NOT motion;
    /// `G53 G0 Z0` is; modal lines (bare `X10 Y20`) count as motion.
    public static func classify(_ line: String) -> LineType {
        let t = line.trimmingCharacters(in: .whitespaces)
        if t.isEmpty || t.hasPrefix("(") || t.hasPrefix(";") || t == "%" {
            return .comment
        }
        let words = GCodeParser.tokenize(t.uppercased())
        var sawG = false
        for (letter, value) in words {
            guard letter == "G" else { continue }
            sawG = true   // fractional G words (G28.2, G38.2) count as G
            if let g = Int(exactly: value), [0, 1, 2, 3].contains(g) { return .motion }
        }
        if sawG { return .gcode }
        if words.contains(where: { "XYZ".contains($0.0) }) {
            return .motion
        }
        return .gcode
    }

    /// True when a _status code should abort a stream (alarm/fatal classes).
    private static func isStreamFatal(_ code: Int) -> Bool {
        switch code {
        case 0, 2, 3, 4, 5, 6: return false
        // Round 11 P1-6: STAT_ERROR (1) must abort — the old `default:
        // code >= 9` let it fall through as non-fatal (1 >= 9 == false).
        default: return code == 1 || code >= 9
        }
    }

    private func pump() {
        guard isConnected else { return }
        pumpLock.lock()          // one pump at a time (round-5 P0-1 / issue 6)
        let post = pumpLocked()
        pumpLock.unlock()
        post?()                  // runs AFTER pumpLock is released
    }

    /// Pump body. MUST be called with `pumpLock` held. Returns an optional
    /// action that must run AFTER the lock is released (it may re-enter
    /// pump(), e.g. cancel()).
    private func pumpLocked() -> (() -> Void)? {
        while true {
            lock.lock()
            // Round 11 P0-2: once disconnect() starts tearing the session
            // down, no queued line may reach the wire.
            if sessionClosing { lock.unlock(); return nil }
            // Abort immediately if a safety interlock trips mid-stream (§7.3)
            if streaming, !flow.killFlag,
               _flags.interlock || _flags.estop || _flags.escRebooting || _flags.alarmed {
                streaming = false
                let finished = streamFinished
                streamFinished = nil
                queue.removeAll()
                lock.unlock()
                // Round 11 P1-3: async — pumpLock is still held until this
                // function returns; a synchronous completion re-entering
                // enqueue()/runProgram() would self-deadlock.
                if let finished { DispatchQueue.global().async { finished(.failure(CoreError.safetyStop)) } }
                return { [weak self] in
                    self?.cancel(retractZ: false, reason: .safetyStop)
                }
            }
            guard !queue.isEmpty else {
                let wasStreaming = streaming
                let finished = streamFinished
                if wasStreaming && queue.isEmpty {
                    streaming = false
                    streamFinished = nil
                }
                lock.unlock()
                // completed OUTSIDE the lock (review P0-1: scheduleStreamIdle
                // acquires lock; calling it while held deadlocks on drain)
                if wasStreaming, finished != nil {
                    scheduleStreamIdleCompletion(finished)
                }
                return nil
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
            } else if verdict == -6 {
                // a line that can never fit the RX window: abort, never skip
                // a move silently (issue 4)
                queue.removeFirst()
                let finished = streamFinished
                streamFinished = nil
                streaming = false
                queue.removeAll()
                lock.unlock()
                log("oversize line exceeds the RX window — aborting", received: false)
                // Round 11 P1-3: async (pumpLock held — see safety-trip branch)
                if let finished { DispatchQueue.global().async { finished(.failure(CoreError.unsupported("line exceeds RX buffer"))) } }
                return { [weak self] in
                    self?.cancel(retractZ: false, reason: .unsupported("line exceeds RX buffer"))
                }
            } else {
                // blocked: ARM planner full → poll qr instead of blind waiting
                // (only when the RX window can still accept the poll itself)
                if machine.type != .avrFTDI, type == .motion || type == .gcode,
                   flow.pendingBytes < FlowController.pendingBytesMax - 16,
                   Date().timeIntervalSince(lastQRRequest) > 0.4 {
                    lastQRRequest = Date()
                    lock.unlock()
                    sendInit("qr")
                } else {
                    lock.unlock()
                }
                schedulePumpRetry()
                return nil
            }
        }
    }

    /// Deduplicated 50 ms retry (prevents exponential timer storms).
    private func schedulePumpRetry() {
        // ALWAYS called with `lock` released (issue 12 — one convention)
        lock.lock()
        if pumpScheduled { lock.unlock(); return }
        pumpScheduled = true
        lock.unlock()
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.05) { [weak self] in
            guard let self else { return }
            self.lock.lock()
            self.pumpScheduled = false
            self.lock.unlock()
            self.pump()
        }
    }

    /// Complete a finished stream once the mill reports idle and then answers
    /// an end-of-job marker, as the vendor app does. If the mill goes quiet
    /// for 45 s first, the job fails: nobody knows whether it finished.
    /// MUST be called with `lock` NOT held (review P0-1).
    private func scheduleStreamIdleCompletion(_ finished: ((Result<Void, Error>) -> Void)?) {
        guard let finished else { return }
        lock.lock()
        pendingStreamCompletion = finished
        tailStatusRequested = false
        completionMark = nil
        lock.unlock()
        armStreamIdleWatchdog()
        requestTailStatusIfAnswered()
    }

    /// Reports sent before the mill read the job's last line say nothing about
    /// that line's motion. Once every line is answered, ask for one report, so
    /// a job that causes no further reports still completes promptly.
    private func requestTailStatusIfAnswered() {
        let ask = lock.withLock { () -> Bool in
            guard pendingStreamCompletion != nil, !tailStatusRequested,
                  flow.pendingBytes == 0 else { return false }
            tailStatusRequested = true
            return true
        }
        if ask { requestSR() }
    }

    /// Sends `(MSG@mark:<token>)` once per job. The firmware repeats the text
    /// in its response to that line.
    private func sendCompletionMark() {
        let token = lock.withLock { () -> String? in
            guard pendingStreamCompletion != nil, completionMark == nil else { return nil }
            jobsMarked += 1
            completionMark = "job\(jobsMarked)"
            return completionMark
        }
        if let token { writeLine("(MSG@mark:\(token))", type: .gcode) }
    }

    /// Completes the job when its marker comes back. A mill set to a JSON
    /// verbosity below 2 answers the line without the text; that answer is
    /// enough, because the marker is only sent after the mill reported idle.
    private func completeIfMarkAnswered(message: String?) {
        let done = lock.withLock { () -> Bool in
            guard let token = completionMark, !_flags.alarmed else { return false }
            return message == "@mark:\(token)" || flow.pendingBytes == 0
        }
        guard done, let finished = claimStreamIdleCompletion() else { return }
        // Round 11 P1-3: async — this runs on othermill.serial.read.
        DispatchQueue.global().async { finished(.success(())) }
    }

    /// (Re)arms the 45 s limit. Every _status report received while the
    /// planner is still draining pushes it out, so a slow-but-moving cut never
    /// trips it (issue 9). It fires only after 45 s with NO _status reports at
    /// all, when the mill may still be cutting.
    private func armStreamIdleWatchdog() {
        lock.lock()
        guard pendingStreamCompletion != nil else { lock.unlock(); return }
        streamIdleWatchdog?.cancel()
        let deadline = DispatchWorkItem { [weak self] in
            guard let self else { return }
            let tripped = self.lock.withLock {
                self._flags.interlock || self._flags.estop || self._flags.alarmed
            }
            if let owned = self.claimStreamIdleCompletion() {
                // Round 11 P1-3: async — the watchdog fires on a global-queue
                // thread, but completions must never run with controller
                // internals in flight.
                DispatchQueue.global().async {
                    owned(.failure(tripped ? CoreError.safetyStop : CoreError.unsupported(
                        "the mill stopped reporting before the job was confirmed complete — check it")))
                }
            }
        }
        streamIdleWatchdog = deadline
        lock.unlock()
        DispatchQueue.global().asyncAfter(deadline: .now() + reportSilenceLimit, execute: deadline)
    }

    /// Claims (and cancels) the idle watchdog; returns the owned completion.
    private func claimStreamIdleCompletion() -> ((Result<Void, Error>) -> Void)? {
        lock.lock()
        let wd = streamIdleWatchdog
        streamIdleWatchdog = nil
        let finished = pendingStreamCompletion
        pendingStreamCompletion = nil
        completionMark = nil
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
            log("write failed — aborting (partial line would splice G-code)", received: false)
            // a half-delivered line leaves an unterminated fragment in the MCU
            // RX buffer; continuing would splice the next line onto it (P0-7.2)
            cancel(retractZ: false, reason: .serial("partial write — link aborted"))
            return
        }
        lock.lock()
        flow.didSend(line: line, wirePayload: payload, type: type)
        lock.unlock()
        log(payload, received: false)
        // `%` boundary: the original app dumps buffers, arms a kill-flag and
        // resumes (finishFlush) 1 s later (§5.3). The resync runs on a fresh
        // thread — pump() re-entrancy is guarded by pumpLock being released
        // before this fires (asyncAfter ⇒ different execution context).
        if payload.contains("%") {
            DispatchQueue.global().asyncAfter(deadline: .now() + 1.0) { [weak self] in
                guard let self, self.isConnected else { return }
                self.lock.lock()
                self.flow.finishFlush()
                self.lock.unlock()
                // Round 8 P1-2: on AVR the flush window must be re-queried —
                // clearFlowControlState never touched charWindow and the
                // footers were discarded with the flush.
                if self.machine.type == .avrFTDI { self.sendInit("rx") }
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
        var settingsDone: (() -> Void)? = nil
        if let r = J.object(obj, "r") {
            var statusCode = 0
            if let f = obj["f"] as? [Any], f.count >= 3 {
                // Round 10 P2-6: trap-safe Int extraction — (f[i] as?
                // NSNumber)?.intValue on a fuzzed 1e30 footer silently
                // truncates; Int(exactly:) rejects instead.
                func footInt(_ i: Int, in range: ClosedRange<Int>) -> Int? {
                    guard f.count > i, let d = (f[i] as? NSNumber)?.doubleValue,
                          d.isFinite, let v = Int(exactly: d.rounded(.towardZero)),
                          range.contains(v) else { return nil }
                    return v
                }
                let p0 = footInt(0, in: 0...100) ?? 1
                if p0 != 1 {
                    log("protocol footer mismatch: f[0]=\(p0) (expected 1)", received: true)
                }
                let st = footInt(1, in: 0...255) ?? 0
                let linelen = footInt(2, in: 0...10_000) ?? 0
                lock.lock()
                statusCode = flow.processFooter(protocolVersion: p0, status: st, processedLength: linelen)
                // standalone read-settings completion (issue 19): each
                // request line gets exactly one footer — decrement until the
                // last response, then fire the callback
                if configReadCount > 0 {
                    configReadCount -= 1
                    if configReadCount == 0 {
                        settingsDone = configReadCompletion
                        configReadCompletion = nil
                    }
                }
                lock.unlock()
                shouldPump = true
            }
            if processResponse(r, statusCode) { shouldPump = true }
            if obj["f"] != nil { completeIfMarkAnswered(message: J.string(r, "msg")) }
        }
        if let settingsDone { DispatchQueue.global().async(execute: settingsDone) }
        if let sr = J.object(obj, "sr") {
            processStatusResponse(sr)
        }
        if let prb = J.object(obj, "prb") {
            processProbe(prb)
        }
        if let qr = J.int(obj, "qr", in: 0...64) {
            lock.lock()
            flow.processQueueReport(buffersAvailable: qr)
            qrResponseEpoch &+= 1   // Round 9 P0-2: a REAL qr frame arrived
            lastRawQR = qr          // Round 11 P1-2: UNCLAMPED (FlowController caps lineCredits at 28)
            // Round 11 P0-1: only a quiescent reading reveals the true pool
            // size — mid-cut readings (partially full planner) would let a
            // later halt test pass against 2 buffered moves.
            // Round 11 P1-4: only a FULLY quiescent reading reveals the
            // pool size — a tail drain (pending completion) or a claimed
            // operation can report a partially-full planner.
            let quiescent = _status.stat == .ready || _status.stat == .stop || _status.stat == .end
            if quiescent, !streaming, pendingStreamCompletion == nil,
               activeOperation == .none, queue.isEmpty {
                observedMaxQR = max(observedMaxQR, qr)
            }
            lock.unlock()
            shouldPump = true
        }
        if let er = J.object(obj, "er") {
            let st = J.int(er, "st") ?? 0
            let msg = J.string(er, "msg") ?? ""
            log("ER \(st) \(msg)", received: true)
        }
        if shouldPump { pump() }
        requestTailStatusIfAnswered()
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
        // sys → firmware version + identity
        if let sys = J.object(r, "sys"), let fb = J.number(sys, "fb"),
           fb > 0, fb < 10_000 {   // plausible TinyG/g2core build range (P1-8)
            let wasConfirmed = lock.withLock { _identityConfirmed }
            lock.lock()
            _firmwareVersion = fb
            _identityConfirmed = true
            lock.unlock()
            if !wasConfirmed {
                log("firmware identity: fb \(fb)", received: true)
                // Round 8 P1-5: the VID/PIDs we match (1D50:606D / 03EB:6124)
                // are shared by stock TinyG v2 / g2core / Arduino Due. Before
                // writing Bantam kinematics (ja=1000000, mt=600) warn loudly
                // when the build number is outside any known Othermill
                // firmware family: ARM g2core forks report fb ~100–199,
                // TinyG-classic (V1) below 2. Motion on ARM is additionally
                // blocked until real safety telemetry is seen (P0-4).
                if machine.type != .avrFTDI, !(100..<200).contains(fb) {
                    event("WARNING: firmware build \(fb) is not a known Othermill (g2) build — verify this device before running jobs")
                    log("unrecognized firmware build \(fb) — kinematics writes will be SKIPPED; verify this device manually", received: false)
                }
                // Phase 2: now safe to send the mutating configuration cascade
                DispatchQueue.global().async { [weak self] in self?.runConfigurationCascade() }
            }
        }
        // axis config → soft _limits (g2core: "tn" travel-min / "tm" travel-max)
        readAxisConfig(r, axisKey: "x")
        readAxisConfig(r, axisKey: "y")
        readAxisConfig(r, axisKey: "z")
        // AVR free-RX readback
        if let rx = J.number(r, "rx"), let rxi = J.int(r, "rx", in: 0...4096) {
            lock.lock()
            flow.processRXReport(rxi)
            lock.unlock()
            pump = true
        }
        // g55 → tool offset
        if let g55 = J.object(r, "g55"), let c = J.number(g55, "c") {
            lock.lock()
            _toolOffset = c
            lock.unlock()
        }
        // jid → cached job id (4 words, trap-safe)
        if r.keys.contains(where: { $0.hasPrefix("jid") }) {
            let words = ["jida", "jidb", "jidc", "jidd"].compactMap { key -> String? in
                guard let d = J.number(r, key), d.isFinite else { return nil }
                // firmware stores raw uint32 words in float slots: recover via
                // Float.bitPattern (review round-3 P1-5)
                let f = Float(d)
                guard f.isFinite else { return nil }
                return String(UInt32(bitPattern: Int32(bitPattern: f.bitPattern)), radix: 16)
            }
            if words.count == 4 {
                lock.lock()
                _cachedToolUUID = words.joined(separator: "-")
                lock.unlock()
            }
        }
        // init handshake: initializing clears only after the LAST cascade
        // response — the identity probe does not count (review P1-2).
        // Round 11 P2-3: a solicited {"r":{"qr":N}} poll response is NOT a
        // cascade line — it must not consume a pending slot (it fired "init
        // complete" before RequestSettings/G21 G90 had landed).
        let isQrPollResponse = r["qr"] != nil && r.count <= 2
        lock.lock()
        if initPhase == .runningCascade, pendingInitLines > 0, !isQrPollResponse {
            pendingInitLines -= 1
            let done = pendingInitLines == 0
            lock.unlock()
            if done { finishInitialization(failed: false) }
        } else {
            lock.unlock()
        }
        // solicited queue reports arrive nested in r ({"r":{"qr":N},…}) —
        // without this the poll in pump() is silently discarded (P0-8.2)
        if let qr = J.int(r, "qr", in: 0...64) {
            lock.lock()
            flow.processQueueReport(buffersAvailable: qr)
            qrResponseEpoch &+= 1   // Round 9 P0-2: a REAL qr frame arrived
            lastRawQR = qr          // Round 11 P1-2: UNCLAMPED (FlowController caps lineCredits at 28)
            // Round 11 P1-4: only a FULLY quiescent reading reveals the
            // pool size — a tail drain (pending completion) or a claimed
            // operation can report a partially-full planner.
            let quiescent = _status.stat == .ready || _status.stat == .stop || _status.stat == .end
            if quiescent, !streaming, pendingStreamCompletion == nil,
               activeOperation == .none, queue.isEmpty {
                observedMaxQR = max(observedMaxQR, qr)
            }
            lock.unlock()
            pump = true
        }
        // stream abort on fatal _status (alarm/buffer-fatal classes) — also
        // during the planner tail drain (round-5 P0-3)
        if code != 0, Self.isStreamFatal(code),
           lock.withLock({ streaming || pendingStreamCompletion != nil ||
                           probeCompletion != nil || probeSettleCompletion != nil }) {
            cancel(retractZ: false, reason: .safetyStop)
        }
        return pump
    }

    private func readAxisConfig(_ r: [String: Any], axisKey: String) {
        guard let axis = J.object(r, axisKey) else { return }
        // g2core travel limits: "tn" (min) / "tm" (max); older builds: "min"/"max"
        let mn = J.number(axis, "tn") ?? J.number(axis, "min")
        let mx = J.number(axis, "tm") ?? J.number(axis, "max")
        guard let mn, let mx, mx > mn else { return }
        // physical sanity: a rogue device must not command a 1e30 travel
        guard abs(mn) <= 500, abs(mx) <= 500 else { return }
        lock.lock()
        switch axisKey {
        case "x": _limits.min.x = mn; _limits.max.x = mx
        case "y": _limits.min.y = mn; _limits.max.y = mx
        case "z": _limits.min.z = mn; _limits.max.z = mx
        default: break
        }
        seenLimitAxes.insert(axisKey)
        if seenLimitAxes.isSuperset(of: ["x", "y", "z"]) { _limitsValid = true }
        lock.unlock()
    }

    private func processStatusResponse(_ sr: [String: Any]) {
        // ---- snapshot under lock, then mutate state WITHOUT holding it ----
        lock.lock()
        let rehomeLatch = _requireRehome   // Round 12 P1-2: locked snapshot
        var s = _status
        // delta reports: MERGE keys, never overwrite (review P1-2 — a delta
        // without "coor" must not clobber the active WCS). Keys are allowlisted
        // and bounded so a rogue stream cannot grow memory unboundedly (P2-2).
        let knownKeys: Set<String> = ["mpox", "mpoy", "mpoz", "posx", "posy", "posz",
                                      "ofsx", "ofsy", "ofsz", "g55x", "g55y", "g55z",
                                      "unit", "stat", "coor", "momo", "dist", "home",
                                      "mots", "plan", "line", "path", "frmo", "prbe",
                                      "safe", "estp", "estpc", "spc", "hold", "macs",
                                      "cycs", "sps", "feed", "vel", "tool", "ilck"]
        for (k, v) in sr where knownKeys.contains(k) {
            if let d = (v as? NSNumber)?.doubleValue, d.isFinite, s.raw.count < 128 {
                s.raw[k] = d
            }
        }
        srEpoch &+= 1   // Round 11 P1-4: a fresh report landed
        if let stat = J.int(sr, "stat", in: 0...255) {
            s.stat = CombinedState(rawValue: stat) ?? .initializing
        }
        if let x = J.number(sr, "mpox") { s.mpos.x = x }
        if let y = J.number(sr, "mpoy") { s.mpos.y = y }
        if let z = J.number(sr, "mpoz") { s.mpos.z = z }
        if let x = J.number(sr, "posx") { s.pos.x = x }
        if let y = J.number(sr, "posy") { s.pos.y = y }
        if let z = J.number(sr, "posz") { s.pos.z = z }
        // work coords fallback: mpos − ofs when the profile omits posx/y/z
        if sr["posx"] == nil, let ox = s.raw["ofsx"] { s.pos.x = s.mpos.x - ox }
        if sr["posy"] == nil, let oy = s.raw["ofsy"] { s.pos.y = s.mpos.y - oy }
        if sr["posz"] == nil, let oz = s.raw["ofsz"] { s.pos.z = s.mpos.z - oz }
        if let f = J.number(sr, "feed") { s.feed = f }
        if let sp = J.number(sr, "sps") { s.spindleSpeed = sp }
        if let h = J.number(sr, "home"), let hu = Int(exactly: h.rounded(.towardZero)),
           hu >= 0, hu <= 0xFFFF {
            s.homedFlags = UInt(hu)
        }
        let wasStreaming = streaming
        let oldFlags = _flags
        // jobActive covers the planner TAIL DRAIN (streaming is already false
        // while up to 28 moves still execute) plus jog/probe/home (issue 2)
        // Round 11 P1-7: a MANUALLY started spindle (no job streaming), a
        // settling probe, and any claimed operation all count as "active" —
        // cover-open/ESC must cancel and M5 them too.
        // Round 12 P2-3: spc parses BEFORE jobActive reads s.spindleState.
        if let spc = J.int(sr, "spc", in: 0...3) {
            s.spindleState = spc
        }
        let jobActive = wasStreaming || pendingStreamCompletion != nil ||
                        probeCompletion != nil || probeSettleCompletion != nil ||
                        activeOperation != .none ||
                        (s.spindleState ?? 0) != 0 || s.spindleSpeed > 50 ||
                        !oldFlags.idle || s.stat.isMoving
        var newFlags = _flags
        // "idle" ONLY in truly quiescent states — .alarm/.shutdown/.initializing
        // must hold the lockouts (review P0-4.4)
        var statAlarmTrip = false
        var rehomeLatchSet = false
        if let st = J.int(sr, "stat", in: 0...255) {
            let combined = CombinedState(rawValue: st) ?? .initializing
            newFlags.idle = (combined == .ready || combined == .stop || combined == .end)
            newFlags.alarmed = (combined == .alarm || combined == .shutdown)
            // Round 11 P1-5: a fresh .alarm/.shutdown is a SAFETY TRIP —
            // queued moves kept streaming into an alarmed machine, homed
            // stayed true, and a manually started spindle kept spinning.
            if newFlags.alarmed, !oldFlags.alarmed {
                statAlarmTrip = true
                newFlags.homed = false
                rehomeLatchSet = true   // Round 12 P1-2 (applied under lock below)
            }
        }
        if let home = J.number(sr, "home") {
            // Round 12 P1-2: firmware home bits survive alarms, e-stops and
            // sleep halts — a stale home==1 must not override the re-home
            // lockout.
            newFlags.homed = (home != 0) && !rehomeLatch && !newFlags.alarmed
        }
        if let coor = J.int(sr, "coor", in: 0...6) {
            s.coordSystem = coor
        }
        _status = s
        let flagsChanged = (newFlags != oldFlags)
        _flags = newFlags
        if rehomeLatchSet { _requireRehome = true }   // Round 12 P1-2
        let snapshot = s
        let homedNow = newFlags.homed
        lock.unlock()
        onStatus?(snapshot)
        // notify on ANY flag change — delta sr reports omit unchanged safety
        // keys, so onStatus alone would leave the UI stale (review P0-4.1)
        if flagsChanged { onFlagsChanged?(newFlags) }
        // Two-edge homing completion (issue 17): a periodic sr reporting
        // home == 1 BEFORE the G28.2 cycle started must not fire "homed".
        // Require observing stat == .homing or home == 0 first.
        let homingActive = lock.withLock { homingInProgress }
        if homingActive {
            let started = lock.withLock { () -> Bool in
                if snapshot.stat == .homing || snapshot.raw["home"] == 0 {
                    sawHomingStart = true
                }
                return sawHomingStart
            }
            if snapshot.stat == .alarm || snapshot.stat == .shutdown {
                // homing aborted (switch not found etc.) — unlock the controller
                clearHomingTracking()
                releaseOperation()
                log("homing aborted (\(snapshot.stat)) — clear the alarm and re-home", received: false)
            } else if started, homedNow, !snapshot.stat.isMoving, snapshot.stat != .homing {
                clearHomingTracking()
                releaseOperation()
                lock.withLock { _requireRehome = false }   // Round 12 P1-2: fresh homing cycle
                fireOnce("homed")
            }
        } else if homedNow && !oldFlags.homed {
            fireOnce("homed")
        }
        // Release a JOG claim once motion ended (two-edge: we must have SEEN
        // motion first, so a claim made while idle is not dropped instantly)
        // (issue 18). Round 9 P1-2: ONLY jogging — the probe's first staging
        // rapid (G53 G0 Z<startZ>) produced a motion→idle edge that released
        // .probing BEFORE G38.2 ever touched, and homing has its own
        // two-edge completion above.
        let opFinished = lock.withLock { () -> Bool in
            guard activeOperation == .jogging else { return false }
            if !_flags.idle { sawOperationMotion = true }
            return sawOperationMotion && _flags.idle
        }
        if opFinished { releaseOperation() }

        // Round 9 P2-2 / Round 11 P1-7: only NUMERIC safety fields count,
        // and the write is under the lock (it was previously after unlock).
        if J.int(sr, "ilck") != nil || J.int(sr, "safe") != nil || J.int(sr, "estp", in: 0...7) != nil {
            lock.withLock { _safetyTelemetrySeen = true }
        }
        // safety fields (§5.2) — abort any active stream the instant the
        // cover opens or the e-stop/ESC trips (NO locks held here)
        var safetyTrip = false
        if let ilck = J.number(sr, "ilck") {
            let open = (ilck != 0)
            updateFlags { $0.interlock = open }
            if open && !oldFlags.interlock { safetyTrip = true }
        }
        if statAlarmTrip { safetyTrip = true }   // Round 11 P1-5: alarm stat = safety trip
        if safetyTrip {
            lock.withLock { _requireRehome = true }   // Round 12 P1-2
        }
        if sr["safe"] != nil, let safe = J.number(sr, "safe"),
           let bits = Int(exactly: safe.rounded(.towardZero)) {
            let open = (bits & 0x1) != 0          // interlock OPEN
            let escFault = (bits & 0xE) != 0      // offline | lockout | rebooting
            updateFlags {
                $0.interlock = open
                $0.escRebooting = escFault
            }
            if (open || escFault) && !(oldFlags.interlock || oldFlags.escRebooting) {
                safetyTrip = true
            }
        }
        if safetyTrip {
            // an interlock break / ESC fault ALWAYS clears homed (§7.3); the
            // halt sequence only runs when a job/jog/probe/home is active
            updateFlags { $0.homed = false }
            if jobActive {
                cancel(retractZ: false, reason: .safetyStop)
            }
        }
        if let estp = J.int(sr, "estp", in: 0...7) {
            processEstop(estp)
        }
        if sr["estpc"] != nil {
            requestSR()
        }
        // finished stream: ask for the end-of-job marker only when the planner
        // reports a non-moving, non-alarm state. Each report while still
        // moving pushes the 45 s limit out (issue 9).
        let hasIdleWatchdog = lock.withLock { streamIdleWatchdog != nil }
        if !wasStreaming, hasIdleWatchdog {
            // Unanswered lines may still start a move: this report is too old.
            let answered = lock.withLock { flow.pendingBytes == 0 }
            let bad = (snapshot.stat == .alarm || snapshot.stat == .shutdown)
            if bad {
                if let finished = claimStreamIdleCompletion() {
                    // Round 11 P1-3: async — this runs on othermill.serial.read.
                    DispatchQueue.global().async { finished(.failure(CoreError.safetyStop)) }
                }
            } else if answered && !snapshot.stat.isMoving && snapshot.stat != .hold {
                sendCompletionMark()
            } else {
                armStreamIdleWatchdog()
            }
        }
        // spindleRunning must not be clobbered when the profile omits sps
        // (AppModel keys off snapshot.raw["sps"] — review P0-4.2)
    }

    /// processEstop (§7.2).
    private func processEstop(_ estp: Int) {
        let wasActive = lock.withLock { estopWasActive }
        // NOTE: never cancel haltWork here — that would also cancel the
        // pending M5 and leave the spindle running after an e-stop (issue 1).
        // The halt steps re-check safety before retracting.
        if estp == 0 {
            if wasActive {
                sendLineRaw("M30\n")   // raw recovery
            }
        } else {
            if !wasActive {
                let wasInitializing = flagsSnapshot().initializing
                flushJobQueue(reason: .safetyStop)
                port.flushRX()   // Round 10 P1-5: NEVER flush TX — the halt bytes just written live there
                _ = sendLineRaw("M5\n")   // Round 11 P1-5: the e-stop does NOT stop the spindle by itself
                lock.lock()
                flow.clearFlowControlState()
                lock.unlock()
                // Round 8 P1-2: tcflush discarded any footers that would
                // have refilled the AVR char window — re-query free RX.
                if machine.type == .avrFTDI { sendInit("rx") }
                cancelJogResumeTimer()
                failAllPending(reason: .safetyStop)
                releaseOperation()
                clearHomingTracking()
                updateFlags { $0.homed = false }   // re-home after any e-stop (§7.3)
                lock.withLock { _requireRehome = true }   // Round 12 P1-2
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
        lock.lock()
        let cb = probeCompletion
        probeCompletion = nil
        let wd = probeTimeoutWork
        probeTimeoutWork = nil
        let gen = probeGeneration
        lock.unlock()
        wd?.cancel()
        guard let cb else { return }
        // g2core nests coordinates under "c"; TinyG classic reports them flat
        let coords = J.object(prb, "c") ?? prb
        // polarity per firmware: e != 0 → probe SUCCEEDED (contact made)
        let e = J.int(prb, "e") ?? 0
        let z = J.number(coords, "z")
        let lims = lock.withLock { _limits }
        var result: MachinePosition?
        var failureMessage: String
        var retractTarget: Double
        if e != 0, let z, (lims.min.z - 1.0)...(lims.max.z + 1.0) ~= z {
            result = MachinePosition(x: J.number(coords, "x") ?? 0,
                                     y: J.number(coords, "y") ?? 0,
                                     z: z)
            failureMessage = ""
            // Round 10 P1-4 / Round 12 P1-3: retract AFTER contact, in
            // MACHINE coordinates clamped to BOTH Z limits — a fuzzed
            // {"prb":{"e":1,"z":-9999}} must never drive a G53 G0 Z-9997
            // rapid plunge.
            retractTarget = min(lims.max.z, max(lims.min.z, z + 2.0))
        } else if e != 0 {
            result = nil
            failureMessage = "probe report outside Z envelope (z=\(z.map { String($0) } ?? "?")) — refused"
            retractTarget = lock.withLock { probeStartHeight }
        } else {
            result = nil
            failureMessage = "probe failed (no contact)"
            // Round 9 P1-2 / Round 10 P1-4: no contact — retreat to the
            // start height (machine coords) and restore metric/absolute.
            retractTarget = lock.withLock { probeStartHeight }
        }
        // Retract/retreat goes out with the modal distance mode re-asserted
        // (Round 12 P1-3), then a fresh status report.
        var post: [String] = ["G21 G90", String(format: "G53 G0 Z%.3f", retractTarget)]
        post.append(contentsOf: refreshLines)
        enqueue(post.map { ($0, Self.classify($0)) })
        // Round 11 P1-6: srEpoch baseline AFTER the enqueue, BEFORE the
        // async settle — a retract completing before the settle starts
        // still counts as observed.
        let baselineSrEpoch = lock.withLock { srEpoch }
        // Round 8 P0-3 / Round 9 P1-2: prb arrives while `G91 G0 z<retract>`
        // and `G90` are STILL queued/executing. Release .probing here and
        // the UI re-enables jogs / origin writes in incremental mode
        // mid-retract. Hold the completion (and the operation claim) until
        // the HOST QUEUE is empty AND the machine is quiescent. The
        // completion lives in probeSettleCompletion from here on, so
        // cancel()/estop/disconnect (failAllPending) can still fail it —
        // and a superseded probe can never complete (gen guard).
        // Round 11 P1-6: srEpoch baseline captured AFTER the enqueue and
        // BEFORE the async settle — a retract that completes before the
        // settle starts must still count as observed. (Captured above, at
        // the enqueue site — see Round 12 P1-3.)
        let settle = DispatchWorkItem { [weak self] in
            guard let self else { return }
            // Round 11 P1-4: require a status report that arrived AFTER the
            // retract was queued (srEpoch baseline captured pre-enqueue) and
            // a fully drained wire — otherwise the settle passed at t≈0 ms.
            var settled = false
            // Round 11 P1-6: sized to the retract travel (≤30 s) — a fixed
            // 6 s released .probing mid-retreat on slower Z moves.
            for _ in 0..<300 {
                if self.lock.withLock({ self.probeGeneration }) != gen { return }
                if !self.isConnected { break }       // link gone: report failure below
                let (queueEmpty, pending, srNow) = self.lock.withLock {
                    (self.queue.isEmpty, self.flow.pendingBytes, self.srEpoch)
                }
                let st = self.lock.withLock { self._status.stat }
                if queueEmpty, pending == 0, srNow > baselineSrEpoch,
                   !st.isMoving, st != .hold { settled = true; break }
                Thread.sleep(forTimeInterval: 0.1)
            }
            self.lock.lock()
            let pending = self.probeGeneration == gen ? self.probeSettleCompletion : nil
            self.probeSettleCompletion = nil
            self.lock.unlock()
            guard let pending else { return }        // failed by cancel/estop/superseded
            self.releaseOperation()
            switch (settled, self.isConnected, result) {
            case (true, true, .some(let r)):
                pending(.success(r))
            default:
                if result != nil {
                    self.enqueue([("G21 G90", .gcode)])   // modal may still be G91
                    pending(.failure(CoreError.unsupported("probe aborted before settling — absolute mode restored")))
                } else {
                    pending(.failure(CoreError.unsupported(failureMessage)))
                }
            }
        }
        lock.lock()
        guard probeGeneration == gen else { lock.unlock(); return }   // superseded mid-setup
        probeSettleWork?.cancel()
        probeSettleWork = settle
        probeSettleCompletion = cb
        lock.unlock()
        DispatchQueue.global().async(execute: settle)
    }

    // MARK: - Public command surface (§6, §8)

    public func requestSR() {
        sendInit("sr")
    }

    /// Round 9 P2-4: `{"rx":""}` is AVR-only — on ARM firmware an
    /// unknown-name error _status (>= 9) for it is stream-fatal and would
    /// abort a probe/stream spuriously. Filter it out everywhere.
    private var refreshLines: [String] {
        machine.type == .avrFTDI
            ? templates.refreshStatus
            : templates.refreshStatus.filter { !$0.contains("rx") }
    }

    public func refreshStatus() {
        enqueue(refreshLines.map { ($0, LineType.request) })
    }

    public func readSettings(completion: (() -> Void)? = nil) {
        // During init, RequestSettings is already queued — the completion is
        // satisfied by finishInitialization instead (review P1-4).
        lock.lock()
        let duringInit = initPhase == .runningCascade || initPhase == .awaitingIdentity
        if duringInit {
            if let completion { configReadCompletion = completion }
        } else {
            configReadCount = templates.requestSettings.count
            if completion != nil { configReadCompletion = completion }
        }
        lock.unlock()
        if !duringInit {
            enqueue(templates.requestSettings.map { ($0, LineType.request) })
        }
    }

    /// Feedhold `!\n` (§5.3 / pause).
    public func pause() {
        cancelJogResumeTimer()
        // do NOT touch haltWork: a pending cancel()'s M5 must still land
        sendLineRaw("!\n")
    }

    /// Round 9 P1-6 / Round 10 P0-1: SYNCHRONOUS last-resort halt for
    /// imminent system sleep. The willSleep notification returns almost
    /// immediately — macOS then suspends USB — so the halt must complete on
    /// the caller's thread with bounded waits. ORDER MATTERS (issue 8):
    /// `!` → bounded settle → planner flush → qr-confirmed `~` (empty
    /// planner only) → M5 — an M5 sent while in Hold never executes, and a
    /// `%` BEFORE the M5 would flush the M5 itself. Never resumes unflushed
    /// motion. The full cancel() extras (retract, retries) cannot run under
    /// sleep pressure; host-side job state is torn down here.
    public func emergencyHaltSync() {
        cancelJogResumeTimer()
        lock.lock()
        haltEpoch &+= 1          // invalidate any pending halt work
        let prior = haltWork
        haltWork = nil
        lock.unlock()
        prior?.cancel()
        // Host-side teardown: a sleeping host must never resume into the job.
        flushJobQueue(reason: .safetyStop)
        failAllPending(reason: .safetyStop)
        releaseOperation()
        clearHomingTracking()
        updateFlags { $0.homed = false }
        lock.withLock { _requireRehome = true }   // Round 12 P1-2

        _ = sendLineRaw("!\n")                       // feedhold: decel now
        _ = settleForHalt(timeout: 1.0)              // bounded decel settle
        if machine.type == .avrFTDI {
            _ = sendLineRaw("{\"qf\":\"\"}\n")       // planner flush
        } else {
            _ = sendLineRaw("%\n")
        }
        Thread.sleep(forTimeInterval: 0.15)
        // Exit Hold ONLY on a fresh qr confirming an empty planner.
        let startQr = lock.withLock {
            flow.lineCredits = 0
            return qrResponseEpoch
        }
        let threshold = plannerEmptyThreshold()
        for _ in 0..<4 {
            sendInit("qr")
            Thread.sleep(forTimeInterval: 0.12)
            let empty = lock.withLock { qrResponseEpoch > startQr &&
                                        lastRawQR >= threshold }
            if empty {
                _ = sendLineRaw("~\n")               // nothing buffered: safe
                break
            }
        }
        _ = sendLineRaw("M5\n")                      // executes (not in Hold)
        Thread.sleep(forTimeInterval: 0.1)
        _ = sendLineRaw("M5\n")                      // belt-and-braces pulse
        // Round 12 P2-2: the qr zeroing must not wedge the post-wake session
        // — reset flow-control accounting and re-query the AVR window.
        lock.withLock { flow.clearFlowControlState() }
        if machine.type == .avrFTDI { sendInit("rx") }
    }

    /// Round 9 P1-8: soft-alarm clear ({"clear":null}) — TinyG's standard
    /// alarm-reset. Gated on an alarm actually being latched, a closed
    /// cover and no E-stop (a hardware condition must be fixed first).
    public func clearAlarm() throws {
        let f = flagsSnapshot()
        guard f.connected else { throw CoreError.machineNotConnected }
        guard f.alarmed else { throw CoreError.unsupported("no alarm latched") }
        guard !f.interlock else { throw CoreError.interlockOpen }
        guard !f.estop else { throw CoreError.estopActive }
        sendLineRaw("{\"clear\":null}\n")
        // Round 11 P1-5 / Round 12 P1-2: the alarm corrupted step coordinates
        // — motion stays locked until a fresh homing cycle.
        updateFlags { $0.homed = false }
        lock.withLock { _requireRehome = true }
        refreshStatus()
    }

    /// Cycle resume `~\n` — Round 11 P1-10: gated. A `~` while an E-stop is
    /// latched, the cover is open, an alarm is up, or the machine is not in
    /// Hold would resume motion into the hazard that tripped it.
    public func resume() {
        let f = flagsSnapshot()
        let st = lock.withLock { _status.stat }
        guard isConnected, !f.estop, !f.interlock, !f.escRebooting, !f.alarmed,
              st == .hold else {
            log("resume refused (safety gate: hold/estop/interlock/alarm)", received: false)
            return
        }
        sendLineRaw("~\n")
    }

    /// Real firmware-level stop: feedhold `!` → planner flush (`%` on ARM,
    /// `{"qf":""}` on AVR) → raw out-of-band `M5` after decel → optional
    /// `G53 G0 Z0` retract. The M5 is ALWAYS sent (even on an e-stop — the
    /// e-stop does not stop the spindle by itself); the retract is
    /// re-evaluated at execution time and never sent on a safety trip, an
    /// open cover, an alarm, or an unhomed machine.
    public func cancel(retractZ: Bool = true, reason: CoreError = .estopActive) {
        cancelJogResumeTimer()
        lock.lock()
        haltEpoch &+= 1
        let epoch = haltEpoch
        let prior = haltWork
        haltWork = nil
        lock.unlock()
        prior?.cancel()
        // Round 8 P0-2: the feedhold goes out SYNCHRONOUSLY, here, BEFORE
        // any deferred work. The old code scheduled `!` 50 ms out on the
        // halt queue — repeated safety trips or rapid E-Stop clicks kept
        // cancelling `prior` and re-deferring `!` indefinitely while the
        // axes kept cutting. `!` is a single-byte real-time char and
        // sendLineRaw is the exact path processEstop already uses from the
        // read thread, so this cannot deadlock.
        let safetyStop = isSafetyStop(reason)
        _ = sendLineRaw("!\n")
        // Then wait for deceleration to settle, THEN the planner flush (raw,
        // out-of-band). Order matters (issue 8):
        // a) an M5 sent while the machine is in Hold never runs, and
        // b) an M5 sitting in the RX buffer is discarded WITH the planner by
        // the deferred `%` flush. Settling first guarantees M5 lands AFTER.
        // NO TCOFLUSH (issue 7): `!` + `%` discard the in-flight lines on
        // the machine. The settle runs on the halt queue, never on the
        // serial read thread.
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.haltStepValid(epoch) else { return }
            self.settleForHalt(timeout: 2.5)
            guard self.haltStepValid(epoch) else { return }
            if self.machine.type == .avrFTDI {
                self.sendLineRaw("{\"qf\":\"\"}\n")   // AVR: JSON queue flush
            } else {
                self.sendLineRaw("%\n")               // ARM: real-time queue-flush char
            }
            self.runHaltSteps(epoch: epoch, wantsRetract: retractZ,
                              safetyStop: safetyStop)
        }
        lock.lock()
        haltWork = work
        lock.unlock()
        haltQueue.async(execute: work)
        // 3. host-side cleanup; dangling completions fail fast. NO
        // refreshStatus() here — _status polling must not contend with the
        // halt bytes (issue 16); runHaltSteps refreshes at the very end.
        failAllPending(reason: reason)
        flushJobQueue(reason: reason)
        releaseOperation()
        clearHomingTracking()
        lock.lock()
        flow.clearFlowControlState()
        flow.killFlag = false
        lock.unlock()
        // Round 8 P1-2: on AVR, clearFlowControlState resets lineCredits and
        // pendingBytes but NOT charWindow — and tcflush/`%` discarded the
        // f[2] footers that were the only thing refilling it. With
        // charWindow <= 52 every send returns -2 forever (session deadlock).
        // Re-query the free RX buffer to resynchronise.
        if machine.type == .avrFTDI { sendInit("rx") }
        // 4. a tripped machine must be re-homed before further motion (§7.3)
        if safetyStop {
            updateFlags { $0.homed = false }
        }
    }

    /// True while `epoch` is still the current halt generation.
    private func haltStepValid(_ epoch: Int) -> Bool {
        isConnected && lock.withLock { haltEpoch == epoch }
    }

    /// Wait (bounded) until the machine reports a post-feedhold state
    /// (Hold / Stop / End) after `!` (issue 8). MUST be called off the
    /// serial read thread. Returns true when the halt settled inside the
    /// deadline; false on timeout or invalidation — callers proceed anyway
    /// (the M5 retries + verification still protect the spindle) and log.
    @discardableResult
    public func settleForHalt(timeout: TimeInterval) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            guard isConnected else { return false }
            let st = lock.withLock { _status.stat }
            if st == .hold || st == .stop || st == .end { return true }
            // Round 7 P1-2: a QUIESCENT machine (idle/ready — spindle on,
            // axes stopped, or the axes already at rest) never enters Hold
            // from `!`, so waiting for Hold burns the full deadline before
            // the M5 lands. Nothing is decelerating; there is nothing to
            // wait for (mirrors runHaltSteps' exit condition).
            if !st.isMoving && st != .initializing { return true }
            Thread.sleep(forTimeInterval: 0.05)
        }
        log("halt settle timeout (\(Int(timeout))s) — sending M5 without Hold/Stop confirmation", received: false)
        return false
    }

    /// True when the latest _status says the spindle is OFF (issue 8):
    /// `spc` (control state) when the profile reports it, `sps` otherwise.
    /// Round 9 P0-2: a profile that reports NEITHER (Type 1/3 omit spc/sps)
    /// can never confirm the spindle is off — `spindleSpeed <= 50` on a nil
    /// report reads 0 and skipped every M5 retry. Unreportable = unconfirmed.
    private var spindleConfirmedOff: Bool {
        lock.withLock {
            if let spc = _status.spindleState { return spc == 0 }
            if _status.raw["sps"] != nil { return _status.spindleSpeed <= 50 }
            return false   // no spindle telemetry at all: never confirmed
        }
    }

    /// Delayed halt sequence (runs on `haltQueue`, never the serial read
    /// thread). Issues 1 & 8: M5 is unconditional; the retract is re-checked
    /// at execution time; Hold is exited with `~` only after the planner
    /// flush has settled; the spindle is verified off with bounded retries.
    private func runHaltSteps(epoch: Int, wantsRetract: Bool, safetyStop: Bool) {
        // Runs AFTER `!` → settle → `%`/`{qf}` (see cancel()). Round 10
        // P0-2: the M5 is NOT sent here — an M5 queued while in Hold
        // consumes a planner slot, so qr can never report a full buffer and
        // the Hold-exit below would deadlock. Order: settle → flush →
        // Hold-wait → qr-confirmed `~` → M5 (executes immediately).
        guard haltStepValid(epoch) else { return }
        requestSR()
        Thread.sleep(forTimeInterval: 0.15)          // let the planner flush land

        // Wait (bounded, ≤1 s) for the machine to leave Run and reach Hold —
        // an M5 queued in the RX buffer does not execute while running.
        var inHold = false
        for _ in 0..<10 {
            guard haltStepValid(epoch) else { return }
            let st = lock.withLock { _status.stat }
            if st == .hold { inHold = true; break }
            if !st.isMoving && st != .run { break }
            Thread.sleep(forTimeInterval: 0.1)
        }
        guard haltStepValid(epoch) else { return }

        // Exit Hold once the planner is CONFIRMED empty (issue 16): stat ==
        // Hold is reported as soon as deceleration finishes, BEFORE the `%`
        // flush necessarily executed — a `~` sent then can RESUME BUFFERED
        // MOTION. Round 8 P0-2: this now applies to SAFETY stops too — M5
        // does not execute while the machine sits in Hold, so a safety stop
        // that never exits Hold leaves the spindle spinning with three dead
        // M5s in the RX buffer. With qr == plannerCredits there is NO
        // buffered motion to resume, so `~` moves nothing on any stop class.
        if inHold {
            // Round 9 P0-2: require a FRESH machine-reported qr. The host-side
            // lineCredits were reset to 28 by clearFlowControlState() in
            // cancel(), so a bare `credits >= 28` test passed on iteration 0
            // with NO machine confirmation — sending `~` into unflushed
            // motion. Zero the credits and demand a new qr frame.
            // Round 10 P0-2: the empty threshold is min(plannerCredits,
            // observedMaxQR) — some firmware builds have 24- or 32-slot
            // planner pools, so a hard-coded 28 never matches.
            let startQrEpoch = lock.withLock {
                flow.lineCredits = 0
                return qrResponseEpoch
            }
            var plannerEmpty = false
            for _ in 0..<6 {                       // ≤0.9 s of qr confirmations
                guard haltStepValid(epoch) else { return }
                sendInit("qr")
                Thread.sleep(forTimeInterval: 0.15)
                guard haltStepValid(epoch) else { return }
                let threshold = plannerEmptyThreshold()
                if lock.withLock({ qrResponseEpoch > startQrEpoch &&
                                   lastRawQR >= threshold }) {
                    plannerEmpty = true
                    break
                }
            }
            guard haltStepValid(epoch) else { return }
            if plannerEmpty {
                _ = sendLineRaw("~\n")            // planner confirmed empty: safe for operator AND safety stops
            } else if safetyStop {
                log("safety stop: planner NOT confirmed empty — machine stays in Hold; clear the safety condition, then Resume and verify the spindle (spc == 0)", received: false)
            } else {
                log("machine left in Hold — planner not confirmed empty; use Resume to clear", received: false)
            }
        }

        // Round 10 P0-2: the FIRST M5 goes here — AFTER the Hold exit, so it
        // cannot consume a planner slot while in Hold (self-deadlocking the
        // qr poll) and cannot be swept by the earlier flush (issue 8).
        _ = sendLineRaw("M5\n")
        if machine.type == .avrFTDI { sendInit("rx") }

        // Verify the spindle is off with a fresh `sr` (issue 8: "confirm
        // spc == 0 in a _status report, and retry if it isn't").
        for attempt in 0..<3 {
            guard haltStepValid(epoch) else { return }
            if spindleConfirmedOff { break }
            _ = sendLineRaw("M5\n")
            if machine.type == .avrFTDI { sendInit("rx") }
            requestSR()
            Thread.sleep(forTimeInterval: 0.3)
            guard haltStepValid(epoch) else { return }
            if spindleConfirmedOff { break }
            if attempt == 2 {
                log("halt: spindle still reports running after 3× M5 — check manually", received: false)
            }
        }
        guard haltStepValid(epoch) else { return }

        // Round 11 P1-2: restore metric/absolute BEFORE the retract — a
        // G91-aborted job otherwise runs "G53 G0 Z0" as an incremental
        // delta (cutter stays buried in the workpiece). Both go out RAW:
        // enqueue() would pump(), and a wedged link whose writes time out
        // re-enters cancel() from writeLine → infinite halt loop (R10 P1-5).
        sendLineRaw("G21 G90\n")
        // Retract is re-evaluated AT EXECUTION TIME (issue 1): never rapid Z
        // with the cover open, e-stop latched, alarm, init, or still moving.
        if wantsRetract {
            let f = flagsSnapshot()
            let (alarmed, st) = lock.withLock { (_flags.alarmed, _status.stat) }
            if f.homed, !f.estop, !f.interlock, !f.escRebooting, !alarmed,
               !f.initializing, !st.isMoving {
                sendLineRaw("G53 G0 Z0\n")
            }
        }
        lock.lock()
        if haltEpoch == epoch { haltWork = nil }
        lock.unlock()
        // Round 9 P0-6: the flush discards whatever trailing modal-restore
        // lines the aborted program still had queued — the raw G21 G90
        // above re-asserts metric/absolute after EVERY halt.
        // final _status refresh AFTER all halt bytes (issue 16) — raw, for
        // the same loop-avoidance reason.
        sendInit("sr")
    }

    public func flushJobQueue(reason: CoreError = .estopActive) {
        lock.lock()
        queue.removeAll()
        let wasStreaming = streaming
        streaming = false
        let finished = streamFinished
        streamFinished = nil
        lock.unlock()
        // Round 11 P1-3: async — this runs on the serial read thread (estop)
        // and a synchronous completion calling disconnect() would starve
        // sr/qr delivery during the halt.
        if wasStreaming { DispatchQueue.global().async { finished?(.failure(reason)) } }
    }

    @discardableResult
    private func sendLineRaw(_ line: String) -> Bool {
        let ok = port.write(Array(line.utf8))
        if !ok {
            log("raw write failed (link down?): \(line.trimmingCharacters(in: .whitespacesAndNewlines))", received: false)
            return false
        }
        lock.lock()
        flow.didSend(line: line, wirePayload: line, type: .feedholdRaw)
        lock.unlock()
        log(line, received: false)
        return true
    }

    /// Set work origin: G10 L2 P<coord> (§6.3) — metric + absolute enforced,
    /// only provided axes are emitted.
    public func setWorkOrigin(coord: Int, x: Double?, y: Double?, z: Double?) {
        // Round 11 P2-3: G55-C are the tool-LENGTH cache and G57-G58 the
        // bracket cache — a bad coord silently overwrites safety-relevant
        // offsets, and a non-finite value serializes as 0.
        guard (1...6).contains(coord) else {
            log("setWorkOrigin refused: coord \(coord) outside G54…G59", received: false)
            return
        }
        guard [x, y, z].allSatisfy({ $0.map { $0.isFinite } ?? true }) else {
            log("setWorkOrigin refused: non-finite coordinate", received: false)
            return
        }
        var lines = ["G21 G90"]
        lines += templates.setWorkOrigin(coord: coord, x: x, y: y, z: z)
        enqueue(lines.map { ($0, LineType.gcode) })
    }

    /// Set cached tool offset (G55 C, §6.3). Round 11 P2-3: a non-finite
    /// offset silently serializes as 0 via the Mustache template — refuse.
    public func setToolOffset(_ offset: Double) {
        guard offset.isFinite else {
            log("setToolOffset refused: non-finite offset", received: false)
            return
        }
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
        // Round 7 P0-2: the FULL safety gate is mandatory before a spindle —
        // connected, no e-stop, cover closed, no ESC fault, init complete,
        // homed, idle, no alarm, no active operation, not streaming.
        // (issue 18 claim + cover/estop/homing gates restored)
        try guardSafeToMove()
        if lock.withLock({ streaming }) {
            throw CoreError.unsupported("job already streaming — spindle refused")
        }
        guard rpm > 0, rpm <= maxRPM else {
            throw CoreError.unsupported("RPM \(rpm) outside 1…\(maxRPM) for this machine")
        }
        lock.lock()
        haltEpoch &+= 1
        haltWork?.cancel()
        haltWork = nil
        lock.unlock()
        enqueue([("G21", .gcode), ("M3 S\(rpm)", .gcode)])
    }
    public func spindleOff() {
        // Out-of-band raw M5 — a spindle stop must never queue behind flow
        // control (issue 21). sendLineRaw keeps the RX-window accounting exact.
        sendLineRaw("M5\n")
    }

    /// Jogging (§6.5): absolute machine-coordinate target, clamped to travel.
    public func jog(axis: Axis, toTarget target: Double) throws {
        // atomic gate + claim: a rapid probe/jog/spindle call can never slip
        // in before telemetry catches up (issue 18)
        try tryBeginOperation(.jogging)
        // Round 8 P1-3: a fresh jog kills any pending resume timer from the
        // previous jog cycle — releasing and immediately re-pressing within
        // 1 s used to let the stale `~` fire mid-jog.
        cancelJogResumeTimer()
        do {
            guard target.isFinite else { throw CoreError.unsupported("non-finite jog target") }
            let lims = lock.withLock { _limits }
            let cur = lock.withLock {
                switch axis {
                case .x: return _status.mpos.x
                case .y: return _status.mpos.y
                case .z: return _status.mpos.z
                }
            }
            let clamped: Double
            switch axis {
            case .x: clamped = min(max(target, lims.min.x), lims.max.x)
            case .y: clamped = min(max(target, lims.min.y), lims.max.y)
            case .z: clamped = min(max(target, lims.min.z), lims.max.z)
            }
            // Round 7 P1-1: a zero-distance jog (tapping X+ at a soft limit)
            // moves nothing, so `_flags.idle` never transitions and the
            // two-edge release would wedge .jogging FOREVER. Release the
            // claim immediately instead of sending a no-op move.
            if abs(clamped - cur) < 1e-4 {
                releaseOperation()
                log("jog \(axis) is already at target — no move sent", received: false)
                return
            }
            enqueue([("G21 G90", .gcode)])
            enqueue(templates.jog(axis: axis.rawValue, pos: clamped).map { ($0, LineType.motion) })
        } catch {
            releaseOperation()
            throw error
        }
    }

    public func jog(axis: String, toTarget target: Double) throws {
        guard let a = Axis(rawValue: axis.lowercased()) else {
            throw CoreError.unsupported("axis \(axis)")
        }
        try jog(axis: a, toTarget: target)
    }

    public func jogIncremental(axis: Axis, delta: Double) throws {
        let m = lock.withLock { _status.mpos }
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

    /// Homing (§6.2) — metric-enforced, refused on estop/interlock/ESC/motion,
    /// requires real _limits, clears the homed flag at start. Completion fires
    /// only after the MCU is OBSERVED to start homing (issue 17).
    public func home(completion: (() -> Void)? = nil) throws {
        // Round 8 P0-1: homing is the operation that CLEARS not-homed — it
        // must be exempt from the homed gate (requireHomed: false) or an
        // unhomed / post-safety-trip machine can never be homed at all.
        try tryBeginOperation(.homing, requireHomed: false)   // atomic gate + claim (issue 18)
        let lims = lock.withLock { _limits }
        updateFlags { $0.homed = false }
        clearHomingTracking()
        lock.lock()
        homingInProgress = true
        sawHomingStart = false
        lock.unlock()
        lock.lock()
        haltEpoch &+= 1
        haltWork?.cancel()
        haltWork = nil
        lock.unlock()
        var lines: [String] = []
        lines.append("M5")            // spindle off before any staging motion
        lines.append("(homing)")
        lines.append("M30")           // resets modal state — G21/G90 must FOLLOW it
        lines.append("G21 G90")       // staging coordinates are millimetres (P1-4.1)
        lines.append(String(format: "G28.3 X%.3f Y%.3f Z%.3f", lims.max.x + 1, lims.max.y + 1, lims.min.z - 1))
        lines.append("G28.2 Z0X0Y0")
        lines.append("M5")            // no staged S word (review P0-1)
        lines.append(contentsOf: refreshLines)
        enqueue(lines.map { ($0, Self.classify($0)) })
        if let completion {
            onEventOnce("homed", completion)
        }
    }

    /// G38.2 Z-probe (§6.4): metric preamble, spindle off first, validated
    /// parameters, G90 restored unconditionally. On V1 the slow second probe
    /// is skipped (fast probe + retract only) — no dual-probe race (P0-6).
    public func probeZ(startZ: Double, distance: Double = -100, speed: Double = 100,
                       completion: ((Result<Double, Error>) -> Void)? = nil) {
        guard isConnected else { completion?(.failure(CoreError.machineNotConnected)); return }
        // Round 10 P1-4: ALL parameter validation happens BEFORE the claim —
        // a non-finite distance previously reached DispatchTime math
        // (Int64 overflow trap) and sized the watchdog with .infinity.
        guard startZ.isFinite, distance.isFinite, speed.isFinite else {
            completion?(.failure(CoreError.unsupported("non-finite probe parameter"))); return
        }
        let valid = lock.withLock { _limitsValid }
        guard valid else { completion?(.failure(CoreError.unsupported("machine travel _limits not loaded"))); return }
        let lims = lock.withLock { _limits }
        guard lims.min.z ... lims.max.z ~= startZ else {
            completion?(.failure(CoreError.unsupported("startZ \(startZ) outside Z travel"))); return
        }
        guard distance < 0, speed >= 10, speed <= 200 else {
            completion?(.failure(CoreError.unsupported("probe distance must be negative; speed 10–200 mm/min"))); return
        }
        guard startZ + distance >= lims.min.z else {
            completion?(.failure(CoreError.unsupported("probe would travel beyond Z soft limit"))); return
        }
        // Watchdog sized to the actual travel time + margin (Round 9 P1-2).
        let travelSec = abs(distance) / max(10, speed) * 60.0
        let probeTimeout = max(15.0, travelSec + 15.0)
        do { try tryBeginOperation(.probing, watchdogTimeout: probeTimeout + 20.0) } catch { completion?(.failure(error)); return }
        func fail(_ msg: String) {
            releaseOperation()
            completion?(.failure(CoreError.unsupported(msg)))
        }
        // Round 10 P1-4: the retract is NOT pre-queued — the pre-queued
        // G91 G0 z+2 overshot Z_max whenever contact happened near the top
        // of travel. On prb contact, processProbe() enqueues a machine-coord
        // G53 retract clamped to lims.max.z. Only the descent is queued here.
        var lines: [String] = []
        lines.append("G21 G90")                                   // mm, absolute (P0-5)
        lines.append("M5")                                        // never probe with a spinning tool
        lines.append(String(format: "G53 G0 Z%.3f", startZ))       // setup rapid to probe height
        lines.append(contentsOf: templates.probeCycleStart(axis: "z", pos: distance, speed: speed))
        lines.append("G90")                                       // ALWAYS restore absolute mode
        lines.append("G21")
        // Round 12 P2-3: NO refreshLines here — a pre-retract {"sr":""}
        // would satisfy the settle loop's srEpoch guard before the retract
        // has even moved (processProbe sends its own refresh).
        lock.lock()
        probeCompletion = { result in
            switch result {
            case .success(let p): completion?(.success(p.z))
            case .failure(let e): completion?(.failure(e))
            }
        }
        probeTarget = MachinePosition(x: 0, y: 0, z: startZ + distance)
        probeStartHeight = startZ
        haltEpoch &+= 1
        haltWork?.cancel()   // no stale M5 during a probe (round-3 P0-1)
        haltWork = nil
        lock.unlock()
        // watchdog: a missed prb report must not leave the UI probing forever.
        // Round 10 P1-4: a timed-out probe may still be DESCENDING — feedhold
        // + flush + M5 via cancel() instead of silently unlocking motion.
        let timeout = probeTimeout
        let wd = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.lock.lock()
            let pending = self.probeCompletion
            self.probeCompletion = nil
            self.lock.unlock()
            if let pending {
                pending(.failure(CoreError.unsupported("probe timed out — no prb report")))
                self.cancel(retractZ: false, reason: .unsupported("probe timed out"))
            }
        }
        lock.lock()
        probeTimeoutWork?.cancel()
        probeTimeoutWork = wd
        probeSettleWork?.cancel()        // a fresh probe never inherits a stale settle
        probeSettleWork = nil
        probeSettleCompletion = nil      // its cb is owned by the new probe now
        probeGeneration &+= 1            // invalidate any in-flight settle loop
        lock.unlock()
        DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: wd)
        enqueue(lines.map { ($0, Self.classify($0)) })
    }

    /// Atomically runs the FULL safety gate and, on success, records the
    /// operation — in ONE critical section, so a second rapid call can never
    /// slip between the gate and the claim before telemetry catches up
    /// (issue 18). Re-claiming the same operation (chained jogs) is allowed.
    private func tryBeginOperation(_ op: ActiveOperation, requireHomed: Bool = true, watchdogTimeout: TimeInterval? = nil) throws {
        lock.lock()
        defer { lock.unlock() }
        if !_flags.connected { throw CoreError.machineNotConnected }
        if _flags.estop { throw CoreError.estopActive }
        if _flags.interlock { throw CoreError.interlockOpen }
        if _flags.escRebooting { throw CoreError.estopActive }
        if _flags.initializing { throw CoreError.unsupported("machine is initializing") }
        if _initFailed { throw CoreError.unsupported("machine identity not confirmed") }
        // Round 8 P0-4, narrowed Round 9 P1-1: MachineFlags.interlock/.estop
        // default to FALSE (safe). ONLY the Type 2 (.armOpenMoko) sr profile
        // carries ilck/safe/estp — Type 1 (AVR) AND Type 3 (.armAtmel) take
        // the {{^g2}} profile which omits them (vendor ground truth, issue
        // #19), so demanding telemetry there bricks the machine forever.
        // Type 1/3 are gated behind the app's explicit operator ack instead.
        if machine.type == .armOpenMoko, !_safetyTelemetrySeen {
            throw CoreError.unsupported("no safety telemetry (ilck/safe/estp) seen — refusing motion")
        }
        // Round 8 P0-1: `homed` is FALSE on a fresh connect and reset by
        // every safety trip — a gate that applies to homing itself deadlocks
        // the state machine forever (home() was the ONLY way to set homed).
        // Homing is exempt; everything downstream of homing still requires
        // it. Motion gates (idle/interlock/estop/alarm) still apply.
        if requireHomed, !_flags.homed { throw CoreError.notHomed }
        if !_flags.idle { throw CoreError.unsupported("machine is moving — wait for idle") }
        if _flags.alarmed { throw CoreError.unsupported("machine is in alarm") }
        if !_limitsValid { throw CoreError.unsupported("machine travel _limits not loaded yet") }
        if streaming { throw CoreError.unsupported("job already streaming") }
        if activeOperation != .none, activeOperation != op {
            throw CoreError.unsupported("operation \(activeOperation) is active")
        }
        activeOperation = op
        sawOperationMotion = false
        armOperationWatchdog(op, timeout: watchdogTimeout)
    }

    /// Arms the bounded release watchdog for a claim (Round 7 P1-1). If the
    /// normal two-edge release (motion seen → idle seen) never fires — a
    /// zero-move jog, a step that completes between _status reports, a lost
    /// `stat == .jog` edge — the claim still expires instead of locking out
    /// home/probe/spindle/job forever. Homing gets a longer bound because a
    /// G28 seek legitimately takes several seconds.
    ///
    /// MUST be called with `lock` ALREADY HELD (Round 9 P0-1): NSLock is
    /// non-reentrant and the old inner lock.lock() deadlocked every
    /// connected home()/jog()/probeZ() instantly.
    private func armOperationWatchdog(_ op: ActiveOperation, timeout override: TimeInterval? = nil) {
        let timeout: TimeInterval = override ?? {
            switch op {
            case .jogging: return 5
            case .homing: return 90
            case .probing: return 30
            case .none: return 0
            }
        }()
        guard op != .none, timeout > 0 else { return }
        let started = Date()
        let wd = DispatchWorkItem { [weak self] in
            guard let self else { return }
            let claim: ActiveOperation = self.lock.withLock {
                guard self.activeOperation == op,
                      started.timeIntervalSince1970 == self.opWatchdogStarted.timeIntervalSince1970
                else { return .none }      // already released or superseded
                self.activeOperation = .none
                self.sawOperationMotion = false
                return op
            }
            if claim != .none {
                self.log("operation \(op) claim expired after \(Int(timeout))s without a motion edge — released", received: false)
            }
        }
        opWatchdog?.cancel()
        opWatchdog = wd
        opWatchdogStarted = started
        DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: wd)
    }

    /// Releases the operation claim (idempotent) and disarms the watchdog.
    private func releaseOperation() {
        lock.lock()
        activeOperation = .none
        sawOperationMotion = false
        opWatchdog?.cancel()
        opWatchdog = nil
        opWatchdogStarted = .distantPast
        lock.unlock()
    }

    /// Full safety gate for read-only checks (no claim).
    private func guardSafeToMove() throws {
        let f = flagsSnapshot()
        if !f.connected { throw CoreError.machineNotConnected }
        if f.estop { throw CoreError.estopActive }
        if f.interlock { throw CoreError.interlockOpen }
        if f.escRebooting { throw CoreError.estopActive }
        if f.initializing { throw CoreError.unsupported("machine is initializing") }
        if lock.withLock({ _initFailed }) { throw CoreError.unsupported("machine identity not confirmed") }
        // Round 8 P0-4 / Round 9 P1-1: same gate as tryBeginOperation —
        // Type 2 only (Type 1/3 profiles carry no safety telemetry at all).
        if machine.type == .armOpenMoko, !lock.withLock({ _safetyTelemetrySeen }) {
            throw CoreError.unsupported("no safety telemetry (ilck/safe/estp) seen — refusing motion")
        }
        if !f.homed { throw CoreError.notHomed }
        if !f.idle { throw CoreError.unsupported("machine is moving — wait for idle") }
        if f.alarmed { throw CoreError.unsupported("machine is in alarm") }
        if lock.withLock({ activeOperation != .none }) {
            throw CoreError.unsupported("another operation is active")
        }
        let valid = lock.withLock { _limitsValid }
        guard valid else { throw CoreError.unsupported("machine travel _limits not loaded yet") }
    }

    /// Drops the homing two-edge tracking (#17).
    private func clearHomingTracking() {
        lock.lock()
        homingInProgress = false
        sawHomingStart = false
        lock.unlock()
    }

    // MARK: - Jog resume timer (P0-2)

    /// Ends a jog cycle cleanly: feedhold + planner flush, then (only if the
    /// machine is unhurt, idle-streaming-free, and actually in Hold) a single
    /// `~` to exit Hold. The timer is cancellable and is cancelled by cancel(),
    /// pause(), disconnect(), estop, and new jogs.
    public func stopJogNow() {
        cancelJogResumeTimer()
        let myEpoch = lock.withLock { jogResumeEpoch }
        sendLineRaw("!\n")
        // NOTE: no tcdrain here — it can block ioQueue indefinitely on a
        // stalled CDC device and starve a later E-Stop write (round-3 P0-2)
        // Round 8 P1-3: the flush no longer chases the feedhold back-to-back
        // — a short decel settle runs first, the whole sequence is epoch-
        // guarded (a new jog / cancel invalidates it), and it runs on a
        // background queue so the UI thread can never block inside a stalled
        // CDC write.
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            func stale() -> Bool {
                !self.isConnected || !self.lock.withLock { self.jogResumeEpoch == myEpoch }
            }
            // Round 11 P1-1: the claim releases on EVERY exit path (unless
            // superseded — the epoch guard means a newer claim owns it now),
            // and the QR loop re-checks staleness so an E-Stop landing
            // mid-poll can never be followed by our `~`.
            defer { if !stale() { self.releaseOperation() } }
            if stale() { return }
            Thread.sleep(forTimeInterval: 0.15)      // deceleration settle
            if stale() { return }
            if self.machine.type == .avrFTDI {
                self.sendLineRaw("{\"qf\":\"\"}\n")
                self.sendInit("rx")   // Round 10 P2-2: resync the char window
            } else {
                self.sendLineRaw("%\n")
            }
            // Wait to leave Run, then resume ONLY when it is safe and
            // actually needed (in Hold, nothing streaming, no safety trip,
            // planner CONFIRMED empty — a `~` into buffered motion resumes a
            // cut, Round 9 P0-2 lesson)
            for _ in 0..<10 {
                if stale() { return }
                let st = self.lock.withLock { self._status.stat }
                if st == .hold { break }
                if !st.isMoving && st != .run { self.refreshStatus(); return }
                Thread.sleep(forTimeInterval: 0.1)
            }
            if stale() { return }
            let f = self.flagsSnapshot()
            guard !f.estop, !f.interlock, !f.escRebooting, !f.alarmed,
                  !self.lock.withLock({ self.streaming }),
                  self.lock.withLock({ self._status.stat }) == .hold else {
                self.refreshStatus()
                return
            }
            let startQr = self.lock.withLock { self.qrResponseEpoch }
            var plannerEmpty = false
            for _ in 0..<4 {
                if stale() { return }   // Round 11 P1-1: E-stop mid-poll
                self.sendInit("qr")
                Thread.sleep(forTimeInterval: 0.12)
                let threshold = self.plannerEmptyThreshold()
                if self.lock.withLock({ self.qrResponseEpoch > startQr &&
                                        self.lastRawQR >= threshold }) {
                    plannerEmpty = true
                    break
                }
            }
            if stale() { return }
            guard plannerEmpty else {
                self.log("jog stop: planner not confirmed empty — machine stays in Hold", received: false)
                self.refreshStatus()
                return
            }
            self.resume()
            self.refreshStatus()
            // Round 10 P2-2 / Round 11 P1-1: the claim releases here AND via
            // the defer on every early-return path.
        }
        lock.lock()
        jogResumeWork = work
        lock.unlock()
        // Round 7 P1-1 / Round 10 P2-2: the claim now releases inside the
        // work item AFTER the flush/resume completes (releasing at entry
        // allowed a new jog to start mid-teardown). If the epoch is
        // invalidated before the work runs, cancel()/jog() already released
        // or re-claimed it.
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.05, execute: work)
    }

    private func cancelJogResumeTimer() {
        lock.lock()
        jogResumeEpoch &+= 1     // invalidate any in-flight resume work (Round 8 P1-3)
        let w = jogResumeWork
        jogResumeWork = nil
        lock.unlock()
        w?.cancel()
    }

    // MARK: - One-shot events

    private var onceHandlers: [(String, () -> Void)] = []
    private func onEventOnce(_ name: String, _ cb: @escaping () -> Void) {
        lock.lock(); onceHandlers.append((name, cb)); lock.unlock()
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

    /// Public one-shot event wait (used by the CLI to await init).
    public func onEventOncePublic(_ name: String, _ cb: @escaping () -> Void) {
        onEventOnce(name, cb)
    }
}

private func isSafetyStop(_ reason: CoreError) -> Bool {
    // Round 8 P0-2: an E-Stop reason IS a safety stop — the machine must be
    // re-homed, never resumed, and never retracted into. Only an explicit
    // `.operatorStop` keeps the operator-cancel semantics.
    switch reason {
    case .safetyStop, .estopActive: return true
    default: return false
    }
}

extension NSLock {
    fileprivate func withLock<T>(_ body: () -> T) -> T {
        lock(); defer { unlock() }
        return body()
    }
}
