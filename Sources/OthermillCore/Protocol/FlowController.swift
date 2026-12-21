import Foundation

/// Line classification, mirroring the original app's `OLineType` [BIN].
public enum LineType: Int32, Sendable {
    case gcode = 1          // config / gcode line
    case comment = 2        // comment-only line: written locally, never transmitted
    case motion = 3         // motion line (G0/G1/G2/G3 with axis words)
    case request = 4        // init/status request {"sr":""} etc. (sent with \r by sendInit)
    case feedholdRaw = 5    // "!\n" / "~\n" — always admitted
}

public enum MachineArch: Sendable {
    case avr    // tinyGType 1
    case arm    // tinyGType 2/3
}

/// Admission control + response accounting, mirroring the decompiled
/// `OTinyGWriter` (protocol spec §5.3), with hardware-review corrections:
///  - AVR: sliding window (decrement on send, refill from footers and the
///    `{"r":{"rx":N}}` readback). The 52-byte reserve applies only to short
///    lines so long init JSON can never deadlock an empty buffer.
///  - ARM: `f[]` footers fire when a line is PARSED (not executed), so they
///    refill `pendingBytes` only. Planner credits come exclusively from
///    `{"qr":N}` reports (exact assignment), with `{"qv":1}` enabled at init.
public struct FlowController: Sendable {
    public var arch: MachineArch

    // Character-counting window (AVR): free chars in the machine's RX buffer
    public var charWindow: Int
    // Line-mode window (ARM): bytes sent but not yet parsed by the firmware
    public var pendingBytes: Int
    public var lineCredits: Int     // free planner slots, driven by {"qr":N}
    public var awaitingInitResponse: Bool
    public var killFlag: Bool

    public static let plannerCredits = 28
    public static let charWindowMax = 255
    public static let charWindowReserve = 52
    /// g2core USB_LINE_BUFFER_SIZE is 255 — never have more than ~250 bytes
    /// of unparsed data in flight.
    public static let pendingBytesMax = 250
    public static let motionCreditFloor = 8

    public init(arch: MachineArch) {
        self.arch = arch
        charWindow = arch == .avr ? 0 : Self.charWindowMax
        pendingBytes = 0
        lineCredits = Self.plannerCredits
        awaitingInitResponse = false
        killFlag = false
    }

    public mutating func clearFlowControlState() {
        lineCredits = Self.plannerCredits
        pendingBytes = 0
        awaitingInitResponse = false
    }

    /// `{"r":{"rx":N}}` readback — the AVR's free RX byte count.
    public mutating func processRXReport(_ free: Int) {
        guard arch == .avr else { return }
        charWindow = max(0, min(Self.charWindowMax, free))
    }

    /// True when `payload` is a single-character real-time code (`!`, `~`, `%`)
    /// that the firmware consumes inline without a line buffer.
    static func isRealtimeChar(_ payload: String) -> Bool {
        let t = payload.trimmingCharacters(in: .whitespacesAndNewlines)
        return t.count <= 1 && (t == "!" || t == "~" || t == "%")
    }

    /// Admission check. `line` is the payload WITHOUT the trailing newline;
    /// the newline the writer appends is accounted internally (+1 byte),
    /// matching `f[2] = linelen + 1` on the machine side.
    public mutating func canSend(_ line: String, type: LineType) -> Int {
        if killFlag { return -1 }
        let wireLen = line.utf8.count + 1
        // A line that cannot fit the RX window can NEVER be admitted, no
        // matter how empty the buffer is. Return a dedicated reject code so
        // the caller aborts the stream instead of blocking forever or
        // silently skipping a move (issue 4).
        if type != .feedholdRaw, wireLen > Self.pendingBytesMax { return -6 }
        // ARM: exact byte-boundary test — a line is admitted only if it fits
        // entirely inside the unparsed window (review P0-8.1 / issue 4:
        // applies even when pendingBytes == 0)
        let armBufferFull = pendingBytes + wireLen > Self.pendingBytesMax
        switch type {
        case .feedholdRaw:
            return 0
        case .comment:
            return -5 // handled locally by the caller (never transmitted)
        case .motion:
            if line.isEmpty { return -5 }
            if awaitingInitResponse && pendingBytes > 0 { return -1 }
            if arch == .avr {
                if charWindow < wireLen { return -2 }
                if wireLen <= 200, charWindow - wireLen < Self.charWindowReserve { return -2 }
            } else {
                if lineCredits < Self.motionCreditFloor { return -7 }
                if armBufferFull { return -1 }
            }
            return 0
        case .gcode:
            if line.isEmpty { return -5 }
            if awaitingInitResponse && pendingBytes > 0 { return -1 }
            if arch == .avr {
                if charWindow < wireLen { return -2 }
                if wireLen <= 200, charWindow - wireLen < Self.charWindowReserve { return -2 }
                return 0
            }
            if lineCredits < 5 { return -3 }
            if armBufferFull { return -1 }
            return 0
        case .request:
            if awaitingInitResponse && pendingBytes > 0 { return -1 }
            if arch == .avr {
                if charWindow < wireLen { return -2 }
            } else if armBufferFull {
                return -1
            }
            return 0
        }
    }

    /// Called when `line` (the exact string passed to canSend) is written.
    /// `wirePayload` is what actually went out the port (line + terminator).
    public mutating func didSend(line: String, wirePayload: String, type: LineType) {
        // Realtime chars (`!`, `~`, `%`) never arm the kill-flag and never
        // touch line accounting — the firmware consumes them inline
        // (review P0-2: `stopJogNow`'s `%` must not deadlock the controller).
        if type == .feedholdRaw && Self.isRealtimeChar(wirePayload) {
            return
        }
        if wirePayload.contains("%") {
            clearFlowControlState()
            killFlag = true
            return
        }
        awaitingInitResponse = (type == .request)
        let wireLen = wirePayload.utf8.count
        // Every non-realtime byte sent consumes the window. On ARM this
        // INCLUDES raw lines (M5, M30, {"estpc":""}): the firmware parses
        // them and their footers subtract from pendingBytes, so not counting
        // them made pendingBytes drift low and overrun the 255-byte buffer
        // (issue 11). On AVR the char window already tracks every byte.
        if arch == .avr {
            charWindow = max(0, charWindow - wireLen)
            if type != .feedholdRaw { pendingBytes += wireLen }
        } else {
            pendingBytes += wireLen
        }
        if type == .motion { lineCredits = max(0, lineCredits - 1) }
    }

    /// Footer `f:[protocol, status, linelen]` — fires when the firmware PARSES
    /// the line. Refills the AVR window and ARM pendingBytes; planner credits
    /// are NOT touched here (they come from `{"qr":N}`).
    public mutating func processFooter(protocolVersion: Int, status: Int, processedLength: Int) -> Int {
        // clamp: a fuzzed f[2] must never trap checked arithmetic (review P0-6)
        let credit = min(max(0, processedLength), Self.charWindowMax)
        if credit > 0 {
            if arch == .avr {
                charWindow = min(Self.charWindowMax, charWindow + credit)
            }
            pendingBytes = max(0, pendingBytes - credit)
        }
        awaitingInitResponse = false
        return status
    }

    /// `{"qr":N}` — planner buffers available: EXACT assignment (a low report
    /// must lower the credits, not be ignored).
    public mutating func processQueueReport(buffersAvailable: Int) {
        lineCredits = min(Self.plannerCredits, max(0, buffersAvailable))
    }

    /// Finish the post-`%` flush pause (original: QTimer::singleShot(1000, finishFlush)).
    public mutating func finishFlush() {
        killFlag = false
        clearFlowControlState()
    }
}
