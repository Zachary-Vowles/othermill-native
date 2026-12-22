import SwiftUI
import OthermillCore

/// Observable bridge between the UI and OthermillCore.
@MainActor
final class AppModel: ObservableObject {
    enum CameraPreset: Equatable { case isometric, top, fit }

    // Connection & telemetry
    @Published var machines: [DiscoveredMachine] = []
    @Published var selectedMachine: DiscoveredMachine?
    @Published var connected = false
    @Published var flags = MachineFlags()
    @Published var status = StatusReport()
    @Published var limits = MachineLimits()
    @Published var firmwareVersion: Double = 0
    @Published var logLines: [LogLine] = []
    @Published var startupError: String?

    // Jog / spindle / probe
    @Published var jogStep: Double = 1.0
    @Published var continuousJogMode = false
    /// True only while a continuous jog button is physically held (P0-2/P0-8).
    @Published var continuousJogActive = false
    @Published var spindleRPM: Double = 12000
    @Published var spindleRunning = false
    @Published var probeStartZ: Double = -5
    @Published var probeDistance: Double = -50
    @Published var probeSpeed: Double = 100
    @Published var probing = false
    @Published var lastProbeZ: Double?

    // Program & 3D viewport
    @Published var gcodeText: String = ""
    @Published var gcodeName: String?
    @Published var parsed: ParsedProgram?
    @Published var parsing = false
    @Published var streaming = false
    @Published var streamProgress: (sent: Int, total: Int) = (0, 0)
    @Published var openGCodePanel = false
    @Published var cameraPreset: CameraPreset = .isometric
    @Published var cameraTrigger = UUID()

    // Library
    @Published var library: ToolLibrary?
    @Published var selectedToolIndex = 4
    @Published var selectedLaminateIndex = 0

    // pcb2gcode
    @Published var pcb2gcodePath = "/opt/homebrew/bin/pcb2gcode"
    @Published var pcbMessage: String?
    @Published var pcbRunning = false

    private var controller: MachineController?
    private let templates: NCTemplates?
    private var sleepActivity: NSObjectProtocol?

    /// Read-only access for the app-terminate halt path (review P2-6).
    var rawController: MachineController? { controller }

    struct LogLine: Identifiable {
        let id = UUID()
        let text: String
        let received: Bool
        var isError: Bool { text.hasPrefix("ER ") || text.contains("error") || text.contains("failed") || text.contains("refused") }
    }

    init() {
        do {
            templates = try NCTemplates()
        } catch {
            templates = nil
            startupError = "Missing protocol templates: \(error)"
        }
        library = try? ToolLibrary()
        refreshMachines()
        installSleepObserver()
    }

    /// Round 8 P2-2 / Round 9 P1-6: the idle-sleep assertion does NOT stop
    /// FORCED sleep (lid close, critical battery, manual Sleep) — USB I/O is
    /// suspended right after the notification returns. The halt must be
    /// SYNCHRONOUS inside the observer: no @MainActor hop, no detached task,
    /// no settle — just raw `!` + M5 + flush with bounded writes before the
    /// notification handler returns.
    private func installSleepObserver() {
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.willSleepNotification, object: nil, queue: .main
        ) { [weak self] _ in
            guard let self else { return }
            let snapshot = (self.connected, self.streaming, self.spindleRunning,
                            self.probing, self.flags.idle, self.continuousJogActive)
            let active = snapshot.0 &&
                (snapshot.1 || snapshot.2 || snapshot.3 || !snapshot.4 || snapshot.5)
            guard active, let c = self.controller else { return }
            // Round 10 P0-1: the halt also tears down host-side job state —
            // clear the UI flags so a wake-up cannot silently resume into
            // the (flushed) job.
            self.streaming = false
            self.spindleRunning = false
            self.probing = false
            self.continuousJogActive = false
            self.updateSleepLock()
            c.emergencyHaltSync()   // raw bytes on the wire before returning
        }
    }

    func refreshMachines() {
        machines = MachineDiscovery.machines()
        if selectedMachine == nil { selectedMachine = machines.first }
    }

    func connect() {
        guard let m = selectedMachine, let templates else { return }
        let c = MachineController(machine: m, templates: templates)
        c.onLog = { [weak self] line, received in
            Task { @MainActor in self?.appendLog(line, received: received) }
        }
        c.onFlagsChanged = { [weak self] f in
            Task { @MainActor in
                self?.flags = f
                self?.connected = f.connected
                if f.interlock || f.estop { self?.spindleRunning = false }
            }
        }
        c.onStatus = { [weak self] s in
            Task { @MainActor in
                self?.status = s
                // Real spindle state — but ONLY when the sr profile actually
                // delivered sps (Type 1/3 profiles may omit it; clobbering the
                // flag would fake "spindle stopped" while cutting — review P0-4)
                if let spc = s.spindleState {
                    self?.spindleRunning = (spc != 0)   // spc = control state (P1-5)
                } else if s.raw["sps"] != nil {
                    self?.spindleRunning = s.spindleSpeed > 50
                }
                self?.updateSleepLock()
            }
        }
        c.onStreamProgress = { [weak self] sent, total in
            Task { @MainActor in self?.streamProgress = (sent, total) }
        }
        // Round 9 P1-7: controller events (firmware warnings, claim expiry,
        // halt notes) must reach the operator log — nothing bound onEvent
        // before, so the unrecognized-firmware warning vanished.
        c.onEvent = { [weak self] message in
            Task { @MainActor in self?.appendLog(message, received: false) }
        }
        c.onDisconnected = { [weak self] reason in
            Task { @MainActor in
                self?.connected = false
                self?.spindleRunning = false
                self?.streaming = false
                self?.probing = false                 // Round 10 P2-2
                self?.continuousJogActive = false     // Round 10 P2-2
                self?.lastProbeZ = nil                // Round 10 P2-2: stale probe height must not survive
                self?.flags = MachineFlags()          // Round 11 P2-1: stale safety pills offline
                self?.v1SafetyAcknowledged = false    // Round 8 P0-4: re-acknowledge per session
                self?.updateSleepLock()   // release the assertion (review P2-3)
                self?.appendLog("-- disconnected: \(reason) --", received: false)
            }
        }
        controller = c
        appendLog("-- connecting \(m.controlPort) (\(m.type.label)) --", received: false)
        connected = c.connect()
        spindleRPM = min(max(spindleRPM, spindleRange.lowerBound), spindleRange.upperBound)
        if connected { readMachineSettings() }
    }

    func disconnect() {
        controller?.disconnect()
        connected = false
        spindleRunning = false
        // Round 9 P1-4 / Round 10 P2-2: a manual disconnect must reset the
        // same state the onDisconnected handler does — otherwise a V1 ack
        // leaks across reconnects, flags go stale, and a probe height from
        // the PREVIOUS setup gets applied after a tool swap.
        streaming = false
        probing = false
        continuousJogActive = false
        v1SafetyAcknowledged = false
        lastProbeZ = nil
        status = StatusReport()
        flags = MachineFlags()   // Round 11 P2-1: stale Cover Open / E-Stop pills offline
        limits = MachineLimits()          // Round 12 P2-3: stale travel limits offline
        firmwareVersion = 0
        updateSleepLock()
        appendLog("-- disconnected --", received: false)
    }

    /// macOS idle-sleep prevention while the spindle runs or a job streams
    /// (a sleeping Mac mid-cut is a fire/broken-tool hazard).
    private func updateSleepLock() {
        let need = streaming || spindleRunning || probing ||
                   continuousJogActive || (connected && !flags.idle)
        if need && sleepActivity == nil {
            sleepActivity = ProcessInfo.processInfo.beginActivity(
                options: [.idleSystemSleepDisabled, .suddenTerminationDisabled],
                reason: "Othermill job running")
        } else if !need, let a = sleepActivity {
            ProcessInfo.processInfo.endActivity(a)
            sleepActivity = nil
        }
    }

    func readMachineSettings() {
        controller?.readSettings { [weak self] in
            Task { @MainActor in
                if let c = self?.controller {
                    self?.limits = c.limits
                    self?.firmwareVersion = c.firmwareVersion
                }
            }
        }
    }

    func appendLog(_ line: String, received: Bool) {
        logLines.append(LogLine(text: line, received: received))
        if logLines.count > 800 { logLines.removeFirst(logLines.count - 800) }
    }

    func clearLog() { logLines.removeAll() }

    // MARK: Safety Status & Lockout Reason

    var motionAllowed: Bool {
        connected && flags.homed && !flags.interlock && !flags.estop &&
        !flags.escRebooting && !flags.initializing && flags.idle &&
        // Round 8 P0-4: a V1 (AVR) machine reports no cover/E-stop telemetry
        // at all — motion stays locked until the operator explicitly
        // acknowledges running without that safety net.
        (coverTelemetryAvailable || v1SafetyAcknowledged)
    }

    /// Round 8 P0-4: explicit operator acknowledgment for V1 (AVR) machines
    /// whose profiles carry no ilck/safe/estp telemetry. Reset on disconnect.
    @Published var v1SafetyAcknowledged = false

    var motionLockReason: String? {
        if let startupError { return startupError }
        if !connected { return "Connect your Othermill via USB to begin." }
        if flags.estop { return "Emergency Stop is active — twist-release the red button to reset." }
        if flags.alarmed { return "Machine is in alarm/shutdown — clear the alarm and re-home before motion." }
        if flags.interlock { return "Safety cover is open — close the lid to enable motion and spindle." }
        if flags.escRebooting { return "Spindle controller (ESC) is initializing — wait a moment." }
        if flags.initializing { return "Initializing machine parameters…" }
        if !flags.homed { return "Machine is not homed — run Home Axes before jogging or cutting." }
        // Round 9 P2-2: motion can be locked solely by the missing V1
        // telemetry acknowledgment — the operator must see WHY.
        if !coverTelemetryAvailable && !v1SafetyAcknowledged {
            return "This machine reports no cover/E-stop telemetry — acknowledge the warning above to enable motion."
        }
        return nil
    }

    /// Whether the connected machine reports interlock/e-stop telemetry.
    /// Type 1 (AVR) profiles may omit it — the UI must show "N/A" instead of
    /// a false green "Cover Closed" (review P0-4).
    var coverTelemetryAvailable: Bool {
        controller?.safetyTelemetrySeen ?? false
    }

    // MARK: Work Origin Zeroing (G10 L2, §6.3)

    /// Active WCS from `sr.coor` (1–6 → G54–G59). coor==0 (G53) falls back to
    /// G55 — Bantam's standard work-offset convention.
    var activeCoordSystem: Int {
        // typed + bounded at parse time — a corrupted `{"sr":{"coor":1e20}}`
        // frame must never reach an Int() conversion (issue 15)
        let c = status.coordSystem
        return (1...6).contains(c) ? c : 2
    }

    func zeroAxis(_ axis: String) {
        // Round 10 P2-4: zeroing writes a work origin — never while a job
        // streams or a probe runs, and never on an un-homed machine (the
        // DRO reads machine coords then).
        guard connected, flags.idle, !flags.isMovingFlag, !streaming, !probing,
              flags.homed, !flags.alarmed, !flags.interlock, !flags.estop,
              let c = controller else { return }
        let m = status.mpos
        switch axis.lowercased() {
        case "x": c.setWorkOrigin(coord: activeCoordSystem, x: m.x, y: nil, z: nil)
        case "y": c.setWorkOrigin(coord: activeCoordSystem, x: nil, y: m.y, z: nil)
        case "z": c.setWorkOrigin(coord: activeCoordSystem, x: nil, y: nil, z: m.z)
        default: break
        }
        c.refreshStatus()
    }

    func zeroXY() {
        guard connected, flags.idle, !flags.isMovingFlag, !streaming, !probing,
              flags.homed, !flags.alarmed, !flags.interlock, !flags.estop,
              let c = controller else { return }
        c.setWorkOrigin(coord: activeCoordSystem, x: status.mpos.x, y: status.mpos.y, z: nil)
        c.refreshStatus()
    }

    // MARK: Jogging (§6.5 — absolute machine-coordinate targets)
    // Start/stop are serialized on the main actor so a feedhold can never
    // overtake its own jog command (review P0-3).

    /// Buttons stay live while a continuous jog is in progress even though
    /// stat == .jog flips motionAllowed (review P0-8).
    var jogGestureEnabled: Bool {
        motionAllowed || (continuousJogActive && connected &&
                          flags.homed && !flags.interlock && !flags.estop && !flags.escRebooting)
    }

    /// Round 9 P1-4: ALL jog commands (start + stop) flow through this one
    /// serial queue — the old mix of @MainActor-synchronous starts and a
    /// detached stop let a stale stopJogNow() abort a freshly started jog.
    private let jogQueue = DispatchQueue(label: "othermill.jog", qos: .userInitiated)

    func jog(axis: String, direction: Double) {
        guard motionAllowed, let c = controller else { return }
        let cur: Double
        let mn: Double, mx: Double
        switch axis {
        case "x": cur = status.mpos.x; mn = limits.min.x; mx = limits.max.x
        case "y": cur = status.mpos.y; mn = limits.min.y; mx = limits.max.y
        default:  cur = status.mpos.z; mn = limits.min.z; mx = limits.max.z
        }
        let target = min(max(cur + direction * jogStep, mn), mx)
        jogQueue.async { [weak self] in
            do { try c.jog(axis: axis, toTarget: target) }
            catch { Task { @MainActor in self?.appendLog("jog blocked: \(error)", received: false) } }
        }
    }

    func jogTowardLimit(axis: String, positive: Bool) {
        guard motionAllowed, let c = controller else { return }
        let target: Double
        switch axis {
        case "x": target = positive ? limits.max.x : limits.min.x
        case "y": target = positive ? limits.max.y : limits.min.y
        default:  target = positive ? limits.max.z : limits.min.z
        }
        jogQueue.async { [weak self] in
            do { try c.jog(axis: axis, toTarget: target) }
            catch { Task { @MainActor in self?.appendLog("jog blocked: \(error)", received: false) } }
        }
    }

    func beginContinuousJog() { continuousJogActive = true }

    /// Feedhold + planner flush — cleanly ends a jog cycle (never leaves the
    /// machine parked in Hold). Only meaningful while a jog is active; the
    /// focus-loss handler gates on `continuousJogActive` (review P0-2).
    func stopJog() {
        guard continuousJogActive else { return }
        continuousJogActive = false
        updateSleepLock()
        // Round 9 P1-4: serialized with jog starts on jogQueue (a stale stop
        // can never overtake a fresh jog), and OFF @MainActor — stopJogNow
        // writes (`!`, `%`) can block up to 2 s inside a stalled CDC
        // ioQueue.sync.
        let c = controller
        jogQueue.async { c?.stopJogNow() }
    }

    // MARK: Spindle, Homing & Probing

    func spindleToggle() {
        guard let c = controller else { return }
        defer { updateSleepLock() }
        if spindleRunning {
            c.spindleOff()
            spindleRunning = false
        } else {
            do {
                try c.spindleOn(rpm: Int(spindleRPM))
                spindleRunning = true
            } catch {
                appendLog("spindle blocked: \(error)", received: false)
            }
        }
    }

    func home() {
        guard let c = controller else { return }
        // Round 10 P1-6: homing moves ALL axes — on Type 1/3 machines with
        // no cover/E-stop telemetry it must respect the operator ack just
        // like every other motion.
        guard coverTelemetryAvailable || v1SafetyAcknowledged else {
            appendLog("home blocked: acknowledge the missing-telemetry warning first", received: false)
            return
        }
        do {
            try c.home { [weak self] in
                Task { @MainActor in
                    self?.appendLog("homing complete", received: false)
                    self?.updateSleepLock()
                }
            }
            updateSleepLock()
        } catch {
            appendLog("home blocked: \(error)", received: false)
        }
    }

    /// Round 10 P2-4: soft-alarm clear ({"clear":null}) — operator path
    /// after fixing the alarm cause; re-home is still required afterwards.
    func clearAlarm() {
        guard let c = controller else { return }
        do {
            try c.clearAlarm()
            appendLog("alarm cleared — re-home before any motion", received: false)
        } catch {
            appendLog("clear refused: \(error)", received: false)
        }
    }

    func probeZ() {
        guard motionAllowed, let c = controller else { return }
        probing = true
        updateSleepLock()
        // Round 10 P2-5 / Round 11 P2-1: clamp travel to the loaded limits,
        // but NEVER positive — a positive distance is rejected downstream,
        // so a too-low startZ fails explicitly instead.
        let limsMinZ = limits.min.z
        let clampedDistance = min(-1.0, max(probeDistance, limsMinZ - probeStartZ + 1.0))
        c.probeZ(startZ: probeStartZ, distance: clampedDistance, speed: probeSpeed) { [weak self] result in
            Task { @MainActor in
                self?.probing = false
                self?.updateSleepLock()
                switch result {
                case .success(let z):
                    self?.lastProbeZ = z
                    self?.appendLog(String(format: "probe touch: Z=%.3f", z), received: false)
                case .failure(let e):
                    self?.appendLog("probe failed: \(e)", received: false)
                }
            }
        }
    }

    func setWorkOriginZFromProbe() {
        // Round 11 P2-1: same safety envelope as zeroAxis — a stale probe
        // height must never become a work origin on an un-homed/alarming
        // machine, and a zeroed lastProbeZ (safety trips) blocks it.
        guard connected, flags.homed, flags.idle, !streaming, !probing,
              !flags.alarmed, !flags.interlock, !flags.estop else {
            appendLog("Set Z = 0 blocked: machine must be homed, idle and safe", received: false)
            return
        }
        guard let c = controller, let z = lastProbeZ else { return }
        // Only the work offset — the G55-C slot is the tool-LENGTH cache, not a
        // surface height (review: don't overwrite the tool-length offset).
        c.setWorkOrigin(coord: activeCoordSystem, x: nil, y: nil, z: z)
        c.refreshStatus()
    }

    // MARK: Streaming & Camera (§5.3)

    func setCamera(_ preset: CameraPreset) {
        cameraPreset = preset
        cameraTrigger = UUID()
    }

    func loadGCode(text: String, name: String) {
        guard !streaming else {
            appendLog("refused: cannot swap programs mid-cut", received: false)
            return
        }
        guard text.utf8.count < 50_000_000 else {
            appendLog("refused: \(name) exceeds 50 MB", received: false)
            return
        }
        parsing = true
        appendLog("parsing \(name)…", received: false)
        Task.detached { [weak self] in
            let p = GCodeParser.parse(text)
            await MainActor.run { [weak self] in
                guard let self else { return }
                self.gcodeText = text
                self.gcodeName = name
                self.parsed = p
                self.parsing = false
                self.streamProgress = (0, p.streamableLines.count)
                self.setCamera(.fit)
                var summary = "loaded \(name): \(p.segments.count) moves, \(p.streamableLines.count) lines"
                if !p.rejected.isEmpty {
                    summary += ", \(p.rejected.count) REJECTED lines (protocol/control characters)"
                }
                if p.maxRequestedRPM > 0 {
                    summary += ", max S\(p.maxRequestedRPM)"
                }
                self.appendLog(summary, received: false)
            }
        }
    }

    /// Pre-flight checks before cutting an untrusted file: rejected lines and
    /// overspeed S-words block the start (review P0-SEC-1).
    var programSafetyIssues: [String] {
        guard let p = parsed else { return [] }
        var issues: [String] = []
        if !p.rejected.isEmpty {
            issues.append("\(p.rejected.count) line(s) contain protocol/control characters — refusing to stream")
        }
        if p.maxRequestedRPM > maxRPM {
            issues.append("file requests S\(p.maxRequestedRPM) — above this machine's \(maxRPM) RPM limit")
        }
        // Round 8 P1-1: the travel check below is only meaningful against
        // REAL machine limits — with defaults loaded (220 mm wide by the old
        // default!) a bounds pass proves nothing. Block until tn/tm arrived.
        if controller?.limitsValid != true {
            issues.append("machine travel limits not loaded yet — refusing to stream")
        }
        // soft-limit pre-flight: toolpath bounds + work origin must fit travel
        let w = workOrigin
        let bmin = SIMD3(p.bounds.min.x + w.x, p.bounds.min.y + w.y, p.bounds.min.z + w.z)
        let bmax = SIMD3(p.bounds.max.x + w.x, p.bounds.max.y + w.y, p.bounds.max.z + w.z)
        if bmax.x > limits.max.x + 0.001 || bmin.x < limits.min.x - 0.001 ||
           bmax.y > limits.max.y + 0.001 || bmin.y < limits.min.y - 0.001 ||
           bmax.z > limits.max.z + 0.001 || bmin.z < limits.min.z - 0.001 {
            issues.append("toolpath bounds exceed machine travel (X \(String(format: "%.1f", bmin.x))…\(String(format: "%.1f", bmax.x)), Y \(String(format: "%.1f", bmin.y))…\(String(format: "%.1f", bmax.y)))")
        }
        return issues
    }

    var maxRPM: Int {
        controller?.maxRPM ?? (selectedMachine?.type == .avrFTDI ? 12000 : 16500)
    }

    var spindleRange: ClosedRange<Double> {
        switch selectedMachine?.type {
        case .avrFTDI: return 5000 ... 12000
        case .armAtmel: return 5000 ... 28000
        default: return 5000 ... 16500
        }
    }

    func startStream() {
        guard motionAllowed, let c = controller, !streaming, let p = parsed else { return }
        let issues = programSafetyIssues
        guard issues.isEmpty else {
            appendLog("start refused: " + issues.joined(separator: " · "), received: false)
            return
        }
        streaming = true
        streamProgress = (0, p.streamableLines.count)
        updateSleepLock()
        appendLog("-- streaming \(gcodeName ?? "program") (\(p.streamableLines.count) lines) --", received: false)
        c.runProgram(p.streamableLines) { [weak self] result in
            Task { @MainActor in
                self?.streaming = false
                self?.updateSleepLock()
                switch result {
                case .success: self?.appendLog("-- stream complete --", received: false)
                case .failure(let e): self?.appendLog("-- stream ended: \(e) --", received: false)
                }
            }
        }
    }

    func pauseStream() { controller?.pause() }
    func resumeStream() { controller?.resume() }

    func emergencyStop() {
        // dispatched off @MainActor: serial I/O must never block the UI while
        // halting (review P0-1.4); retractZ is ALWAYS false on E-Stop — no
        // rapid axis motion while a tool may be entangled (review P0-1.3)
        appendLog("-- EMERGENCY STOP: feedhold + flush + spindle off --", received: false)
        let c = controller
        streaming = false
        spindleRunning = false
        // Round 11 P2-5: the sleep assertion must not outlive the emergency
        // stop, and a probe in flight is aborted with the job.
        continuousJogActive = false
        probing = false
        lastProbeZ = nil
        updateSleepLock()
        Task.detached(priority: .userInitiated) {
            c?.cancel(retractZ: false, reason: .safetyStop)
        }
    }

    func cancelStream() {
        // operator "Cancel & Retract": halt now, Z retract only if homed+safe
        appendLog("-- cancel: feedhold, flush, spindle off (+ retract if safe) --", received: false)
        let c = controller
        streaming = false
        spindleRunning = false   // profiles without spc/sps must not latch (issue 21)
        updateSleepLock()
        Task.detached(priority: .userInitiated) {
            // Round 8 P0-2: an operator abort is NOT an e-stop — .operatorStop
            // keeps retract + resume-after-flush + homing intact, while
            // .estopActive now means a real safety stop.
            c?.cancel(retractZ: true, reason: .operatorStop)
        }
    }

    // MARK: pcb2gcode (Stage B.3)

    func runPCB2Gcode(gerberFront: String?, gerberBack: String?, excellon: String?, outDir: String) {
        // Round 8 P1-4: the executable path comes from a user-editable
        // TextField and is handed to Process() — restrict it to the standard
        // Homebrew install locations so an arbitrary binary (or a path that
        // smuggles arguments) can never be launched.
        let allowedBins = ["/opt/homebrew/bin", "/usr/local/bin",
                           "/opt/homebrew/sbin", "/usr/local/sbin"]
        let resolvedPath = URL(fileURLWithPath: (pcb2gcodePath as NSString)
            .standardizingPath).standardizedFileURL.path
        guard allowedBins.contains((resolvedPath as NSString).deletingLastPathComponent),
              (resolvedPath as NSString).lastPathComponent == "pcb2gcode",
              FileManager.default.isExecutableFile(atPath: resolvedPath) else {
            pcbMessage = "pcb2gcode must be a Homebrew-installed executable (/opt/homebrew/bin or /usr/local/bin) — found \(pcb2gcodePath)"
            return
        }
        // argument-injection guard: paths must never start with "-" (review
        // P0-SEC-2; Round 9 P1-8: abort the WHOLE run if any provided path
        // looks like a flag — dropping just that input silently launched a
        // partial job).
        for (label, path) in [("front", gerberFront), ("back", gerberBack), ("drill", excellon)] {
            if let path, !path.isEmpty, path.hasPrefix("-") {
                pcbMessage = "\(label) path looks like a flag (\(path.prefix(24))…) — run aborted"
                return
            }
        }
        let inputs = [("front", gerberFront), ("back", gerberBack), ("drill", excellon)]
            .compactMap { label, path -> (String, String)? in
                guard let path, !path.isEmpty else { return nil }
                return (label, path)
            }
        guard !inputs.isEmpty else { pcbMessage = "choose at least one Gerber/Excellon file"; return }
        // User-visible output directory (issue 20): expand ~, refuse silly
        // targets, create and verify writable — generated .ngc files are
        // KEPT there instead of vanishing with a temp dir.
        let trimmed = outDir.trimmingCharacters(in: .whitespacesAndNewlines)
        let expanded = ((trimmed.isEmpty ? NSHomeDirectory() + "/othermill-pcb" : trimmed) as NSString)
            .expandingTildeInPath
        // Round 7 P2-1: canonicalize so a relative outDir can never leak
        // into the pcb2gcode argv as a flag-like token ("-"… etc.).
        // standardizedFileURL resolves relative paths against cwd and
        // strips "." / ".." components.
        let outPath = URL(fileURLWithPath: expanded).standardizedFileURL.path
        guard outPath != "/" else {
            pcbMessage = "refusing to write output to /"
            return
        }
        let outFM = FileManager.default
        do {
            try outFM.createDirectory(atPath: outPath, withIntermediateDirectories: true,
                                      attributes: [.posixPermissions: 0o755])
        } catch {
            pcbMessage = "cannot create output directory \(outPath): \(error.localizedDescription)"
            return
        }
        guard outFM.isWritableFile(atPath: outPath) else {
            pcbMessage = "output directory is not writable: \(outPath)"
            return
        }
        let safeOutDir = outPath
        // Round 9 P1-8: each run writes to a fresh timestamped subdirectory
        // — the old `mtime >= runStart` filter fails on 1-second-granularity
        // filesystems (HFS+/exFAT) and runs no longer mix outputs.
        let stamp = DateFormatter()
        stamp.dateFormat = "yyyyMMdd-HHmmss"
        // Round 10 P2-5: UUID suffix — two runs in the same second no longer
        // collide into one directory.
        let runDir = safeOutDir + "/" + stamp.string(from: Date()) + "-" + UUID().uuidString.prefix(6) + "-pcb"
        do {
            try outFM.createDirectory(atPath: runDir, withIntermediateDirectories: true,
                                      attributes: [.posixPermissions: 0o755])
        } catch {
            pcbMessage = "cannot create run directory \(runDir): \(error.localizedDescription)"
            return
        }

        var args = [
            "--noconfigfile",               // never let a stray millproject hijack settings
            "--output-dir", runDir,
            "--metric", "--metricoutput",   // boolean flags (no path argument!)
            "--nog81", "--nog64",
            "--mill-diameters", String(format: "%.4f", currentMillDiameter),
            "--offset", "0.15",
            "--zwork", "-0.05",
            "--zsafe", "2.0",
            "--zchange", "2.0",             // required for milling as well as drilling
            "--isolation-width", "0.25",
            "--mill-feed", String(Int(currentXYFeed)),
            "--mill-speed", String(Int(currentSpindleSpeed))
        ]
        for (label, path) in inputs {
            switch label {
            case "front": args += ["--front", path]
            case "back": args += ["--back", path]
            default: args += ["--drill", path, "--drill-feed", "120", "--drill-speed", "8000",
                              "--zdrill", String(format: "%.2f", -(currentDrillDepth + 0.2)),
                              // T and M0 have no such option; PCB2GCodeOutput
                              // removes them below.
                              "--nom6"]
            }
        }

        pcbRunning = true
        pcbMessage = "Generating toolpaths…"
        let pcbPath = resolvedPath
        let capturedArgs = args
        Task.detached { [weak self] in
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: pcbPath)
            proc.arguments = capturedArgs
            let pipe = Pipe()
            proc.standardOutput = pipe
            proc.standardError = pipe
            do {
                try proc.run()
                // watchdog: a hung pcb2gcode would leave availableData blocked
                // forever and pcbRunning stuck true (round-5 P1-9)
                let killer = DispatchWorkItem {
                    if proc.isRunning { proc.terminate() }
                }
                let hardKiller = DispatchWorkItem {
                    // Round 11 P2-2: SIGTERM is not enough for a process
                    // wedged in CGAL — escalate to SIGKILL after 2 s.
                    if proc.isRunning { kill(proc.processIdentifier, SIGKILL) }
                }
                DispatchQueue.global().asyncAfter(deadline: .now() + 120, execute: killer)
                DispatchQueue.global().asyncAfter(deadline: .now() + 122, execute: hardKiller)
                defer { killer.cancel(); hardKiller.cancel() }
                // drain BEFORE waitUntilExit (pipe deadlock) — bounded at 1 MB
                // (review round-3 P1-4). Round 11 P2-2: read(upToCount:)
                // instead of availableData (uncatchable ObjC exception on a
                // closed handle) with bounded chunks.
                var collected = Data()
                let h = pipe.fileHandleForReading
                while collected.count < 1_000_000 {
                    let chunk = (try? h.read(upToCount: 65_536)) ?? Data()
                    if chunk.isEmpty { break }
                    collected.append(chunk)
                }
                if collected.count >= 1_000_000 {
                    proc.terminate()   // pathological output — stop the tool
                    // Round 10 P2-5: close the read end BEFORE waitUntilExit —
                    // a full pipe with no reader deadlocks waitUntilExit.
                    try? h.close()
                }
                let out = String(data: collected, encoding: .utf8) ?? ""
                proc.waitUntilExit()
                let ok = proc.terminationStatus == 0
                let unusable = ok ? Self.preparePCBFiles(in: runDir) : [:]
                await MainActor.run { [weak self] in
                    guard let self else { return }
                    self.pcbRunning = false
                    self.pcbMessage = ok ? "Generated G-code (loaded below)" : "pcb2gcode error:\n" + String(out.suffix(500))
                    if ok {
                        // Round 8 P1-4 / Round 9 P1-8: pcb2gcode emits
                        // SEPARATE .ngc files per input (front.ngc + drill.ngc)
                        // — surface every file from this run's directory; load
                        // the newest as the active program.
                        let fm = FileManager.default
                        let produced = ((try? fm.contentsOfDirectory(atPath: runDir)) ?? [])
                            .filter { $0.hasSuffix(".ngc") }
                            .map { runDir + "/" + $0 }
                            .sorted()
                        if produced.isEmpty {
                            self.pcbMessage = "pcb2gcode reported success but produced no .ngc files in \(runDir)"
                        } else {
                            let names = produced.map { ($0 as NSString).lastPathComponent }.joined(separator: ", ")
                            // Round 10 P2-5: load front.ngc FIRST if present
                            // (the isolation pass is the primary job) and NAME
                            // the loaded file — alphabetical .first is not
                            // necessarily the most relevant output.
                            let primary = produced.first { $0.hasSuffix("/front.ngc") } ?? produced.first!
                            let loadedName = (primary as NSString).lastPathComponent
                            if unusable[loadedName] == nil,
                               (try? URL(fileURLWithPath: primary).resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0 < 50_000_000,
                               let text = try? String(contentsOfFile: primary, encoding: .utf8) {
                                self.loadGCode(text: text, name: loadedName)
                            }
                            let loaded = unusable[loadedName] == nil
                            let summary = !loaded
                                ? "Generated \(names), kept in \(runDir)"
                                : produced.count > 1
                                ? "Generated \(produced.count) G-code files: \(names)\nLoaded \(loadedName) — ALL are kept in \(runDir)"
                                : "Generated \(loadedName) (loaded below; kept in \(runDir))"
                            var notes = loaded ? ["Fit the right bit before you press Start."] : []
                            for (name, reason) in unusable.sorted(by: { $0.key < $1.key }) {
                                notes.append("\(name) can't be run: \(reason)")
                            }
                            self.pcbMessage = ([summary] + notes).joined(separator: "\n")
                        }
                    }
                }
            } catch {
                await MainActor.run { [weak self] in
                    self?.pcbRunning = false
                    self?.pcbMessage = "Launch failed: \(error.localizedDescription)"
                }
            }
        }
    }

    /// Rewrites each generated file so it can be run. Returns the ones that
    /// can't be, by name, with the reason.
    private nonisolated static func preparePCBFiles(in directory: String) -> [String: String] {
        var unusable: [String: String] = [:]
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory)) ?? []
        for name in names where name.hasSuffix(".ngc") {
            let path = directory + "/" + name
            guard let text = try? String(contentsOfFile: path, encoding: .utf8) else {
                unusable[name] = "it could not be read"
                continue
            }
            switch PCB2GCodeOutput.prepare(text) {
            case .success(let prepared):
                do { try prepared.write(toFile: path, atomically: true, encoding: .utf8) }
                catch { unusable[name] = error.localizedDescription }
            case .failure(.severalTools(let count)):
                unusable[name] = "it needs \(count) different bits. Split the drill file by hole size."
            case .failure(.pauseAfterCutting):
                unusable[name] = "it pauses for a tool change part-way through."
            }
        }
        return unusable
    }

    private var currentMillVersion: String {
        selectedMachine?.type == .avrFTDI ? "V1" : (selectedMachine?.type == .armAtmel ? "Pro" : "V2")
    }

    /// Live work-origin offset — derived from `mpos − pos` (always present in
    /// the ARM sr profile; review P1-3), falling back to ofsx/y/z on profiles
    /// that never report posx/y/z.
    var workOrigin: SIMD3<Double> {
        // Round 11 P2-1: PER-AXIS source choice — a partial delta sr that
        // reports only posz must not mix mpos−pos (fresh) with ofs (stale)
        // on the other axes.
        func axis(_ m: Double, _ p: Double, _ key: String, _ fallback: Double) -> Double {
            status.raw[key] != nil ? m - p : fallback
        }
        return SIMD3(
            axis(status.mpos.x, status.pos.x, "posx", status.raw["ofsx"] ?? 0),
            axis(status.mpos.y, status.pos.y, "posy", status.raw["ofsy"] ?? 0),
            axis(status.mpos.z, status.pos.z, "posz", status.raw["ofsz"] ?? 0))
    }

    /// Cutting diameter (mm) from the tool profile. The profile lists points
    /// from shank down to tip as [diameter, length, taper, tip]; the shank is
    /// almost always 3.175 mm and must NOT be used as the cut width.
    ///  - flat end mills / engraving bits: the diameter at the bottom point
    ///  - ball mills (bottom point diameter 0): the largest diameter of the
    ///    rounded cutting end (tip-flagged points)
    // MARK: Round 8 P1-4 — non-cutting tool guard
    /// The tool whose cutting parameters feed pcb2gcode / spindle defaults.
    /// A probe (0 flutes) selected in the picker never becomes the cutting
    /// tool — parameters fall back to the first millable tool instead, and
    /// the picker simply doesn't offer probes.
    var effectiveToolIndex: Int {
        guard let tools = library?.tools else { return selectedToolIndex }
        if tools[safe: selectedToolIndex]?.isMillable == true { return selectedToolIndex }
        return tools.firstIndex(where: { $0.isMillable }) ?? selectedToolIndex
    }

    var currentMillDiameter: Double {
        if let profile = library?.tools[safe: effectiveToolIndex]?.profile,
           let last = profile.last, let lastD = last.first {
            if lastD > 0 { return lastD }
            let tipDias = profile
                .filter { $0.count > 3 && $0[3] > 0 }
                .compactMap { $0.first }
                .filter { $0 > 0 }
            if let ballD = tipDias.max() { return ballD }
        }
        return 3.175
    }

    var currentXYFeed: Double {
        library?.tools[safe: effectiveToolIndex]?.params(forMill: currentMillVersion)?.xy_feed_rate ?? 350
    }

    var currentSpindleSpeed: Double {
        let raw = library?.tools[safe: effectiveToolIndex]?
            .params(forMill: currentMillVersion)?.spindle_speed ?? 12000
        return min(raw, Double(maxRPM))   // V1 tools without V1 params must not overspeed (P1-6)
    }

    /// Selected laminate thickness + breakthrough → drill depth (review P1-6.4)
    var currentDrillDepth: Double {
        library?.laminates[safe: selectedLaminateIndex]?.sizes.first?.depth ?? 1.6
    }
}

extension Array {
    subscript(safe i: Int) -> Element? { indices.contains(i) ? self[i] : nil }
}

extension MachineFlags {
    var isMovingFlag: Bool { !idle }
}
