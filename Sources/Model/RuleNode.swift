import Foundation

/// Mihomo 官方支持的 26 种核心规则类型 (严格枚举)
public enum MihomoRuleType: String, CaseIterable, Codable, Equatable {
    case domain = "DOMAIN"
    case domainSuffix = "DOMAIN-SUFFIX"
    case domainKeyword = "DOMAIN-KEYWORD"
    case domainWildcard = "DOMAIN-WILDCARD"
    case domainRegex = "DOMAIN-REGEX"
    case geosite = "GEOSITE"
    case ipCidr = "IP-CIDR"
    case ipCidr6 = "IP-CIDR6"
    case ipSuffix = "IP-SUFFIX"
    case ipAsn = "IP-ASN"
    case geoip = "GEOIP"
    case srcGeoip = "SRC-GEOIP"
    case srcIpCidr = "SRC-IP-CIDR"
    case port = "PORT"
    case dstPort = "DST-PORT"
    case srcPort = "SRC-PORT"
    case inPort = "IN-PORT"
    case processPath = "PROCESS-PATH"
    case processName = "PROCESS-NAME"
    case processNameWildcard = "PROCESS-NAME-WILDCARD"
    case processNameRegex = "PROCESS-NAME-REGEX"
    case network = "NETWORK"
    case dscp = "DSCP"
    case ruleSet = "RULE-SET"
    case subRule = "SUB-RULE"
    case and = "AND"
    case or = "OR"
    case not = "NOT"
    case match = "MATCH"
}

/// 流量处理策略
public enum RuleAction: String, CaseIterable, Codable, Equatable {
    case direct = "DIRECT"
    case reject = "REJECT"
    case rejectDrop = "REJECT-DROP"
    case pass = "PASS"
    case compatible = "COMPATIBLE"
    case proxy = "PROXY"
}

/// 单条规则的原子数据结构
public struct RuleNode: Identifiable, Codable, Equatable {
    public let id: UUID
    public var type: MihomoRuleType
    public var match: String
    public var action: RuleAction
    public var sort: Int
    public var isEnabled: Bool
    public var proxyGroup: String?
    public var note: String?
    /// Rule parameter tokens such as `no-resolve` / `src`. Kept separate from
    /// the human-readable note so a comma-separated parameter is not mistaken
    /// for a comment or silently dropped on save.
    public var parameters: [String]
    
    public init(id: UUID = UUID(), type: MihomoRuleType, match: String, action: RuleAction, sort: Int, isEnabled: Bool = true, proxyGroup: String? = nil, note: String? = nil, parameters: [String] = []) {
        self.id = id
        self.type = type
        self.match = match
        self.action = action
        self.sort = sort
        self.isEnabled = isEnabled
        self.proxyGroup = proxyGroup
        self.note = note
        self.parameters = parameters
    }
}

/// A rule-shaped line the parser cannot understand. It is never shown as an
/// editable rule and never moves with its neighbours; save writes it back at
/// its original anchor.
public struct OpaqueRuleLine: Identifiable, Equatable {
    public let id: UUID
    public let raw: String
    /// Index among parsed rules at load time; `nil` means before the first rule.
    public let afterRuleIndex: Int?
    public let anchorID: UUID?

    public init(id: UUID = UUID(), raw: String, afterRuleIndex: Int?, anchorID: UUID?) {
        self.id = id
        self.raw = raw
        self.afterRuleIndex = afterRuleIndex
        self.anchorID = anchorID
    }
}

public struct RuleExtraction: Equatable {
    public let rules: [RuleNode]
    public let opaque: [OpaqueRuleLine]

    public init(rules: [RuleNode], opaque: [OpaqueRuleLine]) {
        self.rules = rules
        self.opaque = opaque
    }
}

public enum RuleDiffKind: String, Equatable {
    case added, removed, modified, moved
}

public struct RuleDiffItem: Equatable {
    public let kind: RuleDiffKind
    public let index: Int
    public let old: RuleNode?
    public let new: RuleNode?

    public init(kind: RuleDiffKind, index: Int, old: RuleNode?, new: RuleNode?) {
        self.kind = kind
        self.index = index
        self.old = old
        self.new = new
    }
}

public enum RuleDiff {
    /// Compare two rule lists by stable id. `sort` is order metadata, not
    /// content, so a pure reorder is reported as `.moved`, not `.modified`.
    public static func diff(before: [RuleNode], after: [RuleNode]) -> [RuleDiffItem] {
        let beforeIndex = Dictionary(before.enumerated().map { ($0.element.id, $0.offset) }, uniquingKeysWith: { a, _ in a })
        let afterIndex = Dictionary(after.enumerated().map { ($0.element.id, $0.offset) }, uniquingKeysWith: { a, _ in a })
        var items: [RuleDiffItem] = []

        for (i, node) in after.enumerated() {
            guard let oldIndex = beforeIndex[node.id] else {
                items.append(RuleDiffItem(kind: .added, index: i, old: nil, new: node))
                continue
            }
            let old = before[oldIndex]
            if !sameContent(old, node) {
                items.append(RuleDiffItem(kind: .modified, index: i, old: old, new: node))
            } else if oldIndex != i {
                items.append(RuleDiffItem(kind: .moved, index: i, old: old, new: node))
            }
        }
        for (i, node) in before.enumerated() where afterIndex[node.id] == nil {
            items.append(RuleDiffItem(kind: .removed, index: i, old: node, new: nil))
        }
        return items.sorted { $0.index < $1.index }
    }

    public static func sameContent(_ a: RuleNode, _ b: RuleNode) -> Bool {
        a.type == b.type && a.match == b.match && a.action == b.action
            && a.isEnabled == b.isEnabled && a.proxyGroup == b.proxyGroup
            && a.note == b.note && a.parameters == b.parameters
    }

    public static func summary(_ items: [RuleDiffItem]) -> String {
        let added = items.filter { $0.kind == .added }.count
        let removed = items.filter { $0.kind == .removed }.count
        let modified = items.filter { $0.kind == .modified }.count
        let moved = items.filter { $0.kind == .moved }.count
        return "新增 \(added) · 删除 \(removed) · 修改 \(modified) · 移动 \(moved)"
    }

    /// Human-readable affected range (1-based, inclusive). nil when identical.
    public static func affectedRange(before: [RuleNode], after: [RuleNode]) -> String? {
        let items = diff(before: before, after: after)
        guard !items.isEmpty else { return nil }
        let lo = (items.map(\.index).min() ?? 0) + 1
        let hi = (items.map(\.index).max() ?? 0) + 1
        return lo == hi ? "第 \(lo) 条" : "第 \(lo)–\(hi) 条"
    }
}
