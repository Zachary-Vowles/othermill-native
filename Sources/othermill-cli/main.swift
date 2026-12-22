import Foundation
import OthermillCore

let prog = CommandLine.arguments.first ?? "othermill-cli"

func usage() {
    print("""
    \(prog) — Othermill Pro serial smoke-test tool (Stage A)

    USAGE:
      \(prog) list                         Discover connected Othermill machines
      \(prog) status [--wait <seconds>]    Connect, run MachineInit, print live sr + interlock state
      \(prog) status --watch-spindle       Watch spindle state (spc/sps/stat) until Ctrl-C — issue #8 test
      \(prog) jog --axis <x|y|z> [--delta <mm>] [--target <mm>]   Single-step jog (safe, gated)
      \(prog) home                         Run the guided homing program
      \(prog) probe [--start <mm>] [--dist <mm>] [--speed <mm/min>]  G38.2 Z-probe (default: from -5 to the bottom of travel)
      \(prog) send --line '<gcode>'               One G-code line (JSON is blocked)
      \(prog) monitor                      Connect and print everything until Ctrl-C
      \(prog) spindle <rpm|off>            M3 S<rpm> / M5

    Safety: jogs are refused unless homed, idle, interlock closed, no e-stop.
    """)
}

func findMachine() throws -> DiscoveredMachine {
    let machines = MachineDiscovery.machines()
    guard let m = machines.first else {
        FileHandle.standardError.write("no Othermill machine found (VID 1D50:606D / 0403:FT230X / 03EB:6124)\n".data(using: .utf8)!)
        throw CoreError.notFound
    }
    for m in machines {
        let dataPort = m.dataPort ?? "-"
        print("found: type=\(m.type.rawValue) (\(m.type.label)) control=\(m.controlPort) data=\(dataPort) sn=\(m.serialNumber) name=\(m.productName)")
    }
    return machines[0]
}

func makeController(_ machine: DiscoveredMachine) -> MachineController {
    let templates: NCTemplates
    do {
        templates = try NCTemplates()
    } catch {
        FileHandle.standardError.write("fatal: \(error)\n".data(using: .utf8)!)
        exit(2)
    }
    let c = MachineController(machine: machine, templates: templates)
    c.onLog = { line, received in
        print(received ? "» \(line)" : "« \(line)")
    }
    c.onFlagsChanged = { f in
        var parts: [String] = []
        parts.append(f.connected ? "connected" : "disconnected")
        if f.initializing { parts.append("INITIALIZING") }
        parts.append(f.homed ? "homed" : "NOT-HOMED")
        parts.append(f.interlock ? "⚠️  INTERLOCK OPEN (cover)" : "interlock closed")
        if f.estop { parts.append("🛑 ESTOP") }
        if f.escRebooting { parts.append("ESC rebooting") }
        parts.append(f.idle ? "idle" : "moving")
        print("── " + parts.joined(separator: " │ "))
    }
    c.onStatus = { s in
        print(String(format: "sr: stat=%d mpos=(%.3f, %.3f, %.3f) feed=%.0f spc=%.0f",
                     s.stat.rawValue, s.mpos.x, s.mpos.y, s.mpos.z, s.feed, s.spindleSpeed))
    }
    return c
}

/// Connects and blocks until the init handshake completes (no arbitrary sleeps).
/// Registers the listener BEFORE connecting (no init race) and honors the
/// timeout (review P1-7).
func connectAndWaitInit(_ c: MachineController, timeout: Double = 15) -> Bool {
    let done = DispatchSemaphore(value: 0)
    c.onEventOncePublic("initialized") { done.signal() }
    guard c.connect() else { return false }
    return done.wait(timeout: .now() + timeout) == .success
}

/// Retained for process lifetime — a local DispatchSourceSignal is
/// deallocated by ARC, leaving SIGINT permanently ignored (review P0-3).
var activeSignalSource: DispatchSourceSignal?

/// Safe-halt on Ctrl-C for any motion/spindle subcommand.
func installSignalHalt(_ c: MachineController) {
    signal(SIGINT, SIG_IGN)   // BEFORE resume
    let src = DispatchSource.makeSignalSource(signal: SIGINT, queue: .global())
    src.setEventHandler {
        // disconnect() halts, sends M5 and waits for a bounded drain before
        // closing the port (issue 3) — do not exit before the drain.
        c.disconnect()
        exit(130)
    }
    activeSignalSource = src
    src.resume()
}

/// Keep the Mac awake during motion/spindle commands (issue 21) — a sleeping
/// Mac mid-cut is a fire/broken-tool hazard.
func beginSleepAssertion() -> NSObjectProtocol {
    ProcessInfo.processInfo.beginActivity(
        options: [.idleSystemSleepDisabled, .suddenTerminationDisabled],
        reason: "othermill-cli motion")
}
func endSleepAssertion(_ a: NSObjectProtocol) {
    ProcessInfo.processInfo.endActivity(a)
}

let args = Array(CommandLine.arguments.dropFirst())
guard let cmd = args.first else { usage(); exit(0) }

func arg(_ name: String) -> String? {
    guard let i = args.firstIndex(of: name), i + 1 < args.count else { return nil }
    return args[i + 1]
}
func flag(_ name: String) -> Bool { args.contains(name) }

let semaphore = DispatchSemaphore(value: 0)

switch cmd {
case "list", "--help", "-h":
    if cmd == "list" {
        do { _ = try findMachine(); exit(0) } catch { exit(1) }
    } else { usage() }

case "status":
    guard let machine = try? findMachine() else { exit(1) }
    let c = makeController(machine)
    print("connecting + MachineInit…")
    guard connectAndWaitInit(c) else { print("failed to open serial port"); exit(1) }
    // issue #8 verification: watch spc/sps + stat while a cut is halted
    if flag("--watch-spindle") {
        installSignalHalt(c)
        c.onStatus = { s in
            let spc = s.spindleState ?? 0
            let sps = Int(s.spindleSpeed)
            let on = (s.spindleState != nil ? (spc != 0) : (sps > 50))
            // Round 9 P1-5: `%s` in String(format:) expects a C char* —
            // passing a Swift String is undefined behaviour (EXC_BAD_ACCESS).
            let state = (on ? "RUNNING" : "off").padding(toLength: 7, withPad: " ", startingAt: 0)
            print("spindle: \(state) spc=\(spc) sps=\(sps)  (stat=\(s.stat.rawValue) mpos z=\(String(format: "%.3f", s.mpos.z)))")
        }
        print("watching spindle — run Cancel / Quit / Ctrl-C on the other process, then Ctrl-C here")
        dispatchMain()
    }
    print("initialized — live status follows (Ctrl-C to stop)")
    let wait = Double(arg("--wait") ?? "10") ?? 10
    DispatchQueue.global().asyncAfter(deadline: .now() + wait) {
        c.disconnect()
        semaphore.signal()
    }
    semaphore.wait()
    print("done.")

case "monitor":
    guard let machine = try? findMachine() else { exit(1) }
    let c = makeController(machine)
    guard connectAndWaitInit(c) else { print("failed to open serial port"); exit(1) }
    print("monitoring — Ctrl-C to exit")
    signal(SIGINT, SIG_IGN)
    let sigintSrc = DispatchSource.makeSignalSource(signal: SIGINT, queue: .main)
    sigintSrc.setEventHandler {
        c.disconnect()
        exit(0)
    }
    activeSignalSource = sigintSrc   // retained for process lifetime (P2-1)
    sigintSrc.resume()
    dispatchMain()

case "jog":
    guard let machine = try? findMachine() else { exit(1) }
    let c = makeController(machine)
    let axis = (arg("--axis") ?? "x").lowercased()
    guard ["x", "y", "z"].contains(axis) else { print("axis must be x, y or z"); exit(1) }
    let delta = Double(arg("--delta") ?? "1.0") ?? 1.0
    guard delta.isFinite else { print("delta must be finite"); exit(1) }
    let target = arg("--target").flatMap(Double.init)
    if let target, !target.isFinite { print("target must be finite"); exit(1) }
    // wait for init + homed, then jog (review P1-4: jog never connected)
    DispatchQueue.global().async {
        guard connectAndWaitInit(c) else { print("failed to connect or init timed out"); semaphore.signal(); return }
        installSignalHalt(c)
        let sleepActivity = beginSleepAssertion()
        defer { endSleepAssertion(sleepActivity) }
        do {
            if let target {
                print("jog \(axis) → target \(target)")
                try c.jog(axis: axis, toTarget: target)
            } else {
                print("jog \(axis) by \(delta) mm (single step)")
                try c.jogIncremental(axis: axis, delta: delta)
            }
            // Round 11 P2-4/P1-7: wait for the move to START (stat lags the
            // enqueue by up to one sr period) then for it to END (bounded).
            var waited = 0.0
            while !c.status.stat.isMoving, waited < 2.0 {
                Thread.sleep(forTimeInterval: 0.1)
                waited += 0.1
            }
            waited = 0.0
            while c.status.stat.isMoving, waited < 30 {
                Thread.sleep(forTimeInterval: 0.2)
                waited += 0.2
            }
            c.disconnect()
        } catch {
            print("jog refused: \(error)")
            c.disconnect()   // Round 11 P2-4: never leave the port open on refusal
        }
        semaphore.signal()
    }
    semaphore.wait()

case "home":
    guard let machine = try? findMachine() else { exit(1) }
    let c = makeController(machine)
    DispatchQueue.global().async {
        guard connectAndWaitInit(c) else { print("failed to connect or init timed out"); semaphore.signal(); return }
        installSignalHalt(c)
        let sleepActivity = beginSleepAssertion()
        defer { endSleepAssertion(sleepActivity) }
        print("homing…")
        do {
            try c.home {
                print("homing cycle complete (homed flag set)")
                Thread.sleep(forTimeInterval: 1.0)
                c.disconnect()
                semaphore.signal()
            }
        } catch {
            print("home refused: \(error)")
            c.disconnect()   // Round 11 P2-4: never leave the port open on refusal
            semaphore.signal()
        }
    }
    // Round 9 P1-5 / Round 10 P2-5: a homing alarm or disconnect never
    // fires the completion — wait bounded, then HALT before exiting.
    let homeTimeout = Double(arg("--timeout") ?? "120") ?? 120
    if semaphore.wait(timeout: .now() + homeTimeout) == .timedOut {
        print("home timed out after \(Int(homeTimeout))s — halting the machine; check it (alarm? switches?)")
        c.disconnect()
    }

case "probe":
    guard let machine = try? findMachine() else { exit(1) }
    let c = makeController(machine)
    let startZRaw = arg("--start") ?? "-5"
    let speedRaw = arg("--speed") ?? "100"
    guard let start = Double(startZRaw), start.isFinite,
          let speed = Double(speedRaw), speed.isFinite else {
        print("probe parameters must be finite numbers"); exit(1)
    }
    let requestedDist = arg("--dist").map { Double($0) ?? .nan }
    if let requestedDist, !requestedDist.isFinite {
        print("probe parameters must be finite numbers"); exit(1)
    }
    DispatchQueue.global().async {
        guard connectAndWaitInit(c) else { print("failed to connect or init timed out"); semaphore.signal(); return }
        installSignalHalt(c)
        let sleepActivity = beginSleepAssertion()
        defer { endSleepAssertion(sleepActivity) }
        // By default, probe down to the end of this machine's own travel: a
        // fixed distance is refused wherever Z is shorter than that.
        let dist = requestedDist ?? (c.limits.min.z - start)
        print("probing Z from \(start) mm, dist \(dist), speed \(speed)…")
        c.probeZ(startZ: start, distance: dist, speed: speed) { result in
            switch result {
            case .success(let z): print(String(format: "probe success: Z touch at %.3f (machine coords)", z))
            case .failure(let e): print("probe failed: \(e)")
            }
            Thread.sleep(forTimeInterval: 1.0)
            c.disconnect()
            semaphore.signal()
        }
    }
    // Round 11 P2-4: bounded wait — a lost prb report must not hang the CLI
    // forever (the controller's own probe watchdog fails the completion, so
    // 5 min covers the longest legal probe). Round 12 P2-2: disconnect on
    // timeout.
    if semaphore.wait(timeout: .now() + 300) == .timedOut {
        print("probe timed out")
        c.disconnect()
    }

case "spindle":
    guard let machine = try? findMachine() else { exit(1) }
    let c = makeController(machine)
    let what = args.count > 1 ? args[1] : "off"
    if let rpm = Int(what), rpm <= 0 {
        print("rpm must be positive"); exit(1)
    }
    DispatchQueue.global().async {
        guard connectAndWaitInit(c) else { print("init failed"); semaphore.signal(); return }
        installSignalHalt(c)
        let sleepActivity = beginSleepAssertion()
        defer { endSleepAssertion(sleepActivity) }
        if let rpm = Int(what) {
            print("spindle on @ \(rpm) rpm")
            do { try c.spindleOn(rpm: rpm) } catch {
                print("spindle refused: \(error)")
                c.disconnect()
                semaphore.signal()
                return
            }
            Thread.sleep(forTimeInterval: 3.0)
            print("spindle off")
            c.spindleOff()
        } else {
            c.spindleOff()
        }
        Thread.sleep(forTimeInterval: 1.0)
        c.disconnect()
        semaphore.signal()
    }
    semaphore.wait()

case "send":
    guard let machine = try? findMachine() else { exit(1) }
    let c = makeController(machine)
    guard var line = arg("--line") else { print("need --line"); exit(1) }
    if line.contains("{") || line.contains("}") {
        print("send is for single G-code lines — JSON control is blocked"); exit(1)
    }
    let sendSleep = beginSleepAssertion()
    // Same untrusted-file allowlist the app uses (issue 14): reject WCS,
    // G28.3/G92, protocol chars, oversize lines, and RPMs above the machine
    // limit. --unsafe is an explicit developer override.
    var parsedBounds: (min: SIMD3<Double>, max: SIMD3<Double>)? = nil
    if !flag("--unsafe") {
        let parsed = GCodeParser.parse(line)
        if !parsed.rejected.isEmpty {
            print("refused: \(parsed.rejected.map { $0.reason }.joined(separator: "; ")) — pass --unsafe to override")
            exit(1)
        }
        if parsed.maxRequestedRPM > c.maxRPM {
            print("refused: S\(parsed.maxRequestedRPM) exceeds this machine's \(c.maxRPM) RPM limit — pass --unsafe to override")
            exit(1)
        }
        guard !parsed.streamableLines.isEmpty else {
            print("refused: nothing streamable"); exit(1)
        }
        // stream the canonical re-serialized line, never the raw input
        line = parsed.streamableLines.joined(separator: "\n")
        parsedBounds = parsed.bounds
    }
    DispatchQueue.global().async {
        guard connectAndWaitInit(c) else { print("init failed"); semaphore.signal(); return }
        installSignalHalt(c)
        // Travel-limit bounds check (issue 20, Round 8 P2-3): runs AFTER
        // connectAndWaitInit — limitsValid is always false pre-connect, so
        // the old pre-connect check was dead code and never ran.
        if let b = parsedBounds {
            guard c.limitsValid else {
                print("refused: machine travel limits not loaded — cannot bounds-check. Pass --unsafe to override")
                Thread.sleep(forTimeInterval: 1.0)
                c.disconnect(); endSleepAssertion(sendSleep); semaphore.signal()
                return
            }
            let lims = c.limits
            // Round 9 P1-5: bounds are in the WORK frame — convert to
            // machine frame with the live work origin (mpos − pos, falling
            // back to ofs) before comparing against machine travel.
            let s = c.status
            let w = SIMD3<Double>(
                s.raw["posx"] != nil ? s.mpos.x - s.pos.x : (s.raw["ofsx"] ?? 0),
                s.raw["posy"] != nil ? s.mpos.y - s.pos.y : (s.raw["ofsy"] ?? 0),
                s.raw["posz"] != nil ? s.mpos.z - s.pos.z : (s.raw["ofsz"] ?? 0))
            let (bmin, bmax) = (b.min + w, b.max + w)
            if bmax.x > lims.max.x || bmin.x < lims.min.x ||
               bmax.y > lims.max.y || bmin.y < lims.min.y ||
               bmax.z > lims.max.z || bmin.z < lims.min.z {
                print(String(format: "refused: toolpath bounds exceed machine travel (X %.1f…%.1f, Y %.1f…%.1f, Z %.1f…%.1f) — pass --unsafe to override",
                             bmin.x, bmax.x, bmin.y, bmax.y, bmin.z, bmax.z))
                Thread.sleep(forTimeInterval: 1.0)
                c.disconnect(); endSleepAssertion(sendSleep); semaphore.signal()
                return
            }
        }
        // Round 9 P1-5: stream the canonical lines as INDIVIDUAL entries —
        // joining them into one newline-joined string made the whole
        // program a single flow-control credit and corrupted accounting.
        let linesToSend = line.components(separatedBy: "\n").filter { !$0.isEmpty }
        c.runProgram(linesToSend) { result in
            print("send result: \(result)")
            Thread.sleep(forTimeInterval: 1.0)
            c.disconnect()
            endSleepAssertion(sendSleep)
            semaphore.signal()
        }
    }
    semaphore.wait()

case "clear-alarm":
    // Round 9 P1-8: soft-alarm reset ({"clear":null}) — an operator path
    // to clear a latched alarm after fixing the cause, then re-home.
    guard let machine = try? findMachine() else { exit(1) }
    let c = makeController(machine)
    DispatchQueue.global().async {
        guard connectAndWaitInit(c) else { print("failed to connect or init timed out"); semaphore.signal(); return }
        installSignalHalt(c)
        do {
            try c.clearAlarm()
            print("alarm cleared — re-home before any motion")
        } catch {
            print("clear refused: \(error)")
        }
        Thread.sleep(forTimeInterval: 1.0)
        c.disconnect()
        semaphore.signal()
    }
    if semaphore.wait(timeout: .now() + 30) == .timedOut {
        print("timed out")
        c.disconnect()
    }

default:
    usage()
    exit(1)
}
