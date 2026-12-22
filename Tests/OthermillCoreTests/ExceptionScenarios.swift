import Foundation
import OthermillCore

extension MillScenarios {
    @objc func scenarioLimitSwitchShutdown() {
        let (mill, controller) = connectedMill()
        mill.sync { mill.moveSeconds = 20 }
        let done = DispatchSemaphore(value: 0)
        var failed = false
        controller.runProgram(["G1 X20 Y20 F300"]) { if case .failure = $0 { failed = true }; done.signal() }
        pause(0.5)
        mill.hitLimitSwitch()
        expect(done.wait(timeout: .now() + 2) == .success && failed, "a limit-switch shutdown fails the job")
        expect(controller.flags.alarmed && !controller.flags.homed, "a limit-switch shutdown shows as an alarm")
    }

    @objc func scenarioUnknownExceptionThenSilence() {
        let (mill, controller) = connectedMill()
        mill.sync { mill.shutdown = true; mill.send(#"{"er":{"fb":100.19,"st":21,"msg":"Generic error"}}"#) }
        expect(eventually(within: 4) { controller.flags.alarmed }, "an exception followed by silence shows as an alarm")
    }

    @objc func scenarioHarmlessException() {
        let (mill, controller) = connectedMill()
        mill.sync { mill.send(#"{"er":{"fb":100.19,"st":21,"msg":"Generic error"}}"#) }
        pause(2.5)
        expect(!controller.flags.alarmed && controller.flags.homed, "an exception from a running mill is not an alarm")
    }
}
