import Foundation

public enum YamlScalar {

    /// A `#` only opens a comment when whitespace precedes it. mihomo configs rely
    /// on that: `100.100.100.100#utun8` pins a nameserver to an egress interface
    /// and `https://dns.google/dns-query#默认代理` to a policy group.
    ///
    /// A quoted scalar keeps its quotes; unquoting belongs to the caller.
    public static func stripInlineComment(_ v: String) -> String {
        if let first = v.first, first == "'" || first == "\"" {
            guard let close = closingQuote(in: v, quote: first) else { return v }
            let rest = v[v.index(after: close)...]
            guard let cut = commentCut(in: rest) else { return v }
            return String(v[..<cut]).trimmingCharacters(in: .whitespaces)
        }
        guard let cut = commentCut(in: v[...]) else { return v }
        return String(v[..<cut]).trimmingCharacters(in: .whitespaces)
    }

    /// Earliest whitespace-preceded `#`; the returned index is the whitespace that
    /// opens the comment.
    private static func commentCut(in text: Substring) -> String.Index? {
        var cut: String.Index?
        for sep in [" #", "\t#"] {
            if let r = text.range(of: sep), cut == nil || r.lowerBound < cut! {
                cut = r.lowerBound
            }
        }
        return cut
    }

    /// Honors YAML escapes: doubled quotes in single-quoted scalars ('it''s'),
    /// backslash escapes in double-quoted ones ("a\"b"). nil when unterminated:
    /// leave the value alone.
    private static func closingQuote(in v: String, quote: Character) -> String.Index? {
        var i = v.index(after: v.startIndex)
        while i < v.endIndex {
            let ch = v[i]
            if quote == "\"" && ch == "\\" {
                i = v.index(after: i)
                if i < v.endIndex { i = v.index(after: i) }
                continue
            }
            if ch == quote {
                if quote == "'" {
                    let next = v.index(after: i)
                    if next < v.endIndex && v[next] == "'" {
                        i = v.index(after: next)
                        continue
                    }
                }
                return i
            }
            i = v.index(after: i)
        }
        return nil
    }

    public static func parse(_ raw: String) -> Any {
        let value = stripInlineComment(raw)
        if value == "true" { return true }
        if value == "false" { return false }
        if let i = Int(value) { return i }
        if value.hasPrefix("'") && value.hasSuffix("'") && value.count >= 2 {
            return String(value.dropFirst().dropLast())
        }
        if value.hasPrefix("\"") && value.hasSuffix("\"") && value.count >= 2 {
            return String(value.dropFirst().dropLast())
        }
        if value.hasPrefix("[") && value.hasSuffix("]") {
            let inner = value.dropFirst().dropLast().trimmingCharacters(in: .whitespaces)
            if inner.isEmpty { return [] as [String] }
            return splitFlowItems(inner).map {
                $0.trimmingCharacters(in: .whitespaces)
                  .trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))
            }
        }
        return value
    }

    /// Split a flow sequence on commas OUTSIDE quotes only. Single-quote doubling
    /// ('a''b') needs no special case: the close+reopen pair keeps interior commas
    /// protected.
    private static func splitFlowItems(_ inner: String) -> [String] {
        var items: [String] = []
        var current = ""
        var quote: Character?
        var escaped = false
        for ch in inner {
            if let q = quote {
                current.append(ch)
                if escaped { escaped = false }
                else if q == "\"" && ch == "\\" { escaped = true }
                else if ch == q { quote = nil }
                continue
            }
            if ch == "'" || ch == "\"" { quote = ch; current.append(ch); continue }
            if ch == "," { items.append(current); current = ""; continue }
            current.append(ch)
        }
        items.append(current)
        return items
    }

    /// Read one scalar from a top-level mapping block. `block:` starts at column 0,
    /// `key:` is an indented line inside it, the first match wins, and the next
    /// top-level key ends the block.
    public static func nestedScalar(in text: String, block: String, key: String) -> String? {
        var lines = text.components(separatedBy: "\n")
        guard YamlConfigBlocks.normalizeToBlock(block, in: &lines),
              let parent = YamlConfigBlocks.index(of: block, in: lines),
              let range = YamlConfigBlocks.childRange(parent: parent, key: key, in: lines),
              let entry = YamlConfigBlocks.topLevelEntry(lines[range.lowerBound].trimmingCharacters(in: .whitespaces)),
              !entry.rest.hasPrefix("#") else { return nil }
        var value = stripInlineComment(entry.rest)
        if value.count >= 2, let q = value.first, q == "\"" || q == "'", value.last == q {
            value = String(value.dropFirst().dropLast())
        }
        return value.isEmpty ? nil : value
    }

    /// Quote a string scalar when the raw text would not survive a round-trip
    /// through YAML as a plain scalar, e.g. a bare `*` starts an alias node.
    public static func quoteIfNeeded(_ s: String) -> String {
        let indicators: Set<Character> = ["*", "&", "!", "|", ">", "%", "@", "`",
                                          "[", "]", "{", "}", ",", "#", "\"", "'",
                                          "?", ":", "-", " ", "\t"]
        let needsQuote = s.isEmpty
            || indicators.contains(s.first!)
            || s.contains(": ")
            || s.contains(" #")
            || s.hasSuffix(":")
            || s.contains(where: { ",[]{}".contains($0) })
            || s.contains("\n") || s.contains("\r")
            || s != s.trimmingCharacters(in: .whitespacesAndNewlines)
        guard needsQuote else { return s }
        let escaped = s
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
            .replacingOccurrences(of: "\n", with: "\\n")
            .replacingOccurrences(of: "\r", with: "\\r")
            .replacingOccurrences(of: "\t", with: "\\t")
        return "\"\(escaped)\""
    }

    // MARK: - Pure config block rendering (shared with EngineControl)

    /// Render one YAML value without losing Double precision or unquoting a
    /// nested array element that contains YAML syntax.
    public static func renderValue(_ value: Any) -> String {
        if let b = value as? Bool { return b ? "true" : "false" }
        if let i = value as? Int { return "\(i)" }
        if let d = value as? Double {
            guard d.isFinite else { return "\"\(d)\"" }
            return String(d)
        }
        if let s = value as? String { return quoteIfNeeded(s) }
        if let arr = value as? [Any] {
            return "[" + arr.map { renderValue($0) }.joined(separator: ", ") + "]"
        }
        if let dict = value as? [String: Any] {
            let pairs = dict.keys.sorted().map { key in
                "\(quoteIfNeeded(key)): \(renderValue(dict[key]!))"
            }
            return "{" + pairs.joined(separator: ", ") + "}"
        }
        return "\(value)"
    }

    private static func leadingIndent(_ line: String) -> Int {
        line.prefix(while: { $0 == " " || $0 == "\t" }).count
    }

    private static func isTopLevelKey(_ line: String, _ key: String) -> Bool {
        YamlConfigBlocks.topLevelEntry(line)?.key == key
    }

    /// Apply top-level scalars / one-level nested mappings to YAML text. All
    /// unknown lines, anchors, flow syntax and block scalars are left verbatim.
    public static func applyingScalars(_ kv: [String: Any], to text: String) -> String {
        var lines = text.components(separatedBy: "\n")
        for (key, value) in kv {
            if let nested = value as? [String: Any] {
                applyingNestedScalars(parent: key, kv: nested, in: &lines)
                continue
            }
            let val = renderValue(value)
            var found = false
            for i in lines.indices where isTopLevelKey(lines[i], key) {
                let end = YamlConfigBlocks.nodeEnd(at: i, indent: 0, in: lines)
                lines.replaceSubrange(i..<end, with: ["\(key): \(val)"])
                found = true
                break
            }
            if !found { lines.insert("\(key): \(val)", at: YamlConfigBlocks.topInsertIndex(lines)) }
        }
        return lines.joined(separator: "\n")
    }

    /// Replace/insert keys strictly at the direct-child indentation level of
    /// `parent`. A same-named deeper key (e.g. under `dns.fallback`) must not be
    /// mistaken for `dns.fake-ip-filter`.
    public static func applyingNestedScalars(parent: String, kv: [String: Any], in lines: inout [String]) {
        var parentIdx = -1
        for i in lines.indices where isTopLevelKey(lines[i], parent) {
            parentIdx = i
            break
        }

        if parentIdx == -1 {
            var block = ["\(parent):"]
            for (k, v) in kv { block.append("  \(k): \(renderValue(v))") }
            lines.insert(contentsOf: block, at: YamlConfigBlocks.topInsertIndex(lines))
            return
        }
        // 别名等无法安全编辑的写法保持原文。
        guard YamlConfigBlocks.normalizeToBlock(parent, in: &lines) else { return }

        let parentIndent = leadingIndent(lines[parentIdx])
        var childIndent: Int? = nil
        var i = parentIdx + 1
        while i < lines.count {
            let line = lines[i]
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty || trimmed.hasPrefix("#") { i += 1; continue }
            let indent = leadingIndent(line)
            if indent <= parentIndent { break }
            if childIndent == nil { childIndent = indent }
            i += 1
        }
        let indent = childIndent ?? (parentIndent + 2)
        let prefix = String(repeating: " ", count: indent)

        for (k, v) in kv {
            let val = renderValue(v)
            if let range = YamlConfigBlocks.childRange(parent: parentIdx, key: k, in: lines) {
                lines.replaceSubrange(range, with: ["\(prefix)\(k): \(val)"])
            } else {
                let insertAt = YamlConfigBlocks.nodeEnd(at: parentIdx, indent: parentIndent, in: lines)
                lines.insert("\(prefix)\(k): \(val)", at: insertAt)
            }
        }
    }
}
