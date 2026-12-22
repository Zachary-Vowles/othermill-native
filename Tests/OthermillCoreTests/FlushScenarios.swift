import Foundation
import OthermillCore

extension MillScenarios {
    @objc func scenarioGCodeRunsAfterCancel() {
        let (mill, controller) = connectedMill()
        mill.sync { mill.moveSeconds = 20 }
        controller.runProgram(["G1 X10 Y10 F300"])
        pause(0.5)
        controller.cancel(retractZ: true, reason: .operatorStop)
        expect(eventually(within: 5) { mill.sync { mill.executed.contains("G53 G0 Z0") } }, "the Z retract runs after a cancel")
        expect(mill.sync { mill.ignored }.isEmpty, "the mill ignores nothing during a cancel")
        mill.change { mill.moveSeconds = 0.5; mill.stat = 3 }
        pause(0.5)
        let done = DispatchSemaphore(value: 0)
        var succeeded = false
        controller.runProgram(["G1 X20 Y20 F300"]) { if case .success = $0 { succeeded = true }; done.signal() }
        expect(done.wait(timeout: .now() + 6) == .success && succeeded, "a job completes after an earlier cancel")
        expect(mill.sync { mill.executed.contains("G1 X20 Y20 F300") }, "the mill runs the job after an earlier cancel")
    }

    @objc func scenarioGCodeRunsAfterJogStop() {
        let (mill, controller) = connectedMill()
        controller.stopJogNow()                      // flushes, and sends no G-code itself
        pause(1)
        do { try controller.spindleOn(rpm: 9000) } catch { expect(false, "spindle accepted after a jog (\(error))") }
        expect(eventually(within: 3) { mill.sync { mill.spc == 1 } }, "the spindle starts after a jog was stopped")
        expect(mill.sync { mill.ignored }.isEmpty, "the mill ignores nothing after a jog was stopped")
    }

    @objc func scenarioGCodeRunsAfterReconnect() {
        let (mill, first) = connectedMill()
        first.disconnect()
        mill.sync { mill.waitingForProgramEnd = true }   // e.g. the app was killed during a halt
        let second = makeController(mill)
        expect(connect(second), "reconnects to a mill that was just flushed")
        pause(0.3)
        expect(!mill.sync { mill.ignored.contains("G21 G90") }, "the mill runs the setup G-code after a reconnect")
    }

    @objc func scenarioGCodeRunsAfterAlarm() {
        let (mill, controller) = connectedMill()
        mill.change { mill.stat = 2 }
        pause(3)
        try? controller.clearAlarm()
        pause(0.5)
        mill.sync { mill.ignored = [] }
        try? controller.home()
        expect(eventually(within: 3) { mill.sync { mill.executed.last == "M5" && mill.home == 1 } }, "homing runs after an alarm")
        expect(mill.sync { mill.ignored }.isEmpty, "the mill ignores nothing after an alarm is cleared")
    }
}
