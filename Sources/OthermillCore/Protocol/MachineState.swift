import Foundation

public enum CoreError: Error, CustomStringConvertible {
    case missingResource(String)
    case machineNotConnected
    case notFound
    case interlockOpen
    case estopActive
    case safetyStop
    case notHomed
    case unsupported(String)
    case serial(String)

    public var description: String {
        switch self {
        case .missingResource(let r): return "missing resource: \(r)"
        case .machineNotConnected: return "machine not connected"
        case .notFound: return "no machine found"
        case .interlockOpen: return "interlock circuit broken (cover open)"
        case .estopActive: return "e-stop active"
        case .safetyStop: return "safety stop (cover open or e-stop)"
        case .notHomed: return "machine not homed"
        case .unsupported(let s): return "unsupported: \(s)"
        case .serial(let s): return "serial error: \(s)"
        }
    }
}

/// Combined `stat` values (§3.1 of the protocol spec).
public enum CombinedState: Int, Sendable {
    case initializing = 0, ready = 1, alarm = 2, stop = 3, end = 4
    case run = 5, hold = 6, probe = 7, cycle = 8, homing = 9, jog = 10, shutdown = 11
    public var isMoving: Bool { self == .run || self == .hold || self == .probe ||
                                self == .cycle || self == .homing || self == .jog }
}

/// Machine connection state flags — mirrors `OMachineState` [BIN].
public struct MachineFlags: Sendable, Equatable {
    public var connected = false
    public var initializing = false
    public var homed = false
    public var interlock = false      // true = interlock circuit BROKEN (cover open)
    public var estop = false
    public var escRebooting = false
    public var alarmed = false        // stat == .alarm or .shutdown (blocks motion)
    public var idle = true

    public init() {}

    public var safeToMove: Bool {
        connected && !initializing && homed && !interlock && !estop && !escRebooting &&
        !alarmed && !idleIsMoving
    }
    private var idleIsMoving: Bool { !idle }
}

/// Position readout in machine coordinates.
public struct MachinePosition: Sendable, Equatable {
    public var x: Double = 0
    public var y: Double = 0
    public var z: Double = 0

    public init() {}
    public init(x: Double, y: Double, z: Double) { self.x = x; self.y = y; self.z = z }
}

/// Soft limits read from the axis config objects.
public struct MachineLimits: Sendable {
    public var min = MachinePosition(x: -110, y: -75, z: -55)
    public var max = MachinePosition(x: 110, y: 75, z: 35)
    public init() {}
}

/// Parsed sr report + safety fields.
public struct StatusReport: Sendable {
    public var stat: CombinedState = .initializing
    public var mpos = MachinePosition()
    public var pos = MachinePosition()
    public var feed: Double = 0
    public var spindleSpeed: Double = 0
    /// Spindle CONTROL state from `sr.spc` (0 = off, 1 = CW, 2 = CCW) — nil
    /// when the profile omits it (review P1-5).
    public var spindleState: Int?
    /// Active WCS from `sr.coor` (1–6 → G54–G59, 0 = G53) — parsed BOUNDED so
    /// a corrupted frame can never reach an `Int(...)` conversion (issue 15).
    public var coordSystem: Int = 1
    public var homedFlags: UInt = 0
    public var raw: [String: Double] = [:]
    public init() {}
}
