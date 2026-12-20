import Foundation
import OthermillCore

// Minimal test harness (no XCTest in Command Line Tools toolchains).

var failures = 0
var checks = 0

func check(_ cond: Bool, _ name: String) {
    checks += 1
    if cond {
        print("  ✓ \(name)")
    } else {
        failures += 1
        print("  ✗ \(name)")
    }
}

func checkEqual<T: Equatable>(_ a: T, _ b: T, _ name: String) {
    checks += 1
    if a == b {
        print("  ✓ \(name)")
    } else {
        failures += 1
        print("  ✗ \(name)  (got \(a), want \(b))")
    }
}

print("== Mustache templates ==")
do {
    let t = try NCTemplates()

    let initG2 = t.machineInit(g2: true)
    check(initG2.contains { $0.contains(#"{"sys":{"ja":1000000}}"#) }, "g2 init contains ja=1000000")
    check(initG2.contains { $0.contains(#"{"ss":null}"#) }, "g2 init reads ss")
    check(initG2.contains { $0.contains(#"{"fxa":null}"#) }, "g2 init reads fxa")
    check(initG2.contains { $0.contains("estp") && $0.contains("spc") }, "g2 sr profile has safety fields")
    check(!initG2.contains { $0.contains("{{") }, "g2 init fully rendered")

    let initNonG2 = t.machineInit(g2: false)
    check(!initNonG2.contains { $0.contains("ja") }, "non-g2 init skips ja")
    check(!initNonG2.contains { $0.contains("fxa") }, "non-g2 init skips fxa")
    check(initNonG2.contains { $0.contains(#"{"sr":null}"#) }, "non-g2 init ends with sr:null")

    checkEqual(t.jog(axis: "x", pos: 12.5), [#"{"jogx":12.5}"#], "jog template")

    checkEqual(t.probeCycleStart(axis: "z", pos: -100, speed: 100),
               ["G91", "G38.2 z-100 F100"], "probe start template")
    checkEqual(t.probeCycleFinish(v1ReprobeRetract: 2, retract: 2),
               ["G91 G0 z2", "G38.2 z0 F20", "G91 G0 z2"], "probe finish (V1 re-probe)")
    checkEqual(t.probeCycleFinish(retract: 3), ["G91 G0 z3"], "probe finish (plain retract)")

    checkEqual(t.postCancel(retractZ: true), ["M5", "G53 G0 Z0"], "post cancel (retract)")
    checkEqual(t.postCancel(retractZ: false), ["M5"], "post cancel (no retract)")

    checkEqual(t.setWorkOrigin(coord: 4, x: 1.5, y: 2, z: 3.25),
               ["G10 L2 P4 X1.5 Y2 Z3.25"], "set work origin (all axes)")
    checkEqual(t.setWorkOrigin(coord: 1, x: nil, y: nil, z: -5.0),
               ["G10 L2 P1 Z-5"], "set work origin (Z only, no bare X/Y)")
    checkEqual(t.setWorkOrigin(coord: 2, x: 10, y: nil, z: nil),
               ["G10 L2 P2 X10"], "set work origin (X only)")
    checkEqual(t.setWorkOrigin(coord: 1, x: nil, y: nil, z: nil),
               [], "set work origin (no axes → empty)")

    checkEqual(t.refreshStatus,
               [#"{"rx":""}"#, #"{"sr":""}"#, #"{"qr":""}"#, #"{"hom":""}"#], "refresh status macro")

    checkEqual(t.setCachedToolOffset(5.75), [#"{"g55":{"c":5.75 } }"#], "cached tool offset")
} catch {
    print("  ✗ templates failed to load: \(error)")
    failures += 1
}

print("== Flow control ==")
do {
    var fc = FlowController(arch: .arm)
    checkEqual(fc.canSend("G1 X1 Y1", type: .motion), 0, "ARM: first motion admitted")
    fc.didSend("G1 X1 Y1", type: .motion)
    checkEqual(fc.canSend("G1 X2 Y2", type: .motion), -7, "ARM: motion blocked while credits not full")
    checkEqual(fc.canSend("M3 S10000", type: .gcode), 0, "ARM: gcode flows (credits >= 5)")
    _ = fc.processFooter(protocolVersion: 1, status: 0, processedLength: "G1 X1 Y1\n".utf8.count + 1)
    checkEqual(fc.canSend("G1 X2 Y2", type: .motion), 0, "ARM: credit restored by footer")

    var fc2 = FlowController(arch: .arm)
    fc2.didSend(String(repeating: "x", count: 1200), type: .gcode)
    checkEqual(fc2.canSend("G1 X1", type: .gcode), -1, "ARM: pending-byte cap enforced")

    var fc3 = FlowController(arch: .avr)
    checkEqual(fc3.canSend(String(repeating: "a", count: 100), type: .gcode), -2,
               "AVR: blocked while window empty")
    _ = fc3.processFooter(protocolVersion: 1, status: 0, processedLength: 250)
    checkEqual(fc3.canSend(String(repeating: "a", count: 100), type: .gcode), 0,
               "AVR: admitted after window refill")
    // window = 250 (< 255): reserve check active → 203 would leave 47 < 52
    checkEqual(fc3.canSend(String(repeating: "a", count: 203), type: .gcode), -2,
               "AVR: 52-char reserve enforced")
    checkEqual(fc3.canSend(String(repeating: "a", count: 198), type: .gcode), 0,
               "AVR: window-52 exactly admitted")
    // once the window saturates at 255 the check no longer applies
    _ = fc3.processFooter(protocolVersion: 1, status: 0, processedLength: 101)
    checkEqual(fc3.canSend(String(repeating: "a", count: 204), type: .gcode), 0,
               "AVR: saturated window unrestricted")

    var fc4 = FlowController(arch: .arm)
    fc4.didSend("x", type: .gcode)
    checkEqual(fc4.canSend("!\n", type: .feedholdRaw), 0, "feedhold always admitted")

    var fc5 = FlowController(arch: .arm)
    fc5.didSend("%", type: .gcode)
    check(fc5.killFlag, "% line arms kill flag")
    checkEqual(fc5.canSend("G1 X1", type: .gcode), -1, "kill flag blocks sends")

    var fc6 = FlowController(arch: .arm)
    let srLine = "{\"sr\":\"\"}\n"
    checkEqual(fc6.canSend(srLine, type: .request), 0, "request admitted")
    fc6.didSend(srLine, type: .request)
    check(fc6.awaitingInitResponse, "request sets init-wait")
    checkEqual(fc6.canSend("G1 X1 Y1", type: .motion), -1, "motion blocked during init-wait")
    _ = fc6.processFooter(protocolVersion: 1, status: 0, processedLength: srLine.utf8.count + 1)
    check(!fc6.awaitingInitResponse, "footer clears init-wait")
}

print("== Line classification ==")
checkEqual(MachineController.classify("G1 X10 Y10 F100"), .motion, "G1 = motion")
checkEqual(MachineController.classify("G0 Z5"), .motion, "G0 = motion")
checkEqual(MachineController.classify("M3 S10000"), .gcode, "M3 = gcode")
checkEqual(MachineController.classify("(comment)"), .comment, "paren = comment")
checkEqual(MachineController.classify(""), .comment, "empty = comment")

print("== GCode parsing (comment stripping, % skip) ==")
do {
    let src = """
    %
    (this is a very long parenthetical comment that would eat RX buffer bytes) 
    G1 X10 Y10 F100 ; trailing comment
    %
    """
    let p = GCodeParser.parse(src)
    checkEqual(p.streamableLines, ["G1 X10 Y10 F100"], "comments & % stripped from stream")
    checkEqual(p.segments.count, 1, "one motion segment parsed")
    check(!p.segments[0].rapid, "G1 is a cut move")
}

print("== VID/PID table ==")
checkEqual(MachineDiscovery.tinyGType(vid: 0x1D50, pid: 0x606D, registryPath: ""), .armOpenMoko,
           "1D50:606D = ARM composite")
checkEqual(MachineDiscovery.tinyGType(vid: 0x0403, pid: 0x6015,
                                      registryPath: "IOService:/x/FT230X/y"), .avrFTDI,
           "FTDI + FT230X path = AVR")
check(MachineDiscovery.tinyGType(vid: 0x0403, pid: 0x6015, registryPath: "nope") == nil,
      "FTDI without FT230X path rejected")
checkEqual(MachineDiscovery.tinyGType(vid: 0x03EB, pid: 0x6124, registryPath: ""), .armAtmel,
           "03EB:6124 = Atmel ARM")
check(MachineDiscovery.tinyGType(vid: 0x2341, pid: 0x0043, registryPath: "") == nil,
      "unmatched VID/PID rejected")

print("== MachineFlags ==")
do {
    var f = MachineFlags()
    f.connected = true; f.homed = true; f.idle = true
    check(f.safeToMove, "safe when connected+homed+idle")
    f.interlock = true
    check(!f.safeToMove, "unsafe when interlock open")
    checkEqual(CombinedState(rawValue: 10), .jog, "stat 10 = jog")
    check(CombinedState.hold.isMoving, "hold counts as moving")
}

print("")
if failures == 0 {
    print("ALL \(checks) CHECKS PASSED")
    exit(0)
} else {
    print("\(failures)/\(checks) CHECKS FAILED")
    exit(1)
}
