import Foundation

/// 顶层配置块（`dns:` / `tun:` …）的行级读写，支持任意缩进与单行 / 多行 `{…}` 写法。
/// 无法安全改写的形态（别名、标签）一律保持原文，绝不写出半成品 YAML。
public enum YamlConfigBlocks {

    // MARK: 定位

    /// 顶层 `key:` 行的键名与冒号后的原文；键可带引号。
    static func topLevelEntry(_ line: String) -> (key: String, rest: String)? {
        guard let first = line.first, !first.isWhitespace, first != "#", first != "-" else { return nil }
        let key: String, after: Substring
        if first == "\"" || first == "'" {
            let body = line.dropFirst()
            guard let close = body.firstIndex(of: first) else { return nil }
            key = String(body[..<close])
            after = body[body.index(after: close)...]
        } else {
            guard let colon = line.indices.first(where: { i in
                guard line[i] == ":" else { return false }
                let next = line.index(after: i)
                return next == line.endIndex || line[next].isWhitespace
            }) else { return nil }
            key = String(line[..<colon])
            after = line[colon...]
        }
        guard after.first == ":" else { return nil }
        let rest = after.dropFirst()
        guard rest.isEmpty || rest.first!.isWhitespace else { return nil }
        return (key, rest.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    static func index(of key: String, in lines: [String]) -> Int? {
        lines.firstIndex { topLevelEntry($0)?.key == key }
    }

    /// 新增顶层键的插入位置：必须在 `---` 之后，否则内核只会读到插入的那一小份文档。
    static func topInsertIndex(_ lines: [String]) -> Int {
        for (i, line) in lines.enumerated() {
            let t = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if t == "---" || t.hasPrefix("--- #") { return i + 1 }
            if t.isEmpty || t.hasPrefix("#") || t.hasPrefix("%") { continue }
            return 0
        }
        return 0
    }

    // MARK: `{…}` 展开

    /// 把 `key: {…}` 改写成块写法。返回 false 表示该形态无法安全编辑，`lines` 未改动。
    static func normalizeToBlock(_ key: String, in lines: inout [String]) -> Bool {
        guard let start = index(of: key, in: lines), let entry = topLevelEntry(lines[start]) else { return false }
        let value = entry.rest.hasPrefix("#") ? "" : YamlScalar.stripInlineComment(entry.rest)
        if value.isEmpty { return true }
        if value.hasPrefix("&"), !value.contains(where: \.isWhitespace) { return true }
        if value == "{}" || value == "~" || value == "null" {
            lines[start] = "\(key):"
            return true
        }
        guard let flow = flowEntries(startingAt: start, value: entry.rest, in: lines) else { return false }
        lines.replaceSubrange(start...flow.end, with: ["\(key):"] + flow.entries.map { "  \($0.key): \($0.value)" })
        return true
    }

    private static func flowEntries(startingAt start: Int, value: String, in lines: [String])
        -> (entries: [(key: String, value: String)], end: Int)? {
        guard value.hasPrefix("{") else { return nil }
        var text = "", depth = 0, quote: Character?, escaped = false
        var end = start
        scan: while true {
            let source = end == start ? value : lines[end]
            var previous: Character = " "
            for ch in source {
                if let q = quote {
                    text.append(ch)
                    if escaped { escaped = false }
                    else if q == "\"", ch == "\\" { escaped = true }
                    else if ch == q { quote = nil }
                    previous = ch
                    continue
                }
                if ch == "#", previous.isWhitespace { break }
                if depth == 0, !text.isEmpty {
                    guard ch.isWhitespace else { return nil }
                    previous = ch
                    continue
                }
                if ch == "\"" || ch == "'" { quote = ch }
                if ch == "{" || ch == "[" { depth += 1 }
                if ch == "}" || ch == "]" { depth -= 1 }
                text.append(ch)
                previous = ch
            }
            if depth == 0 { break scan }
            text.append(" ")
            end += 1
            guard end < lines.count else { return nil }
        }
        let inner = text.trimmingCharacters(in: .whitespaces).dropFirst().dropLast()
        var entries: [(key: String, value: String)] = []
        for item in splitTopLevel(String(inner)) {
            let t = item.trimmingCharacters(in: .whitespaces)
            if t.isEmpty { continue }
            guard let pair = splitPair(t) else { return nil }
            entries.append(pair)
        }
        return (entries, end)
    }

    private static func splitTopLevel(_ s: String) -> [String] {
        var out: [String] = [], cur = "", depth = 0, quote: Character?, escaped = false
        for ch in s {
            if let q = quote {
                cur.append(ch)
                if escaped { escaped = false }
                else if q == "\"", ch == "\\" { escaped = true }
                else if ch == q { quote = nil }
                continue
            }
            switch ch {
            case "\"", "'": quote = ch
            case "{", "[": depth += 1
            case "}", "]": depth -= 1
            case "," where depth == 0:
                out.append(cur); cur = ""
                continue
            default: break
            }
            cur.append(ch)
        }
        out.append(cur)
        return out
    }

    private static func splitPair(_ s: String) -> (key: String, value: String)? {
        let first = s.first!
        if first == "\"" || first == "'" {
            let body = s.dropFirst()
            guard let close = body.firstIndex(of: first) else { return nil }
            let after = body[body.index(after: close)...].drop { $0 == " " }
            guard after.first == ":" else { return nil }
            return (YamlScalar.quoteIfNeeded(String(body[..<close])),
                    after.dropFirst().trimmingCharacters(in: .whitespaces))
        }
        guard let r = s.range(of: ": ") else {
            return s.hasSuffix(":") ? (String(s.dropLast()), "") : nil
        }
        return (String(s[..<r.lowerBound]), s[r.upperBound...].trimmingCharacters(in: .whitespaces))
    }

    // MARK: 子键

    static func indent(_ line: String) -> Int { line.prefix { $0 == " " || $0 == "\t" }.count }

    /// `lines[parent]` 的直接子行范围内，名为 `key` 的整个节点（含其下的列表 / 映射，不含尾随注释）。
    static func childRange(parent: Int, key: String, in lines: [String]) -> Range<Int>? {
        var childIndent: Int?
        var i = parent + 1
        while i < lines.count {
            let t = lines[i].trimmingCharacters(in: .whitespacesAndNewlines)
            if t.isEmpty || t.hasPrefix("#") { i += 1; continue }
            let ind = indent(lines[i])
            if ind == 0 { return nil }
            let level = childIndent ?? ind
            childIndent = level
            if ind == level, let entry = topLevelEntry(t), entry.key == key {
                return i..<nodeEnd(at: i, indent: level, in: lines)
            }
            i += 1
        }
        return nil
    }

    /// 与键同缩进的 `- item` 仍属于该键，这是合法且常见的 YAML 写法。
    static func nodeEnd(at start: Int, indent level: Int, in lines: [String]) -> Int {
        var end = start + 1, i = start + 1
        while i < lines.count {
            let t = lines[i].trimmingCharacters(in: .whitespacesAndNewlines)
            if t.isEmpty || t.hasPrefix("#") { i += 1; continue }
            let ind = indent(lines[i])
            guard ind > level || (ind == level && (t == "-" || t.hasPrefix("- "))) else { break }
            i += 1
            end = i
        }
        return end
    }

    public static func hasChild(_ key: String, of parent: String, in text: String) -> Bool {
        var lines = text.components(separatedBy: "\n")
        guard normalizeToBlock(parent, in: &lines), let p = index(of: parent, in: lines) else { return false }
        return childRange(parent: p, key: key, in: lines) != nil
    }

    public static func removingChild(_ key: String, of parent: String, from text: String) -> String {
        guard hasChild(key, of: parent, in: text) else { return text }
        var lines = text.components(separatedBy: "\n")
        guard normalizeToBlock(parent, in: &lines), let p = index(of: parent, in: lines),
              let range = childRange(parent: p, key: key, in: lines) else { return text }
        lines.removeSubrange(range)
        return lines.joined(separator: "\n")
    }

    public static func removingTopLevel(_ key: String, from text: String) -> String {
        var lines = text.components(separatedBy: "\n")
        guard let i = index(of: key, in: lines) else { return text }
        lines.removeSubrange(i..<nodeEnd(at: i, indent: 0, in: lines))
        return lines.joined(separator: "\n")
    }

    // MARK: 客户端固定改写

    /// 没有 `tun:` 块时不新建；关闭时若本就没写 `enable`（缺省为关）也不改动。
    public static func settingTunEnabled(_ on: Bool, in text: String) -> String {
        let lines = text.components(separatedBy: "\n")
        guard index(of: "tun", in: lines) != nil, on || hasChild("enable", of: "tun", in: text) else { return text }
        return YamlScalar.applyingScalars(["tun": ["enable": on]], to: text)
    }

    /// `nil` 删除 `device`，让内核重新自行分配接口名。
    public static func settingTunDevice(_ name: String?, in text: String) -> String {
        guard index(of: "tun", in: text.components(separatedBy: "\n")) != nil else { return text }
        guard let name else { return removingChild("device", of: "tun", from: text) }
        return YamlScalar.applyingScalars(["tun": ["device": name]], to: text)
    }

    /// 低内存默认值，只补缺失的键，不覆盖用户设置。
    public static func memoryOptimized(_ text: String) -> String {
        var next = text
        let lines = text.components(separatedBy: "\n")
        for (key, value) in [("geodata-mode", "true"), ("geodata-loader", "memconservative")]
        where index(of: key, in: lines) == nil {
            var l = next.components(separatedBy: "\n")
            l.insert("\(key): \(value)", at: topInsertIndex(l))
            next = l.joined(separator: "\n")
        }
        guard index(of: "dns", in: lines) != nil else { return next }
        if !hasChild("cache-max-size", of: "dns", in: next) {
            // 旧版本写的是内核不识别的 `dns.size`，就地换成真正生效的键。
            next = removingChild("size", of: "dns", from: next)
            next = YamlScalar.applyingScalars(["dns": ["cache-max-size": 1500]], to: next)
        }
        if !hasChild("cache-algorithm", of: "dns", in: next) {
            next = YamlScalar.applyingScalars(["dns": ["cache-algorithm": "lru"]], to: next)
        }
        return next
    }

    // MARK: 读取

    /// 顶层标量 + 一层子键（标量或字符串列表）。更深的映射与顶层列表不展开。
    public static func parse(_ text: String) -> [String: Any] {
        let lines = text.components(separatedBy: "\n")
        var result: [String: Any] = [:]
        var i = 0
        while i < lines.count {
            guard let entry = topLevelEntry(lines[i]) else { i += 1; continue }
            let value = entry.rest.hasPrefix("#") ? "" : YamlScalar.stripInlineComment(entry.rest)
            if value.hasPrefix("{"), let flow = flowEntries(startingAt: i, value: entry.rest, in: lines) {
                if !flow.entries.isEmpty {
                    result[entry.key] = Dictionary(flow.entries.map { ($0.key, YamlScalar.parse($0.value)) },
                                                   uniquingKeysWith: { _, new in new })
                }
                i = flow.end + 1
                continue
            }
            if !value.isEmpty, !value.hasPrefix("&") {
                result[entry.key] = YamlScalar.parse(value)
                i += 1
                continue
            }
            let (children, next) = parseChildren(from: i + 1, in: lines)
            if !children.isEmpty { result[entry.key] = children }
            i = next
        }
        return result
    }

    private static func parseChildren(from start: Int, in lines: [String]) -> ([String: Any], Int) {
        var dict: [String: Any] = [:]
        var level: Int?, lastKey: String?
        var i = start
        while i < lines.count {
            let t = lines[i].trimmingCharacters(in: .whitespacesAndNewlines)
            if t.isEmpty || t.hasPrefix("#") { i += 1; continue }
            let ind = indent(lines[i])
            let isItem = t == "-" || t.hasPrefix("- ")
            if ind == 0, !isItem { break }
            if isItem {
                if let key = lastKey {
                    let raw = String(t.dropFirst()).trimmingCharacters(in: .whitespaces)
                    var arr = dict[key] as? [String] ?? []
                    arr.append(YamlScalar.parse(raw) as? String ?? YamlScalar.stripInlineComment(raw))
                    dict[key] = arr
                }
                i += 1
                continue
            }
            if level == nil { level = ind }
            if ind == level, let entry = topLevelEntry(t) {
                let v = entry.rest.hasPrefix("#") ? "" : entry.rest
                dict[entry.key] = v.isEmpty ? [String]() : YamlScalar.parse(v)
                lastKey = entry.key
            }
            i += 1
        }
        return (dict, i)
    }
}
