import Foundation
import OthermillCore

extension MillScenarios {
    @objc func scenarioDoubleHome() {
        let (mill, controller) = connectedMill(homed: false)
        var refused = false
        try? controller.home()
        do { try controller.home() } catch { refused = true }
        expect(refused, "a second home is refused while homing")
        expect(eventually(within: 5) { controller.flags.homed }, "the first homing still completes")
        pause(1)
        expect(mill.sync { mill.executed.filter { $0.hasPrefix("G28.2") }.count } == 1, "the mill homes once")
        do { try controller.home() } catch { expect(false, "homing again later is accepted (\(error))") }
    }

    @objc func scenarioDoubleProbe() {
        let (mill, controller) = connectedMill()
        let first = DispatchSemaphore(value: 0), second = DispatchSemaphore(value: 0)
        var firstOK = false, secondRefused = false
        controller.probeZ(startZ: -5, distance: -40) { if case .success = $0 { firstOK = true }; first.signal() }
        controller.probeZ(startZ: -5, distance: -40) { if case .failure = $0 { secondRefused = true }; second.signal() }
        expect(second.wait(timeout: .now() + 1) == .success && secondRefused, "a second probe is refused while probing")
        expect(first.wait(timeout: .now() + 8) == .success && firstOK, "the first probe still completes")
        expect(mill.sync { mill.executed.filter { $0.hasPrefix("G38.2") }.count } == 1, "the mill probes once")
    }

    @objc func scenarioChainedJogs() {
        let (_, controller) = connectedMill()
        do {
            try controller.jog(axis: .x, toTarget: 10)
            try controller.jog(axis: .x, toTarget: 11)
            expect(true, "chained jogs are still accepted")
        } catch { expect(false, "chained jogs are still accepted (\(error))") }
    }
}
