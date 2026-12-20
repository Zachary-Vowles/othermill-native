import SwiftUI
import OthermillCore

struct ContentView: View {
    @ObservedObject var model: AppModel
    @State private var logFilter = ""

    var body: some View {
        HSplitView {
            VStack(spacing: 10) {
                connectionPanel
                droPanel
                safetyPanel
                jogPanel
                spindlePanel
                probePanel
                Spacer()
            }
            .padding(10)
            .frame(minWidth: 360, maxWidth: 420)

            VStack(spacing: 10) {
                toolpathPanel
                streamPanel
                PCBPanel(model: model)
                logPanel
            }
            .padding(10)
            .frame(minWidth: 700)
        }
        .sheet(isPresented: $model.openGCodePanel) {
            GCodeOpenView(model: model)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(nsColor: .windowBackgroundColor))
    }

    // MARK: Connection

    private var connectionPanel: some View {
        GroupBox("Machine") {
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Picker("Device", selection: $model.selectedMachine) {
                        if model.machines.isEmpty {
                            Text("none found").tag(DiscoveredMachine?.none)
                        }
                        ForEach(model.machines, id: \.deviceKey) { m in
                            Text("\(m.productName.isEmpty ? "Othermill" : m.productName) — \(m.controlPort)")
                                .tag(DiscoveredMachine?.some(m))
                        }
                    }
                    Button { model.refreshMachines() } label: { Image(systemName: "arrow.clockwise") }
                }
                HStack {
                    if model.connected {
                        Button("Disconnect", action: model.disconnect).foregroundStyle(.red)
                    } else {
                        Button("Connect") { model.connect() }
                            .disabled(model.selectedMachine == nil)
                    }
                    Button("Read settings") { model.readMachineSettings() }
                        .disabled(!model.connected)
                    if model.firmwareVersion > 0 {
                        Text(String(format: "fw %.2f", model.firmwareVersion)).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Circle().fill(model.connected ? .green : .gray).frame(width: 10, height: 10)
                }
            }
            .padding(4)
        }
    }

    // MARK: DRO

    private var droPanel: some View {
        GroupBox("Position (machine coords)") {
            VStack(spacing: 4) {
                droRow("X", model.status.mpos.x)
                droRow("Y", model.status.mpos.y)
                droRow("Z", model.status.mpos.z)
                HStack {
                    Text(String(format: "stat: %d (%@)", model.status.stat.rawValue,
                                model.status.stat.description)).font(.caption)
                    Spacer()
                    Text(String(format: "feed %.0f", model.status.feed)).font(.caption)
                }
                .foregroundStyle(.secondary)
            }
            .padding(4)
            .font(.system(.body, design: .monospaced))
        }
    }

    private func droRow(_ axis: String, _ v: Double) -> some View {
        HStack {
            Text(axis).bold().frame(width: 20)
            Text(String(format: "%8.3f", v))
                .frame(maxWidth: .infinity, alignment: .trailing)
        }
    }

    // MARK: Safety

    private var safetyPanel: some View {
        GroupBox("Safety") {
            HStack(spacing: 14) {
                indicator("Cover", !model.flags.interlock,
                          okText: "closed", badText: "OPEN")
                indicator("E-Stop", !model.flags.estop,
                          okText: "ok", badText: "ACTIVE")
                indicator("ESC", !model.flags.escRebooting,
                          okText: "nominal", badText: "rebooting")
                indicator("Homed", model.flags.homed,
                          okText: "yes", badText: "no")
                Spacer()
                Button(role: .destructive) {
                    model.cancelStream()
                } label: {
                    Label("STOP / Cancel", systemImage: "octagon.fill")
                }
                .disabled(!model.connected)
            }
            .padding(4)
        }
    }

    private func indicator(_ name: String, _ ok: Bool, okText: String, badText: String) -> some View {
        VStack(spacing: 2) {
            Circle().fill(ok ? .green : .orange).frame(width: 12, height: 12)
            Text(name).font(.caption2)
            Text(ok ? okText : badText).font(.caption2).foregroundStyle(.secondary)
        }
    }

    // MARK: Jog (§6.5 — {"jog<axis>":<machine-coord target>})

    private var jogPanel: some View {
        GroupBox("Jog") {
            VStack(spacing: 8) {
                Picker("Step", selection: $model.jogStep) {
                    ForEach([0.1, 0.5, 1.0, 5.0, 10.0], id: \.self) { Text(String(format: "%.1f mm", $0)).tag($0) }
                }
                .pickerStyle(.segmented)
                HStack(spacing: 16) {
                    ForEach(["x", "y", "z"], id: \.self) { axis in
                        VStack(spacing: 4) {
                            Text(axis.uppercased()).font(.caption).bold()
                            if axis == "z" {
                                jogButton("▲", axis: axis, dir: +1)
                                jogButton("▼", axis: axis, dir: -1)
                            } else {
                                HStack(spacing: 4) {
                                    jogButton("−", axis: axis, dir: -1)
                                    jogButton("+", axis: axis, dir: +1)
                                }
                            }
                        }
                    }
                    VStack(spacing: 4) {
                        Text("CONT").font(.caption).bold().foregroundStyle(.secondary)
                        Button("X+") { model.jogTowardLimit(axis: "x", positive: true) }
                            .disabled(!model.motionAllowed)
                        Button("X−") { model.jogTowardLimit(axis: "x", positive: false) }
                            .disabled(!model.motionAllowed)
                    }
                    VStack(spacing: 4) {
                        Button("Hold") { model.stopJog() }
                            .disabled(!model.connected)
                        Button("Home") { model.home() }
                            .disabled(!model.connected || model.flags.isMovingFlag)
                    }
                }
            }
            .padding(4)
        }
    }

    private func jogButton(_ label: String, axis: String, dir: Double) -> some View {
        Button(label) { model.jog(axis: axis, direction: dir) }
            .disabled(!model.motionAllowed)
            .frame(width: 44)
    }

    // MARK: Spindle (§6.1 — M3 S<rpm> / M5)

    private var spindlePanel: some View {
        GroupBox("Spindle") {
            HStack {
                Slider(value: $model.spindleRPM, in: 5000...18000, step: 500)
                    .disabled(!model.connected)
                Text("\(Int(model.spindleRPM)) rpm").monospacedDigit().frame(width: 90)
                Button(model.spindleRunning ? "Stop (M5)" : "Start (M3)") { model.spindleToggle() }
                    .disabled(!model.connected || !model.flags.homed)
                    .buttonStyle(.borderedProminent)
                    .tint(model.spindleRunning ? .red : .blue)
            }
            .padding(4)
        }
    }

    // MARK: Probe (§6.4 — G38.2)

    private var probePanel: some View {
        GroupBox("Z-Probe (G38.2)") {
            VStack(spacing: 6) {
                HStack {
                    Text("Start Z").frame(width: 60, alignment: .leading)
                    Slider(value: $model.probeStartZ, in: -15...0, step: 0.5)
                    Text(String(format: "%.1f", model.probeStartZ)).monospacedDigit().frame(width: 44)
                }
                HStack {
                    Text("Distance").frame(width: 60, alignment: .leading)
                    Slider(value: $model.probeDistance, in: -150 ... -20, step: 5)
                    Text(String(format: "%.0f", model.probeDistance)).monospacedDigit().frame(width: 44)
                }
                HStack {
                    Text("Speed").frame(width: 60, alignment: .leading)
                    Slider(value: $model.probeSpeed, in: 20...200, step: 10)
                    Text(String(format: "%.0f", model.probeSpeed)).monospacedDigit().frame(width: 44)
                }
                HStack {
                    Button(model.probing ? "Probing…" : "Probe Z") { model.probeZ() }
                        .disabled(!model.motionAllowed || model.probing)
                    Button("Set Z origin from probe") { model.setWorkOriginZFromProbe() }
                        .disabled(model.lastProbeZ == nil)
                    if let z = model.lastProbeZ {
                        Text(String(format: "touch Z=%.3f", z)).font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                }
            }
            .padding(4)
        }
    }

    // MARK: Toolpath + stream

    private var toolpathPanel: some View {
        GroupBox("Toolpath — \(model.gcodeName ?? "no file")") {
            VStack(spacing: 6) {
                HStack {
                    Button("Open G-code…") { model.openGCodePanel = true }
                    if let p = model.parsed {
                        let boundsText = String(format: "%d moves · bounds X %.1f…%.1f Y %.1f…%.1f",
                                                p.segments.count, p.bounds.min.x, p.bounds.max.x,
                                                p.bounds.min.y, p.bounds.max.y)
                        Text(boundsText).font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Picker("Tool", selection: $model.selectedToolIndex) {
                        ForEach(Array((model.library?.tools ?? []).enumerated()), id: \.offset) { i, t in
                            Text(t.name).tag(i)
                        }
                    }
                    .frame(maxWidth: 260)
                }
                ToolpathPreviewView(segments: model.parsed?.segments ?? [],
                                    limits: model.limits)
                    .frame(height: 300)
                    .background(Color.black.opacity(0.85))
                    .cornerRadius(6)
            }
            .padding(4)
        }
    }

    private var streamPanel: some View {
        GroupBox("Stream") {
            HStack {
                Button("Run") { model.startStream() }
                    .disabled(!model.motionAllowed || model.streaming || model.parsed == nil)
                    .buttonStyle(.borderedProminent)
                Button("Pause (feedhold !)") { model.pauseStream() }
                    .disabled(!model.streaming)
                Button("Resume (~)") { model.resumeStream() }
                    .disabled(!model.streaming)
                Spacer()
                if model.streaming { ProgressView().controlSize(.small) }
                Text(model.parsed.map { "\($0.streamableLines.count) lines queued via line-mode flow control" } ?? "")
                    .font(.caption).foregroundStyle(.secondary)
            }
            .padding(4)
        }
    }

    // MARK: Log

    private var logPanel: some View {
        GroupBox {
            VStack(spacing: 4) {
                HStack {
                    TextField("filter", text: $logFilter).textFieldStyle(.roundedBorder)
                    Text("« received   » sent").font(.caption2).foregroundStyle(.secondary)
                }
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 1) {
                            ForEach(filteredLog) { line in
                                Text(line.text)
                                    .font(.system(size: 11, design: .monospaced))
                                    .foregroundStyle(line.received ? .green : .primary)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .id(line.id)
                            }
                        }
                        .padding(4)
                    }
                    .onChange(of: model.logLines.count) { _ in
                        if let last = model.logLines.last { proxy.scrollTo(last.id, anchor: .bottom) }
                    }
                }
                .frame(height: 160)
                .background(Color.black.opacity(0.85))
                .cornerRadius(6)
            }
        }
    }

    private var filteredLog: [AppModel.LogLine] {
        logFilter.isEmpty ? model.logLines : model.logLines.filter { $0.text.localizedCaseInsensitiveContains(logFilter) }
    }
}

// MARK: G-code open sheet

struct GCodeOpenView: View {
    @ObservedObject var model: AppModel
    @Environment(\.dismiss) var dismiss
    @State private var url: URL?
    @State private var text = ""

    var body: some View {
        VStack(spacing: 12) {
            Text("Load G-code (.nc/.tap/.gcode)").font(.headline)
            HStack {
                Button("Choose file…") {
                    let panel = NSOpenPanel()
                    panel.allowedContentTypes = [.plainText, .data]
                    panel.canChooseDirectories = false
                    if panel.runModal() == .OK, let u = panel.url {
                        url = u
                        text = (try? String(contentsOf: u, encoding: .utf8)) ?? ""
                    }
                }
                Text(url?.lastPathComponent ?? "no file").foregroundStyle(.secondary)
            }
            HStack {
                Button("Load") {
                    if let u = url { model.loadGCode(text: text, name: u.lastPathComponent) }
                    dismiss()
                }
                .disabled(text.isEmpty)
                Button("Cancel") { dismiss() }
            }
        }
        .padding(24)
    }
}

extension CombinedState {
    var description: String {
        switch self {
        case .initializing: return "Initializing"
        case .ready: return "Ready"
        case .alarm: return "Alarm"
        case .stop: return "Stop"
        case .end: return "End"
        case .run: return "Run"
        case .hold: return "Hold"
        case .probe: return "Probe"
        case .cycle: return "Cycle"
        case .homing: return "Homing"
        case .jog: return "Jog"
        case .shutdown: return "Shutdown"
        }
    }
}
