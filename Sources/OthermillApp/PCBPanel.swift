import SwiftUI
import UniformTypeIdentifiers
import OthermillCore

/// Optional local pcb2gcode integration (Stage B.3).
struct PCBPanel: View {
    @ObservedObject var model: AppModel
    @State private var frontPath = ""
    @State private var backPath = ""
    @State private var drillPath = ""
    @State private var outDir = NSHomeDirectory() + "/othermill-pcb"

    var body: some View {
        GroupBox("pcb2gcode (Gerber/Excellon → G-code)") {
            VStack(alignment: .leading, spacing: 6) {
                fileRow("Front", $frontPath, ext: ["gbr", "gtl"])
                fileRow("Back", $backPath, ext: ["gbr", "gbl"])
                fileRow("Drill", $drillPath, ext: ["drl", "xln", "exc"])
                HStack {
                    Text("pcb2gcode").font(.caption).frame(width: 70, alignment: .leading)
                    TextField("path", text: $model.pcb2gcodePath)
                        .textFieldStyle(.roundedBorder).font(.caption)
                    Text("out").font(.caption)
                    TextField("dir", text: $outDir).textFieldStyle(.roundedBorder).font(.caption)
                }
                HStack {
                    Button("Generate") { model.runPCB2Gcode(gerberFront: frontPath, gerberBack: backPath, excellon: drillPath, outDir: outDir) }
                        .disabled(model.pcbRunning || (frontPath.isEmpty && backPath.isEmpty && drillPath.isEmpty))
                    if model.pcbRunning { ProgressView().controlSize(.small) }
                    if let msg = model.pcbMessage {
                        Text(msg).font(.caption).foregroundStyle(.secondary).lineLimit(3)
                    }
                    Spacer()
                }
            }
            .padding(4)
        }
    }

    private func fileRow(_ label: String, _ binding: Binding<String>, ext: [String]) -> some View {
        HStack {
            Text(label).font(.caption).frame(width: 70, alignment: .leading)
            TextField("choose file…", text: binding)
                .textFieldStyle(.roundedBorder).font(.caption)
            Button("…") {
                let panel = NSOpenPanel()
                panel.allowedContentTypes = ext.compactMap { UTType(filenameExtension: $0) }
                if panel.runModal() == .OK, let u = panel.url { binding.wrappedValue = u.path }
            }
        }
    }
}
