import SwiftUI
import OthermillCore

/// Observable bridge between the UI and OthermillCore.
@MainActor
final class AppModel: ObservableObject {
    // Connection
    @Published var machines: [DiscoveredMachine] = []
    @Published var selectedMachine: DiscoveredMachine?
    @Published var connected = false
    @Published var flags = MachineFlags()
    @Published var status = StatusReport()
    @Published var limits = MachineLimits()
    @Published var firmwareVersion: Double = 0
    @Published var logLines: [LogLine] = []

    // Jog / spindle / probe
    @Published var jogStep: Double = 1.0
    @Published var spindleRPM: Double = 10000
    @Published var spindleRunning = false
    @Published var probeStartZ: Double = -5
    @Published var probeDistance: Double = -100
    @Published var probeSpeed: Double = 100
    @Published var probing = false
    @Published var lastProbeZ: Double?

    // Program
    @Published var gcodeText: String = ""
    @Published var gcodeName: String?
    @Published var parsed: ParsedProgram?
    @Published var streaming = false
    @Published var openGCodePanel = false

    // Library
    @Published var library: ToolLibrary?
    @Published var selectedToolIndex = 3
    @Published var selectedLaminateIndex = 0

    // pcb2gcode
    @Published var pcb2gcodePath = "/opt/homebrew/bin/pcb2gcode"
    @Published var pcbMessage: String?
    @Published var pcbRunning = false

    private var controller: MachineController?
    private let templates = try! NCTemplates()

    struct LogLine: Identifiable {
        let id = UUID()
        let text: String
        let received: Bool
    }

    init() {
        library = try? ToolLibrary()
        refreshMachines()
    }

    // MARK: Connection

    func refreshMachines() {
        machines = MachineDiscovery.machines()
        if selectedMachine == nil { selectedMachine = machines.first }
    }

    func connect() {
        guard let m = selectedMachine else { return }
        let c = MachineController(machine: m, templates: templates)
        c.onLog = { [weak self] line, received in
            Task { @MainActor in
                self?.appendLog(line, received: received)
            }
        }
        c.onFlagsChanged = { [weak self] f in
            Task { @MainActor in
                self?.flags = f
                self?.connected = f.connected
            }
        }
        c.onStatus = { [weak self] s in
            Task { @MainActor in
                self?.status = s
                if let l = self?.library, self?.limits.min.x == 0 && self?.limits.max.x == 0 {
                    // limits arrive from config reads; keep defaults otherwise
                    _ = l
                }
            }
        }
        controller = c
        appendLog("-- connecting \(m.controlPort) (type \(m.type.rawValue)/\(m.type.label)) --", received: false)
        connected = c.connect()
    }

    func disconnect() {
        controller?.disconnect()
        connected = false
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

    private func appendLog(_ line: String, received: Bool) {
        logLines.append(LogLine(text: line, received: received))
        if logLines.count > 800 { logLines.removeFirst(logLines.count - 800) }
    }

    // MARK: Safety gates

    var motionAllowed: Bool {
        connected && flags.homed && !flags.interlock && !flags.estop &&
        !flags.escRebooting && !flags.initializing && !flags.isMovingFlag
    }

    // MARK: Jog (§6.5 — absolute machine-coordinate targets)

    func jog(axis: String, direction: Double) {
        guard motionAllowed, let c = controller else { return }
        let m = status.mpos
        let cur: Double
        switch axis { case "x": cur = m.x; case "y": cur = m.y; default: cur = m.z }
        let lim = limits
        let mn: Double; let mx: Double
        switch axis { case "x": mn = lim.min.x; mx = lim.max.x; case "y": mn = lim.min.y; mx = lim.max.y; default: mn = lim.min.z; mx = lim.max.z }
        let target = min(max(cur + direction * jogStep, mn), mx)
        Task.detached { try? await c.jog(axis: axis, toTarget: target) }
    }

    func jogTowardLimit(axis: String, positive: Bool) {
        guard motionAllowed, let c = controller else { return }
        let lim = limits
        let target: Double
        switch axis {
        case "x": target = positive ? lim.max.x : lim.min.x
        case "y": target = positive ? lim.max.y : lim.min.y
        default: target = positive ? lim.max.z : lim.min.z
        }
        Task.detached { try? await c.jog(axis: axis, toTarget: target) }
    }

    func stopJog() {
        controller?.pause()   // feedhold ends a jog cycle (§6.5)
    }

    // MARK: Spindle (§6.1)

    func spindleToggle() {
        guard connected, let c = controller else { return }
        if spindleRunning {
            c.spindleOff()
            spindleRunning = false
        } else {
            c.spindleOn(rpm: Int(spindleRPM))
            spindleRunning = true
        }
    }

    // MARK: Homing (§6.2)

    func home() {
        guard connected, !flags.isMovingFlag, let c = controller else { return }
        c.home()
    }

    // MARK: Probe (§6.4)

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

    /// Set the probed surface as work origin Z=0 (common workflow).
    func setWorkOriginZFromProbe() {
        guard let c = controller, let z = lastProbeZ else { return }
        c.setWorkOrigin(coord: 1, x: nil, y: nil, z: z)
        c.setToolOffset(z)
    }

    // MARK: Program streaming (§5.3)

    func loadGCode(text: String, name: String) {
        gcodeText = text
        gcodeName = name
        parsed = GCodeParser.parse(text)
        appendLog("loaded \(name): \(parsed?.segments.count ?? 0) segments, \(parsed?.streamableLines.count ?? 0) lines", received: false)
    }

    func startStream() {
        guard motionAllowed, let c = controller, !streaming, let p = parsed else { return }
        streaming = true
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
        appendLog("-- cancelled (PostCancel: M5 + retract) --", received: false)
    }

    // MARK: pcb2gcode (Stage B.3)

    func runPCB2Gcode(gerberFront: String?, gerberBack: String?, excellon: String?, outDir: String) {
        guard FileManager.default.fileExists(atPath: pcb2gcodePath) else {
            pcbMessage = "pcb2gcode not found at \(pcb2gcodePath) (brew install pcb2gcode)"
            return
        }
        var args = ["--output-dir", outDir, "--metric", "--metricoutput", outDir + "/ngc",
                    "--zero-start", false.description, "--nog81", "--nog64",
                    "--mill-diameter", String(format: "%.3f", currentMillDiameter),
                    "--voronoi", false.description]
        if let f = gerberFront, !f.isEmpty { args += ["--front", f] }
        if let b = gerberBack, !b.isEmpty { args += ["--back", b] }
        if let d = excellon, !d.isEmpty {
            args += ["--drill", d,
                     "--drill-feed", "120", "--drill-speed", "8000",
                     "--drill-downto", "0.5", "--drill-depth", "-1.7"]
        }
        args += ["--offset", "0.15", "--zwork", "-0.05", "--zsafe", "2",
                 "--isolation-width", "0.25", "--feed", String(Int(currentXYFeed)),
                 "--speed", String(Int(currentSpindleSpeed))]
        pcbRunning = true
        pcbMessage = "running pcb2gcode…"
        let pcbPath = pcb2gcodePath
        let model = self
        Task.detached { [weak self] in
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: pcbPath)
            proc.arguments = args
            let pipe = Pipe()
            proc.standardOutput = pipe
            proc.standardError = pipe
            do {
                try proc.run()
                proc.waitUntilExit()
                let data = pipe.fileHandleForReading.readDataToEndOfFile()
                let out = String(data: data, encoding: .utf8) ?? ""
                let ok = proc.terminationStatus == 0
                Task { @MainActor in
                    self?.pcbRunning = false
                    self?.pcbMessage = ok ? "pcb2gcode OK → \(outDir)" : "pcb2gcode failed:\n" + String(out.suffix(600))
                    if ok, let self {
                        // auto-load the front isolation gcode if present
                        let candidate = outDir + "/" + ((gerberFront as NSString?)?.lastPathComponent.replacingOccurrences(of: ".gbr", with: "") ?? "front") + "_isolated.ngc"
                        if FileManager.default.fileExists(atPath: candidate),
                           let text = try? String(contentsOfFile: candidate, encoding: .utf8) {
                            self.loadGCode(text: text, name: (candidate as NSString).lastPathComponent)
                        }
                    }
                }
            } catch {
                Task { @MainActor in
                    self?.pcbRunning = false
                    self?.pcbMessage = "pcb2gcode launch failed: \(error)"
                }
            }
        }
    }

    private var currentMillVersion: String { selectedMachine?.type == .avrFTDI ? "V1" : (selectedMachine?.type == .armAtmel ? "Pro" : "V2") }
    var currentMillDiameter: Double { 3.175 }  // 1/8" default; tools carry only feeds/speeds in this JSON
    var currentXYFeed: Double {
        library?.tools[safe: selectedToolIndex]?.params(forMill: currentMillVersion)?.xy_feed_rate ?? 350
    }
    var currentSpindleSpeed: Double {
        library?.tools[safe: selectedToolIndex]?.params(forMill: currentMillVersion)?.spindle_speed ?? 12000
    }
}

extension Array {
    subscript(safe i: Int) -> Element? { indices.contains(i) ? self[i] : nil }
}

extension MachineFlags {
    var isMovingFlag: Bool { !idle }
}
