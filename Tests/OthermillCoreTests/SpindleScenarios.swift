import Foundation
import OthermillCore

extension MillScenarios {
    @objc func scenarioStoppingTheSpindleStopsTheJob() {
        let (mill, controller) = connectedMill()
        mill.sync { mill.moveSeconds = 20 }
        let done = DispatchSemaphore(value: 0)
        var failed = false
        // long enough that lines are still queued on the host
        controller.runProgram(["M3 S9000"] + (0..<2000).map { "G1 X\($0 % 100) Y1 F300" }) {
            if case .failure = $0 { failed = true }
            done.signal()
        }
        expect(eventually(within: 3) { mill.sync { mill.spc == 1 && mill.stat == 5 } }, "the job is cutting")
        controller.spindleOff()
        expect(done.wait(timeout: .now() + 3) == .success && failed, "stopping the spindle ends the job")
        expect(eventually(within: 3) { mill.sync { mill.stat != 5 && mill.spc == 0 } }, "the axes and the spindle both stop")
        let moves = mill.sync { mill.executed.filter { $0.hasPrefix("G1") }.count }
        pause(0.5)
        expect(mill.sync { mill.executed.filter { $0.hasPrefix("G1") }.count } == moves, "no more cutting moves are sent")
    }

    @objc func scenarioStoppingAnIdleSpindle() {
        let (mill, controller) = connectedMill()
        try? controller.spindleOn(rpm: 9000)
        expect(eventually(within: 2) { mill.sync { mill.spc == 1 } }, "the spindle starts")
        pause(0.3)
        controller.spindleOff()
        expect(eventually(within: 2) { mill.sync { mill.spc == 0 } }, "the spindle stops without a job")
        expect(controller.flags.homed, "stopping an idle spindle keeps homed")
    }
}
