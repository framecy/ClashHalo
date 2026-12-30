import Foundation

/// 基于游标的词法行解析器，用于安全替换 YAML 中的 `rules:` 节点，
/// 100% 保护其上下的所有配置（proxies, proxy-groups, 甚至文件头部的注释）。
public final class YamlRuleASTEngine {
    
    public enum EngineError: Error {
        case fileReadError
        case parseError(String)
    }
    
    /// mihomo 认可的规则**参数**（写在第 4 个字段）。除此之外的备注一律写成
    /// YAML 行尾注释：第 4 个字段是参数槽，把「公司内网」这类散文写进去，
    /// 内核不会报错（2026-10-20 实测 `-t` 通过）但语义是错的，而且与真实选项名
    /// 撞车时会静默改变行为（备注写成 `src` 就真成了参数）。
    static let ruleParameterTokens: Set<String> = ["no-resolve", "src"]

    /// 行扫描统一入口：先把 CRLF 归一成 LF，再按裸 `\n` 分割。
    ///
    /// 口径与 `EngineControl.readConfigFile` 的裸 `\n` 行扫描同源。此前本文件两种
    /// 分割混用：`components(separatedBy: .newlines)` 把 `\r` 与 `\n` 各当一个
    /// 分隔符，CRLF 文件每两行之间多出一条空行（保留注释的重写会原样写回，等于
    /// 每行后垫一空行）；裸 `"\n"` 分割则让 `\r` 残留行尾、注入行与旧行换行符
    /// 混杂。归一后 LF / CRLF 两种文件走同一扫描口径，写回统一 LF。
    private static func configLines(_ yaml: String) -> [String] {
        yaml.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
    }

    /// 将 RuleNode 序列化为符合 Clash 规范的字符串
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

        // MATCH 规则无需 match 参数
        if node.type == .match {
            return line("MATCH,\(actionStr)")
        }
        return line("\(node.type.rawValue),\(node.match),\(actionStr)")
    }

    /// Split a rule line on top-level commas only. Logical rules carry a nested
    /// expression like `AND,((DOMAIN,a.com),(NETWORK,TCP)),PROXY`; a naive split
    /// breaks that expression into unrelated fields.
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

    /// 取行尾注释（`#` 之后的内容）。与 `YamlScalar.stripInlineComment` 同一口径：
    /// 只认空白之后的 `#`，引号开头的不算注释。用于把注释读回 `note`，
    /// 保证「写出去 → 读回来」不丢用户填的备注。
    static func trailingComment(in text: String) -> String? {
        guard let first = text.first, first != "'", first != "\"" else { return nil }
        var cut: String.Index?
        for sep in [" #", "\t#"] {
            if let r = text.range(of: sep), cut == nil || r.lowerBound < cut! { cut = r.lowerBound }
        }
        guard let c = cut else { return nil }
        // `c` 是空白字符的位置，注释正文在 `#` 之后。
        let hash = text.index(after: c)
        guard text[hash] == "#" else { return nil }
        let comment = text[text.index(after: hash)...].trimmingCharacters(in: .whitespaces)
        return comment.isEmpty ? nil : comment
    }
    
    /// 将单行规则反序列化为 RuleNode
    public static func parseLine(_ line: String) -> RuleNode? {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        let isEnabled = !trimmed.hasPrefix("#")
        let cleaned = trimmed.trimmingCharacters(in: CharacterSet(charactersIn: "#")).trimmingCharacters(in: .whitespaces)
        guard cleaned.hasPrefix("-") else { return nil }
        
        var content = cleaned.dropFirst().trimmingCharacters(in: .whitespaces)
        // 先取出可能的行尾注释：它可能是用户填的备注（见 serialize）。
        let commentNote = Self.trailingComment(in: content)
        // YAML semantics via YamlScalar: a `#` starts a comment only after
        // whitespace and never inside a quoted scalar — so `a.example.com#v2`
        // is data. The old first-`#` cut silently deleted any rule whose value
        // contained `#` the moment the editor saved.
        content = YamlScalar.stripInlineComment(content)
        let parts = splitRuleFields(content)
        guard parts.count >= 2 else { return nil } // 至少 TYPE,ACTION (MATCH)
        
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
        // Backward compatibility: the legacy model exposed a lone parameter
        // token (e.g. no-resolve) through `note`. Keep that mirror when there is
        // no real comment, while `parameters` remains the structured truth.
        if extras.note == nil, commentNote == nil, extras.parameters.count == 1 {
            extras.note = extras.parameters[0]
        }
        return RuleNode(type: type, match: match, action: action, sort: 0, isEnabled: isEnabled,
                        proxyGroup: proxyGroup, note: extras.note, parameters: extras.parameters)
    }
    
    /// 获取文件中的所有规则
    public static func extractRules(from yaml: String) -> [RuleNode] {
        extractRulesDetailed(from: yaml).rules
    }

    /// Extract parsed rules plus opaque lines that must stay at their original
    /// anchor. Unknown rule-shaped lines are never promoted to editable nodes.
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
    
    /// 在 `rules:` 块**首部**插入一行序列化后的规则，其余字节原样保留。
    ///
    /// 为什么需要它：`injectRules` 是「按节点列表重建整个规则块」，块内的注释行与
    /// 空行不属于任何节点，重建时会被丢弃——用真实配置实测一次空往返（extract →
    /// inject，不做任何修改）就是 925 行 → 875 行、43 行块内注释消失。连接页的
    /// 一键「独立制裁」只应增加一行规则，不该顺带删掉用户手写的证据注释。
    ///
    /// 只处理块状写法（`rules:` 裸键或 `rules: []`）。其它内联形式无法在不破坏语义
    /// 的前提下安全插入，返回 nil 让调用方如实报错，而不是写出一份坏 YAML。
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
                // 去掉行尾注释与空格再判断形态：`rules:` / `rules:  ` / `rules: # 备注`
                // 都是块状写法，`rules: []` 是空块，这两种才做手术。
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
                // 形如 `rules: [{…}]` 的内联数组：不做手术，交由调用方报错。
                return nil
            }
            out.append(raw)
        }

        guard inserted else {
            // 写成 `"rules":` 时再补一个同名键，内核会以重复键拒绝整份配置。
            guard !lines.contains(where: { YamlConfigBlocks.topLevelEntry($0)?.key == "rules" }) else { return nil }
            // 没有 rules: 块：末尾补一个（与 injectRules 的兜底一致）。
            if let last = out.last, !last.isEmpty { out.append("") }
            out.append("rules:")
            out.append("  " + serialized)
            return out.joined(separator: "\n")
        }
        return out.joined(separator: "\n")
    }

    /// 删除 `rules:` 块内匹配 `type + match` 的行，其余字节原样保留
    /// （含块内注释与空行）。
    ///
    /// 判据复用 `parseLine`，保证「能删掉的」与规则页「能读出来的」是同一套理解，
    /// 不引入第二套 YAML 解析。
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
                continue  // 丢弃这一条同匹配规则；注释与空行不受影响
            }
            out.append(raw)
        }
        return out.joined(separator: "\n")
    }

    /// 一条规则只能占一行。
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
        /// 删除后仍留在 `rules:` 块内的上一行和下一行。行号会因别处的编辑失效，
        /// 邻居不会；旧版本保存的撤销记录没有这两项。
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
    /// all match the given node. `removeRuleLines(type:match:)` above predates
    /// per-target removal and would also delete same-domain rules pointing at
    /// other policy groups.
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

    /// Count enabled/disabled RULE-SET rules that reference a provider name.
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

    /// 按节点列表重写 `rules:` 块，**保留块内注释与空行**（注释跟随它原本描述的那条规则）。
    ///
    /// 这是 `injectRules` 的替代品，给规则页保存用。`injectRules` 把整个块按节点重建，
    /// 块内注释/空行不属于任何节点，于是每次保存都被清掉——真实配置实测一次空往返
    /// 925 行 → 875 行、含 `#` 的行 161 → 119 行。那些注释正是用户手写的证据链
    /// （「某域名 12 次 i/o timeout，故提前放行」），不能因为点一次保存就消失。
    ///
    /// 语义：
    /// - 注释/空行按「它后面紧邻的那条规则」归属；规则被删除时，注释转交给原本紧随
    ///   其后的存活规则，末尾无处可去则留在块尾——**任何情况下注释都不丢**。
    /// - 未改动的规则沿用原始行文本（缩进、行尾写法逐字节不变）。因此「打开规则页
    ///   不做任何修改直接保存」得到的文件与原文件完全一致。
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
                    // 与 insertRuleLine 同口径：剥行尾注释与空格后判形态。
                    // 只有裸键 `rules:`（含 `rules: # 备注`）是块状写法；内联数组
                    // （`rules: […]`，含 `rules:[]`）无法安全重写——旧版漏判后在
                    // 末尾再补一个 rules: 块，产生重复键，解码器拒绝或 last-wins
                    // 静默吞掉全部旧规则（CFG-6）。显式报错，交调用方如实提示。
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
                // 第 k 个能解析成规则的块内行，对应 load() 时的第 k 个节点。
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

        // 没有 rules 块：末尾补建（与 injectRules 的兜底一致）。
        if rulesKeyLine == nil {
            if let last = out.last, !last.isEmpty { out.append("") }
            out.append("rules:")
            for node in nodes { out.append("  " + serialize(node: node)) }
        }
        return out.joined(separator: "\n")
    }

    /// 块内一行的归类。
    private enum BlockRow {
        /// 注释或空行（原样输出）。
        case plain(String)
        /// 一条规则行；`id` 是 `load()` 时对应节点的 id。
        case rule(id: UUID, raw: String)
        /// 无法解析的规则行；固定锚定在加载时前一条规则之后，不参与注释搬移。
        case opaque(raw: String, anchorID: UUID?)
    }

    /// 重建 `rules:` 块。注释跟随规则移动，删掉的规则把注释移交给下一条存活规则。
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
                // 一条规则前的注释归它；若同一 id 已出现过（重复匹配的规则行），追加。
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

        // 被删掉的规则：注释移交给原本紧随其后的存活规则（正向携带 carry，
        // 与文档一致）；末尾无处可去则留块尾。旧版反向遍历把注释挂到了前一条
        // 存活规则上，方向与文档相反（CFG-9）。
        let alive = Set(nodes.map(\.id))
        var carry: [String] = []
        var effective: [UUID: [String]] = [:]
        var effectiveOpaque: [UUID: [String]] = [:]
        for loaded in loadedNodes {
            let own = comments[loaded.id] ?? []
            let ownOpaque = opaqueByAnchor[loaded.id] ?? []
            if alive.contains(loaded.id) {
                // carry 来自前面被删规则的注释，own 是本规则紧邻的注释：
                // carry 在前才保持文件原有顺序。
                effective[loaded.id] = carry + own
                effectiveOpaque[loaded.id] = ownOpaque
                carry = []
            } else {
                carry += own
                carry += ownOpaque
            }
        }
        tail = carry + tail

        // `rules:` 这一行由扫描阶段原样输出（含行尾注释），这里只产出块内内容。
        var result: [String] = []
        result.append(contentsOf: leadingOpaque)

        // 原始行（用于未改动规则逐字节复用）与缩进。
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

    /// 将新的 RuleNode 列表安全注入到 YAML 字符串中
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

                    // 立刻注入新的规则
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

            // 如果不在 rules 块内，保留原样
            if !inRulesBlock {
                newLines.append(line)
            }
            // 如果在 rules 块内，丢弃原来的子行（我们已经按节点列表重新序列化）
        }
        
        // 如果原文件没有 rules: 块，则在末尾追加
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
