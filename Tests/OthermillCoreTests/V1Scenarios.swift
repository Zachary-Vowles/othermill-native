import Foundation
import OthermillCore

extension MillScenarios {
    /// Probes from -5 and returns the result, or nil if none came.
    private func probe(_ controller: MachineController) -> Result<Double, Error>? {
        let done = DispatchSemaphore(value: 0)
        var result: Result<Double, Error>?
        controller.probeZ(startZ: -5, distance: -40, speed: 100) { result = $0; done.signal() }
        return done.wait(timeout: .now() + 10) == .success ? result : nil
    }

    private func probes(_ mill: FakeMill) -> [String] {
        mill.sync { mill.executed.filter { $0.hasPrefix("G38.2") } }
    }

    @objc func scenarioV1ProbesTwice() {
        let (mill, controller) = connectedMill(v1: true)
        mill.sync { mill.moveSeconds = 0.1; mill.contacts = [-20, -20.05] }
        let result = probe(controller)
        if case .success(let z)? = result { expect(z == -20.05, "a V1 reports the slow probe's height (got \(z))") }
        else { expect(false, "a V1 probe succeeds (got \(String(describing: result)))") }
        let sent = probes(mill)
        expect(sent.count == 2 && sent.last?.hasSuffix("F20") == true, "a V1 probes again at 20 mm/min (\(sent))")
        let lines = mill.sync { mill.executed }
        let first = lines.firstIndex { $0.hasPrefix("G38.2") } ?? 0
        expect(lines[(first + 1)...].contains("G53 G0 Z-19.200"), "it backs off 0.8 mm in between")
        expect(controller.flags.idle, "the mill is idle afterwards")
    }

    @objc func scenarioV1SlowProbeWithoutContactFails() {
        let (mill, controller) = connectedMill(v1: true)
        mill.sync { mill.moveSeconds = 0.1; mill.contacts = [-20, nil] }
        if case .failure? = probe(controller) { expect(true, "a V1 probe fails when the slow probe finds nothing") }
        else { expect(false, "a V1 probe fails when the slow probe finds nothing") }
    }

    @objc func scenarioV1FirstProbeWithoutContactFails() {
        let (mill, controller) = connectedMill(v1: true)
        mill.sync { mill.moveSeconds = 0.1; mill.contacts = [nil] }
        if case .failure? = probe(controller) { expect(true, "a V1 probe without contact fails") }
        else { expect(false, "a V1 probe without contact fails") }
        expect(probes(mill).count == 1, "a V1 does not probe again without a first contact")
    }

    @objc func scenarioOtherMillsProbeOnce() {
        let (mill, controller) = connectedMill()
        mill.sync { mill.moveSeconds = 0.1 }
        if case .success(let z)? = probe(controller) { expect(z == -20, "an ARM mill reports its only probe") }
        else { expect(false, "an ARM mill's probe succeeds") }
        expect(probes(mill).count == 1, "an ARM mill probes once")
    }

    @objc func scenarioV1StopsAboveTheVendorLimit() {
        let (_, v1) = connectedMill(homed: false, v1: true)
        expect(v1.limits.min.z == -65.5, "a V1 goes no lower than -65.5 (got \(v1.limits.min.z))")
        let (_, v2) = connectedMill(homed: false)
        expect(v2.limits.min.z == -60.1, "an ARM mill keeps its own limit")
    }
}
