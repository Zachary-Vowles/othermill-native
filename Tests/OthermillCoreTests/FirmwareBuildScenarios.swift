import Foundation
import OthermillCore

extension MillScenarios {
    /// Connects to a mill with this firmware build. Returns whether the mill
    /// was configured, and whether the operator was warned about its firmware.
    private func configures(build: Double) -> (configured: Bool, warned: Bool) {
        let mill = FakeMill(), controller = makeController(mill)
        mill.sync { mill.build = build }
        let lock = NSLock()
        var events: [String] = []
        controller.onEvent = { event in lock.withLock { events.append(event) } }
        expect(connect(controller), "a mill with build \(build) initialises")
        let sent = mill.sync { mill.received }
        let configured = sent.contains(#"{"sys":{"ja":1000000}}"#) && sent.contains(#"{"mt":600}"#)
        return (configured, lock.withLock { events.contains { $0.contains("firmware") } })
    }

    @objc func scenarioLegacyVendorFirmwareIsConfigured() {
        let mill = configures(build: 72.73)
        expect(mill.configured, "build 72.73 gets the acceleration and motor timeout settings")
        expect(!mill.warned, "build 72.73 gives no firmware warning")
    }

    @objc func scenarioNewerVendorFirmwareIsConfigured() {
        let mill = configures(build: 101.06)
        expect(mill.configured && !mill.warned, "build 101.06 is configured without a warning")
    }

    @objc func scenarioOtherFirmwareIsNotConfigured() {
        let mill = configures(build: 71.02)
        expect(!mill.configured && mill.warned, "an unknown build is warned about and not configured")
    }
}
