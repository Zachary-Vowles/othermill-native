import Foundation
import ObjectiveC
import OthermillCore

/// Tests that run the real MachineController against a FakeMill.
///
/// To add one, write `@objc func scenarioSomething()` in an extension of this
/// class, in any file. Scenarios are found by name, run at the same time, and
/// each gets its own instance.
final class MillScenarios: NSObject {
    private(set) var results: [(passed: Bool, name: String)] = []
    /// Keeps each mill running even when a test only uses its controller.
    private var mills: [FakeMill] = []

    func expect(_ passed: Bool, _ name: String) { results.append((passed, name)) }

    func pause(_ seconds: Double) { Thread.sleep(forTimeInterval: seconds) }

    func eventually(within seconds: Double, _ condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            if condition() { return true }
            pause(0.02)
        }
        return condition()
    }

    func makeController(_ mill: FakeMill, serial: String = UUID().uuidString) -> MachineController {
        mills.append(mill)
        return MachineController(
            machine: DiscoveredMachine(type: mill.v1 ? .avrFTDI : .armOpenMoko, controlPort: mill.path, dataPort: nil,
                                       serialNumber: serial, productName: "Kwong Pastry Mill", locationID: 1),
            templates: try! NCTemplates())
    }

    func connect(_ controller: MachineController) -> Bool {
        controller.connect() && eventually(within: 10) {
            !controller.flags.initializing && controller.limitsValid &&
                (controller.safetyTelemetrySeen || controller.machine.type == .avrFTDI)
        }
    }

    /// A connected mill and controller, homed unless told otherwise.
    func connectedMill(homed: Bool = true, v1: Bool = false) -> (FakeMill, MachineController) {
        let mill = FakeMill(v1: v1), controller = makeController(mill)
        if !connect(controller) { expect(false, "simulated mill initialises") }
        if homed {
            do { try controller.home() } catch { expect(false, "homing is accepted (\(error))") }
            if !eventually(within: 5, { controller.flags.homed }) { expect(false, "simulated mill homes") }
        }
        return (mill, controller)
    }

    /// Finds and runs every scenario.
    static func runAll() -> [(passed: Bool, name: String)] {
        var count: UInt32 = 0
        guard let methods = class_copyMethodList(MillScenarios.self, &count) else { return [] }
        defer { free(methods) }
        let selectors = (0..<Int(count)).map { method_getName(methods[$0]) }
            .filter { NSStringFromSelector($0).hasPrefix("scenario") }
            .sorted { NSStringFromSelector($0) < NSStringFromSelector($1) }
        let runs = selectors.map { ($0, MillScenarios(), DispatchSemaphore(value: 0)) }
        for (selector, scenario, done) in runs {
            Thread { _ = scenario.perform(selector); done.signal() }.start()
        }
        let deadline = DispatchTime.now() + 60
        return runs.flatMap { selector, scenario, done -> [(passed: Bool, name: String)] in
            guard done.wait(timeout: deadline) == .success else {
                return [(false, "\(NSStringFromSelector(selector)) timed out")]
            }
            return scenario.results.isEmpty
                ? [(false, "\(NSStringFromSelector(selector)) checked nothing")] : scenario.results
        }
    }
}

extension MillScenarios {
    @objc func scenarioHoming() {
        let (mill, controller) = connectedMill(homed: false)
        expect(!controller.flags.homed, "not homed after connecting to an unhomed mill")
        let completed = DispatchSemaphore(value: 0)
        try? controller.home { completed.signal() }
        expect(completed.wait(timeout: .now() + 5) == .success, "homing calls its completion")
        expect(controller.flags.homed, "homed after the homing cycle")
        expect(mill.sync { mill.executed.contains("G28.2 Z0X0Y0") }, "the mill ran the homing cycle")
    }

    @objc func scenarioJobRunsToTheEnd() {
        let (mill, controller) = connectedMill()
        mill.sync { mill.moveSeconds = 1.5 }
        let started = Date(), done = DispatchSemaphore(value: 0)
        var succeeded = false
        controller.runProgram(["G1 X20 Y20 F300"]) {
            if case .success = $0 { succeeded = true }
            done.signal()
        }
        expect(done.wait(timeout: .now() + 8) == .success && succeeded, "a job completes successfully")
        expect(Date().timeIntervalSince(started) >= 1.4, "a job is not complete before its move ends")
        expect(mill.sync { mill.executed.contains("G1 X20 Y20 F300") }, "the mill ran the job's move")
    }

    @objc func scenarioCancelStopsAJob() {
        let (mill, controller) = connectedMill()
        mill.sync { mill.moveSeconds = 20 }
        let done = DispatchSemaphore(value: 0)
        var failed = false
        controller.runProgram(["G1 X20 Y20 F300"]) {
            if case .failure = $0 { failed = true }
            done.signal()
        }
        pause(0.5)
        controller.cancel(retractZ: false, reason: .operatorStop)
        expect(done.wait(timeout: .now() + 3) == .success && failed, "a cancelled job reports failure")
        expect(eventually(within: 3) { mill.sync { mill.stat != 5 } }, "cancel stops the move")
    }
}
