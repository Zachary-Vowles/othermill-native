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

    @objc func scenarioCompletionWaitsForTheMarker() {
        let (mill, controller) = connectedMill()
        mill.sync { mill.moveSeconds = 0.5; mill.answersMessages = false }
        let done = DispatchSemaphore(value: 0)
        var succeeded = false
        controller.runProgram(["G1 X20 Y20 F300"]) {
            if case .success = $0 { succeeded = true }
            done.signal()
        }
        let sent = eventually(within: 4) { mill.sync { mill.messages.count == 1 } }
        expect(sent, "the marker is sent once the move ends")
        guard sent else { return }
        expect(done.wait(timeout: .now() + 1) == .timedOut, "an unanswered marker does not complete the job")
        mill.sync { mill.send("{\"r\":{\"msg\":\"@mark:tofu\"},\"f\":[1,0,0]}") }
        expect(done.wait(timeout: .now() + 0.5) == .timedOut, "another marker does not complete the job")
        let token = mill.sync { mill.messages[0].dropFirst(4).dropLast() }
        mill.sync { mill.send("{\"r\":{\"msg\":\"\(token)\"},\"f\":[1,0,\(mill.messages[0].count + 1)]}") }
        expect(done.wait(timeout: .now() + 2) == .success && succeeded, "the job's own marker completes it")
    }

    @objc func scenarioMarkerIsNotSentWhileMoving() {
        let (mill, controller) = connectedMill()
        mill.sync { mill.moveSeconds = 1.5 }
        let done = DispatchSemaphore(value: 0)
        controller.runProgram(["G1 X20 Y20 F300"]) { _ in done.signal() }
        pause(1)
        expect(mill.sync { mill.messages.isEmpty }, "no marker is sent while the mill is moving")
        expect(done.wait(timeout: .now() + 5) == .success, "the job completes after the move")
    }

    @objc func scenarioQuietMillStillCompletes() {
        let (mill, controller) = connectedMill()
        mill.sync { mill.echoesMessages = false; mill.moveSeconds = 0.5 }
        let done = DispatchSemaphore(value: 0)
        var succeeded = false
        controller.runProgram(["G1 X20 Y20 F300"]) {
            if case .success = $0 { succeeded = true }
            done.signal()
        }
        expect(done.wait(timeout: .now() + 5) == .success && succeeded, "a job completes on a mill that doesn't repeat messages")
    }

    @objc func scenarioSilentMillFailsTheJob() {
        let (mill, controller) = connectedMill()
        controller.reportSilenceLimit = 2
        mill.sync { mill.moveSeconds = 0.2; mill.answersMessages = false }
        let done = DispatchSemaphore(value: 0)
        var failed = false
        controller.runProgram(["G1 X20 Y20 F300"]) {
            if case .failure = $0 { failed = true }
            done.signal()
        }
        expect(done.wait(timeout: .now() + 6) == .success && failed, "a job the mill never confirms is reported as failed")
    }
}
