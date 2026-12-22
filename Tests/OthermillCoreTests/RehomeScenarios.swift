import Foundation
import OthermillCore

extension MillScenarios {
    @objc func scenarioRehomeAfterAlarm() {
        let (mill, controller) = connectedMill()
        mill.change { mill.stat = 2 }
        expect(eventually(within: 2) { controller.flags.alarmed && !controller.flags.homed }, "an alarm clears homed")
        pause(1.5)                                   // let the halt sequence finish
        try? controller.clearAlarm()
        expect(eventually(within: 2) { !controller.flags.alarmed }, "the alarm can be cleared")
        pause(0.3)
        expect(!controller.flags.homed, "still not homed once the alarm is cleared")
        let completed = DispatchSemaphore(value: 0)
        do { try controller.home { completed.signal() } } catch { expect(false, "homing accepted after an alarm (\(error))") }
        expect(completed.wait(timeout: .now() + 5) == .success, "homing completes after an alarm")
        expect(controller.flags.homed, "homed again after an alarm and a homing cycle")
    }

    @objc func scenarioRehomeAfterCoverOpens() {
        let (mill, controller) = connectedMill()
        mill.change { mill.safe = 1 }
        expect(eventually(within: 2) { controller.flags.interlock && !controller.flags.homed }, "opening the cover clears homed")
        mill.change { mill.safe = 0 }
        pause(0.3)
        controller.requestSR()                       // a full report, with home == 1
        pause(0.5)
        expect(!controller.flags.homed, "a status report does not restore homed after the cover opened")
        try? controller.home()
        expect(eventually(within: 5) { controller.flags.homed }, "homing works after the cover opened")
    }

    @objc func scenarioRehomeAfterEmergencyStop() {
        let (_, controller) = connectedMill()
        controller.cancel(retractZ: false, reason: .safetyStop)
        pause(2.5)                                   // the halt ends with a full status report
        expect(!controller.flags.homed, "the app's E-STOP requires homing again")
        try? controller.home()
        expect(eventually(within: 5) { controller.flags.homed }, "homing works after the app's E-STOP")
    }

    @objc func scenarioRehomeStillRequiredAfterReconnect() {
        let mill = FakeMill(), serial = "LINGORM-RECONNECT"
        let first = makeController(mill, serial: serial)
        expect(connect(first), "first session connects")
        try? first.home()
        expect(eventually(within: 5) { first.flags.homed }, "first session homes")
        first.cancel(retractZ: false, reason: .safetyStop)
        pause(2)
        first.disconnect()
        let second = makeController(mill, serial: serial)
        expect(connect(second), "second session connects")
        pause(0.5)
        expect(!second.flags.homed, "reconnecting does not skip a required homing cycle")
        try? second.home()
        expect(eventually(within: 5) { second.flags.homed }, "the second session can home")
        second.disconnect()
        let third = makeController(mill, serial: serial)
        expect(connect(third), "third session connects")
        expect(eventually(within: 2) { third.flags.homed }, "a homed mill stays homed across a normal reconnect")
    }
}
