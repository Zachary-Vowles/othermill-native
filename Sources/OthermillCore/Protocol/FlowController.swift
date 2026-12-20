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

/// Admission control + response accounting, faithful to the decompiled
/// `OTinyGWriter` behavior (protocol spec §5.3).
public struct FlowController: Sendable {
    public var arch: MachineArch

    // Character-counting window (AVR)
    public var charWindow: Int      // free chars in machine RX buffer
    // Line-mode window (ARM)
    public var pendingBytes: Int    // bytes sent but not yet processed
    public var lineCredits: Int     // motion look-ahead credits, 28 total
    public var awaitingInitResponse: Bool
    public var killFlag: Bool

    public static let plannerCredits = 28
    public static let charWindowMax = 255
    public static let charWindowReserve = 52
    public static let pendingBytesMax = 1000 // app checks < 1001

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

    /// Whether `line` may be transmitted now. Returns an advisory negative
    /// "wait" code or 0 when admitted (codes mirror the original enum).
    public mutating func canSend(_ line: String, type: LineType) -> Int {
        if killFlag { return -1 }
        switch type {
        case .feedholdRaw:
            return 0
        case .comment:
            return -5 // handled locally by the caller (didWriteLine, not transmitted)
        case .motion:
            if line.isEmpty { return -5 }
            if awaitingInitResponse && pendingBytes > 0 { return -1 }
            if lineCredits < Self.plannerCredits { return -7 }
            if pendingBytes >= Self.pendingBytesMax { return -1 }
            return 0
        case .gcode:
            if line.isEmpty { return -5 }
            if lineCredits < 5 { return -3 }
            if awaitingInitResponse && pendingBytes > 0 { return -1 }
            if arch == .avr {
                if charWindow < Self.charWindowMax,
                   charWindow - line.utf8.count < Self.charWindowReserve {
                    return -2
                }
                return killFlag ? -1 : 0
            }
            if pendingBytes >= Self.pendingBytesMax { return -1 }
            return 0
        case .request:
            if awaitingInitResponse && pendingBytes > 0 { return -1 }
            if arch == .arm && pendingBytes >= Self.pendingBytesMax { return -1 }
            if arch == .avr {
                if charWindow < Self.charWindowMax,
                   charWindow - line.utf8.count < Self.charWindowReserve {
                    return -2
                }
            }
            return 0
        }
    }

    /// Called when a line has actually been written to the port.
    public mutating func didSend(_ line: String, type: LineType) {
        if line.contains("%") {
            // flush boundary: dumps buffers and re-arms after 1 s in the app
            clearFlowControlState()
            killFlag = true
            return
        }
        awaitingInitResponse = (type == .request)
        guard type != .feedholdRaw else { return }
        pendingBytes += line.utf8.count
        if type == .motion { lineCredits -= 1 }
    }

    /// Called when a footer `f:[protocol, status, linelen]` arrives.
    /// `status` is returned for propagation (mirrors processResponseFlags).
    public mutating func processFooter(protocolVersion: Int, status: Int, processedLength: Int) -> Int {
        if protocolVersion != 1 {
            // "mismatched protocol version error" — warn, continue
        }
        if processedLength > 0 {
            if arch == .avr {
                charWindow = min(Self.charWindowMax, charWindow + processedLength)
            }
            pendingBytes = max(0, pendingBytes - processedLength)
            lineCredits = min(Self.plannerCredits, lineCredits + 1)
        }
        awaitingInitResponse = false
        return status
    }

    /// `{"qr":<buffers>}` restores motion credits directly.
    public mutating func processQueueReport(buffersAvailable: Int) {
        lineCredits = min(Self.plannerCredits, max(lineCredits, buffersAvailable))
    }
}
