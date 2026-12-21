import Foundation

/// Tool library / laminate models matching the embedded JSON files
/// (`default-tools.json`, `default-laminates.json`).
public struct MillingParams: Sendable, Codable {
    public var millVersion: String
    public var xy_feed_rate: Double
    public var z_feed_rate: Double
    public var spindle_speed: Double
    public var stepover: Double
    public var pass_depth: Double
}

public struct ToolProfilePoint: Sendable, Codable {
    public var diameter: Double
    public var length: Double
    public var taper: Double
    public var tip: Double
}

public struct ToolDef: Sendable, Codable {
    public var uuid: String
    public var name: String
    public var flutes: String
    public var group: String
    public var conductive: String?
    public var profile: [[Double]]?
    // Several bundled tools (probe, large end mills) omit "params".
    public var params: [MillingParams]?

    public var flutesInt: Int { Int(flutes) ?? 2 }
    /// Round 8 P1-4: touch probes (group "Probe", 0 flutes) are measuring
    /// tools — they must never appear in a milling-tool picker or feed
    /// pcb2gcode cutting parameters.
    public var isMillable: Bool { group != "Probe" && flutesInt > 0 }
    public func params(forMill version: String) -> MillingParams? {
        params?.first { $0.millVersion == version }
    }
}

public struct LaminateLayer: Sendable, Codable {
    public var material: String
    public var fixed: Double?
    public var float: Double?
}

public struct LaminateSize: Sendable, Codable {
    public var name: String
    public var width: Double
    public var height: Double
    public var depth: Double
}

public struct LaminateDef: Sendable, Codable {
    public var uuid: String
    public var name: String
    public var group: String
    public var layers: [LaminateLayer]
    public var sizes: [LaminateSize]
}

public struct ToolLibrary {
    public let tools: [ToolDef]
    public let laminates: [LaminateDef]

    public init(bundle: Bundle? = nil) throws {
        // Round 9 P2-3: in a signed .app the SwiftPM resource bundle is
        // copied to Contents/Resources/ — Bundle.module's hardcoded .build/
        // fallback only works on the build machine. Prefer the app bundle.
        let b = bundle ?? Bundle.main.resourceURL
            .map { URL(fileURLWithPath: $0.path).appendingPathComponent("OthermillNative_OthermillCore.bundle") }
            .flatMap { Bundle(url: $0) } ?? Bundle.module
        guard let toolsURL = b.url(forResource: "default-tools", withExtension: "json", subdirectory: "Settings")
                ?? b.url(forResource: "default-tools", withExtension: "json"),
              let lamURL = b.url(forResource: "default-laminates", withExtension: "json", subdirectory: "Settings")
                ?? b.url(forResource: "default-laminates", withExtension: "json") else {
            throw CoreError.missingResource("settings JSON")
        }
        tools = try JSONDecoder().decode([ToolDef].self, from: Data(contentsOf: toolsURL))
        laminates = try JSONDecoder().decode([LaminateDef].self, from: Data(contentsOf: lamURL))
    }
}
