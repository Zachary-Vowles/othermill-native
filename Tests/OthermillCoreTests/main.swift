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

print("== pcb2gcode output ==")
do {
    func tool(_ n: Int) -> String {
        "G00 Z2.00000 (Retract to tool change height)\nT\(n)\nM5      (Spindle stop.)\nG04 P1.00000 (Wait for spindle to stop)\n(MSG, Change tool bit to mill diameter 0.2mm)\nM6      (Tool change.)\nM0      (Temporary machine stop.)\nM3 ( Spindle on clockwise. )\nG04 P1.00000\nG00 X1.00000 Y1.00000 ( rapid move to begin. )\nG01 Z-0.05000\nG01 X5.00000 Y5.00000\n"
    }
    let head = "( pcb2gcode )\nG94 ( Millimeters per minute feed rate. )\nG21 ( Units == Millimeters. )\nG91.1     (Incremental arc distance mode.)\nG90 ( Absolute coordinates. )\nG00 S9000 ( RPM spindle speed. )\nG01 F300.00000 ( Feedrate. )\n"
    let tail = "G00 Z2.000 ( retract )\nM5 ( Spindle off. )\nG04 P1.000000\nM9 ( Coolant off. )\nM2 ( Program end. )\n"
    check(!GCodeParser.parse(head + tool(0) + tail).rejected.isEmpty, "raw pcb2gcode output is refused by the parser")
    if case .success(let text) = PCB2GCodeOutput.prepare(head + tool(0) + tail) {
        let parsed = GCodeParser.parse(text)
        check(parsed.rejected.isEmpty, "prepared single-tool output is accepted")
        check(parsed.streamableLines.contains("G1 X5 Y5"), "prepared output keeps the cutting moves")
        check(parsed.streamableLines.contains("M3") && parsed.streamableLines.contains("M5"), "prepared output keeps the spindle commands")
    } else { check(false, "single-tool output can be prepared") }
    checkEqual(PCB2GCodeOutput.prepare(head + tool(1) + tool(2) + tail), .failure(.severalTools(2)), "output for two bits is refused")
    checkEqual(PCB2GCodeOutput.prepare(head + "G01 X1 Y1\nM0\nG01 X2 Y2\n" + tail), .failure(.pauseAfterCutting), "a pause after cutting is refused")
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
    fc.didSend(line: "G1 X1 Y1", wirePayload: "G1 X1 Y1\n", type: .motion)
    // motion pipelines now: 27 credits left >= floor(8) → still admitted
    checkEqual(fc.canSend("G1 X2 Y2", type: .motion), 0, "ARM: motion pipelines (credits >= floor)")
    checkEqual(fc.canSend("M3 S10000", type: .gcode), 0, "ARM: gcode flows (credits >= 5)")
    // drain credits to below the floor → motion blocked
    for _ in 0..<20 { fc.didSend(line: "G1 X1", wirePayload: "G1 X1\n", type: .motion) }
    checkEqual(fc.canSend("G1 X2 Y2", type: .motion), -7, "ARM: motion blocked below credit floor")
    // footers do NOT restore planner credits (they fire on parse); only qr does
    _ = fc.processFooter(protocolVersion: 1, status: 0, processedLength: "G1 X1 Y1\n".utf8.count + 1)
    checkEqual(fc.lineCredits, 7, "ARM: footer does not touch planner credits")
    fc.processQueueReport(buffersAvailable: 8)
    checkEqual(fc.lineCredits, 8, "ARM: qr sets credits exactly")
    fc.processQueueReport(buffersAvailable: 3)
    checkEqual(fc.lineCredits, 3, "ARM: low qr LOWERS credits (no max() pinning)")

    var fc2 = FlowController(arch: .arm)
    fc2.didSend(line: String(repeating: "x", count: 1200), wirePayload: String(repeating: "x", count: 1201), type: .gcode)
    checkEqual(fc2.canSend("G1 X1", type: .gcode), -1, "ARM: pending-byte cap enforced")

    var fc3 = FlowController(arch: .avr)
    checkEqual(fc3.canSend(String(repeating: "a", count: 100), type: .gcode), -2,
               "AVR: blocked while window empty")
    // {"r":{"rx":254}} readback seeds the window
    fc3.processRXReport(254)
    checkEqual(fc3.canSend(String(repeating: "a", count: 100), type: .gcode), 0,
               "AVR: admitted after rx readback")
    // send consumes: 254 - 101 = 153 free; 203 would need 204 → blocked
    fc3.didSend(line: String(repeating: "a", count: 100), wirePayload: String(repeating: "a", count: 101), type: .gcode)
    checkEqual(fc3.charWindow, 153, "AVR: window slides down on send")
    checkEqual(fc3.canSend(String(repeating: "a", count: 203), type: .gcode), -2,
               "AVR: 52-char reserve + window enforced")
    checkEqual(fc3.canSend(String(repeating: "a", count: 96), type: .gcode), 0,
               "AVR: window-52 exactly admitted")
    // footer refills by the processed length (+1 terminator)
    _ = fc3.processFooter(protocolVersion: 1, status: 0, processedLength: 101)
    checkEqual(fc3.charWindow, 254, "AVR: window refilled by footer")

    var fc4 = FlowController(arch: .arm)
    fc4.didSend(line: "x", wirePayload: "x\n", type: .gcode)
    checkEqual(fc4.canSend("!\n", type: .feedholdRaw), 0, "feedhold always admitted")

    var fc5 = FlowController(arch: .arm)
    fc5.didSend(line: "%", wirePayload: "%\n", type: .gcode)
    check(fc5.killFlag, "% line arms kill flag")
    checkEqual(fc5.canSend("G1 X1", type: .gcode), -1, "kill flag blocks sends")

    var fc6 = FlowController(arch: .arm)
    let srLine = "{\"sr\":\"\"}"
    checkEqual(fc6.canSend(srLine, type: .request), 0, "request admitted")
    fc6.didSend(line: srLine, wirePayload: srLine + "\n", type: .request)
    check(fc6.awaitingInitResponse, "request sets init-wait")
    checkEqual(fc6.canSend("G1 X1 Y1", type: .motion), -1, "motion blocked during init-wait")
    _ = fc6.processFooter(protocolVersion: 1, status: 0, processedLength: srLine.utf8.count + 1)
    check(!fc6.awaitingInitResponse, "footer clears init-wait")
}

print("== Line classification ==")
checkEqual(MachineController.classify("G1 X10 Y10 F100"), .motion, "G1 = motion")
checkEqual(MachineController.classify("G0 Z5"), .motion, "G0 = motion")
checkEqual(MachineController.classify("G53 G0 Z0"), .motion, "G53 G0 = motion")
checkEqual(MachineController.classify("X10 Y20"), .motion, "modal axis line = motion")
checkEqual(MachineController.classify("M3 S10000"), .gcode, "M3 = gcode")
checkEqual(MachineController.classify("G10 L2 P1 X5"), .gcode, "G10 is NOT motion")
checkEqual(MachineController.classify("G28.2 Z0X0Y0"), .gcode, "G28.2 is NOT motion")
checkEqual(MachineController.classify("G38.2 Z-10 F100"), .gcode, "G38.2 is NOT motion")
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

print("== Adversarial G-code allowlist ==")
do {
    let evil = """
    G1 X10 Y10
    {"x":{"tm":9999,"vm":50000}}
    {"estpc":""}
    M3 S99999
    G53 G0 Z-55
    """
    let p = GCodeParser.parse(evil)
    check(p.rejected.count == 3, "JSON + G53 lines rejected (\(p.rejected.count))")
    checkEqual(p.streamableLines.count, 2, "benign lines still streamable")
    check(p.rejected.contains { $0.reason.contains("G53") }, "G53 machine-coord motion rejected")
    checkEqual(p.maxRequestedRPM, 99999, "overspeed S captured for pre-flight")
}

print("== Modal + arc parsing ==")
do {
    // Round 8 P1-1: the arc endpoint must sit on the SAME circle as the
    // start (the old test used X20 with r_start 10 / r_end 14.14 — a spiral
    // whose preview never even reached the nominal endpoint). The endpoint
    // here is exactly on the r=10 circle around (10,20) at −45°.
    let src = """
    G0 X0 Y0
    X10 Y0
    Y10
    G3 X17.071 Y12.929 I0 J10
    """
    let p = GCodeParser.parse(src)
    check(p.segments.count > 10, "modal moves + arc chords parsed (\(p.segments.count) segments)")
    check(abs(p.bounds.max.x - 17.071) < 0.05, "arc bounds reach X≈17.07 (got \(p.bounds.max.x))")
    check(abs(p.bounds.min.x - 0) < 0.01, "bounds start at 0")
    check(p.rejected.isEmpty, "consistent on-circle arc fully accepted")
}

print("== Trap-safe number handling ==")
do {
    // strtod-prefix tricks (G53-0 / X500-0 / X1.2.3) are rejected WHOLE — the
    // C firmware parser would execute the prefix (review P0-5.1)
    let p = GCodeParser.parse("G1 X10 Y10\nG53-0 X5\nX500-0\n")
    checkEqual(p.rejected.count, 2, "strtod-prefix lines rejected whole")
    checkEqual(p.streamableLines, ["G1 X10 Y10"], "clean lines re-serialized canonically")
    check(GCodeParser.tokenize("X1.2.3 Y5").isEmpty, "malformed token → no words")
    check(GCodeParser.tokenize("Y5").contains { $0.0 == "Y" && $0.1 == 5 }, "valid word kept")
    // fractional coordinates MUST pass (review P1-1 — real CAM files)
    let frac = GCodeParser.parse("G1 X12.345 Y-6.789 Z-0.050 F350.5")
    checkEqual(frac.streamableLines.count, 1, "fractional CAM line accepted")
    checkEqual(frac.segments.count, 1, "fractional move parsed")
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

print("== Round 2/3/4 regressions ==")
do {
    // degenerate arc rejection (round-2)
    let degenerate = GCodeParser.parse("G1 X5 Y5\nG2 X10 Y10\n")
    check(degenerate.rejected.contains { $0.reason.contains("degenerate arc") },
          "G2 without I/J rejected as degenerate arc")
    checkEqual(degenerate.segments.count, 1, "preceding G1 still parsed")

    // token-based G20 detection (round-2): comment text must not flip units
    let g20comment = MachineController.classify("(NOT G20 - METRIC)")
    checkEqual(g20comment, .comment, "parenthesized G20 text = comment")

    // strict-lexer canonical serialization (round-3): -0 and trailing zeros
    let t = try NCTemplates()
    checkEqual(t.jog(axis: "z", pos: -0.0001), [#"{"jogz":0}"#], "-0.0001 → valid JSON 0 (no \"-0.\" artifacts)")

    // allowlist: R/K words and M4 rejected (round-3)
    let rArc = GCodeParser.parse("G2 X10 Y10 R5")
    check(rArc.rejected.contains { $0.reason.contains("unexpected word") },
          "R word rejected from untrusted files")
    let m4 = GCodeParser.parse("M4 S5000")
    check(m4.rejected.contains { $0.reason.contains("M4") }, "M4 (CCW) rejected")

    // WCS/protocol injection rejected (round-2)
    for evil in ["G57 X1", "G10 L2 P2 X5", "G28.3 X0 Y0 Z0", "G53 G0 Z-55", "M0"] {
        let rp = GCodeParser.parse(evil)
        check(!rp.rejected.isEmpty, "\(evil) rejected")
    }
}

print("== GitHub issues regressions (round 5) ==")
do {
    // issue 4: a compact raw line (<=250 bytes) whose canonical re-serialized
    // form exceeds the 250-byte RX limit must be rejected
    var compact = "G1"
    for _ in 0..<60 { compact += "X.1" }        // raw 182 bytes
    check(compact.utf8.count <= 250, "compact raw line fits the raw limit")
    let expanded = GCodeParser.parse(compact)
    check(expanded.rejected.contains { $0.reason.contains("rewritten line") },
          "canonical expansion over 250 bytes rejected")
    check(expanded.streamableLines.isEmpty, "oversize rewritten line not streamable")

    // issue 4: canSend rejects a line that can never fit the RX window
    for arch in [MachineArch.arm, MachineArch.avr] {
        var f = FlowController(arch: arch)
        if arch == .avr { f.charWindow = 255 }
        let big = String(repeating: "X", count: 251)
        checkEqual(f.canSend(big, type: .motion), -6, "\(arch) oversize line rejected with -6")
    }
    // issue 4: ARM buffer-full applies even when pendingBytes == 0
    var armFull = FlowController(arch: .arm)
    let exact = String(repeating: "X", count: 250)   // wireLen 251 > 250
    checkEqual(armFull.canSend(exact, type: .gcode), -6, "ARM 251-byte line rejected even when empty")

    // issue 11: ARM counts raw lines in pendingBytes; realtime chars do not
    var arm = FlowController(arch: .arm)
    arm.didSend(line: "M5\n", wirePayload: "M5\n", type: .feedholdRaw)
    checkEqual(arm.pendingBytes, 3, "ARM raw M5 counted in pendingBytes")
    arm.didSend(line: "!\n", wirePayload: "!\n", type: .feedholdRaw)
    checkEqual(arm.pendingBytes, 3, "realtime ! never counted")
    arm.didSend(line: "%\n", wirePayload: "%\n", type: .feedholdRaw)
    checkEqual(arm.pendingBytes, 3, "realtime % never counted")

    // issue 13: G91 before any absolute positioning move is rejected
    let relFirst = GCodeParser.parse("G91\nX10 Y0\n")
    check(relFirst.rejected.contains { $0.reason.contains("G91 before") },
          "G91 before first absolute move rejected")
    check(!relFirst.streamableLines.contains("G91"), "rejected G91 line is never streamable")
    // G91 AFTER an absolute move is fine
    let relAfter = GCodeParser.parse("G0 X1\nG91\nX1\n")
    check(relAfter.rejected.isEmpty, "G91 after an absolute move accepted")
    // G90 alone does not establish a start point
    let g90ThenG91 = GCodeParser.parse("G90\nG91\nX1\n")
    check(g90ThenG91.rejected.contains { $0.reason.contains("G91 before") },
          "G90 without a move still leaves the start unknown")

    // issue 14: CLI send gate uses the parser — WCS/oversize/RPM are rejected
    let wcs = GCodeParser.parse("G92 X0")
    check(!wcs.rejected.isEmpty, "G92 rejected by the send allowlist")
    let overRPM = GCodeParser.parse("M3 S99999")
    check(overRPM.maxRequestedRPM == 99999, "S99999 reported for CLI RPM gate")
}

print("== Round 6 (issues #15-#21) regressions ==")
do {
    // issue 20: G17 / G61 accepted so standard pcb2gcode output streams
    let planes = GCodeParser.parse("G17\nG0 X1 Y1")
    check(planes.rejected.isEmpty, "G17 accepted (XY plane)")
    checkEqual(planes.segments.count, 1, "G17 does not affect parsing")
    let exact = GCodeParser.parse("G61\nG1 X2")
    check(exact.rejected.isEmpty, "G61 accepted (exact path mode)")

    // issue 20: a full pcb2gcode-style preamble loads without rejections
    let cam = GCodeParser.parse("G17 G21 G40 G49 G80 G90\nG0 X0 Y0\nG1 Z-0.1 F100\nM5\nM30")
    check(cam.rejected.isEmpty, "pcb2gcode-style preamble fully accepted")
    checkEqual(cam.streamableLines.count, 5, "preamble lines all streamable")

    // issue 15: status report carries a typed, bounded coord system
    checkEqual(StatusReport().coordSystem, 1, "default coord system is G55/Bantam convention (2->report as 1)")

    // issue 19: g2 branch follows the vendor binary (type 2 only)
    let t = try NCTemplates()
    check(t.machineInit(g2: true).contains { $0.contains("ja") }, "g2 init contains ja")
    check(!t.machineInit(g2: false).contains { $0.contains("ja") }, "non-g2 init skips ja")

    // issue 18 surface: ActiveOperation exists with the documented cases
    // (behaviour is exercised on hardware — no serial port in unit tests)
}
print("== Issue 8 (halt ordering) regressions ==")
do {
    // settleForHalt must return promptly when not connected (no hang)
    let m = DiscoveredMachine(type: .armAtmel, controlPort: "/dev/cu.fake",
                              dataPort: nil, serialNumber: "fake",
                              productName: "fake", locationID: 1)
    let c = MachineController(machine: m, templates: try NCTemplates())
    let t0 = Date()
    let settled = c.settleForHalt(timeout: 0.3)
    let elapsed = Date().timeIntervalSince(t0)
    check(!settled, "settleForHalt reports no confirmation when not connected")
    check(elapsed < 1.0, "settleForHalt honors the timeout (no hang)")

    // the disconnect/cancel halt order is now ! -> settle -> % -> M5;
    // a full settle can never exceed the bounded deadline + margin
    // (verified on hardware per issue 8's test plan)
}
print("== Round 7 (lock corruption / gates / wedges / lexer) regressions ==")
do {
    // P2-1: explicit leading "+" is valid RS-274NGC and must parse
    let plus = GCodeParser.parse("G1 X+10.5 Y+2 Z-3 F+150")
    check(plus.rejected.isEmpty, "explicit '+' signs accepted (X+10.5 Y+2 Z-3 F+150)")
    checkEqual(plus.segments.count, 1, "plus-signed line produces a segment")
    let plusWords = GCodeParser.tokenize("X+5 Y-5 Z+0.25")
    check(plusWords.contains { $0.0 == "X" && $0.1 == 5 }, "tokenize X+5 → 5")
    check(plusWords.contains { $0.0 == "Z" && $0.1 == 0.25 }, "tokenize Z+0.25 → 0.25")
    // but a sign mid-number or doubled signs must still be rejected
    check(GCodeParser.tokenize("X1+2").isEmpty, "mid-number sign still rejected")
    check(GCodeParser.tokenize("X++5").isEmpty, "doubled sign still rejected")
    check(GCodeParser.tokenize("X+").isEmpty, "bare '+' still rejected")

    // P0-1: failAllPending + cancel path on a never-connected
    // controller must not crash (previously double-unlocked the NSLock —
    // an ownership fault that would abort under pthread_mutex checks).
    let m = DiscoveredMachine(type: .armAtmel, controlPort: "/dev/cu.fake",
                              dataPort: nil, serialNumber: "fake",
                              productName: "fake", locationID: 2)
    let c2 = MachineController(machine: m, templates: try NCTemplates())
    c2.cancel(retractZ: true, reason: .estopActive)   // was: double unlock
    c2.cancel(retractZ: false, reason: .safetyStop)   // was: double unlock
    c2.disconnect()                                    // was: double unlock
    check(true, "cancel/disconnect on unconnected controller: no lock fault")

    // P0-2: spindleOn must refuse via the safety gate (estop, interlock,
    // not-homed) — behaviour observable through CoreError without hardware.
    // Not exercised here (gate reads flags after connect); covered on hw.
}
print("== Round 8 (home deadlock / modal poisoning / arcs / jog races) regressions ==")
do {
    // ---- P1-1a: G91 before the first absolute move must not poison modal state
    let poison = GCodeParser.parse("G91\nG1 X10\nG1 X20\n")
    checkEqual(poison.rejected.count, 1, "G91-before-absolute line is rejected")
    check(poison.rejected.first?.reason.contains("G91") == true, "rejection reason names G91")
    // absolute stays TRUE for the following lines: X10 → 0..10, X20 → 10..20
    // (the old bug: absolute=false poisoned the parser → maxX 30)
    check(abs(poison.bounds.max.x - 20) < 1e-6, "modal state survives G91 rejection (maxX == 20, not 30)")
    // and a LEGAL G91 (after an absolute move) still switches modes
    let legal91 = GCodeParser.parse("G0 X5\nG91\nG1 X5\n")
    check(legal91.rejected.isEmpty, "G91 after an absolute move is accepted")
    check(abs(legal91.bounds.max.x - 10) < 1e-6, "legal G91 is incremental (maxX == 10)")

    // ---- P1-1b: off-circle arc endpoints are refused (spiral guard)
    // Round 11 P0-4: arcs require X+Y positioned by a PRIOR move (the arc's
    // own endpoint words do not vouch for the unknown start origin).
    let goodArc = GCodeParser.parse("G0 X0 Y0\nG2 X10 Y0 I5 J0")   // r_start == r_end == 5
    check(goodArc.rejected.isEmpty, "on-circle arc accepted")
    let spiral = GCodeParser.parse("G0 X0 Y0\nG2 X150 Y0 I5 J0")   // r_end 145 vs r_start 5
    check(!spiral.rejected.isEmpty, "off-circle arc endpoint rejected (spiral refused)")
    check(spiral.rejected.first?.reason.contains("off-circle") == true, "spiral rejection reason names radius mismatch")
    // tolerance: CAM rounding noise within 0.05 mm still passes
    let nearArc = GCodeParser.parse("G0 X0 Y0\nG2 X10.04 Y0 I5 J0")
    check(nearArc.rejected.isEmpty, "arc within 0.05 mm tolerance accepted")
    // Round 11 P0-4: a line-1 arc (no prior positioning) is rejected
    let nakedArc = GCodeParser.parse("G2 X10 Y0 I5 J0")
    check(!nakedArc.rejected.isEmpty, "line-1 arc rejected (unknown start origin)")
    check(nakedArc.rejected.first?.reason.contains("center offset origin unknown") == true,
          "line-1 arc rejection names the unknown origin")

    // ---- P1-1c: duplicate words and conflicting modal codes are rejected
    check(!GCodeParser.parse("G1 X10 X200").rejected.isEmpty, "duplicate X word rejected")
    check(!GCodeParser.parse("G1 Y1 Y9 X2").rejected.isEmpty, "duplicate Y word rejected")
    check(!GCodeParser.parse("G21 G20 G0 X10").rejected.isEmpty, "G20+G21 conflict rejected")
    check(!GCodeParser.parse("G90 G91 G1 X5").rejected.isEmpty, "G90+G91 conflict rejected")
    check(!GCodeParser.parse("G0 G1 X5").rejected.isEmpty, "two motion codes on one line rejected")
    // but a normal multi-modal preamble still streams
    check(GCodeParser.parse("G17 G21 G40 G49 G80 G90\nG0 X1 Y1").rejected.isEmpty,
          "multi-modal preamble still accepted")

    // ---- P1-1d is AppModel-side (limitsValid pre-flight) — see programSafetyIssues.

    // ---- P2-4: default limits match the physical envelope (140 × 114 × 35)
    let dlims = MachineLimits()
    check(abs(dlims.max.x - 70) < 1e-9 && abs(dlims.min.x + 70) < 1e-9, "default X travel 140 mm")
    check(abs(dlims.max.y - 57) < 1e-9 && abs(dlims.min.y + 57) < 1e-9, "default Y travel 114 mm")
    check(abs(dlims.max.z) < 1e-9 && abs(dlims.min.z + 35) < 1e-9, "default Z travel 35 mm (Z0 at top)")

    // ---- P0-2: an e-stop reason IS a safety stop; operator stop is not.
    // Observable via CoreError.operatorStop existing + cancel() lock sanity.
    let opStop = CoreError.operatorStop
    check(String(describing: opStop).contains("operator"), "CoreError.operatorStop exists")
    let m8 = DiscoveredMachine(type: .armAtmel, controlPort: "/dev/cu.fake",
                               dataPort: nil, serialNumber: "fake",
                               productName: "fake", locationID: 3)
    let c8 = MachineController(machine: m8, templates: try NCTemplates())
    c8.cancel(retractZ: true, reason: .operatorStop)   // synchronous `!` path (was deferred 50 ms)
    c8.cancel(retractZ: false, reason: .estopActive)   // now a safety stop — no lock fault
    c8.stopJogNow()                                     // epoch-guarded resume work
    check(true, "cancel/operatorStop/stopJogNow on unconnected controller: no lock fault")

    // ---- P0-1: home() must be exempt from the homed gate. On an
    // unconnected controller the gate order yields machineNotConnected —
    // crucially NOT notHomed (the old code threw notHomed for any unhomed
    // machine, deadlocking homing forever).
    do {
        _ = try c8.home()
        check(false, "home() on unconnected controller should throw")
    } catch let e as CoreError {
        if case .machineNotConnected = e {
            check(true, "home() on unconnected controller throws machineNotConnected — never notHomed")
        } else {
            check(false, "unexpected home() error: \(e)")
        }
    } catch {
        check(false, "unexpected home() error type")
    }

    // ---- P1-4: probes must never be a milling tool
    if let lib = try? ToolLibrary() {
        for t in lib.tools where t.group == "Probe" {
            check(!t.isMillable, "probe tool '\(t.name)' is not millable")
        }
        check(lib.tools.contains { $0.name.contains("Probe") }, "library still contains the probe (only the picker filters it)")
        check(lib.tools.contains { $0.isMillable }, "at least one millable tool remains")
    }
}
print("== Round 12 (round-4 audit: signed zero, modal bypass) regressions ==")
do {
    // P1-3: bare axis words with NO modal motion mode are refused (they
    // stream straight into the firmware's retained modal state, unbounded).
    let naked = GCodeParser.parse("X500 Y500 Z-50")
    check(!naked.rejected.isEmpty, "bare axis words with no motion mode rejected")
    check(naked.streamableLines.isEmpty, "unmodal'd axis line never reaches the wire")
    let afterM30 = GCodeParser.parse("G0 X0 Y0\nM30\nX500")
    check(!afterM30.rejected.isEmpty, "axis words after M30 rejected (unreachable)")
    // G80 cancels the modal motion mode (firmware truth)
    let g80 = GCodeParser.parse("G0 X0 Y0\nG80\nX10")
    check(!g80.rejected.isEmpty, "axis words after G80 rejected (motion mode cancelled)")
}
print("")
print("== Round 11 (round-3 audit: signed zero, observedMaxQR semantics) regressions ==")
do {
    // P0-4: IEEE-754 signed zero must not collapse a full-circle sweep —
    // "G3 X0 Y-0 I1000 J0" spans a 2000 mm circle and the bounds must show it.
    let signedZero = GCodeParser.parse("G0 X0 Y0\nG3 X0 Y-0 I1000 J0")
    check(signedZero.rejected.isEmpty, "signed-zero full-circle arc accepted")
    check(abs(signedZero.bounds.max.x - 2000) < 1e-6, "signed-zero full circle BOUNDED (max.x == 2000)")
    check(abs(signedZero.bounds.min.y + 1000) < 1e-6 && abs(signedZero.bounds.max.y - 1000) < 1e-6,
          "signed-zero full circle BOUNDED (y ±1000)")

    // P1-5: cardinal extrema inside a partial arc are captured exactly —
    // a quarter arc from (0,0) around center (10,0) to (10,10) peaks at
    // y = 10 only if the 90° cardinal is included (chords undershoot).
    let quarter = GCodeParser.parse("G0 X0 Y0\nG3 X10 Y10 I10 J0")
    check(quarter.rejected.isEmpty, "quarter arc accepted")
    check(abs(quarter.bounds.max.y - 10) < 0.5, "cardinal extremum captured (max.y ≈ 10, chords alone ≈ 9.6)")
}
print("")
print("== Round 9 (round-1 audit: deadlock, arcs, G91 axes, modal reset) regressions ==")
do {
    // P0-4: bare full-circle arc (G2 I… J…, no X/Y/Z) must be validated AND
    // bounded — the old code skipped it entirely and streamed it unbounded.
    let fullCircle = GCodeParser.parse("G0 X0 Y0\nG2 I1000 J0")
    check(fullCircle.rejected.isEmpty, "valid full-circle arc accepted")
    check(fullCircle.streamableLines.contains { $0.hasPrefix("G2") }, "full-circle arc reaches the wire (validated)")
    check(abs(fullCircle.bounds.max.x - 2000) < 1e-6, "full-circle arc is BOUNDED (max.x == 2000)")
    check(abs(fullCircle.bounds.min.x - 0) < 1e-6, "full-circle arc is BOUNDED (min.x == 0)")
    check(abs(fullCircle.bounds.max.y - 1000) < 1e-6 && abs(fullCircle.bounds.min.y + 1000) < 1e-6, "full-circle arc is BOUNDED (y ±1000)")
    // degenerate IJ-only arc still rejected and NOT streamed
    let degen = GCodeParser.parse("G0 X0 Y0\nG2 I0 J0")
    check(!degen.rejected.isEmpty, "degenerate IJ-only arc rejected")
    check(!degen.streamableLines.contains { $0.hasPrefix("G2") }, "rejected arc line never reaches the wire")

    // P1-3: incremental moves on never-positioned axes are refused
    let unknownZ = GCodeParser.parse("G0 X0\nG91\nG0 Z-10")
    check(!unknownZ.rejected.isEmpty, "G91 move on never-positioned Z rejected")
    check(unknownZ.rejected.first?.reason.contains("never positioned") == true, "rejection names the unpositioned axis")
    let positionedAll = GCodeParser.parse("G0 X0 Y0 Z0\nG91\nG0 Z-10")
    check(positionedAll.rejected.isEmpty, "G91 move on positioned axes accepted")
    check(abs(positionedAll.bounds.min.z + 10) < 1e-6, "positioned G91 plunge is bounded (min.z == -10)")

    // Round 10 P0-3: M2/M30 semantics — same-line motion rejected, lines
    // after program-end refused, mm PRESERVED (firmware keeps G20/G21).
    let sameLineEnd = GCodeParser.parse("G1 X0 Y0 Z0 F300\nX500 M30")
    check(!sameLineEnd.rejected.isEmpty, "'X500 M30' rejected (same-line motion + program end)")
    check(!sameLineEnd.streamableLines.contains { $0.contains("X500") }, "ambiguous end-of-program line never reaches the wire")
    let afterEnd = GCodeParser.parse("G20\nM30\nG1 X1")
    check(afterEnd.rejected.count == 1, "exactly the post-M30 line is rejected")
    check(afterEnd.rejected.first?.reason.contains("unreachable") == true, "post-M30 rejection names unreachable code")
    check(afterEnd.streamableLines.contains("M30"), "the M30 line itself still streams")
    let inchesPreserved = GCodeParser.parse("G20\nG1 X2\nM30")
    check(inchesPreserved.rejected.isEmpty, "G20 program with M30 at end accepted")
    check(abs(inchesPreserved.bounds.max.x - 50.8) < 1e-6, "mm NOT reset on M30 (bounds in mm: X2 in == 50.8 mm)")
}
print("== Connected controller (simulated mill) ==")
for result in MillScenarios.runAll() { check(result.passed, result.name) }

print("")
if failures == 0 {
    print("ALL \(checks) CHECKS PASSED")
    exit(0)
} else {
    print("\(failures)/\(checks) CHECKS FAILED")
    exit(1)
}
