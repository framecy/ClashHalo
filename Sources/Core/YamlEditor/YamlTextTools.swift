import Foundation

/// YAML 导入预览统计、格式化与导出命名的纯逻辑。
/// 策略组名只能由 `ProviderUsage.groupNames(in:)` 提供，这里不解析组名。
public enum YamlTextTools {

    public struct Counts: Equatable {
        public var nodeCount: Int
        public var groupCount: Int
        public var ruleCount: Int
        public var bytes: Int
        public var hasProxyProviders: Bool
        public var nodeNames: [String]
    }

    public static func counts(
        in raw: String,
        groupNames: [String],
        hasProxyProviders: Bool
    ) -> Counts {
        let text = SubscriptionSniff.normalize(raw)
        var nodeCount = 0
        var ruleCount = 0
        var nodeNames: [String] = []
        var sawProviderKey = hasProxyProviders

        for block in topLevelBlocks(in: text) {
            let key = block.key
            if key == "proxy-providers" { sawProviderKey = true }
            switch key {
            case "proxies":
                let items = sequenceItems(afterHeaderValue: block.value, bodyLines: block.body)
                nodeCount += items.count
                for item in items {
                    if nodeNames.count >= 20 { break }
                    if let name = itemName(fromItem: item) { nodeNames.append(name) }
                }
            case "rules":
                ruleCount += sequenceItems(afterHeaderValue: block.value, bodyLines: block.body).count
            default:
                continue
            }
        }

        return Counts(
            nodeCount: nodeCount,
            groupCount: groupNames.count,
            ruleCount: ruleCount,
            bytes: raw.utf8.count,
            hasProxyProviders: sawProviderKey,
            nodeNames: nodeNames
        )
    }

    // MARK: - Section & sequence scanning (pure, quote/flow aware)

    private struct Block {
        let key: String
        let value: String
        let body: [String]
    }

    private static func topLevelBlocks(in text: String) -> [Block] {
        let lines = text.components(separatedBy: "\n")
        var blocks: [Block] = []
        var currentKey: String? = nil
        var currentValue = ""
        var currentBody: [String] = []

        func flush() {
            if let k = currentKey {
                blocks.append(Block(key: k, value: currentValue, body: currentBody))
            }
            currentKey = nil
            currentValue = ""
            currentBody = []
        }

        for line in lines {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty || trimmed.hasPrefix("#") {
                if currentKey != nil { currentBody.append(line) }
                continue
            }
            if !line.hasPrefix(" "), !line.hasPrefix("\t") {
                if trimmed.hasPrefix("- ") || trimmed == "-" || trimmed.hasPrefix("---") || trimmed.hasPrefix("...") {
                    // 0 缩进的序列项（`proxies:\n- name: ...`）仍属于当前块。
                    if currentKey != nil { currentBody.append(line); continue }
                    continue
                }
                if let colon = colonOutsideQuotes(trimmed) {
                    flush()
                    let kRaw = String(trimmed[..<colon]).trimmingCharacters(in: .whitespaces)
                    let key = kRaw.trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))
                    let val = YamlScalar.stripInlineComment(String(trimmed[trimmed.index(after: colon)...]))
                        .trimmingCharacters(in: .whitespaces)
                    currentKey = key
                    currentValue = val
                } else {
                    flush()
                }
            } else {
                if currentKey != nil { currentBody.append(line) }
            }
        }
        flush()
        return blocks
    }

    private static func colonOutsideQuotes(_ s: String) -> String.Index? {
        var quote: Character?
        var escaped = false
        var depth = 0
        for i in s.indices {
            let ch = s[i]
            if let q = quote {
                if escaped { escaped = false; continue }
                if q == "\"" && ch == "\\" { escaped = true; continue }
                if ch == q { quote = nil }
                continue
            }
            if ch == "\"" || ch == "'" { quote = ch; continue }
            if ch == "[" || ch == "{" { depth += 1; continue }
            if ch == "]" || ch == "}" { depth = max(0, depth - 1); continue }
            if ch == ":" && depth == 0 {
                let next = s.index(after: i)
                if next == s.endIndex || s[next] == " " || s[next] == "\t" || s[next] == "[" || s[next] == "{" {
                    return i
                }
            }
        }
        return nil
    }

    private static func sequenceItems(afterHeaderValue value: String, bodyLines: [String]) -> [String] {
        if value.hasPrefix("[") {
            return flowSequenceElements(value)
        }
        let nonEmpty = bodyLines.map { ($0, $0.trimmingCharacters(in: .whitespaces)) }
            .filter { !$0.1.isEmpty && !$0.1.hasPrefix("#") }
        guard !nonEmpty.isEmpty else { return [] }
        // 只有最小缩进的 `- ` 行才是列表项。
        let itemIndents = nonEmpty.compactMap { line, trimmed -> Int? in
            guard trimmed == "-" || trimmed.hasPrefix("- ") else { return nil }
            return indentWidth(line)
        }
        guard let baseIndent = itemIndents.min() else { return [] }
        var result: [String] = []
        for (line, trimmed) in nonEmpty {
            guard indentWidth(line) == baseIndent,
                  trimmed == "-" || trimmed.hasPrefix("- ") else { continue }
            result.append(String(trimmed.dropFirst(1)).trimmingCharacters(in: .whitespaces))
        }
        return result
    }

    private static func indentWidth(_ line: String) -> Int {
        var w = 0
        for ch in line {
            if ch == " " { w += 1 }
            else if ch == "\t" { w += 2 }
            else { break }
        }
        return w
    }

    private static func flowSequenceElements(_ value: String) -> [String] {
        // 括号匹配时忽略引号内的内容。
        guard let open = value.firstIndex(of: "[") else { return [] }
        var depth = 0
        var quote: Character?
        var escaped = false
        var elements: [String] = []
        var current = ""
        var i = open
        while i < value.endIndex {
            let ch = value[i]
            if let q = quote {
                current.append(ch)
                if escaped { escaped = false }
                else if q == "\"" && ch == "\\" { escaped = true }
                else if ch == q { quote = nil }
                i = value.index(after: i)
                continue
            }
            if ch == "\"" || ch == "'" { quote = ch; current.append(ch); i = value.index(after: i); continue }
            if ch == "[" || ch == "{" {
                depth += 1
                if depth > 1 { current.append(ch) }
                i = value.index(after: i)
                continue
            }
            if ch == "]" || ch == "}" {
                depth -= 1
                if depth == 0 {
                    let item = current.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !item.isEmpty { elements.append(item) }
                    break
                }
                current.append(ch)
                i = value.index(after: i)
                continue
            }
            if ch == "," && depth == 1 {
                let item = current.trimmingCharacters(in: .whitespacesAndNewlines)
                if !item.isEmpty { elements.append(item) }
                current = ""
                i = value.index(after: i)
                continue
            }
            current.append(ch)
            i = value.index(after: i)
        }
        return elements
    }

    private static func itemName(fromItem item: String) -> String? {
        if item.hasPrefix("{") {
            for pair in splitTopLevel(String(item.dropFirst().dropLast()), separator: ",") {
                guard let colon = colonOutsideQuotes(pair) else { continue }
                let k = String(pair[..<colon]).trimmingCharacters(in: .whitespaces)
                    .trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))
                if k == "name" {
                    return cleanScalar(String(pair[pair.index(after: colon)...]))
                }
            }
            return nil
        }
        guard let colon = colonOutsideQuotes(item) else { return nil }
        let k = String(item[..<colon]).trimmingCharacters(in: .whitespaces)
            .trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))
        guard k == "name" else { return nil }
        return cleanScalar(String(item[item.index(after: colon)...]))
    }

    private static func cleanScalar(_ raw: String) -> String? {
        let s = YamlScalar.stripInlineComment(raw).trimmingCharacters(in: .whitespaces)
        guard !s.isEmpty, !s.hasPrefix("&"), !s.hasPrefix("*") else { return nil }
        if s.hasPrefix("'") && s.hasSuffix("'") && s.count >= 2 {
            return String(s.dropFirst().dropLast()).replacingOccurrences(of: "''", with: "'")
        }
        if s.hasPrefix("\"") && s.hasSuffix("\"") && s.count >= 2 {
            let inner = String(s.dropFirst().dropLast())
            return inner.replacingOccurrences(of: "\\\"", with: "\"").replacingOccurrences(of: "\\\\", with: "\\")
        }
        return s.isEmpty ? nil : s
    }

    private static func splitTopLevel(_ s: String, separator: Character) -> [String] {
        var out: [String] = []
        var current = ""
        var quote: Character?
        var escaped = false
        var depth = 0
        for ch in s {
            if let q = quote {
                current.append(ch)
                if escaped { escaped = false }
                else if q == "\"" && ch == "\\" { escaped = true }
                else if ch == q { quote = nil }
                continue
            }
            if ch == "\"" || ch == "'" { quote = ch; current.append(ch); continue }
            if ch == "[" || ch == "{" { depth += 1; current.append(ch); continue }
            if ch == "]" || ch == "}" { depth = max(0, depth - 1); current.append(ch); continue }
            if ch == separator && depth == 0 {
                out.append(current); current = ""; continue
            }
            current.append(ch)
        }
        if !current.trimmingCharacters(in: .whitespaces).isEmpty { out.append(current) }
        return out
    }

    // MARK: - Safe formatting

    /// 格式化不能改变语义：只处理换行、BOM、行首 Tab、行尾空白、连续空行和 `key:value` 缺的空格，
    /// 跳过 URL、flow 与块标量内容。不重排引号与缩进，注释与锚点原样保留。
    public static func format(_ raw: String) -> (text: String, note: String) {
        let normalized = SubscriptionSniff.normalize(raw)
        let rawLines = normalized.components(separatedBy: "\n")
        var out: [String] = []
        var convertedTabs = false
        var inBlockScalar = false
        var blockScalarIndent = 0

        for line in rawLines {
            var l = line
            if l.hasPrefix("\t") || l.contains(" \t") || l.prefix(while: { $0 == " " || $0 == "\t" }).contains("\t") {
                var newPrefix = ""
                var restIdx = l.startIndex
                var changed = false
                while restIdx < l.endIndex {
                    if l[restIdx] == " " { newPrefix.append(" "); restIdx = l.index(after: restIdx) }
                    else if l[restIdx] == "\t" { newPrefix.append("  "); restIdx = l.index(after: restIdx); changed = true }
                    else { break }
                }
                if changed {
                    convertedTabs = true
                    l = newPrefix + String(l[restIdx...])
                }
            }
            l = String(l.reversed().drop(while: { $0 == " " || $0 == "\t" }).reversed())

            let trimmed = l.trimmingCharacters(in: .whitespaces)
            let indent = indentWidth(l)

            if inBlockScalar {
                if trimmed.isEmpty || indent > blockScalarIndent {
                    out.append(l)
                    continue
                } else {
                    inBlockScalar = false
                }
            }

            if isBlockScalarHeader(trimmed) {
                inBlockScalar = true
                blockScalarIndent = max(indent, 0)
                out.append(l)
                continue
            }

            if !trimmed.hasPrefix("#"), !trimmed.hasPrefix("-"), let colon = l.firstIndex(of: ":") {
                let before = l[..<colon]
                if !before.contains(" ") || before.hasPrefix("- ") {
                    let afterIdx = l.index(after: colon)
                    if afterIdx < l.endIndex {
                        let after = l[afterIdx...]
                        if let first = after.first, first != " ", first != "\t", first != "/", first != "[", first != "{", first != "\"", first != "'" {
                            // 避免误拆 `12:30` 这类值里的冒号。
                            if isPlainKey(before) {
                                l = String(before) + ": " + after
                            }
                        }
                    }
                }
            }
            out.append(l)
        }

        var collapsed: [String] = []
        var blankRun = 0
        for l in out {
            if l.isEmpty {
                blankRun += 1
                if blankRun <= 1 { collapsed.append(l) }
            } else {
                blankRun = 0
                collapsed.append(l)
            }
        }
        while collapsed.first == "" { collapsed.removeFirst() }
        while collapsed.last == "" { collapsed.removeLast() }

        let result = collapsed.joined(separator: "\n") + (collapsed.isEmpty ? "" : "\n")
        return (result, convertedTabs ? "已转换 Tab 缩进并整理空行/空格" : "已整理缩进空格与空行（未改动注释与值）")
    }

    private static func isPlainKey(_ before: Substring) -> Bool {
        var s = before.trimmingCharacters(in: .whitespaces)
        if s.hasPrefix("- ") { s = String(s.dropFirst(2)).trimmingCharacters(in: .whitespaces) }
        guard !s.isEmpty else { return false }
        return s.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_") }
    }

    private static func isBlockScalarHeader(_ trimmed: String) -> Bool {
        guard !trimmed.isEmpty, !trimmed.hasPrefix("#") else { return false }
        guard let colon = trimmed.firstIndex(of: ":") else { return false }
        let val = trimmed[trimmed.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        guard let first = val.first, first == "|" || first == ">" else { return false }
        let rest = val.dropFirst().filter { $0 != " " && $0 != "\t" }
        return rest.allSatisfy { $0.isNumber || $0 == "-" || $0 == "+" || $0 == "#" }
            || rest.contains("#")
    }

    // MARK: - Export file naming

    /// 名称依次取用户输入、`title`、首个策略组名，最后用 `ClashHalo-<N>节点-yyyyMMdd` 兜底。
    public static func exportFileName(name: String, content: String, groupNames: [String] = [], date: Date = Date()) -> String {
        var base = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if base.lowercased().hasSuffix(".yaml") { base = String(base.dropLast(5)) }
        if base.lowercased().hasSuffix(".yml") { base = String(base.dropLast(4)) }
        base = base.trimmingCharacters(in: .whitespacesAndNewlines)

        if base.isEmpty {
            base = topLevelTitle(in: content) ?? groupNames.first ?? ""
        }
        if base.isEmpty {
            let nodeCount = topLevelBlocks(in: content).first(where: { $0.key == "proxies" }).map {
                sequenceItems(afterHeaderValue: $0.value, bodyLines: $0.body).count
            } ?? 0
            let df = DateFormatter()
            df.dateFormat = "yyyyMMdd"
            base = nodeCount > 0 ? "ClashHalo-\(nodeCount)节点-\(df.string(from: date))" : "ClashHalo-\(df.string(from: date))"
        }

        let illegal = CharacterSet(charactersIn: "/\\:*?\"<>|\n\r\t")
            .union(.controlCharacters)
        var cleaned = base.unicodeScalars.map { scalar -> Character in
            illegal.contains(scalar) ? "_" : Character(scalar)
        }.reduce(into: "") { $0.append($1) }
        cleaned = cleaned.trimmingCharacters(in: CharacterSet(charactersIn: " ."))
        while cleaned.contains("__") { cleaned = cleaned.replacingOccurrences(of: "__", with: "_") }
        if cleaned.isEmpty { cleaned = "ClashHalo-配置" }
        if cleaned.count > 80 { cleaned = String(cleaned.prefix(80)) }
        return cleaned + ".yaml"
    }

    private static func topLevelTitle(in text: String) -> String? {
        let norm = SubscriptionSniff.normalize(text)
        for block in topLevelBlocks(in: norm) where block.key == "profile" {
            for line in block.body {
                let t = line.trimmingCharacters(in: .whitespaces)
                if let k = SubscriptionSniff.mappingKey(in: t), k == "title",
                   let colon = t.firstIndex(of: ":") {
                    let v = cleanScalar(String(t[t.index(after: colon)...]))
                    if let v, !v.isEmpty { return v }
                }
            }
        }
        for line in norm.components(separatedBy: "\n") {
            guard !line.hasPrefix(" "), !line.hasPrefix("\t") else { continue }
            if let k = SubscriptionSniff.mappingKey(in: line), k == "title",
               let colon = line.firstIndex(of: ":") {
                return cleanScalar(String(line[line.index(after: colon)...]))
            }
        }
        return nil
    }
}
