import Foundation
import OthermillCore

extension MillScenarios {
    @objc func scenarioJobWithSpindleCompletesAfterItsMove() {
        let (mill, controller) = connectedMill()
        mill.sync { mill.moveSeconds = 1.5 }
        let started = Date(), done = DispatchSemaphore(value: 0)
        var succeeded = false
        // M3 changes `spc`, so a report arrives before the mill reads the move
        controller.runProgram(["M3 S9000", "G1 X20 Y20 F300"]) {
            if case .success = $0 { succeeded = true }
            done.signal()
        }
        expect(done.wait(timeout: .now() + 8) == .success && succeeded, "a job that starts the spindle completes")
        expect(Date().timeIntervalSince(started) >= 1.4, "it is not complete until its move ends")
    }

    @objc func scenarioSecondJobCompletesAfterItsMove() {
        let (mill, controller) = connectedMill()
        mill.change { mill.momo = 1; mill.moveSeconds = 1.5 }   // left over from an earlier job
        let started = Date(), done = DispatchSemaphore(value: 0)
        controller.runProgram(["G1 X20 Y20 F300"]) { _ in done.signal() }
        expect(done.wait(timeout: .now() + 8) == .success, "a second job completes")
        expect(Date().timeIntervalSince(started) >= 1.4, "a second job is not complete until its move ends")
    }

    @objc func scenarioJobWithoutMotionCompletes() {
        let (_, controller) = connectedMill()
        let done = DispatchSemaphore(value: 0)
        controller.runProgram(["G21"]) { _ in done.signal() }
        expect(done.wait(timeout: .now() + 3) == .success, "a job without any motion completes promptly")
    }
}
