import Darwin
import Foundation
import OthermillCore

/// A simulated mill (Type 2, or a V1) on a pseudo-terminal, so the real MachineController
/// can be tested while connected. The behaviour follows Bantam's published g2
/// firmware (github.com/bantamtools/g2_legacy); it is a model of that source,
/// not a recording of real hardware.
final class FakeMill: @unchecked Sendable {
    /// openpty is not thread-safe, and scenarios start at the same time.
    private static let openLock = NSLock()
    private var master: Int32 = -1
    private var slave: Int32 = -1
    private(set) var path = ""
    private let queue = DispatchQueue(label: "fake-mill")
    private var source: DispatchSourceRead!
    private var rx: [UInt8] = []
    private var lastReport: [String: Int] = [:]
    private var motion = 0

    // Firmware state. Read and write it through `sync`.
    var stat = 3, home = 0, safe = 0, spc = 0, momo = 4
    /// cm_hard_alarm: the main loop stops before status reports and commands.
    var shutdown = false
    /// cm.waiting_for_gcode_resume: set by `%`, cleared by M2/M30.
    var waitingForProgramEnd = false
    var moveSeconds = 1.0
    /// Where each probe in turn touches; nil means it reaches the end without contact.
    var contacts: [Double?] = []
    let v1: Bool
    var executed: [String] = []
    var ignored: [String] = []

    init(v1: Bool = false) {
        self.v1 = v1
        var name = [CChar](repeating: 0, count: 256)
        Self.openLock.lock()
        let opened = openpty(&master, &slave, &name, nil, nil)
        Self.openLock.unlock()
        precondition(opened == 0, "openpty failed (errno \(errno))")
        path = String(cString: name)
        var t = termios()
        tcgetattr(slave, &t); cfmakeraw(&t); tcsetattr(slave, TCSANOW, &t)
        source = DispatchSource.makeReadSource(fileDescriptor: master, queue: queue)
        source.setEventHandler { [weak self] in
            guard let self else { return }
            var chunk = [UInt8](repeating: 0, count: 4096)
            let n = read(self.master, &chunk, chunk.count)
            if n > 0 { for b in chunk[0..<n] { self.receive(b) } }
        }
        let fds = [master, slave]
        source.setCancelHandler { fds.forEach { close($0) } }
        source.resume()
    }

    deinit { source.cancel() }

    func sync<T>(_ body: () -> T) -> T { queue.sync(execute: body) }

    /// Changes firmware state and sends the resulting status report.
    func change(_ body: () -> Void) { queue.sync { body(); report() } }

    func send(_ line: String) {
        let bytes = Array((line + "\n").utf8)
        _ = write(master, bytes, bytes.count)
    }

    /// cm_hard_alarm(STAT_LIMIT_SWITCH_HIT): one exception report, then silence.
    func hitLimitSwitch() {
        queue.sync {
            motion += 1; stat = 11; spc = 0; shutdown = true
            send(#"{"er":{"fb":100.19,"st":204,"msg":"Limit switch hit"}}"#)
        }
    }

    private var values: [String: Int] {
        let common = ["stat": stat, "home": home, "momo": momo, "unit": 1]
        // The V1 status report has no spindle, cover or e-stop fields.
        return v1 ? common : common.merging(["safe": safe, "spc": spc, "estp": 0]) { $1 }
    }

    private func json(_ d: [String: Int]) -> String {
        "{" + d.sorted { $0.key < $1.key }.map { "\"\($0.key)\":\($0.value)" }.joined(separator: ",") + "}"
    }

    /// Filtered status report: only the values that changed.
    private func report() {
        guard !shutdown else { return }
        let changed = values.filter { lastReport[$0.key] != $0.value }
        guard !changed.isEmpty else { return }
        lastReport = values
        send("{\"sr\":\(json(changed))}")
    }

    private func receive(_ b: UInt8) {
        guard !shutdown else { return }
        switch b {
        case UInt8(ascii: "!"): if stat == 5 { motion += 1; stat = 6; report() }
        case UInt8(ascii: "~"): if stat == 6 { stat = 3; report() }
        case UInt8(ascii: "%"):
            motion += 1; waitingForProgramEnd = true
            if stat != 2 { stat = 4 }
            spc = 0; momo = 4
            send(#"{"qr":28}"#); report()
        case 0x0A, 0x0D:
            let line = String(decoding: rx, as: UTF8.self), length = rx.count + 1
            rx = []
            if !line.isEmpty { process(line, length) }
        default: rx.append(b)
        }
    }

    private func respond(_ body: String, _ status: Int, _ length: Int) {
        send("{\"r\":\(body),\"f\":[1,\(status),\(length)]}")
        report()
    }

    private func process(_ line: String, _ length: Int) {
        if line.hasPrefix("{") {
            switch line {
            case #"{"sys":null}"#: respond(#"{"sys":{"fb":100.19}}"#, 0, length)
            case #"{"sr":""}"#, #"{"sr":null}"#: respond("{\"sr\":\(json(values))}", 0, length)
            case #"{"qr":""}"#, #"{"qr":null}"#: respond(#"{"qr":28}"#, 0, length)
            case #"{"rx":""}"#: respond(#"{"rx":254}"#, 0, length)
            case #"{"x":null}"#: respond(#"{"x":{"tn":0,"tm":145.6}}"#, 0, length)
            case #"{"y":null}"#: respond(#"{"y":{"tn":0,"tm":119.1}}"#, 0, length)
            case #"{"z":null}"#: respond(v1 ? #"{"z":{"tn":-70,"tm":0}}"# : #"{"z":{"tn":-60.1,"tm":0}}"#, 0, length)
            case #"{"clear":null}"#: if stat == 2 { stat = 3 }; respond("{}", 0, length)
            default: respond("{}", 0, length)
            }
            return
        }
        if stat == 2 { ignored.append(line); return respond("{}", 203, length) }   // STAT_MACHINE_ALARMED
        if line.hasPrefix("(") { return respond("{}", 0, length) }
        let words = line.split(separator: " ").map(String.init)
        let programEnd = words.contains("M30") || words.contains("M2")
        if waitingForProgramEnd && !programEnd {
            ignored.append(line)
            return respond("{}", 3, length)                                         // STAT_NOOP
        }
        waitingForProgramEnd = false
        executed.append(line)
        if programEnd { stat = 4; spc = 0; momo = 4 }
        if words.contains("G80") { momo = 4 }
        if words.contains("M3") { spc = 1 }
        if words.contains("M5") { spc = 0 }
        if words.contains("G28.2") {
            stat = 9; home = 0
            finishMotion(after: 0.6) { self.home = 1; self.stat = 3 }
        } else if words.contains("G38.2") {
            stat = 7
            finishMotion(after: 0.6) {
                self.stat = 3
                let contact = self.contacts.isEmpty ? -20 : self.contacts.removeFirst()
                self.send("{\"prb\":{\"e\":\(contact == nil ? 0 : 1),\"x\":0,\"y\":0,\"z\":\(contact ?? -60)}}")
            }
        } else if words.contains("G0") || words.contains("G1") {
            momo = 1; stat = 5
            finishMotion(after: moveSeconds) { self.stat = 3 }
        }
        respond("{}", 0, length)
    }

    private func finishMotion(after seconds: Double, _ done: @escaping () -> Void) {
        motion += 1
        let current = motion
        queue.asyncAfter(deadline: .now() + seconds) { [weak self] in
            guard let self, self.motion == current else { return }
            done(); self.report()
        }
    }
}
