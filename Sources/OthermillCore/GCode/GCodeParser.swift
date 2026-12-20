import Foundation

/// Parsed motion segment for 3D preview.
public struct ToolpathSegment: Sendable {
    public var from: SIMD3<Double>
    public var to: SIMD3<Double>
    public var rapid: Bool      // G0 → rapid (different color)
    public var line: Int
}

public struct ParsedProgram: Sendable {
    public var segments: [ToolpathSegment] = []
    public var spindleOnLines: [(line: Int, rpm: Int)] = []
    public var bounds: (min: SIMD3<Double>, max: SIMD3<Double>) = (SIMD3(0, 0, 0), SIMD3(0, 0, 0))
    public var lineCount = 0
    /// Only lines that should be streamed (comments/blank lines dropped upstream too).
    public var streamableLines: [String] = []
}

/// Minimal G-code interpreter for toolpath preview + streaming prep.
/// Supports G0/G1/G2/G3 (IJ arc form), G90/G91, G20/G21, G53, M3/M5.
public enum GCodeParser {
    public static func parse(_ text: String) -> ParsedProgram {
        var p = ParsedProgram()
        var pos = SIMD3<Double>(0, 0, 0)
        var absolute = true
        var mm = true
        var machineCoords = false   // G53 prefix
        var feed = 0.0

        func coord(_ raw: Double, axis: Int) -> Double {
            if machineCoords { return raw }
            if absolute { return raw }
            switch axis {
            case 0: return pos.x + raw
            case 1: return pos.y + raw
            default: return pos.z + raw
            }
        }
        func scale(_ v: Double) -> Double { mm ? v : v * 25.4 }

        for (idx, rawLine) in text.components(separatedBy: .newlines).enumerated() {
            p.lineCount = idx + 1
            var line = rawLine
            if let semi = line.firstIndex(of: ";") { line = String(line[..<semi]) }
            // strip (…) comments
            while let o = line.firstIndex(of: "("), let c = line.firstIndex(of: ")"), o < c {
                line.removeSubrange(o...c)
            }
            let t = line.trimmingCharacters(in: .whitespaces)
            if t.isEmpty || t == "%" { continue }
            // stream the stripped command (comments stripped above) so long
            // parenthetical comments cannot overflow the 255-byte RX buffer
            p.streamableLines.append(t)

            let upper = t.uppercased()
            let words = tokenize(upper)

            if upper.contains("G53") { machineCoords = true }
            if words.contains(where: { $0.0 == "G" && ($0.1 == 90) }) { absolute = true }
            if words.contains(where: { $0.0 == "G" && ($0.1 == 91) }) { absolute = false }
            if words.contains(where: { $0.0 == "G" && ($0.1 == 20) }) { mm = false }
            if words.contains(where: { $0.0 == "G" && ($0.1 == 21) }) { mm = true }
            if let f = words.first(where: { $0.0 == "F" })?.1 { feed = f }

            if let s = words.first(where: { $0.0 == "S" })?.1, words.contains(where: { $0.0 == "M" && ($0.1 == 3 || $0.1 == 03) }) {
                p.spindleOnLines.append((idx, Int(s)))
            }

            let motion = words.first { $0.0 == "G" && [0, 1, 2, 3].contains(Int($0.1)) }
            let hasAxis = words.contains { "XYZ" .contains($0.0) }
            guard let m = motion, hasAxis else {
                machineCoords = false
                continue
            }
            var target = pos
            var got = false
            for (letter, value) in words {
                switch letter {
                case "X": target.x = coord(scale(value), axis: 0); got = true
                case "Y": target.y = coord(scale(value), axis: 1); got = true
                case "Z": target.z = coord(scale(value), axis: 2); got = true
                default: break
                }
            }
            if got {
                p.segments.append(ToolpathSegment(from: pos, to: target,
                                                  rapid: Int(m.1) == 0, line: idx))
                pos = target
            }
            // arcs approximated as straight chord for preview bounds (v1)
            machineCoords = false
        }

        var mn = SIMD3(Double.greatestFiniteMagnitude, Double.greatestFiniteMagnitude, Double.greatestFiniteMagnitude)
        var mx = -mn
        for s in p.segments {
            for pt in [s.from, s.to] {
                mn.x = min(mn.x, pt.x); mn.y = min(mn.y, pt.y); mn.z = min(mn.z, pt.z)
                mx.x = max(mx.x, pt.x); mx.y = max(mx.y, pt.y); mx.z = max(mx.z, pt.z)
            }
        }
        if p.segments.isEmpty { mn = SIMD3<Double>(0, 0, 0); mx = SIMD3<Double>(0, 0, 0) }
        p.bounds = (mn, mx)
        return p
    }

    /// Splits a line into (letter, value) words, e.g. "G1 X10.5 F100" → [("G",1),("X",10.5),("F",100)]
    static func tokenize(_ line: String) -> [(Character, Double)] {
        var out: [(Character, Double)] = []
        var letter: Character?
        var num = ""
        for ch in line {
            if ch.isLetter {
                if let l = letter, !num.isEmpty {
                    out.append((l, Double(num) ?? 0))
                    num = ""
                }
                letter = ch
            } else if ch.isNumber || ch == "." || ch == "-" {
                num.append(ch)
            }
        }
        if let l = letter, !num.isEmpty { out.append((l, Double(num) ?? 0)) }
        return out
    }
}
