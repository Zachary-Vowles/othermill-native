import SwiftUI
import OthermillCore

@main
struct OthermillApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var appDelegate
    @StateObject private var model = AppModel()

    var body: some Scene {
        WindowGroup("Othermill") {
            ContentView(model: model)
                .frame(minWidth: 1180, minHeight: 740)
        }
        .windowStyle(.automatic)
        .commands {
            CommandGroup(replacing: .newItem) {
                Button("Open G-code…") { model.openGCodePanel = true }
                    .keyboardShortcut("o")
            }
        }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    weak var model: AppModel?

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
    }

    /// Quitting mid-cut must halt the machine first (review P0-3.4).
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let model, model.connected else { return .terminateNow }
        if model.streaming || model.spindleRunning || model.probing {
            let alert = NSAlert()
            alert.messageText = "A job appears to be active."
            alert.informativeText = "Quit anyway? The spindle will be stopped and the planner flushed before exit."
            alert.addButton(withTitle: "Stop Machine & Quit")
            alert.addButton(withTitle: "Cancel")
            alert.alertStyle = .warning
            let response = alert.runModal()
            if response == .alertSecondButtonReturn { return .terminateCancel }
        }
        // halt WITHOUT retract on quit; disconnect synchronously so the port
        // cannot close before M5 lands (review P2-6)
        if let c = model.rawController {
            c.cancel(retractZ: false, reason: .estopActive)
            c.disconnect()
        } else {
            model.disconnect()
        }
        return .terminateNow
    }
}
