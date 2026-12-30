import Foundation

/// Line-level writer for the `dns:` sub-blocks that coexist presets need: `fake-ip-filter`
/// (a sequence) and `nameserver-policy` (a mapping, which `EngineControl.setNestedScalars`
/// cannot express).
///
/// It edits whole lines and keeps everything it does not own, including comments. Stay
/// conservative: a wrong edit here breaks name resolution.
public enum YamlDNSBlock {

    /// What a single application changed. Empty = the preset was already in place, so the
    /// caller must not reload the kernel (a reload drops every live connection).
    public struct Change: Equatable {
        public var fakeIPFiltersAdded: [String] = []
        public var nameserverPoliciesSet: [String] = []
        public var nameserverPoliciesReplaced: [String] = []
        /// 解析器不止一个的域：本写入器只处理单值标量，跳过并由调用方如实告知。
        public var skippedMultiResolver: [String] = []

        public init() {}

        public var isNoOp: Bool {
            fakeIPFiltersAdded.isEmpty
                && nameserverPoliciesSet.isEmpty
                && nameserverPoliciesReplaced.isEmpty
        }
    }

    /// Apply a preset. Existing entries with the same value are left untouched; when
    /// `change.isNoOp` the text is returned verbatim.
    public static func applying(
        fakeIPFilters: [String],
        nameserverPolicy: [String: [String]],
        to text: String,
        block: String = "dns"
    ) -> (text: String, change: Change) {
        var change = Change()
        var out = text

        if !fakeIPFilters.isEmpty {
            for item in fakeIPFilters {
                let r = ensureSequenceItem(in: out, block: block, key: "fake-ip-filter", item: item)
                out = r.text
                if r.changed { change.fakeIPFiltersAdded.append(item) }
            }
        }
        for (domain, resolvers) in nameserverPolicy.sorted(by: { $0.key < $1.key }) {
            guard let value = resolvers.first, resolvers.count == 1 else {
                if resolvers.count > 1 { change.skippedMultiResolver.append(domain) }
                continue
            }
            let r = ensureMappingEntry(in: out, block: block, key: "nameserver-policy",
                                       name: domain, value: value)
            out = r.text
            switch r.outcome {
            case .inserted: change.nameserverPoliciesSet.append(domain)
            case .replaced: change.nameserverPoliciesReplaced.append(domain)
            case .unchanged, .failed: break
            }
        }
        return (change.isNoOp ? text : out, change)
    }

    public enum Outcome: Equatable {
        case inserted
        case replaced
        case unchanged
        /// The `dns:` block could not be located, or the value has a shape we refuse to
        /// rewrite blind (e.g. an inline flow mapping).
        case failed
    }

    // MARK: - Sequence

    public static func ensureSequenceItem(
        in text: String,
        block: String,
        key: String,
        item: String
    ) -> (text: String, changed: Bool) {
        var lines = text.components(separatedBy: "\n")
        guard let b = locateBlock(in: lines, name: block) else { return (text, false) }
        let itemIndent = b.keyIndent + 2
        let rendered = String(repeating: " ", count: itemIndent) + "- \(quote(item))"

        guard let k = locateKey(in: lines, block: b, key: key) else {
            lines.insert(contentsOf: [
                String(repeating: " ", count: b.keyIndent) + "\(key):",
                rendered
            ], at: b.appendIndex)
            return (lines.joined(separator: "\n"), true)
        }

        if let rest = flowRest(lines[k.line]), !rest.isEmpty {
            var items = parseFlowSequence(rest)
            guard !items.contains(where: { normalized($0) == normalized(item) }) else {
                return (text, false)
            }
            items.append(quote(item))
            let head = String(repeating: " ", count: k.indent) + "\(key): [\(items.joined(separator: ", "))]"
            lines[k.line] = keepTrailingComment(of: lines[k.line], replacement: head)
            return (lines.joined(separator: "\n"), true)
        }

        let end = blockEnd(in: lines, keyLine: k.line, keyIndent: k.indent)
        var lastItem: Int?
        for i in (k.line + 1)..<max(end, k.line + 1) {
            let trimmed = lines[i].trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty, !trimmed.hasPrefix("#") else { continue }
            guard indent(of: lines[i]) > k.indent, trimmed.hasPrefix("- ") || trimmed == "-" else { continue }
            let value = normalized(String(trimmed.dropFirst(1)))
            if value == normalized(item) { return (text, false) }
            lastItem = i
        }
        let insertAt = (lastItem ?? k.line) + 1
        lines.insert(rendered, at: insertAt)
        return (lines.joined(separator: "\n"), true)
    }

    // MARK: - Mapping

    public static func ensureMappingEntry(
        in text: String,
        block: String,
        key: String,
        name: String,
        value: String
    ) -> (text: String, outcome: Outcome) {
        var lines = text.components(separatedBy: "\n")
        guard let b = locateBlock(in: lines, name: block) else { return (text, .failed) }
        let entryIndent = b.keyIndent + 2

        guard let k = locateKey(in: lines, block: b, key: key) else {
            lines.insert(contentsOf: [
                String(repeating: " ", count: b.keyIndent) + "\(key):",
                String(repeating: " ", count: entryIndent) + "\(quote(name)): \(quote(value))"
            ], at: b.appendIndex)
            return (lines.joined(separator: "\n"), .inserted)
        }

        // Flow mapping: guessing in a hand-written `{a: b}` is riskier than reporting
        // failure, so the caller can ask the user.
        if let rest = flowRest(lines[k.line]), !rest.isEmpty {
            return (text, .failed)
        }

        let end = blockEnd(in: lines, keyLine: k.line, keyIndent: k.indent)
        // Insert after the mapping's *last* line, nested lists included. Inserting right
        // after a key line would split that entry from its own `- …` values and produce
        // invalid YAML.
        var insertAfter = k.line
        for i in (k.line + 1)..<max(end, k.line + 1) {
            let trimmed = lines[i].trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty else { continue }
            let ind = indent(of: lines[i])
            guard ind > k.indent else { continue }
            insertAfter = i
            guard !trimmed.hasPrefix("#"), ind == entryIndent else { continue }
            // A name that already owns a nested list (`"+.cn":` then `- …`) is not a scalar
            // entry: a second key would be a duplicate-key error, and overwriting it would
            // drop resolvers the user chose.
            if let colon = trimmed.firstIndex(of: ":") {
                let name2 = String(trimmed[trimmed.startIndex..<colon])
                let value2 = String(trimmed[trimmed.index(after: colon)...])
                    .trimmingCharacters(in: .whitespaces)
                if normalized(name2) == normalized(name), value2.isEmpty || value2.hasPrefix("#") {
                    return (text, .failed)
                }
            }
            guard let (name2, value2) = splitMappingLine(trimmed) else { continue }
            if normalized(name2) == normalized(name) {
                if normalized(value2) == normalized(value) { return (text, .unchanged) }
                let head = String(repeating: " ", count: ind) + "\(quote(name)): \(quote(value))"
                lines[i] = keepTrailingComment(of: lines[i], replacement: head)
                return (lines.joined(separator: "\n"), .replaced)
            }
        }
        let insertAt = insertAfter + 1
        lines.insert(String(repeating: " ", count: entryIndent) + "\(quote(name)): \(quote(value))",
                     at: insertAt)
        return (lines.joined(separator: "\n"), .inserted)
    }

    // MARK: - Line helpers

    private struct BlockLocation {
        let line: Int
        let keyIndent: Int
        /// Where a new child key may be inserted: before the trailing blank
        /// lines that end the block, so the file keeps its spacing.
        let appendIndex: Int
    }

    private static func locateBlock(in lines: [String], name: String) -> BlockLocation? {
        guard let header = lines.firstIndex(where: {
            indent(of: $0) == 0 && isKeyHeader($0.trimmingCharacters(in: .whitespaces), key: name)
        }) else { return nil }

        var keyIndent: Int?
        var lastOwned = header
        for i in (header + 1)..<lines.count {
            let t = lines[i].trimmingCharacters(in: .whitespaces)
            if t.isEmpty { continue }
            if indent(of: lines[i]) == 0 { break }
            if keyIndent == nil, !t.hasPrefix("#") { keyIndent = indent(of: lines[i]) }
            lastOwned = i
        }
        return BlockLocation(line: header, keyIndent: keyIndent ?? 2, appendIndex: lastOwned + 1)
    }

    private struct KeyLocation {
        let line: Int
        let indent: Int
    }

    private static func locateKey(in lines: [String], block: BlockLocation, key: String) -> KeyLocation? {
        for i in (block.line + 1)..<lines.count {
            let t = lines[i].trimmingCharacters(in: .whitespaces)
            if t.isEmpty { continue }
            if indent(of: lines[i]) == 0 { return nil }
            guard indent(of: lines[i]) == block.keyIndent, !t.hasPrefix("#") else { continue }
            if isKeyHeader(t, key: key) { return KeyLocation(line: i, indent: block.keyIndent) }
        }
        return nil
    }

    private static func blockEnd(in lines: [String], keyLine: Int, keyIndent: Int) -> Int {
        for i in (keyLine + 1)..<lines.count {
            let t = lines[i].trimmingCharacters(in: .whitespaces)
            if t.isEmpty { continue }
            if indent(of: lines[i]) <= keyIndent { return i }
        }
        return lines.count
    }

    private static func indent(of line: String) -> Int {
        line.prefix { $0 == " " || $0 == "\t" }.count
    }

    private static func isKeyHeader(_ trimmed: String, key: String) -> Bool {
        guard trimmed.hasPrefix(key) else { return false }
        let rest = trimmed.dropFirst(key.count)
        guard let first = rest.first, first == ":" else { return false }
        return true
    }

    private static func flowRest(_ line: String) -> String? {
        guard let colon = line.firstIndex(of: ":") else { return nil }
        var rest = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        rest = YamlScalar.stripInlineComment(rest)
        guard let f = rest.first, f == "[" || f == "{" else { return nil }
        return rest
    }

    private static func parseFlowSequence(_ flow: String) -> [String] {
        var body = flow.trimmingCharacters(in: .whitespaces)
        if body.hasPrefix("["), body.hasSuffix("]") {
            body = String(body.dropFirst().dropLast())
        }
        return body.split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
    }

    private static func splitMappingLine(_ trimmed: String) -> (String, String)? {
        guard let colon = trimmed.firstIndex(of: ":") else { return nil }
        let name = String(trimmed[trimmed.startIndex..<colon]).trimmingCharacters(in: .whitespaces)
        let value = String(trimmed[trimmed.index(after: colon)...]).trimmingCharacters(in: .whitespaces)
        guard !name.isEmpty, !value.isEmpty else { return nil }
        guard value != "|" && value != ">" else { return nil }
        return (name, YamlScalar.stripInlineComment(value))
    }

    private static func keepTrailingComment(of original: String, replacement: String) -> String {
        guard let hash = original.range(of: " #") ?? original.range(of: "\t#") else { return replacement }
        return replacement + String(original[hash.lowerBound...])
    }

    private static func normalized(_ raw: String) -> String {
        var s = raw.trimmingCharacters(in: .whitespaces)
        if s.hasPrefix("- ") { s = String(s.dropFirst(2)) }
        s = YamlScalar.stripInlineComment(s).trimmingCharacters(in: .whitespaces)
        if s.count >= 2, (s.hasPrefix("\"") && s.hasSuffix("\"")) || (s.hasPrefix("'") && s.hasSuffix("'")) {
            s = String(s.dropFirst().dropLast())
        }
        return s
    }

    private static func quote(_ raw: String) -> String {
        let escaped = raw
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        return "\"\(escaped)\""
    }
}
