import Foundation

/// 行级解析器：只替换 YAML 中的 `rules:` 节点，其上下的配置与注释原样保留。
public final class YamlRuleASTEngine {
    
    public enum EngineError: Error {
        case fileReadError
        case parseError(String)
    }
    
    /// mihomo 认可的规则参数（写在第 4 个字段）。备注必须写成 YAML 行尾注释：
    /// 把散文写进参数槽，内核 `-t` 不会报错但语义是错的，与真实选项名撞车时
    /// 还会静默改变行为（备注写成 `src` 就真成了参数）。
    static let ruleParameterTokens: Set<String> = ["no-resolve", "src"]

    /// 行扫描统一入口：先把 CRLF 归一成 LF，再按 `\n` 分割，写回统一 LF。
    /// 不要用 `components(separatedBy: .newlines)`：它把 `\r` 与 `\n` 各当一个分隔符，
    /// CRLF 文件每两行之间会多出一条空行。
    private static func configLines(_ yaml: String) -> [String] {
        yaml.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
    }

    public static func serialize(node: RuleNode) -> String {
        let prefix = node.isEnabled ? "-" : "# -"
        let rawNote = node.note?.trimmingCharacters(in: .whitespaces) ?? ""
        var parameters = node.parameters
        let noteIsParameter = ruleParameterTokens.contains(rawNote.lowercased())
        if noteIsParameter, !rawNote.isEmpty, !parameters.contains(where: { $0.lowercased() == rawNote.lowercased() }) {
            parameters.append(rawNote)
        }
        let comment: String? = (!noteIsParameter && !rawNote.isEmpty) ? rawNote : nil

        func line(_ body: String) -> String {
            var out = "\(prefix) \(body)"
            if !parameters.isEmpty { out += "," + parameters.joined(separator: ",") }
            if let comment { out += " # \(comment)" }
            return out
        }

        let actionStr: String
        if node.action == .proxy {
            actionStr = node.proxyGroup ?? "PROXY"
        } else {
            actionStr = node.action.rawValue
        }

        if node.type == .match {
            return line("MATCH,\(actionStr)")
        }
        return line("\(node.type.rawValue),\(node.match),\(actionStr)")
    }

    /// Split on top-level commas only: logical rules carry a nested expression
    /// like `AND,((DOMAIN,a.com),(NETWORK,TCP)),PROXY`.
    static func splitRuleFields(_ content: String) -> [String] {
        var fields: [String] = []
        var current = ""
        var depth = 0
        var quote: Character? = nil
        var escaped = false
        for ch in content {
            if let q = quote {
                current.append(ch)
                if escaped { escaped = false }
                else if q == "\"" && ch == "\\" { escaped = true }
                else if ch == q { quote = nil }
                continue
            }
            if ch == "'" || ch == "\"" { quote = ch; current.append(ch); continue }
            if ch == "(" { depth += 1; current.append(ch); continue }
            if ch == ")" { depth = max(0, depth - 1); current.append(ch); continue }
            if ch == ",", depth == 0 {
                fields.append(current.trimmingCharacters(in: .whitespaces))
                current = ""
                continue
            }
            current.append(ch)
        }
        fields.append(current.trimmingCharacters(in: .whitespaces))
        return fields
    }

    private static func parseAction(_ raw: String) -> (RuleAction, String?) {
        switch raw.uppercased() {
        case "DIRECT": return (.direct, nil)
        case "REJECT": return (.reject, nil)
        case "REJECT-DROP": return (.rejectDrop, nil)
        case "PASS": return (.pass, nil)
        case "COMPATIBLE": return (.compatible, nil)
        default: return (.proxy, raw)
        }
    }

    private static func parseExtras(_ extras: ArraySlice<String>, comment: String?) -> (parameters: [String], note: String?) {
        var parameters: [String] = []
        var note: String? = nil
        for raw in extras {
            let token = raw.trimmingCharacters(in: .whitespaces)
            guard !token.isEmpty else { continue }
            if ruleParameterTokens.contains(token.lowercased()) {
                parameters.append(token)
            } else if note == nil {
                note = token
            }
        }
        if note == nil { note = comment }
        return (parameters, note)
    }

    /// 取行尾注释，与 `YamlScalar.stripInlineComment` 同一口径：只认空白之后的 `#`。
    /// 用于把注释读回 `note`，保证写出去再读回来不丢用户填的备注。
    static func trailingComment(in text: String) -> String? {
        guard let first = text.first, first != "'", first != "\"" else { return nil }
        var cut: String.Index?
        for sep in [" #", "\t#"] {
            if let r = text.range(of: sep), cut == nil || r.lowerBound < cut! { cut = r.lowerBound }
        }
        guard let c = cut else { return nil }
        let hash = text.index(after: c)
        guard text[hash] == "#" else { return nil }
        let comment = text[text.index(after: hash)...].trimmingCharacters(in: .whitespaces)
        return comment.isEmpty ? nil : comment
    }
    
    public static func parseLine(_ line: String) -> RuleNode? {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        let isEnabled = !trimmed.hasPrefix("#")
        let cleaned = trimmed.trimmingCharacters(in: CharacterSet(charactersIn: "#")).trimmingCharacters(in: .whitespaces)
        guard cleaned.hasPrefix("-") else { return nil }
        
        var content = cleaned.dropFirst().trimmingCharacters(in: .whitespaces)
        // 行尾注释可能是用户填的备注（见 serialize），必须先取出。
        let commentNote = Self.trailingComment(in: content)
        // A `#` starts a comment only after whitespace and never inside a quoted
        // scalar, so `a.example.com#v2` is data.
        content = YamlScalar.stripInlineComment(content)
        let parts = splitRuleFields(content)
        guard parts.count >= 2 else { return nil }
        
        let typeStr = parts[0]
        guard let type = MihomoRuleType(rawValue: typeStr.uppercased()) else { return nil }

        if type == .match {
            let (action, proxyGroup) = parseAction(parts[1])
            let extras = parseExtras(parts.dropFirst(2), comment: commentNote)
            return RuleNode(type: type, match: "", action: action, sort: 0, isEnabled: isEnabled,
                            proxyGroup: proxyGroup, note: extras.note, parameters: extras.parameters)
        }
        
        guard parts.count >= 3 else { return nil }
        let match = parts[1]
        let (action, proxyGroup) = parseAction(parts[2])
        var extras = parseExtras(parts.dropFirst(3), comment: commentNote)
        // Backward compatibility: the legacy model exposed a lone parameter token
        // (e.g. no-resolve) through `note`. `parameters` remains the structured truth.
        if extras.note == nil, commentNote == nil, extras.parameters.count == 1 {
            extras.note = extras.parameters[0]
        }
        return RuleNode(type: type, match: match, action: action, sort: 0, isEnabled: isEnabled,
                        proxyGroup: proxyGroup, note: extras.note, parameters: extras.parameters)
    }
    
    public static func extractRules(from yaml: String) -> [RuleNode] {
        extractRulesDetailed(from: yaml).rules
    }

    /// Unknown rule-shaped lines stay opaque at their original anchor and are never
    /// promoted to editable nodes.
    public static func extractRulesDetailed(from yaml: String) -> RuleExtraction {
        let lines = configLines(yaml)
        var rules: [RuleNode] = []
        var opaque: [OpaqueRuleLine] = []
        var inRulesBlock = false
        var sortIndex = 0
        var lastRuleID: UUID? = nil

        for line in lines {
            let trimmed = line.trimmingCharacters(in: .whitespaces)

            let isTopLevelKey = !line.hasPrefix(" ") && !line.hasPrefix("\t") && !trimmed.isEmpty && !trimmed.hasPrefix("-") && !trimmed.hasPrefix("#")

            if isTopLevelKey {
                inRulesBlock = line.hasPrefix("rules:")
                continue
            }

            if inRulesBlock {
                if let node = parseLine(line) {
                    var n = node
                    n.sort = sortIndex
                    rules.append(n)
                    lastRuleID = n.id
                    sortIndex += 1
                } else {
                    let looksLikeRule = trimmed.hasPrefix("-") || trimmed.hasPrefix("# -")
                    if looksLikeRule {
                        opaque.append(OpaqueRuleLine(
                            raw: line,
                            afterRuleIndex: lastRuleID == nil ? nil : sortIndex - 1,
                            anchorID: lastRuleID))
                    }
                }
            }
        }
        return RuleExtraction(rules: rules, opaque: opaque)
    }
    
    /// 在 `rules:` 块首部插入一行序列化后的规则，其余字节原样保留。
    /// 不能用 `injectRules` 代替：它按节点重建整个块，会丢掉用户手写的注释与空行。
    ///
    /// 只处理块状写法（`rules:` 裸键或 `rules: []`）。其它内联形式无法安全插入，
    /// 返回 nil 让调用方报错，而不是写出一份坏 YAML。
    public static func insertRuleLine(_ line: String, into yaml: String) -> String? {
        let serialized = line.trimmingCharacters(in: .whitespacesAndNewlines)
        // 换行会让一条规则变成多行 YAML，等于夹带写入别的配置。
        guard isSingleLine(serialized) else { return nil }
        let lines = configLines(yaml)
        let indent = rulesBlock(in: lines).flatMap { ruleIndent(in: lines[$0]) } ?? "  "
        var out: [String] = []
        out.reserveCapacity(lines.count + 1)
        var inserted = false

        for raw in lines {
            let trimmed = raw.trimmingCharacters(in: .whitespaces)
            let isTopLevelKey = !raw.hasPrefix(" ") && !raw.hasPrefix("\t")
                && !trimmed.isEmpty && !trimmed.hasPrefix("-") && !trimmed.hasPrefix("#")

            if !inserted, isTopLevelKey, trimmed.hasPrefix("rules:") {
                // `rules:`、`rules: # 备注` 与空块 `rules: []` 才能安全插入。
                let head = YamlScalar.stripInlineComment(raw)
                    .replacingOccurrences(of: " ", with: "")
                    .trimmingCharacters(in: .whitespaces)
                if head == "rules:" {
                    out.append(raw)          // 原行照抄，行尾注释不能丢
                    out.append(indent + serialized)
                    inserted = true
                    continue
                }
                if head == "rules:[]" {
                    out.append("rules:")
                    out.append("  " + serialized)
                    inserted = true
                    continue
                }
                // 形如 `rules: [{…}]` 的内联数组交由调用方报错。
                return nil
            }
            out.append(raw)
        }

        guard inserted else {
            // 写成 `"rules":` 时再补一个同名键，内核会以重复键拒绝整份配置。
            guard !lines.contains(where: { YamlConfigBlocks.topLevelEntry($0)?.key == "rules" }) else { return nil }
            if let last = out.last, !last.isEmpty { out.append("") }
            out.append("rules:")
            out.append("  " + serialized)
            return out.joined(separator: "\n")
        }
        return out.joined(separator: "\n")
    }

    /// 删除 `rules:` 块内匹配 `type + match` 的行，其余字节原样保留。
    /// 判据复用 `parseLine`，保证「能删掉的」与规则页「能读出来的」一致。
    public static func removeRuleLines(type: MihomoRuleType, match: String, from yaml: String) -> String {
        let lines = configLines(yaml)
        var out: [String] = []
        out.reserveCapacity(lines.count)
        var inRulesBlock = false

        for raw in lines {
            let trimmed = raw.trimmingCharacters(in: .whitespaces)
            let isTopLevelKey = !raw.hasPrefix(" ") && !raw.hasPrefix("\t")
                && !trimmed.isEmpty && !trimmed.hasPrefix("-") && !trimmed.hasPrefix("#")
            if isTopLevelKey {
                inRulesBlock = trimmed == "rules:" || trimmed.hasPrefix("rules:")
                out.append(raw)
                continue
            }
            if inRulesBlock, let node = parseLine(raw),
               node.type == type, node.match == match {
                continue  // 只丢弃同匹配规则；注释与空行不受影响
            }
            out.append(raw)
        }
        return out.joined(separator: "\n")
    }

    public static func isSingleLine(_ text: String) -> Bool {
        !text.contains(where: \.isNewline)
    }

    /// `rules:` 块内容的行范围（不含键所在行）；没有块状 `rules:` 时返回 nil。
    private static func rulesBlock(in lines: [String]) -> Range<Int>? {
        func isTopLevelKey(_ line: String) -> Bool {
            guard let first = line.first else { return false }
            return !first.isWhitespace && first != "-" && first != "#"
        }
        guard let key = lines.firstIndex(where: { isTopLevelKey($0) && $0.hasPrefix("rules:") }) else { return nil }
        let head = YamlScalar.stripInlineComment(lines[key]).replacingOccurrences(of: " ", with: "")
        guard head == "rules:" else { return nil }
        let end = lines[(key + 1)...].firstIndex(where: isTopLevelKey) ?? lines.count
        return (key + 1)..<end
    }

    /// 块内已有规则的缩进。同一个列表里混用两种缩进，内核会拒绝整份配置。
    private static func ruleIndent(in block: ArraySlice<String>) -> String? {
        block.first { $0.trimmingCharacters(in: .whitespaces).hasPrefix("-") }
            .map { String($0.prefix { $0 == " " || $0 == "\t" }) }
    }

    /// 被删除的规则行，保留原文与位置，供撤销使用。
    public struct RemovedRuleLine: Equatable, Sendable {
        /// 删除前所在的行号（换行归一为 LF 后，从 0 开始）。
        public let lineIndex: Int
        public let text: String
        /// 删除后仍留在 `rules:` 块内的上一行和下一行。行号会因别处的编辑失效，邻居不会。
        /// 旧的撤销记录没有这两项。
        public let previous: String?
        public let next: String?

        public init(lineIndex: Int, text: String, previous: String? = nil, next: String? = nil) {
            self.lineIndex = lineIndex
            self.text = text
            self.previous = previous
            self.next = next
        }
    }

    /// Removes only rules whose `type + match + action + proxyGroup + enabled`
    /// all match the given node. `removeRuleLines(type:match:)` would also delete
    /// same-domain rules pointing at other policy groups.
    public static func removeExactRuleLines(node target: RuleNode, from yaml: String)
        -> (yaml: String, removed: [RemovedRuleLine]) {
        let lines = configLines(yaml)
        var out: [String] = []
        out.reserveCapacity(lines.count)
        var hits: [Int] = []
        var inRulesBlock = false

        for (idx, raw) in lines.enumerated() {
            let trimmed = raw.trimmingCharacters(in: .whitespaces)
            let isTopLevelKey = !raw.hasPrefix(" ") && !raw.hasPrefix("\t")
                && !trimmed.isEmpty && !trimmed.hasPrefix("-") && !trimmed.hasPrefix("#")
            if isTopLevelKey {
                inRulesBlock = trimmed == "rules:" || trimmed.hasPrefix("rules:")
                out.append(raw)
                continue
            }
            if inRulesBlock, let node = parseLine(raw),
               node.type == target.type, node.match == target.match,
               node.action == target.action,
               (node.proxyGroup ?? "") == (target.proxyGroup ?? ""),
               node.isEnabled == target.isEnabled {
                hits.append(idx)
                continue
            }
            out.append(raw)
        }
        let block = rulesBlock(in: lines) ?? 0..<0
        let kept = block.filter { !hits.contains($0) }
        let removed = hits.map { idx in
            RemovedRuleLine(lineIndex: idx, text: lines[idx],
                            previous: kept.last { $0 < idx }.map { lines[$0] },
                            next: kept.first { $0 > idx }.map { lines[$0] })
        }
        return (out.joined(separator: "\n"), removed)
    }

    /// 把删除的规则放回原位，只会写进 `rules:` 块；没有这个块时返回 nil。
    ///
    /// 依次尝试：前后邻居都在 → 只剩一个邻居 → 原行号（限制在块内，且不越过
    /// 兜底的 MATCH，否则恢复的规则永远不会命中）。
    public static func restoreRemovedRuleLines(_ removed: [RemovedRuleLine], into yaml: String) -> String? {
        var lines = configLines(yaml)
        var runs: [[RemovedRuleLine]] = []
        for item in removed.sorted(by: { $0.lineIndex < $1.lineIndex }) {
            if let last = runs.last?.last, last.lineIndex + 1 == item.lineIndex {
                runs[runs.count - 1].append(item)
            } else {
                runs.append([item])
            }
        }
        for run in runs {
            guard let block = rulesBlock(in: lines), let first = run.first else { return nil }
            let position = restorePosition(for: first, in: lines, block: block)
            let indent = ruleIndent(in: lines[block])
            lines.insert(contentsOf: run.map { item in
                let body = item.text.trimmingCharacters(in: .whitespaces)
                guard let indent, body.hasPrefix("-") else { return item.text }
                return indent + item.text.drop { $0 == " " || $0 == "\t" }
            }, at: position)
        }
        return lines.joined(separator: "\n")
    }

    private static func restorePosition(for item: RemovedRuleLine, in lines: [String], block: Range<Int>) -> Int {
        func isAnchor(_ text: String?) -> Bool {
            !(text ?? "").trimmingCharacters(in: .whitespaces).isEmpty
        }
        func nearest(_ slots: [Int]) -> Int? {
            slots.min { abs($0 - item.lineIndex) < abs($1 - item.lineIndex) }
        }
        let slots = Array(block.lowerBound...block.upperBound)
        func before(_ slot: Int) -> String? { slot > block.lowerBound ? lines[slot - 1] : nil }
        func after(_ slot: Int) -> String? { slot < block.upperBound ? lines[slot] : nil }

        if isAnchor(item.previous) || isAnchor(item.next) {
            if let slot = nearest(slots.filter { before($0) == item.previous && after($0) == item.next }) { return slot }
            if isAnchor(item.previous), let slot = nearest(slots.filter { before($0) == item.previous }) { return slot }
            if isAnchor(item.next), let slot = nearest(slots.filter { after($0) == item.next }) { return slot }
        }
        let lastRule = lines[block].lastIndex { $0.trimmingCharacters(in: .whitespaces).hasPrefix("-") }
        let match = lines[block].firstIndex { parseLine($0).map { $0.isEnabled && $0.type == .match } ?? false }
        let upper = match ?? lastRule.map { $0 + 1 } ?? block.lowerBound
        return min(max(item.lineIndex, block.lowerBound), upper)
    }

    public static func ruleSetRuleStats(name: String, in yaml: String) -> (enabled: Int, disabled: Int) {
        let matching = extractRules(from: yaml).filter { $0.type == .ruleSet && $0.match == name }
        return (matching.filter(\.isEnabled).count, matching.filter { !$0.isEnabled }.count)
    }

    /// Enable/disable every RULE-SET rule referencing `name`, leaving the
    /// provider definition and all comments/opaque lines intact. Returns nil
    /// when no matching rule exists (so the UI can disable the action).
    public static func setRuleSetEnabled(_ name: String, enabled: Bool, in yaml: String) -> String? {
        let nodes = extractRules(from: yaml)
        let matchingIDs = Set(nodes.filter { $0.type == .ruleSet && $0.match == name }.map(\.id))
        guard !matchingIDs.isEmpty else { return nil }
        var edited = nodes
        for i in edited.indices where matchingIDs.contains(edited[i].id) {
            edited[i].isEnabled = enabled
        }
        return try? injectRulesPreservingComments(edited, into: yaml, loadedNodes: nodes)
    }

    /// 按节点列表重写 `rules:` 块，任何情况下都不丢块内注释。
    ///
    /// - 注释/空行归属它后面紧邻的那条规则；规则被删除时，注释转交给原本紧随其后的
    ///   存活规则，没有则留在块尾。
    /// - 未改动的规则沿用原始行文本，因此不做修改直接保存得到的文件与原文件一致。
    public static func injectRulesPreservingComments(_ nodes: [RuleNode],
                                                     into yaml: String,
                                                     loadedNodes: [RuleNode]) throws -> String {
        let lines = configLines(yaml)
        var out: [String] = []
        out.reserveCapacity(lines.count + nodes.count)

        var inRulesBlock = false
        var rulesKeyLine: String? = nil
        var rows: [BlockRow] = []
        var blockDone = false
        var parsedCount = 0
        var lastRuleID: UUID? = nil

        for raw in lines {
            let trimmed = raw.trimmingCharacters(in: .whitespaces)

            let isTopLevelKey = !raw.hasPrefix(" ") && !raw.hasPrefix("\t")
                && !trimmed.isEmpty && !trimmed.hasPrefix("-") && !trimmed.hasPrefix("#")

            if isTopLevelKey {
                if inRulesBlock, !blockDone {
                    out.append(contentsOf: renderBlock(nodes: nodes, loadedNodes: loadedNodes, rows: rows))
                    blockDone = true
                }
                if trimmed.hasPrefix("rules:") {
                    // 内联数组（`rules: […]`，含 `rules:[]`）无法安全重写，必须报错：在末尾再补
                    // 一个 rules: 块会产生重复键，被解码器拒绝或静默吞掉全部旧规则。
                    let head = YamlScalar.stripInlineComment(raw)
                        .replacingOccurrences(of: " ", with: "")
                        .trimmingCharacters(in: .whitespaces)
                    guard head == "rules:" else {
                        throw EngineError.parseError(
                            "rules 是内联数组写法（rules: […]），规则页暂不支持保存这种形态。请改成块状写法（rules: 独占一行，每条规则一行）后重试")
                    }
                    inRulesBlock = true
                    rulesKeyLine = raw
                    rows = []
                } else {
                    inRulesBlock = false
                }
                out.append(raw)
                continue
            }

            if inRulesBlock {
                let parsed = parseLine(raw)
                if parsed != nil, parsedCount < loadedNodes.count {
                    let id = loadedNodes[parsedCount].id
                    rows.append(.rule(id: id, raw: raw))
                    lastRuleID = id
                    parsedCount += 1
                } else if parsed != nil {
                    // More parsed rules than load() saw: keep the extra line
                    // verbatim rather than silently dropping it.
                    rows.append(.opaque(raw: raw, anchorID: lastRuleID))
                } else {
                    let trimmed = raw.trimmingCharacters(in: .whitespaces)
                    if trimmed.hasPrefix("-") || trimmed.hasPrefix("# -") {
                        rows.append(.opaque(raw: raw, anchorID: lastRuleID))
                    } else {
                        rows.append(.plain(raw))
                    }
                }
                continue
            }

            out.append(raw)
        }

        if inRulesBlock, !blockDone {
            out.append(contentsOf: renderBlock(nodes: nodes, loadedNodes: loadedNodes, rows: rows))
        }

        if rulesKeyLine == nil {
            if let last = out.last, !last.isEmpty { out.append("") }
            out.append("rules:")
            for node in nodes { out.append("  " + serialize(node: node)) }
        }
        return out.joined(separator: "\n")
    }

    private enum BlockRow {
        case plain(String)
        /// 一条规则行；`id` 是 `load()` 时对应节点的 id。
        case rule(id: UUID, raw: String)
        /// 无法解析的规则行；固定锚定在加载时前一条规则之后，不参与注释搬移。
        case opaque(raw: String, anchorID: UUID?)
    }

    /// 注释跟随规则移动，删掉的规则把注释移交给下一条存活规则。
    private static func renderBlock(nodes: [RuleNode],
                                    loadedNodes: [RuleNode],
                                    rows: [BlockRow]) -> [String] {
        var comments: [UUID: [String]] = [:]
        var opaqueByAnchor: [UUID: [String]] = [:]
        var leadingOpaque: [String] = []
        var pending: [String] = []

        for row in rows {
            switch row {
            case .plain(let text):
                pending.append(text)
            case .rule(let id, _):
                comments[id, default: []].append(contentsOf: pending)
                pending = []
            case .opaque(let raw, let anchorID):
                var block = pending
                block.append(raw)
                if let anchorID {
                    opaqueByAnchor[anchorID, default: []].append(contentsOf: block)
                } else {
                    leadingOpaque.append(contentsOf: block)
                }
                pending = []
            }
        }
        var tail = pending

        // 必须正向遍历：注释移交给原本紧随其后的存活规则，而不是前一条。
        let alive = Set(nodes.map(\.id))
        var carry: [String] = []
        var effective: [UUID: [String]] = [:]
        var effectiveOpaque: [UUID: [String]] = [:]
        for loaded in loadedNodes {
            let own = comments[loaded.id] ?? []
            let ownOpaque = opaqueByAnchor[loaded.id] ?? []
            if alive.contains(loaded.id) {
                // carry 来自前面被删规则的注释，在前才保持文件原有顺序。
                effective[loaded.id] = carry + own
                effectiveOpaque[loaded.id] = ownOpaque
                carry = []
            } else {
                carry += own
                carry += ownOpaque
            }
        }
        tail = carry + tail

        // `rules:` 这一行由扫描阶段原样输出，这里只产出块内内容。
        var result: [String] = []
        result.append(contentsOf: leadingOpaque)

        var rawByID: [UUID: String] = [:]
        for row in rows { if case .rule(let id, let raw) = row, rawByID[id] == nil { rawByID[id] = raw } }
        let loadedByID = Dictionary(loadedNodes.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })

        for node in nodes {
            for extra in effective[node.id] ?? [] {
                result.append(contentsOf: extra.components(separatedBy: "\n"))
            }
            let unchanged = loadedByID[node.id].map { serialize(node: $0) == serialize(node: node) } ?? false
            if unchanged, let raw = rawByID[node.id] {
                result.append(raw)
            } else {
                let indent = rawByID[node.id].map { raw in
                    String(raw.prefix { $0 == " " || $0 == "\t" })
                } ?? "  "
                result.append(indent + serialize(node: node))
            }
            for extra in effectiveOpaque[node.id] ?? [] {
                result.append(contentsOf: extra.components(separatedBy: "\n"))
            }
        }
        for extra in tail {
            result.append(contentsOf: extra.components(separatedBy: "\n"))
        }
        return result
    }

    /// 按节点列表重建整个 `rules:` 块，块内注释与空行会丢失。
    /// 需要保留注释时用 `injectRulesPreservingComments`。
    public static func injectRules(_ nodes: [RuleNode], into yaml: String) throws -> String {
        let lines = configLines(yaml)
        var newLines: [String] = []

        var inRulesBlock = false
        var rulesInjected = false

        for line in lines {
            let trimmed = line.trimmingCharacters(in: .whitespaces)

            let isTopLevelKey = !line.hasPrefix(" ") && !line.hasPrefix("\t") && !trimmed.isEmpty && !trimmed.hasPrefix("-") && !trimmed.hasPrefix("#")

            if isTopLevelKey {
                if line.hasPrefix("rules:") {
                    inRulesBlock = true
                    newLines.append(line)

                    let sortedNodes = nodes.sorted { $0.sort < $1.sort }
                    for node in sortedNodes {
                        newLines.append("  " + serialize(node: node))
                    }
                    rulesInjected = true
                    continue
                } else {
                    inRulesBlock = false
                }
            }

            if !inRulesBlock {
                newLines.append(line)
            }
        }
        
        if !rulesInjected {
            if !newLines.isEmpty && !newLines.last!.isEmpty {
                newLines.append("")
            }
            newLines.append("rules:")
            let sortedNodes = nodes.sorted { $0.sort < $1.sort }
            for node in sortedNodes {
                newLines.append("  " + serialize(node: node))
            }
        }
        
        return newLines.joined(separator: "\n")
    }
}
