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
    @Published var spindleRPM: Double = 12000
    @Published var spindleRunning = false
    @Published var probeStartZ: Double = -5
    @Published var probeDistance: Double = -100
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
            Task { @MainActor in self?.status = s }
        }
        c.onStreamProgress = { [weak self] sent, total in
            Task { @MainActor in self?.streamProgress = (sent, total) }
        }
        controller = c
        appendLog("-- connecting \(m.controlPort) (\(m.type.label)) --", received: false)
        connected = c.connect()
        if connected { readMachineSettings() }
    }

    func disconnect() {
        controller?.disconnect()
        connected = false
        spindleRunning = false
        appendLog("-- disconnected --", received: false)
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
        !flags.escRebooting && !flags.initializing && flags.idle
    }

    var motionLockReason: String? {
        if let startupError { return startupError }
        if !connected { return "Connect your Othermill via USB to begin." }
        if flags.estop { return "Emergency Stop is active — twist-release the red button to reset." }
        if flags.interlock { return "Safety cover is open — close the lid to enable motion and spindle." }
        if flags.escRebooting { return "Spindle controller (ESC) is initializing — wait a moment." }
        if flags.initializing { return "Initializing machine parameters…" }
        if !flags.homed { return "Machine is not homed — run Home Axes before jogging or cutting." }
        return nil
    }

    // MARK: Work Origin Zeroing (G10 L2, §6.3)

    var activeCoordSystem: Int {
        max(1, min(6, Int(status.raw["coor"] ?? 1)))
    }

    func zeroAxis(_ axis: String) {
        guard connected, let c = controller else { return }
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
        guard connected, let c = controller else { return }
        c.setWorkOrigin(coord: activeCoordSystem, x: status.mpos.x, y: status.mpos.y, z: nil)
        c.refreshStatus()
    }

    // MARK: Jogging (§6.5 — absolute machine-coordinate targets)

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
        Task.detached { try? c.jog(axis: axis, toTarget: target) }
    }

    func jogTowardLimit(axis: String, positive: Bool) {
        guard motionAllowed, let c = controller else { return }
        let target: Double
        switch axis {
        case "x": target = positive ? limits.max.x : limits.min.x
        case "y": target = positive ? limits.max.y : limits.min.y
        default:  target = positive ? limits.max.z : limits.min.z
        }
        Task.detached { try? c.jog(axis: axis, toTarget: target) }
    }

    func stopJog() { controller?.pause() }   // feedhold ends a jog cycle

    // MARK: Spindle, Homing & Probing

    func spindleToggle() {
        guard let c = controller else { return }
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
        do {
            try c.home { [weak self] in
                Task { @MainActor in self?.appendLog("homing complete", received: false) }
            }
        } catch {
            appendLog("home blocked: \(error)", received: false)
        }
    }

    func probeZ() {
        guard motionAllowed, let c = controller else { return }
        probing = true
        c.probeZ(startZ: probeStartZ, distance: probeDistance, speed: probeSpeed) { [weak self] result in
            Task { @MainActor in
                self?.probing = false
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
        guard let c = controller, let z = lastProbeZ else { return }
        c.setWorkOrigin(coord: activeCoordSystem, x: nil, y: nil, z: z)
        c.setToolOffset(z)
        c.refreshStatus()
    }

    // MARK: Streaming & Camera (§5.3)

    func setCamera(_ preset: CameraPreset) {
        cameraPreset = preset
        cameraTrigger = UUID()
    }

    func loadGCode(text: String, name: String) {
        parsing = true
        let progressText = "parsing \(name)…"
        appendLog(progressText, received: false)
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
                self.appendLog("loaded \(name): \(p.segments.count) moves, \(p.streamableLines.count) lines", received: false)
            }
        }
    }

    func startStream() {
        guard motionAllowed, let c = controller, !streaming, let p = parsed else { return }
        streaming = true
        streamProgress = (0, p.streamableLines.count)
        appendLog("-- streaming \(gcodeName ?? "program") (\(p.streamableLines.count) lines) --", received: false)
        c.runProgram(p.streamableLines) { [weak self] result in
            Task { @MainActor in
                self?.streaming = false
                switch result {
                case .success: self?.appendLog("-- stream complete --", received: false)
                case .failure(let e): self?.appendLog("-- stream ended: \(e) --", received: false)
                }
            }
        }
    }

    func pauseStream() { controller?.pause() }
    func resumeStream() { controller?.resume() }

    func cancelStream() {
        controller?.cancel(retractZ: true)   // PostCancel.nc: M5 + G53 G0 Z0
        spindleRunning = false
        streaming = false
        appendLog("-- cancelled (spindle off + Z retract) --", received: false)
    }

    // MARK: pcb2gcode (Stage B.3)

    func runPCB2Gcode(gerberFront: String?, gerberBack: String?, excellon: String?, outDir: String) {
        guard FileManager.default.isExecutableFile(atPath: pcb2gcodePath) else {
            pcbMessage = "pcb2gcode not found at \(pcb2gcodePath) (brew install pcb2gcode)"
            return
        }
        try? FileManager.default.createDirectory(atPath: outDir, withIntermediateDirectories: true)

        var args = [
            "--output-dir", outDir,
            "--metric", "--metricoutput",   // boolean flags (no path argument!)
            "--nog81", "--nog64",
            "--mill-diameter", String(format: "%.4f", currentMillDiameter),
            "--offset", "0.15",
            "--zwork", "-0.05",
            "--zsafe", "2.0",
            "--isolation-width", "0.25",
            "--mill-feed", String(Int(currentXYFeed)),
            "--mill-speed", String(Int(currentSpindleSpeed))
        ]
        if let f = gerberFront, !f.isEmpty { args += ["--front", f] }
        if let b = gerberBack, !b.isEmpty { args += ["--back", b] }
        if let d = excellon, !d.isEmpty {
            args += ["--drill", d, "--drill-feed", "120", "--drill-speed", "8000",
                     "--drill-downto", "0.5", "--drill-depth", "-1.7"]
        }

        pcbRunning = true
        pcbMessage = "Generating toolpaths…"
        let pcbPath = pcb2gcodePath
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
                proc.waitUntilExit()
                let out = String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
                let ok = proc.terminationStatus == 0
                await MainActor.run { [weak self] in
                    guard let self else { return }
                    self.pcbRunning = false
                    self.pcbMessage = ok ? "Generated G-code in \(outDir)" : "pcb2gcode error:\n" + String(out.suffix(500))
                    if ok {
                        // load the newest generated .ngc in the output dir
                        let fm = FileManager.default
                        if let files = try? fm.contentsOfDirectory(atPath: outDir) {
                            let ngc = files.filter { $0.hasSuffix(".ngc") }
                                .compactMap { name -> (Date, String)? in
                                    let p = outDir + "/" + name
                                    guard let attr = try? fm.attributesOfItem(atPath: p),
                                          let d = attr[.modificationDate] as? Date else { return nil }
                                    return (d, p)
                                }
                                .max { $0.0 < $1.0 }
                            if let newest = ngc?.1,
                               let text = try? String(contentsOfFile: newest, encoding: .utf8) {
                                self.loadGCode(text: text, name: (newest as NSString).lastPathComponent)
                            }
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

    private var currentMillVersion: String {
        selectedMachine?.type == .avrFTDI ? "V1" : (selectedMachine?.type == .armAtmel ? "Pro" : "V2")
    }

    /// Tip diameter (mm) from the selected tool's profile — last point holds the tip.
    var currentMillDiameter: Double {
        if let tip = library?.tools[safe: selectedToolIndex]?.profile?.last?.first, tip > 0 {
            return tip
        }
        return 3.175
    }

    var currentXYFeed: Double {
        library?.tools[safe: selectedToolIndex]?.params(forMill: currentMillVersion)?.xy_feed_rate ?? 350
    }

    var currentSpindleSpeed: Double {
        library?.tools[safe: selectedToolIndex]?.params(forMill: currentMillVersion)?.spindle_speed ?? 16500
    }
}

extension Array {
    subscript(safe i: Int) -> Element? { indices.contains(i) ? self[i] : nil }
}

extension MachineFlags {
    var isMovingFlag: Bool { !idle }
}
