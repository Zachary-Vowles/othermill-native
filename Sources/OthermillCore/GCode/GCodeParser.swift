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
    public var id = UUID()
    public var segments: [ToolpathSegment] = []
    public var spindleOnLines: [(line: Int, rpm: Int)] = []
    public var bounds: (min: SIMD3<Double>, max: SIMD3<Double>) = (SIMD3(0, 0, 0), SIMD3(0, 0, 0))
    /// Round 10 P0-3: a program-end (M2/M30) was seen — everything after it
    /// is unreachable and refused.
    public var sawProgramEnd = false
    public var lineCount = 0
    /// Allowlist-checked, canonically re-serialized lines safe to stream.
    public var streamableLines: [String] = []
    /// Lines rejected by the adversarial allowlist (index + text + reason).
    public var rejected: [(index: Int, text: String, reason: String)] = []
    /// Max spindle RPM requested by ANY S word (modal, split-line, M4 included).
    public var maxRequestedRPM: Int = 0
}

/// Minimal G-code interpreter for toolpath preview + streaming prep.
///
/// Security model (review P0-5): untrusted files get a strict full-line lexer —
/// every word must parse completely (`strtod`-style prefix parsing is NOT
/// accepted: `G53-0` / `S99999-0` / `X500-0` are rejected whole), only
/// whitelisted G/M codes and parameter letters pass, and **canonically
/// re-serialized** words (never the raw input line) go into `streamableLines`.
/// WCS switching (G54–G59), planes (G17–G19), R/K words, M4, G10/G28/G30/G38/
/// G53/G92 and M0/M1/M6 are rejected outright.
public enum GCodeParser {
    /// Characters that must never reach the firmware from an untrusted file:
    /// JSON braces, TinyG query/override chars, feedhold/resume, program %.
    static let forbiddenCharacters: Set<Character> = ["{", "}", "$", "?", "!", "~", "%", "=",
                                                      "/", "*", "#", "[", "]", ","]

    /// Strict allowlist for untrusted programs (review P0-5.2): WCS codes and
    /// secondary planes removed — a downloaded file has no business switching
    /// coordinate systems or planes, and bracket caches live in G57/G58.
    // G17 (XY plane — the plane this parser models) and G61 (exact path mode)
    // are accepted as explicit no-op confirmations so standard CAM output
    // (pcb2gcode) streams without manual edits (issue 20)
    static let allowedGCodes: Set<Int> = [0, 1, 2, 3, 4, 17, 20, 21, 40, 49, 61, 80, 90, 91, 94]
    static let allowedMCodes: Set<Int> = [2, 3, 5, 30]   // M4 (CCW) rejected
    static let allowedLetters: Set<Character> = ["G", "M", "X", "Y", "Z", "I", "J", "F", "S", "P", "N"]

    public static func parse(_ text: String) -> ParsedProgram {
        var p = ParsedProgram()
        var pos = SIMD3<Double>(0, 0, 0)
        var absolute = true
        var mm = true
        var sawAbsoluteMove = false   // a positioning move in absolute mode (issue 13)
        var sawAbsoluteAxes: Set<Character> = []   // Round 9 P1-3: per-axis absolute positioning
        var lastMotionMode: Int?    // modal G0–G3 continuation

        func coord(_ raw: Double, axis: Int) -> Double {
            if absolute { return raw }
            switch axis {
            case 0: return pos.x + raw
            case 1: return pos.y + raw
            default: return pos.z + raw
            }
        }
        func scale(_ v: Double) -> Double { mm ? v : v * 25.4 }

        // normalize CRLF/CR so line numbers match the source file (review P2-3)
        let normalized = text
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")

        for (idx, rawLine) in normalized.components(separatedBy: "\n").enumerated() {
            p.lineCount = idx + 1
            var line = rawLine
            if let semi = line.firstIndex(of: ";") { line = String(line[..<semi]) }
            // unclosed comment → the whole tail is a comment, but a stray "("
            // with no ")" means we cannot know where it ends → reject
            let opens = line.filter { $0 == "(" }.count
            let closes = line.filter { $0 == ")" }.count
            if opens > closes {
                p.rejected.append((idx, String(rawLine.prefix(120)), "unterminated '(' comment"))
                continue
            }
            while let o = line.firstIndex(of: "("), let c = line.firstIndex(of: ")"), o < c {
                line.removeSubrange(o...c)
            }
            let t = line.trimmingCharacters(in: .whitespaces)
            if t.isEmpty || t == "%" { continue }

            // ---- adversarial allowlist (review P0-SEC-1/9) ----
            let scalars = t.unicodeScalars
            if scalars.contains(where: { forbiddenCharacters.contains(Character($0)) }) {
                p.rejected.append((idx, String(t.prefix(120)),
                                   "contains a reserved protocol/control character"))
                continue
            }
            if scalars.contains(where: { $0.value < 0x20 || $0.value > 0x7E }) {
                p.rejected.append((idx, String(t.prefix(120)),
                                   "contains non-printable-ASCII characters"))
                continue
            }
            if t.utf8.count > 250 {
                p.rejected.append((idx, String(t.prefix(120)),
                                   "exceeds the 250-byte RX line limit"))
                continue
            }

            // ---- strict full-line lexer (review P0-5.1) ----
            // every word must parse COMPLETELY; the emitted line is the
            // canonical re-serialization, never the raw input
            guard let canonical = lexStrict(t.uppercased()) else {
                p.rejected.append((idx, String(t.prefix(120)),
                                   "malformed word (strtod-prefix tricks are rejected whole)"))
                continue
            }

            // word/code allowlist (letters enforced here — lexStrict only
            // validates shape; review P1-1/P1-2)
            var rejection: String?
            for word in canonical {
                if !allowedLetters.contains(word.letter) {
                    rejection = "unexpected word '\(word.letter)'"
                    break
                }
                if ["G", "M", "S", "F", "P", "N"].contains(word.letter), word.value < 0 {
                    rejection = "negative \(word.letter)-word"
                    break
                }
                if word.letter == "G" || word.letter == "M" {
                    // fractional G/M codes (G28.2, G38.2, M30.5) are NOT in the
                    // allowlist — Int(exactly:) failing must reject, not skip
                    guard let code = Int(exactly: word.value) else {
                        rejection = "fractional \(word.letter)-word not allowed from a file"
                        break
                    }
                    if word.letter == "G", !allowedGCodes.contains(code) {
                        rejection = "G\(code) is not allowed from a file"
                        break
                    }
                    if word.letter == "M", !allowedMCodes.contains(code) {
                        rejection = "M\(code) is not allowed from a file"
                        break
                    }
                }
            }
            if let rejection {
                p.rejected.append((idx, String(t.prefix(120)), rejection))
                continue
            }

            let words = canonical.map { ($0.letter, $0.value) }

            // the REWRITTEN line is what goes on the wire; words joined with
            // spaces and expanded numbers can exceed the raw-line limit
            // (issue 4). Reject on the canonical length + newline.
            let canonicalLine = canonical.map { $0.wireString }.joined(separator: " ")
            if canonicalLine.utf8.count + 1 > 250 {
                p.rejected.append((idx, String(t.prefix(120)),
                                   "rewritten line exceeds the 250-byte RX line limit"))
                continue
            }

            // Round 8 P1-1: RS-274 ambiguity guards — the wire line must
            // never depend on "last word wins" quirks. Reject duplicate
            // parameter letters (X10 X200) and conflicting same-line modal
            // codes (G20+G21, G90+G91, two motion modes); the real machine
            // resolves these by line order or errors, so a file relying on
            // them is either malformed or hostile.
            var seenParams = Set<Character>()
            for w in canonical where w.letter != "G" && w.letter != "M" {
                if !seenParams.insert(w.letter).inserted {
                    p.rejected.append((idx, String(t.prefix(120)),
                                       "duplicate \(w.letter) word on one line"))
                    continue
                }
            }
            if !p.rejected.isEmpty, p.rejected.last?.index == idx { continue }
            let gCodes = canonical.filter { $0.letter == "G" }.compactMap { Int(exactly: $0.value) }
            let motionCodes = Set(gCodes.filter { [0, 1, 2, 3].contains($0) })
            if motionCodes.count > 1 {
                p.rejected.append((idx, String(t.prefix(120)),
                                   "multiple motion G-codes on one line"))
                continue
            }
            if gCodes.contains(20) && gCodes.contains(21) {
                p.rejected.append((idx, String(t.prefix(120)),
                                   "conflicting unit codes on one line (G20 + G21)"))
                continue
            }
            if gCodes.contains(90) && gCodes.contains(91) {
                p.rejected.append((idx, String(t.prefix(120)),
                                   "conflicting distance-mode codes on one line (G90 + G91)"))
                continue
            }

            // Round 11 P1-3: G80 cancels the modal motion mode (firmware
            // truth) — a following bare axis word is meaningless.
            if words.contains(where: { $0.0 == "G" && $0.1 == 80 }) { lastMotionMode = nil }
            if words.contains(where: { $0.0 == "G" && $0.1 == 90 }) { absolute = true }
            if words.contains(where: { $0.0 == "G" && $0.1 == 91 }) {
                // incremental mode before any absolute positioning move: the
                // real start point is wherever the tool currently is, so the
                // preview and soft-limit pre-flight would be wrong (issue 13)
                if !sawAbsoluteMove {
                    p.rejected.append((idx, String(t.prefix(120)),
                                       "G91 before the first absolute move — start position is unknown"))
                    // Round 8 P1-1: the modal state is NOT mutated on a
                    // rejected line — the old order set absolute = false
                    // BEFORE the rejection, poisoning every following line
                    // (parser incremental, machine still absolute).
                    continue
                }
                absolute = false
            }
            if words.contains(where: { $0.0 == "G" && $0.1 == 20 }) { mm = false }
            if words.contains(where: { $0.0 == "G" && $0.1 == 21 }) { mm = true }

            // EVERY S word counts (modal/split-line, M4 already rejected)
            for word in canonical where word.letter == "S" && word.value.isFinite && word.value >= 0 {
                let rpm = Int(min(word.value, 999_999))
                p.spindleOnLines.append((idx, rpm))
                p.maxRequestedRPM = max(p.maxRequestedRPM, rpm)
            }

            // Round 10 P0-3: M2/M30 is END OF PROGRAM. Three hazards fixed:
            // (1) same-line motion ("X500 M30") used to lose its modal
            // motion mode (reset ran before evaluation) and streamed with
            // ZERO bounds; (2) mm/absolute were reset although firmware
            // PRESERVES G20/G21 across M2/M30 — a desync that reads 50.8 mm
            // as 2 mm; (3) anything after M2/M30 runs under firmware-reset
            // G54 WCS — unreachable by design, refused wholesale.
            let hasProgramEnd = words.contains { $0.0 == "M" && ($0.1 == 2 || $0.1 == 30) }
            let hasMotionOrAxis = words.contains { $0.0 == "G" && [0, 1, 2, 3].contains(Int(exactly: $0.1) ?? -1) } ||
                                   words.contains { "XYZIJ".contains($0.0) }
            if hasProgramEnd, hasMotionOrAxis {
                p.rejected.append((idx, String(t.prefix(120)),
                                   "M2/M30 combined with motion/axis words on one line — ambiguous end-of-program"))
                continue
            }
            if hasProgramEnd {
                p.streamableLines.append(canonicalLine)
                lastMotionMode = nil   // motion modal ends; G20/G21 persists (firmware truth)
                p.sawProgramEnd = true
                continue
            }
            if p.sawProgramEnd {
                p.rejected.append((idx, String(t.prefix(120)),
                                   "lines after M2/M30 are unreachable — firmware resets the work origin (G54)"))
                continue
            }
            // Round 10 P2-1: G4 (dwell) takes a P word only — "G4 X5" would
            // fall through to the modal motion word and move the preview.
            if words.contains(where: { $0.0 == "G" && $0.1 == 4 }),
               words.contains(where: { "XYZIJ".contains($0.0) }) {
                p.rejected.append((idx, String(t.prefix(120)),
                                   "G4 dwell with axis/center words (only P is valid)"))
                continue
            }
            // Round 10 P2-1: multiple M codes on one line have conflicting
            // semantics (M3 M5 = spin up AND stop?); reject whole line.
            let mCount = canonical.filter { $0.letter == "M" }.count
            if mCount > 1 {
                p.rejected.append((idx, String(t.prefix(120)),
                                   "multiple M-codes on one line"))
                continue
            }

            let motionWord = words.first { $0.0 == "G" && [0, 1, 2, 3].contains(Int(exactly: $0.1) ?? -1) }
            if let mw = motionWord { lastMotionMode = Int(mw.1) }
            let hasAxis = words.contains { "XYZ".contains($0.0) }
            let motion = motionWord.map { Int($0.1) } ?? lastMotionMode
            // Round 9 P0-4: a bare full-circle arc (G2 I… J… with NO X/Y/Z)
            // is a real 360° sweep on g2core — it must be validated and
            // bounded, not silently skipped past every soft-limit check.
            let hasArcCenter = (motion == 2 || motion == 3) &&
                words.contains { $0.0 == "I" || $0.0 == "J" }
            guard let m = motion, hasAxis || hasArcCenter else {
                // Round 11 P1-3: axis/center words with NO modal motion mode
                // ("X500" as the first line, or after M30/G80) stream straight
                // into the firmware's retained modal state — the parser can
                // neither bound nor preview them. Refuse.
                if hasAxis || words.contains(where: { $0.0 == "I" || $0.0 == "J" }) {
                    p.rejected.append((idx, String(t.prefix(120)),
                                       "axis/center words with no motion mode in effect (G0–G3 required first)"))
                    continue
                }
                p.streamableLines.append(canonicalLine)   // non-motion line: stream unchanged
                continue
            }
            // Round 11 P0-4: snapshot BEFORE inserting this line's words —
            // an arc's own X/Y endpoints must not vouch for their own start
            // origin (the arc START is still wherever the machine sits).
            let positionedBeforeLine = sawAbsoluteAxes
            if absolute {
                sawAbsoluteMove = true
                for (letter, _) in words where "XYZ".contains(letter) {
                    sawAbsoluteAxes.insert(letter)
                }
            }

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

            // Round 9 P1-3: an incremental move on an axis that was NEVER
            // positioned in absolute mode has an unknown start point — the
            // parser's assumed 0 can be tens of mm away from the physical
            // position, so the soft-limit pre-flight would be fiction.
            if !absolute, got {
                let unpositioned = words
                    .filter { "XYZ".contains($0.0) && !sawAbsoluteAxes.contains($0.0) }
                    .map { String($0.0) }
                    .sorted()
                if !unpositioned.isEmpty {
                    p.rejected.append((idx, String(t.prefix(120)),
                                       "G91 moves \(unpositioned.joined(separator: ", ")) which was never positioned in absolute mode — start position unknown"))
                    continue
                }
            }

            var arcRejected = false
            if m == 2 || m == 3 {
                // Round 10 P1-3 / Round 11 P0-4: I/J offsets are ALWAYS
                // incremental from the CURRENT physical X/Y (even in G90) —
                // if either axis was not positioned by a PRIOR move, the
                // parser's origin is fiction and the bounds are wrong by the
                // real offset. This line's own endpoint words do NOT count.
                if !positionedBeforeLine.isSuperset(of: ["X", "Y"]) {
                    p.rejected.append((idx, String(t.prefix(120)),
                                       "arc before X and Y are absolutely positioned — center offset origin unknown"))
                    arcRejected = true
                }
                // Arc (IJ center form, XY plane): chord-approximate so sweeping
                // collisions are visible. start == end ⇒ full 360° sweep.
                // Degenerate arcs (no I/J, or zero radius) are REJECTED rather
                // than silently downgraded to a straight cut (round-2 P1-2).
                let hasIJ = words.contains { $0.0 == "I" } || words.contains { $0.0 == "J" }
                let i = words.first { $0.0 == "I" }?.1 ?? 0
                let j = words.first { $0.0 == "J" }?.1 ?? 0
                let center = SIMD3<Double>(pos.x + scale(i), pos.y + scale(j), pos.z)
                let r = simd_length(SIMD2<Double>(pos.x - center.x, pos.y - center.y))
                if !(hasIJ && r > 0.01) {
                    p.rejected.append((idx, String(t.prefix(120)),
                                       "degenerate arc (G2/G3 without a usable I/J radius)"))
                    arcRejected = true
                } else {
                    // Round 8 P1-1: the endpoint must sit on the SAME circle —
                    // an off-circle endpoint means the real controller feeds a
                    // spiral (g2core spirals toward the far radius); our chord
                    // approximation hid the excursion from the soft-limit
                    // pre-flight. 0.05 mm covers CAM rounding noise only.
                    let rEnd = simd_length(SIMD2<Double>(target.x - center.x, target.y - center.y))
                    if abs(rEnd - r) > 0.05 {
                        p.rejected.append((idx, String(t.prefix(120)),
                                           String(format: "arc endpoint radius %.2f mm off-circle (start radius %.2f mm) — spiral refused", rEnd, r)))
                        arcRejected = true
                    }
                }
                if !arcRejected {
                    let start = SIMD2<Double>(pos.x, pos.y)
                    let a0 = atan2(start.y - center.y, start.x - center.x)
                    var a1 = atan2(target.y - center.y, target.x - center.x)
                    // Round 11 P0-4: detect full circles by EUCLIDEAN
                    // endpoint distance, not angle equality — signed-zero
                    // angles (atan2 ±π) made abs(a1-a0) read 2π for a
                    // start==end arc and collapsed the sweep.
                    let full = simd_length(SIMD2<Double>(pos.x - target.x, pos.y - target.y)) < 1e-6
                    // Rounding can close an arc that was open in the file. A
                    // nearly complete circle may close; a tiny arc must not
                    // become a full circle.
                    if full {
                        func lost(_ axis: Character) -> Double {
                            canonical.first { $0.letter == axis }.map { scale($0.original - $0.value) } ?? 0
                        }
                        let dx = lost("X"), dy = lost("Y")
                        if dx != 0 || dy != 0 {
                            let written = atan2(target.y + dy - center.y, target.x + dx - center.x)
                            var turn = (m == 2 ? a0 - written : written - a0)
                                .truncatingRemainder(dividingBy: 2 * .pi)
                            if turn < 0 { turn += 2 * .pi }
                            if turn < .pi {
                                p.rejected.append((idx, String(t.prefix(120)),
                                                   "arc shorter than 0.0001 — it would be sent as a full circle"))
                                continue
                            }
                        }
                    }
                    if m == 2 && (a1 > a0 || full) { a1 -= 2 * .pi }      // CW
                    if m == 3 && (a1 < a0 || full) { a1 += 2 * .pi }      // CCW
                    let sweep = full ? 2 * .pi : abs(a1 - a0)
                    let steps = max(12, Int(sweep / (Double.pi / 16)))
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
                    // Round 10 P2-1 / Round 11 P1-5: chords under-approximate
                    // the arc by up to r·(1−cos(5.625°)) ≈ 0.34 mm at r=70.
                    // Add ZERO-LENGTH segments at the TRUE cardinal angles
                    // strictly inside the sweep — invisible in the preview
                    // (no chord is drawn), but they carry the exact radial
                    // extrema into the bounds.
                    let lo = min(a0, a1)
                    let hi = max(a0, a1)
                    var cardinal = (lo / (.pi / 2)).rounded(.up) * (.pi / 2)
                    while cardinal < hi {
                        var pt = center
                        pt.x += r * cos(cardinal)
                        pt.y += r * sin(cardinal)
                        p.segments.append(ToolpathSegment(from: pt, to: pt,
                                                          rapid: false, line: idx))
                        cardinal += .pi / 2
                    }
                    // Round 8 P1-1: close the arc AT the endpoint so bounds
                    // always include the target (the interpolated points end
                    // at radius r; within the 0.05 mm tolerance the final
                    // chord is where the tool actually lands).
                    p.segments.append(ToolpathSegment(from: prev, to: target,
                                                      rapid: false, line: idx))
                    pos = target
                    got = false
                }
            } else if got {
                p.segments.append(ToolpathSegment(from: pos, to: target,
                                                  rapid: m == 0, line: idx))
                pos = target
            }

            // Round 9 P0-4: the line is appended to streamableLines only
            // AFTER every validation passed — the old order appended BEFORE
            // the arc checks, so rejected arcs (degenerate/spiral/unbounded
            // full circles) still reached the wire.
            if !arcRejected {
                p.streamableLines.append(canonicalLine)
            }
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

    // MARK: - Strict lexer

    struct LexWord {
        let letter: Character
        /// What the mill receives, so what is validated and previewed: words
        /// are sent with four decimals, and `value` is already rounded to that.
        let value: Double
        /// The number as written in the file.
        let original: Double

        init(letter: Character, value: Double) {
            self.letter = letter
            original = value
            // G, M and N are codes: rounding could turn G1.00001 into a valid G1
            let rounded = "GMN".contains(letter) || abs(value) >= 1e11
                ? value : (value * 10_000).rounded() / 10_000
            self.value = rounded == 0 ? 0.0 : rounded   // no -0
        }

        var wireString: String {
            let v = (value == 0 || value == -0.0) ? 0.0 : value   // normalize -0
            if v == v.rounded(.towardZero) && abs(v) < 1e15 {
                // Round 11 P2-9: -0.00001 truncates to -0 → "X-0" on the wire.
                let iv = Int(v) == 0 ? 0 : Int(v)
                return "\(letter)\(iv)"
            }
            return "\(letter)" + String(format: "%.4f", v)
                       .replacingOccurrences(of: #"(\.\d*?)0+$"#, with: "$1", options: .regularExpression)
                       .replacingOccurrences(of: #"\.$"#, with: "", options: .regularExpression)
        }
    }

    /// Lexes an uppercase G-code line. Returns nil when ANY character is
    /// unrecognized or any number is malformed — the caller rejects the whole
    /// line (a C `strtod` would happily execute `G53-0` as `G53`; we will not).
    static func lexStrict(_ line: String) -> [LexWord]? {
        var out: [LexWord] = []
        var letter: Character?
        var num = ""
        func flush() -> Bool {
            guard let l = letter else { return num.isEmpty }
            guard !num.isEmpty else { return false }        // bare letter
            guard let v = Double(num), v.isFinite else { return false }  // malformed number
            // Round 11 P0-4: normalize -0.0 to +0.0 — IEEE-754 signed zero
            // survives atan2 asymmetrically (atan2(-0.0, x) = -π vs +π),
            // which collapsed a full-circle arc's sweep to zero.
            let norm = v == 0 ? 0.0 : v
            out.append(LexWord(letter: l, value: norm))
            num = ""
            return true
        }
        for ch in line {
            if ch == " " || ch == "\t" { continue }          // word separator
            if ch.isLetter {
                if !flush() { return nil }
                letter = ch
            } else if ch.isNumber || ch == "." {
                num.append(ch)
            } else if ch == "-" || ch == "+" {
                // sign only valid as the first char of a number
                // (Round 7 P2-1: CAM output emits explicit `+` as well)
                if !num.isEmpty { return nil }
                num.append(ch)
            } else {
                return nil                                   // any other char: reject whole line
            }
        }
        guard flush() else { return nil }
        return out
    }

    /// Splits a line into (letter, value) words. Malformed numbers
    /// (`X1.2.3`) yield nothing for that letter instead of a silent 0.
    public static func tokenize(_ line: String) -> [(Character, Double)] {
        lexStrict(line)?.map { ($0.letter, $0.value) } ?? []
    }
}
