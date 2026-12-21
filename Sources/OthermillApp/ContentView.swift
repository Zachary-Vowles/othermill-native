import SwiftUI
import UniformTypeIdentifiers
import OthermillCore

struct ContentView: View {
    @ObservedObject var model: AppModel
    @State private var selectedTab: InspectorTab = .control
    @State private var logFilter = ""
    @State private var isDropTargeted = false

    enum InspectorTab: String, CaseIterable {
        case control = "Control"
        case job = "Job & PCB"
        case console = "Console"
    }

    var body: some View {
        VStack(spacing: 0) {
            topStatusBar
            if let reason = model.motionLockReason {
                lockoutBanner(reason)
            }
            Divider()
            HStack(spacing: 0) {
                viewportCanvas
                Divider()
                rightInspector
                    .frame(width: 370)
                    .background(Color(nsColor: .windowBackgroundColor))
            }
        }
        .sheet(isPresented: $model.openGCodePanel) {
            GCodeOpenView(model: model)
        }
        .frame(minWidth: 1180, minHeight: 720)
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification)) { _ in
            // window lost focus while HOLDING a continuous jog → halt (P0-2).
            // Gated on an active jog: never flush a running cut on Cmd+Tab.
            model.stopJog()
        }
        .onAppear {
            (NSApp.delegate as? AppDelegate)?.model = model
        }
    }

    // MARK: - Top Status Toolbar

    private var topStatusBar: some View {
        HStack(spacing: 12) {
            HStack(spacing: 6) {
                Image(systemName: "cpu").foregroundStyle(.secondary)
                Picker("Machine", selection: $model.selectedMachine) {
                    if model.machines.isEmpty {
                        Text("No Othermill detected").tag(DiscoveredMachine?.none)
                    }
                    ForEach(model.machines, id: \.deviceKey) { m in
                        Text("\(m.productName.isEmpty ? "Othermill Pro" : m.productName) (\(m.controlPort.replacingOccurrences(of: "/dev/", with: "")))")
                            .tag(DiscoveredMachine?.some(m))
                    }
                }
                .labelsHidden()
                .frame(width: 240)

                Button(action: model.refreshMachines) { Image(systemName: "arrow.clockwise") }
                    .help("Scan USB ports")

                if model.connected {
                    Button("Disconnect", action: model.disconnect).buttonStyle(.bordered)
                } else {
                    Button("Connect", action: model.connect)
                        .buttonStyle(.borderedProminent)
                        .disabled(model.selectedMachine == nil)
                }
            }

            Divider().frame(height: 20)

            HStack(spacing: 8) {
                statusPill(
                    title: model.flags.interlock ? "Cover Open"
                        : (model.connected && !model.coverTelemetryAvailable ? "Cover: N/A" : "Cover Closed"),
                    systemImage: model.flags.interlock ? "lock.open.fill" : "lock.fill",
                    ok: model.connected && !model.flags.interlock && model.coverTelemetryAvailable,
                    warn: model.flags.interlock
                )
                statusPill(
                    title: model.flags.homed ? "Homed" : "Unhomed",
                    systemImage: "scope",
                    ok: model.connected && model.flags.homed,
                    warn: model.connected && !model.flags.homed
                )
                statusPill(
                    title: model.connected ? model.status.stat.description : "Offline",
                    systemImage: "waveform.path.ecg",
                    ok: model.connected && !model.flags.estop && !model.flags.alarmed,
                    warn: model.flags.estop || model.flags.alarmed
                )
                // Round 8 P0-4: V1 (AVR) machines carry no cover/E-stop
                // telemetry — motion stays locked until the operator
                // explicitly accepts running without that safety net.
                if model.connected && !model.coverTelemetryAvailable && !model.v1SafetyAcknowledged {
                    Button("No cover/E-stop telemetry — acknowledge to enable motion") {
                        model.v1SafetyAcknowledged = true
                    }
                    .buttonStyle(.bordered)
                    .tint(.orange)
                    .controlSize(.small)
                }
                if model.firmwareVersion > 0 {
                    Text(String(format: "fw %.2f", model.firmwareVersion))
                        .font(.caption2.monospacedDigit()).foregroundStyle(.secondary)
                }
            }

            Spacer()

            Button(action: model.emergencyStop) {
                Label("EMERGENCY STOP", systemImage: "octagon.fill")
                    .font(.system(size: 12, weight: .bold))
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
            }
            .buttonStyle(.borderedProminent)
            .tint(.red)
            .disabled(!model.connected)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(Color(nsColor: .controlBackgroundColor))
    }

    private func statusPill(title: String, systemImage: String, ok: Bool, warn: Bool) -> some View {
        HStack(spacing: 5) {
            Image(systemName: systemImage).font(.caption2)
            Text(title).font(.caption.weight(.medium))
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 4)
        .background(
            Capsule().fill(
                warn ? Color.orange.opacity(0.2) :
                ok ? Color.green.opacity(0.16) : Color.secondary.opacity(0.12)
            )
        )
        .foregroundStyle(warn ? .orange : (ok ? .green : .secondary))
    }

    private func lockoutBanner(_ text: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
            Text(text).font(.caption.weight(.medium))
            Spacer()
            if model.connected && !model.flags.homed && !model.flags.interlock && !model.flags.estop {
                // Round 10 P1-6: homing moves every axis — it must respect
                // the V1/Type-3 telemetry acknowledgment and the same safety
                // state as the rest of the motion UI.
                Button("Home Axes Now", action: model.home)
                    .buttonStyle(.bordered).controlSize(.small)
                    .disabled(!model.flags.idle || model.flags.alarmed || model.flags.initializing ||
                              !(model.coverTelemetryAvailable || model.v1SafetyAcknowledged))
            }
            if model.flags.alarmed && !model.flags.interlock && !model.flags.estop {
                // Round 10 P2-4: soft-alarm clear path ({"clear":null}).
                Button("Clear Alarm", action: model.clearAlarm)
                    .buttonStyle(.bordered).controlSize(.small)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 6)
        .background(Color.orange.opacity(0.14))
    }

    // MARK: - Hero 3D Viewport + Floating DRO HUD

    private var viewportCanvas: some View {
        ZStack {
            ToolpathPreviewView(
                segments: model.parsed?.segments ?? [],
                programID: model.parsed?.id,
                bounds: model.parsed?.bounds,
                limits: model.limits,
                workOrigin: model.workOrigin,
                toolPosition: model.status.mpos,
                cameraPreset: model.cameraPreset,
                cameraTrigger: model.cameraTrigger
            )
            .onDrop(of: [.fileURL], isTargeted: $isDropTargeted) { providers in
                handleDrop(providers)
            }

            VStack {
                HStack(alignment: .top) {
                    droHUD
                    Spacer()
                    cameraControlsHUD
                }
                Spacer()
                if let name = model.gcodeName, let p = model.parsed {
                    jobFooterHUD(name: name, parsed: p)
                }
            }
            .padding(14)

            if isDropTargeted {
                RoundedRectangle(cornerRadius: 12)
                    .strokeBorder(Color.accentColor, style: StrokeStyle(lineWidth: 3, dash: [8]))
                    .background(Color.accentColor.opacity(0.12))
                    .padding(10)
                    .overlay(
                        Label("Drop G-code (.nc, .gcode, .tap) to load", systemImage: "arrow.down.doc.fill")
                            .font(.headline)
                            .padding(16)
                            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10))
                    )
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var droHUD: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("WORK POSITION (G\(53 + model.activeCoordSystem))")
                    .font(.caption2.weight(.bold)).foregroundStyle(.secondary)
                Spacer()
                Button("Zero XY") { model.zeroXY() }
                    .buttonStyle(.bordered).controlSize(.mini)
                    .disabled(!model.connected || !model.flags.idle)
            }

            droAxisRow(axis: "X", wpos: model.status.pos.x, mpos: model.status.mpos.x) { model.zeroAxis("x") }
            droAxisRow(axis: "Y", wpos: model.status.pos.y, mpos: model.status.mpos.y) { model.zeroAxis("y") }
            droAxisRow(axis: "Z", wpos: model.status.pos.z, mpos: model.status.mpos.z) { model.zeroAxis("z") }

            Divider()
            HStack {
                Text(String(format: "Feed: %.0f mm/min", model.status.feed))
                Spacer()
                Text(String(format: "Spindle: %.0f RPM", model.status.spindleSpeed))
            }
            .font(.caption2.monospacedDigit()).foregroundStyle(.secondary)
        }
        .padding(12)
        .frame(width: 265)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(Color.white.opacity(0.12), lineWidth: 1))
    }

    private func droAxisRow(axis: String, wpos: Double, mpos: Double, onZero: @escaping () -> Void) -> some View {
        HStack(spacing: 8) {
            Text(axis)
                .font(.system(size: 14, weight: .bold, design: .monospaced))
                .foregroundStyle(.secondary).frame(width: 16)
            VStack(alignment: .trailing, spacing: 1) {
                Text(String(format: "%8.3f", wpos))
                    .font(.system(size: 17, weight: .semibold, design: .monospaced))
                Text(String(format: "M %7.3f", mpos))
                    .font(.system(size: 10, design: .monospaced)).foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .trailing)

            Button("Zero", action: onZero)
                .buttonStyle(.bordered).controlSize(.mini)
                .disabled(!model.connected || !model.flags.idle)
        }
    }

    private var cameraControlsHUD: some View {
        HStack(spacing: 6) {
            Button("Top") { model.setCamera(.top) }
            Button("Iso") { model.setCamera(.isometric) }
            Button("Fit") { model.setCamera(.fit) }
        }
        .buttonStyle(.bordered).controlSize(.small)
        .padding(6)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 8))
    }

    private func jobFooterHUD(name: String, parsed: ParsedProgram) -> some View {
        HStack(spacing: 12) {
            Image(systemName: "doc.text.fill").foregroundStyle(Color.accentColor)
            Text(name).font(.caption.weight(.semibold))
            Text(String(format: "Bounds: X %.1f…%.1f  Y %.1f…%.1f mm",
                        parsed.bounds.min.x, parsed.bounds.max.x,
                        parsed.bounds.min.y, parsed.bounds.max.y))
                .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
            Spacer()
            Text("\(parsed.segments.count) moves").font(.caption).foregroundStyle(.secondary)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 8))
    }

    // MARK: - Tabbed Right Inspector

    private var rightInspector: some View {
        VStack(spacing: 0) {
            Picker("Inspector", selection: $selectedTab) {
                ForEach(InspectorTab.allCases, id: \.self) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.segmented).labelsHidden()
            .padding(12)

            Divider()

            switch selectedTab {
            case .control:
                ScrollView {
                    VStack(spacing: 14) { jogCard; probeCard; spindleCard }
                        .padding(14)
                }
            case .job:
                ScrollView {
                    VStack(spacing: 14) { jobRunCard; PCBPanel(model: model) }
                        .padding(14)
                }
            case .console:
                consoleTab
            }
        }
    }

    // MARK: Tab 1: Control

    private var jogCard: some View {
        GroupBox {
            VStack(spacing: 12) {
                HStack {
                    Label("Axis Jogging", systemImage: "dpad.fill")
                        .font(.subheadline.weight(.semibold))
                    Spacer()
                    Button("Home Axes", action: model.home)
                        .buttonStyle(.bordered).controlSize(.small)
                        .disabled(!model.connected || !model.flags.idle || model.flags.alarmed ||
                                  model.flags.initializing || model.flags.interlock || model.flags.estop ||
                                  !(model.coverTelemetryAvailable || model.v1SafetyAcknowledged))
                }

                Picker("Step", selection: $model.jogStep) {
                    ForEach([0.1, 0.5, 1.0, 5.0, 10.0], id: \.self) { step in
                        Text(step < 1 ? String(format: "%.1f", step) : "\(Int(step)) mm").tag(step)
                    }
                }
                .pickerStyle(.segmented)
                .disabled(model.continuousJogMode)

                Toggle("Hold-to-Jog Continuously", isOn: $model.continuousJogMode)
                    .font(.caption).toggleStyle(.switch)

                HStack(spacing: 20) {
                    // XY Pad
                    VStack(spacing: 6) {
                        MomentaryJogButton(label: "Y+", icon: "chevron.up", continuous: model.continuousJogMode, enabled: model.jogGestureEnabled, jogActive: model.continuousJogActive) {
                            model.continuousJogMode ? (model.beginContinuousJog(), model.jogTowardLimit(axis: "y", positive: true)).1 : model.jog(axis: "y", direction: 1)
                        } onRelease: { model.stopJog() }

                        HStack(spacing: 6) {
                            MomentaryJogButton(label: "X−", icon: "chevron.left", continuous: model.continuousJogMode, enabled: model.jogGestureEnabled, jogActive: model.continuousJogActive) {
                                model.continuousJogMode ? (model.beginContinuousJog(), model.jogTowardLimit(axis: "x", positive: false)).1 : model.jog(axis: "x", direction: -1)
                            } onRelease: { model.stopJog() }

                            Circle()
                                .fill(Color.secondary.opacity(0.15))
                                .frame(width: 44, height: 44)
                                .overlay(Text("XY").font(.caption2.bold()).foregroundStyle(.secondary))

                            MomentaryJogButton(label: "X+", icon: "chevron.right", continuous: model.continuousJogMode, enabled: model.jogGestureEnabled, jogActive: model.continuousJogActive) {
                                model.continuousJogMode ? (model.beginContinuousJog(), model.jogTowardLimit(axis: "x", positive: true)).1 : model.jog(axis: "x", direction: 1)
                            } onRelease: { model.stopJog() }
                        }

                        MomentaryJogButton(label: "Y−", icon: "chevron.down", continuous: model.continuousJogMode, enabled: model.jogGestureEnabled, jogActive: model.continuousJogActive) {
                            model.continuousJogMode ? (model.beginContinuousJog(), model.jogTowardLimit(axis: "y", positive: false)).1 : model.jog(axis: "y", direction: -1)
                        } onRelease: { model.stopJog() }
                    }

                    Divider().frame(height: 130)

                    // Z Column
                    VStack(spacing: 10) {
                        Text("Z Height").font(.caption2.bold()).foregroundStyle(.secondary)
                        MomentaryJogButton(label: "Z+", icon: "arrow.up", continuous: model.continuousJogMode, enabled: model.jogGestureEnabled, jogActive: model.continuousJogActive) {
                            model.continuousJogMode ? (model.beginContinuousJog(), model.jogTowardLimit(axis: "z", positive: true)).1 : model.jog(axis: "z", direction: 1)
                        } onRelease: { model.stopJog() }

                        MomentaryJogButton(label: "Z−", icon: "arrow.down", continuous: model.continuousJogMode, enabled: model.jogGestureEnabled, jogActive: model.continuousJogActive) {
                            model.continuousJogMode ? (model.beginContinuousJog(), model.jogTowardLimit(axis: "z", positive: false)).1 : model.jog(axis: "z", direction: -1)
                        } onRelease: { model.stopJog() }
                    }
                }
                .padding(.vertical, 4)
            }
            .padding(6)
        }
    }

    private var probeCard: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Label("Z-Height Touch Probe", systemImage: "arrow.down.to.line")
                        .font(.subheadline.weight(.semibold))
                    Spacer()
                    if let z = model.lastProbeZ {
                        Text(String(format: "Last: %.3f mm", z))
                            .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                    }
                }

                Text("Position a conductive tool over the bare bed or copper board before probing.")
                    .font(.caption).foregroundStyle(.secondary)

                DisclosureGroup("Probe Parameters") {
                    VStack(spacing: 6) {
                        HStack {
                            Text("Start Z").font(.caption).frame(width: 65, alignment: .leading)
                            Slider(value: $model.probeStartZ, in: -15 ... 0, step: 0.5)
                            Text(String(format: "%.1f", model.probeStartZ)).font(.caption.monospacedDigit()).frame(width: 38)
                        }
                        HStack {
                            Text("Max Travel").font(.caption).frame(width: 65, alignment: .leading)
                            Slider(value: $model.probeDistance, in: -120 ... -10, step: 5)
                            Text(String(format: "%.0f", model.probeDistance)).font(.caption.monospacedDigit()).frame(width: 38)
                        }
                        HStack {
                            Text("Speed").font(.caption).frame(width: 65, alignment: .leading)
                            Slider(value: $model.probeSpeed, in: 20 ... 150, step: 10)
                            Text(String(format: "%.0f", model.probeSpeed)).font(.caption.monospacedDigit()).frame(width: 38)
                        }
                    }
                    .padding(.top, 4)
                }
                .font(.caption)

                HStack {
                    Button(action: model.probeZ) {
                        Label(model.probing ? "Probing…" : "Probe Z", systemImage: "arrow.down.to.line.compact")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(!model.motionAllowed || model.probing)

                    Button("Set Z = 0", action: model.setWorkOriginZFromProbe)
                        .buttonStyle(.bordered)
                        .disabled(model.lastProbeZ == nil || !model.connected ||
                                  !model.flags.idle || model.streaming || model.probing)
                }
            }
            .padding(6)
        }
    }

    private var spindleCard: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Label("Spindle", systemImage: "hurricane")
                        .font(.subheadline.weight(.semibold))
                    Spacer()
                    Text("\(Int(model.spindleRPM)) RPM")
                        .font(.subheadline.monospacedDigit().bold())
                }

                Slider(value: $model.spindleRPM, in: model.spindleRange, step: 500)
                    .disabled(!model.connected || model.spindleRunning)

                HStack(spacing: 6) {
                    ForEach([8000, 12000, 16500, 24000], id: \.self) { rpm in
                        if Double(rpm) <= model.spindleRange.upperBound {
                            Button("\(rpm / 1000)k") { model.spindleRPM = Double(rpm) }
                                .buttonStyle(.bordered).controlSize(.mini)
                                .disabled(model.spindleRunning)
                        }
                    }
                    Spacer()
                    Button(action: model.spindleToggle) {
                        Label(model.spindleRunning ? "Stop Spindle" : "Start Spindle",
                              systemImage: model.spindleRunning ? "stop.fill" : "play.fill")
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(model.spindleRunning ? .red : .blue)
                    .disabled(!model.spindleRunning && !model.motionAllowed)
                }
            }
            .padding(6)
        }
    }

    // MARK: Tab 2: Job & PCB

    private var jobRunCard: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Label("Milling Job", systemImage: "play.rectangle.fill")
                        .font(.subheadline.weight(.semibold))
                    Spacer()
                    Button("Open G-code…") { model.openGCodePanel = true }
                        .buttonStyle(.bordered).controlSize(.small)
                }

                if let tools = model.library?.tools {
                    Picker("Tool", selection: $model.selectedToolIndex) {
                        // Round 8 P1-4: touch probes (0 flutes) are measuring
                        // tools — offering them as cutters spins a probe at
                        // 12k RPM into FR-1. Only millable tools are listed;
                        // tags keep the library indices so params stay valid.
                        ForEach(Array(tools.enumerated().filter { $1.isMillable }), id: \.offset) { i, t in
                            Text(t.name).tag(i)
                        }
                    }
                    .font(.caption)
                }

                if let laminates = model.library?.laminates {
                    Picker("Material", selection: $model.selectedLaminateIndex) {
                        ForEach(Array(laminates.enumerated()), id: \.offset) { i, l in
                            Text(l.name).tag(i)
                        }
                    }
                    .font(.caption)
                }

                if model.streaming && model.streamProgress.total > 0 {
                    VStack(alignment: .leading, spacing: 4) {
                        ProgressView(value: Double(model.streamProgress.sent), total: Double(model.streamProgress.total))
                        Text("Streaming line \(model.streamProgress.sent) of \(model.streamProgress.total)")
                            .font(.caption2.monospacedDigit()).foregroundStyle(.secondary)
                    }
                } else if model.parsing {
                    HStack { ProgressView().controlSize(.small); Text("Parsing…").font(.caption) }
                }

                if !model.programSafetyIssues.isEmpty {
                    ForEach(model.programSafetyIssues, id: \.self) { issue in
                        Label(issue, systemImage: "exclamationmark.shield.fill")
                            .font(.caption)
                            .foregroundStyle(.red)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                HStack(spacing: 8) {
                    Button(action: model.startStream) {
                        Label("Start Cut", systemImage: "play.fill").frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(!model.motionAllowed || model.streaming || model.parsed == nil ||
                              !model.programSafetyIssues.isEmpty)

                    Button(action: model.cancelStream) {
                        // Round 9 P2-4: the operator abort path existed in the
                        // model but was never wired to the UI — add it.
                        Label("Cancel & Retract", systemImage: "stop.circle")
                    }
                    .buttonStyle(.bordered)
                    .tint(.orange)
                    .disabled(!model.streaming && !model.spindleRunning)

                    Button(action: model.pauseStream) {
                        Label("Pause", systemImage: "pause.fill")
                    }
                    .buttonStyle(.bordered)
                    .disabled(!model.streaming)

                    Button(action: model.resumeStream) {
                        Label("Resume", systemImage: "play.circle")
                    }
                    .buttonStyle(.bordered)
                    // Round 10 P2-4: a cancel() can leave the machine in
                    // Hold (planner not confirmed empty) — the operator
                    // needs a Resume path out of it.
                    .disabled(!model.streaming &&
                              !(model.connected && model.status.stat == .hold &&
                                !model.flags.interlock && !model.flags.estop && !model.flags.alarmed))
                }
            }
            .padding(6)
        }
    }

    // MARK: Tab 3: Serial Console

    private var consoleTab: some View {
        VStack(spacing: 8) {
            HStack {
                TextField("Filter serial output…", text: $logFilter)
                    .textFieldStyle(.roundedBorder)
                Button("Clear", action: model.clearLog)
                    .buttonStyle(.bordered).controlSize(.small)
            }
            .padding(.horizontal, 12)
            .padding(.top, 10)

            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 2) {
                        ForEach(filteredLog) { line in
                            Text(line.text)
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundStyle(line.isError ? .red : (line.received ? .green : .primary))
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .id(line.id)
                        }
                    }
                    .padding(8)
                }
                .onChange(of: model.logLines.count) { _ in
                    if let last = model.logLines.last {
                        proxy.scrollTo(last.id, anchor: .bottom)
                    }
                }
            }
            .background(Color(nsColor: .textBackgroundColor))
            .cornerRadius(8)
            .padding([.horizontal, .bottom], 12)
        }
    }

    private var filteredLog: [AppModel.LogLine] {
        logFilter.isEmpty ? model.logLines : model.logLines.filter { $0.text.localizedCaseInsensitiveContains(logFilter) }
    }

    private func handleDrop(_ providers: [NSItemProvider]) -> Bool {
        guard let provider = providers.first else { return false }
        provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
            guard let data = item as? Data,
                  let url = URL(dataRepresentation: data, relativeTo: nil) else { return }
            // size + regular-file checks BEFORE reading any bytes (review P2-1)
            guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
                  values.isRegularFile == true,
                  let size = values.fileSize, size < 50_000_000 else { return }
            guard let text = try? String(contentsOf: url, encoding: .utf8) else { return }
            Task { @MainActor in
                model.loadGCode(text: text, name: url.lastPathComponent)
            }
        }
        return true
    }
}

// MARK: - Momentary Press-and-Hold Jog Button

struct MomentaryJogButton: View {
    let label: String
    let icon: String
    let continuous: Bool
    let enabled: Bool
    /// Round 9 P2-4: the model's continuousJogActive — observed so a
    /// focus-loss stopJog() (which the button cannot see) also clears
    /// isPressing; otherwise the button stays latched until a second click.
    var jogActive: Bool = false
    let onPress: () -> Void
    let onRelease: () -> Void

    @State private var isPressing = false

    var body: some View {
        VStack(spacing: 2) {
            Image(systemName: icon).font(.system(size: 13, weight: .bold))
            Text(label).font(.system(size: 10, weight: .medium))
        }
        .frame(width: 48, height: 48)
        .background(
            RoundedRectangle(cornerRadius: 8)
                .fill(isPressing ? Color.accentColor.opacity(0.3) : Color(nsColor: .controlColor))
        )
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.primary.opacity(0.15), lineWidth: 1))
        .opacity(enabled ? 1.0 : 0.45)
        .contentShape(RoundedRectangle(cornerRadius: 8))
        .simultaneousGesture(
            DragGesture(minimumDistance: 0)
                .onChanged { _ in
                    guard enabled, !isPressing else { return }
                    isPressing = true
                    onPress()
                }
                .onEnded { _ in
                    guard isPressing else { return }
                    isPressing = false
                    if continuous { onRelease() }
                }
        )
        // Gesture-cancel safety nets: SwiftUI has no onCancelled, so any view
        // teardown or mid-hold state change must halt the axis (review P0-8)
        .onChange(of: enabled) { nowEnabled in
            if isPressing && !nowEnabled {
                isPressing = false
                if continuous { onRelease() }
            }
        }
        .onChange(of: jogActive) { nowActive in
            // Round 9 P2-4: the model stopped the jog out-of-band (focus
            // loss, disconnect) — un-latch the button to match.
            if isPressing && !nowActive {
                isPressing = false
            }
        }
        .onChange(of: continuous) { _ in
            if isPressing && !continuous {
                isPressing = false
                onRelease()
            }
        }
        .onDisappear {
            if isPressing {
                isPressing = false
                if continuous { onRelease() }
            }
        }
    }
}

// MARK: - G-code open sheet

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
                        let values = try? u.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
                        let size = values?.fileSize ?? 0
                        guard values?.isRegularFile == true, size < 50_000_000 else {
                            text = ""; url = nil
                            return
                        }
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
