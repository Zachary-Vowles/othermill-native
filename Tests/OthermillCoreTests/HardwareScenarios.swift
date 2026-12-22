import Foundation
import OthermillCore

extension MillScenarios {
    private func hardware(six: Int, seven: Int) -> MachineController {
        let mill = FakeMill(), controller = makeController(mill)
        mill.sync { mill.switches = ["6": six, "7": seven] }
        expect(connect(controller), "a mill with switch inputs \(six) and \(seven) initialises")
        return controller
    }

    @objc func scenarioV2IsRecognised() {
        let v2 = hardware(six: 0, seven: 0)
        expect(v2.hardware == .v2 && v2.maxRPM == 16500, "a V2 is limited to 16500 rpm")
        expect(v2.hardware.toolLibraryVersion == "V2", "a V2 uses V2 feeds and speeds")
    }

    @objc func scenarioProIsRecognised() {
        let pro = hardware(six: 0, seven: 1)
        expect(pro.hardware == .pro && pro.maxRPM == 28000, "a Pro may run faster than a V2")
        expect(pro.hardware.toolLibraryVersion == "Pro", "a Pro uses Pro feeds and speeds")
    }

    @objc func scenarioBantamMillIsRecognised() {
        expect(hardware(six: 1, seven: 0).hardware == .bantam, "a Bantam mill is recognised")
        expect(hardware(six: 1, seven: 1).hardware == .bantam, "the other Bantam board is recognised")
    }

    @objc func scenarioUnidentifiedMillGetsTheLowerLimit() {
        let unread = hardware(six: -1, seven: -1)
        expect(unread.hardware == .v2 && unread.maxRPM == 16500, "a board that can't be identified gets the V2 limit")
    }

    @objc func scenarioMillInUpdateModeIsNotControlled() {
        expect(!TinyGType.armAtmel.runsMillFirmware, "a mill in firmware update mode is not offered as a machine")
        expect(TinyGType.armOpenMoko.runsMillFirmware && TinyGType.avrFTDI.runsMillFirmware, "running mills are offered")
    }
}
