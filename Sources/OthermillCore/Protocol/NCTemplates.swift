import Foundation

/// Loads and renders the extracted `.nc` Mustache templates.
/// The templates are copied verbatim from the original app bundle
/// (`:/nc/*.nc`) into the bundle resources — no hardcoded protocol strings.
public struct NCTemplates {
    public let templates: [String: String]

    public init(bundle: Bundle? = nil) throws {
        // Round 9 P2-3: prefer the app-bundle copy of the resource bundle
        // (Contents/Resources/) — Bundle.module's hardcoded .build/ path
        // only resolves on the build machine.
        let bundle = bundle ?? Bundle.main.resourceURL
            .map { URL(fileURLWithPath: $0.path).appendingPathComponent("OthermillNative_OthermillCore.bundle") }
            .flatMap { Bundle(url: $0) } ?? Bundle.module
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

    /// SetWorkOrigin — G10 L2 with only the axes provided.
    /// Built directly (not from the template): `SetWorkOrigin.nc` cannot express
    /// optional axis words, and bare `X Y Z` tokens are a G-code syntax error.
    public func setWorkOrigin(coord: Int, x: Double?, y: Double?, z: Double?) -> [String] {
        var parts = ["G10 L2 P\(coord)"]
        if let x { parts.append("X\(fmt(x))") }
        if let y { parts.append("Y\(fmt(y))") }
        if let z { parts.append("Z\(fmt(z))") }
        guard parts.count > 1 else { return [] }
        return [parts.joined(separator: " ")]
    }

    private func fmt(_ d: Double) -> String {
        guard d.isFinite else { return "0" }
        if d == d.rounded(.towardZero) && abs(d) < 1e15 { return String(Int(d)) }
        return String(format: "%.3f", d)
            .replacingOccurrences(of: #"(\.\d*?)0+$"#, with: "$1", options: .regularExpression)
            .replacingOccurrences(of: #"\.$"#, with: "", options: .regularExpression)
            .replacingOccurrences(of: "^-0$", with: "0", options: .regularExpression)
    }

    /// ProbeCycleStart.nc — relative G38.2 probe.
    public func probeCycleStart(axis: String, pos: Double, speed: Double) -> [String] {
        render("ProbeCycleStart", [
            "axis": .string(axis), "pos": .double(pos), "speed": .double(speed)
        ])
    }

    /// ProbeCycleFinish.nc — optional V1 re-probe + retract.
    /// `pos` is the RELATIVE probe distance reused for the slow V1 re-probe
    /// (G38.2 with a zero-distance target is a no-op/error in G91).
    public func probeCycleFinish(v1ReprobeRetract: Double? = nil, retract: Double? = nil,
                                 axis: String = "z", pos: Double? = nil) -> [String] {
        var vars: Mustache.Context = ["axis": .string(axis)]
        if let r = v1ReprobeRetract {
            vars["v1ReprobeRetract"] = .double(r)
            vars["pos"] = .double(pos ?? 0)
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
