import Foundation

/// Minimal Mustache renderer sufficient for the extracted `.nc` templates.
/// Supports: {{var}}, {{#section}}, {{^inverted}}, {{/section}}.
/// Sections are boolean (render block when true / false respectively).
public enum Mustache {
    public typealias Context = [String: Variant]

    public enum Variant {
        case bool(Bool)
        case string(String)
        case double(Double)
        case int(Int)
    }

    public static func render(_ template: String, _ context: Context) -> String {
        var output = ""
        renderLines(template.split(separator: "\n", omittingEmptySubsequences: false).map(String.init),
                    context, &output)
        return output
    }

    private static func valueString(_ v: Variant) -> String {
        switch v {
        case .bool(let b): return b ? "true" : "false"
        case .string(let s): return s
        case .double(let d):
            // Match the app's practical formatting: up to 3 decimals, no trailing zeros.
            if d == d.rounded(.towardZero) && abs(d) < 1e15 {
                return String(Int(d))
            }
            return String(format: "%.3f", d).replacingOccurrences(of: #"(\.\d*?)0+$"#,
                                                                  with: "$1",
                                                                  options: .regularExpression)
                       .replacingOccurrences(of: #"\.$"#, with: "")
        case .int(let i): return String(i)
        }
    }

    private static func lookup(_ name: String, _ ctx: Context) -> Variant? { ctx[name] }

    private static func renderLines(_ lines: [String], _ ctx: Context, _ out: inout String) {
        var i = 0
        while i < lines.count {
            let line = lines[i]
            if let m = sectionOpen(line) {
                let (name, inverted) = m
                // find matching close
                var depth = 1
                var j = i + 1
                let closeTag = "{{/" + name + "}}"
                while j < lines.count {
                    if sectionOpen(lines[j])?.0 == name { depth += 1 }
                    if lines[j].trimmingCharacters(in: .whitespaces) == closeTag {
                        depth -= 1
                        if depth == 0 { break }
                    }
                    j += 1
                }
                let inner = Array(lines[(i + 1)..<(j < lines.count ? j : lines.count)])
                let raw = lookup(name, ctx)
                let truthy: Bool
                switch raw {
                case .bool(let b): truthy = b
                case .none: truthy = false
                case .some: truthy = true
                }
                let render = inverted ? !truthy : truthy
                if render {
                    renderLines(inner, ctx, &out)
                }
                i = j + 1
                continue
            }
            out += interpolate(line, ctx) + "\n"
            i += 1
        }
    }

    /// Returns (name, inverted) when the whole line is a section-open tag.
    private static func sectionOpen(_ line: String) -> (String, Bool)? {
        let t = line.trimmingCharacters(in: .whitespaces)
        guard t.hasPrefix("{{"), t.hasSuffix("}}") else { return nil }
        let inner = String(t.dropFirst(2).dropLast(2))
        if inner.hasPrefix("#") { return (String(inner.dropFirst()), false) }
        if inner.hasPrefix("^") { return (String(inner.dropFirst()), true) }
        return nil
    }

    private static func interpolate(_ line: String, _ ctx: Context) -> String {
        var result = line
        while let start = result.range(of: "{{") {
            guard let end = result.range(of: "}}", range: start.upperBound..<result.endIndex) else { break }
            let key = String(result[start.upperBound..<end.lowerBound])
                .trimmingCharacters(in: .whitespaces)
            guard !key.hasPrefix("#"), !key.hasPrefix("^"), !key.hasPrefix("/") else {
                // stray tag; drop it
                result.replaceSubrange(start.lowerBound..<end.upperBound, with: "")
                continue
            }
            let replacement: String
            if key.isEmpty { replacement = "" }
            else if let v = lookup(key, ctx) { replacement = valueString(v) }
            else { replacement = "" }
            result.replaceSubrange(start.lowerBound..<end.upperBound, with: replacement)
        }
        return result
    }
}
