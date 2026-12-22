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
            // Round 11 P1-9: AFTER (not replacing) .newItem — Cmd-N keeps
            // working so a closed window can be reopened instead of leaving
            // a headless app running with the mill cutting.
            CommandGroup(after: .newItem) {
                Button("Open G-code…") { model.openGCodePanel = true }
                    .keyboardShortcut("o")
            }
        }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    weak var model: AppModel?
    private weak var trackedWindow: NSWindow?

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
        // Round 9 P0-5: SwiftUI ALWAYS installs its own NSWindowDelegate on
        // managed windows, so `w.delegate == nil` was never true and
        // windowShouldClose was dead code — a mid-cut Cmd-W closed the
        // window with no halt. Route last-window-close into
        // applicationShouldTerminate (which warns + halts), and keep a
        // willCloseNotification safety net for any window teardown.
        NotificationCenter.default.addObserver(
            forName: NSWindow.willCloseNotification, object: nil, queue: .main
        ) { [weak self] note in
            // Round 10 P1-1: log only — applicationShouldTerminate owns the
            // single synchronous halt (TerminateAfterLastWindowClosed routes
            // the close through it). An emergencyStop() here would zero
            // streaming/spindleRunning first and RACE the disconnect().
            guard let self, let w = note.object as? NSWindow else { return }
            // delivered on .main (see `queue:`)
            MainActor.assumeIsolated {
                guard w === self.trackedWindow else { return }
                guard let model = self.model, model.connected else { return }
                let active = model.streaming || model.spindleRunning || model.probing ||
                    !model.flags.idle || model.continuousJogActive
                if active {
                    model.appendLog("-- window closing while a job is active — quitting halts the machine --", received: false)
                }
            }
        }
        NotificationCenter.default.addObserver(
            forName: NSWindow.didBecomeKeyNotification, object: nil, queue: .main
        ) { [weak self] note in
            // Round 10 P1-1: never track panels, sheets or dialogs — closing
            // an NSOpenPanel must not look like closing the main window.
            guard let self, let w = note.object as? NSWindow else { return }
            guard !(w is NSPanel), w.sheetParent == nil else { return }
            self.trackedWindow = w
        }
    }

    /// Round 9 P0-5: closing the last window must go through the terminate
    /// path (which warns about active jobs and halts) instead of leaving an
    /// app running with no window and a spinning spindle.
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        true
    }

    /// Closing the window mid-cut is handled by the willCloseNotification
    /// observer + applicationShouldTerminateAfterLastWindowClosed (Round 9
    /// P0-5 — the old windowShouldClose was dead code under SwiftUI).

    /// Quitting mid-cut must halt the machine first (review P0-3.4).
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let model, model.connected else { return .terminateNow }
        // Round 11 P1-9: if no main window remains visible, offering Cancel
        // leaves a headless app with no E-Stop UI — halt unconditionally.
        let hasMainWindow = NSApp.windows.contains {
            $0.isVisible && !($0 is NSPanel) && $0.sheetParent == nil
        }
        // Round 10 P1-1: jogging/homing (idle flag false, continuous jog
        // active) is an active machine state even when nothing streams.
        if model.streaming || model.spindleRunning || model.probing ||
            !model.flags.idle || model.continuousJogActive {
            if hasMainWindow {
                let alert = NSAlert()
                alert.messageText = "A job appears to be active."
                alert.informativeText = "Quit anyway? The spindle will be stopped and the planner flushed before exit."
                alert.addButton(withTitle: "Stop Machine & Quit")
                alert.addButton(withTitle: "Cancel")
                alert.alertStyle = .warning
                if alert.runModal() == .alertSecondButtonReturn { return .terminateCancel }
            } else {
                // Round 12 P2-2: headless (Cmd-W mid-cut) — a modal here
                // delays the halt while nothing can be observed. Halt NOW.
                model.appendLog("-- headless quit with active job — halting --", received: false)
            }
        }
        // disconnect() is the single halt path: feedhold + planner flush +
        // raw M5 + bounded TIOCOUTQ drain before close (issue 3). No retract.
        if let c = model.rawController {
            c.disconnect()
        } else {
            model.disconnect()
        }
        return .terminateNow
    }
}
