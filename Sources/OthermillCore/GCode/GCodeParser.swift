import Foundation
import simd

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
    /// Comment-stripped lines safe to stream (see `rejected` for blocked ones).
    public var streamableLines: [String] = []
    /// Lines rejected by the adversarial allowlist (index + text + reason).
    public var rejected: [(index: Int, text: String, reason: String)] = []
    /// Max spindle RPM requested by any M3 S<rpm> word.
    public var maxRequestedRPM: Int = 0
}

/// Minimal G-code interpreter for toolpath preview + streaming prep.
/// Supports G0/G1/G2/G3 (IJ arc form, chord-approximated), G90/G91, G20/G21,
/// G53, M3/M5, modal continuation, and an adversarial allowlist that blocks
/// protocol-injection payloads (JSON config lines, raw control chars, etc.).
public enum GCodeParser {
    /// Characters that must never reach the firmware from an untrusted file:
    /// JSON braces, TinyG query/override chars, feedhold/resume, program %.
    static let forbiddenCharacters: Set<Character> = ["{", "}", "$", "?", "!", "~", "%", "="]

    public static func parse(_ text: String) -> ParsedProgram {
        var p = ParsedProgram()
        var pos = SIMD3<Double>(0, 0, 0)
        var absolute = true
        var mm = true
        var machineCoords = false   // G53 prefix
        var lastMotionMode: Int?    // modal G0–G3 continuation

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
            while let o = line.firstIndex(of: "("), let c = line.firstIndex(of: ")"), o < c {
                line.removeSubrange(o...c)
            }
            let t = line.trimmingCharacters(in: .whitespaces)
            if t.isEmpty || t == "%" { continue }

            // ---- adversarial allowlist (P0-SEC-1) ----
            if t.contains(where: { forbiddenCharacters.contains($0) }) {
                p.rejected.append((idx, String(t.prefix(120)),
                                   "contains a reserved protocol/control character"))
                continue
            }
            if t.unicodeScalars.contains(where: { $0.value < 0x20 }) {
                p.rejected.append((idx, String(t.prefix(120)), "contains control characters"))
                continue
            }

            let upper = t.uppercased()
            let words = tokenize(upper)

            if words.contains(where: { $0.0 == "G" && $0.1 == 90 }) { absolute = true }
            if words.contains(where: { $0.0 == "G" && $0.1 == 91 }) { absolute = false }
            if words.contains(where: { $0.0 == "G" && $0.1 == 20 }) { mm = false }
            if words.contains(where: { $0.0 == "G" && $0.1 == 21 }) { mm = true }

            if let s = words.first(where: { $0.0 == "S" })?.1, s.isFinite,
               words.contains(where: { $0.0 == "M" && $0.1 == 3 }) {
                p.spindleOnLines.append((idx, Int(max(0, min(99999, s)))))
                p.maxRequestedRPM = max(p.maxRequestedRPM, Int(s))
            }

            p.streamableLines.append(t)

            let motionWord = words.first { $0.0 == "G" && [0, 1, 2, 3].contains(Int(exactly: $0.1) ?? -1) }
            let hasAxis = words.contains { "XYZ".contains($0.0) }
            let motion = motionWord.map { Int($0.1) } ?? lastMotionMode
            guard let m = motion, hasAxis else {
                machineCoords = false
                continue
            }
            lastMotionMode = m

            var target = pos
            var got = false
            for (letter, value) in words where value.isFinite {
                switch letter {
                case "X": target.x = coord(scale(value), axis: 0); got = true
                case "Y": target.y = coord(scale(value), axis: 1); got = true
                case "Z": target.z = coord(scale(value), axis: 2); got = true
                default: break
                }
            }

            if m == 2 || m == 3 {
                // Arc (IJ center form, XY plane): chord-approximate so sweeping
                // collisions are visible in the preview.
                let i = words.first { $0.0 == "I" }?.1 ?? 0
                let j = words.first { $0.0 == "J" }?.1 ?? 0
                let center = SIMD3<Double>(pos.x + scale(i), pos.y + scale(j), pos.z)
                let r = simd_length(SIMD2<Double>(pos.x - center.x, pos.y - center.y))
                if r > 0.01, got {
                    let start = SIMD2<Double>(pos.x, pos.y)
                    let end = SIMD2<Double>(target.x, target.y)
                    let a0 = atan2(start.y - center.y, start.x - center.x)
                    var a1 = atan2(end.y - center.y, end.x - center.x)
                    if m == 2 && a1 > a0 { a1 -= 2 * .pi }      // CW
                    if m == 3 && a1 < a0 { a1 += 2 * .pi }      // CCW
                    let steps = max(8, Int(abs(a1 - a0) / (Double.pi / 16)))
                    var prev = pos
                    for k in 1...steps {
                        let a = a0 + (a1 - a0) * Double(k) / Double(steps)
                        var pt = center
                        pt.x += r * cos(a)
                        pt.y += r * sin(a)
                        pt.z = pos.z + (target.z - pos.z) * Double(k) / Double(steps)
                        p.segments.append(ToolpathSegment(from: prev, to: pt,
                                                          rapid: false, line: idx))
                        prev = pt
                    }
                    pos = target
                    got = false
                }
            }

            if got {
                p.segments.append(ToolpathSegment(from: pos, to: target,
                                                  rapid: m == 0, line: idx))
                pos = target
            }
            machineCoords = false
        }

        var mn = SIMD3<Double>(Double.greatestFiniteMagnitude, Double.greatestFiniteMagnitude, Double.greatestFiniteMagnitude)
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

    /// Splits a line into (letter, value) words. Malformed numbers
    /// (`X1.2.3`) yield nothing for that letter instead of a silent 0.
    public static func tokenize(_ line: String) -> [(Character, Double)] {
        var out: [(Character, Double)] = []
        var letter: Character?
        var num = ""
        func flush() {
            if let l = letter, !num.isEmpty, let v = Double(num), v.isFinite {
                out.append((l, v))
            }
            num = ""
        }
        for ch in line {
            if ch.isLetter {
                flush()
                letter = ch
            } else if ch.isNumber || ch == "." || ch == "-" || ch == "+" {
                num.append(ch)
            }
        }
        flush()
        return out
    }
}
