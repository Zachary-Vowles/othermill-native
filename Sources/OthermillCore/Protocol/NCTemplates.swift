import Foundation

/// Loads and renders the extracted `.nc` Mustache templates.
/// The templates are copied verbatim from the original app bundle
/// (`:/nc/*.nc`) into the bundle resources — no hardcoded protocol strings.
public struct NCTemplates {
    public let templates: [String: String]

    public init(bundle: Bundle? = nil) throws {
        let bundle = bundle ?? Bundle.module
        var map: [String: String] = [:]
        let names = ["Jog", "MachineInit", "PostCancel", "ProbeCycleFinish", "ProbeCycleStart",
                     "RefreshStatus", "RequestCoordinates", "RequestSettings", "SetCachedBracket",
                     "SetCachedTool", "SetCachedToolOffset", "SetWorkOrigin"]
        for name in names {
            guard let url = bundle.url(forResource: name, withExtension: "nc", subdirectory: "NC")
                    ?? bundle.url(forResource: name, withExtension: "nc") else {
                throw CoreError.missingResource(name + ".nc")
            }
            map[name] = try String(contentsOf: url, encoding: .utf8)
        }
        templates = map
    }

    public func render(_ name: String, _ vars: Mustache.Context = [:]) -> [String] {
        guard let raw = templates[name] else { return [] }
        return Mustache.render(raw, vars)
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
    }

    // MARK: - Convenience macros (vars mirror the original app)

    /// MachineInit.nc — `g2` true for tinyGType 2 machines only.
    public func machineInit(g2: Bool) -> [String] {
        render("MachineInit", ["g2": .bool(g2)])
    }

    public var refreshStatus: [String] { render("RefreshStatus") }

    public var requestSettings: [String] { render("RequestSettings") }

    public var requestCoordinates: [String] { render("RequestCoordinates") }

    /// Jog.nc — `pos` is an absolute machine-coordinate destination.
    public func jog(axis: String, pos: Double) -> [String] {
        render("Jog", ["axis": .string(axis), "pos": .double(pos)])
    }

    public func setWorkOrigin(coord: Int, x: Double?, y: Double?, z: Double?) -> [String] {
        render("SetWorkOrigin", [
            "coord": .int(coord),
            "x": x.map { .double($0) } ?? .string(""),
            "y": y.map { .double($0) } ?? .string(""),
            "z": z.map { .double($0) } ?? .string("")
        ])
    }

    /// ProbeCycleStart.nc — relative G38.2 probe.
    public func probeCycleStart(axis: String, pos: Double, speed: Double) -> [String] {
        render("ProbeCycleStart", [
            "axis": .string(axis), "pos": .double(pos), "speed": .double(speed)
        ])
    }

    /// ProbeCycleFinish.nc — optional V1 re-probe + retract.
    public func probeCycleFinish(v1ReprobeRetract: Double? = nil, retract: Double? = nil, axis: String = "z") -> [String] {
        var vars: Mustache.Context = ["axis": .string(axis)]
        if let r = v1ReprobeRetract {
            vars["v1ReprobeRetract"] = .double(r)
            vars["pos"] = .double(0)
        }
        if let r = retract { vars["retract"] = .double(r) }
        return render("ProbeCycleFinish", vars)
    }

    public func postCancel(retractZ: Bool) -> [String] {
        render("PostCancel", ["retractZ": .bool(retractZ)])
    }

    public func setCachedToolOffset(_ offset: Double) -> [String] {
        render("SetCachedToolOffset", ["toolOffset": .double(offset)])
    }
}
