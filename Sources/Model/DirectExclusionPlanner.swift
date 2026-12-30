import Foundation

// MARK: - 直连网段排除（建议器）
// 把规则判为 DIRECT 的 IP 段建议写入 `tun.route-exclude-address`，让这些目标不进用户态协议栈。
// 实测每条新建连接经 TUN 比 native 多付「1 × 目标 RTT + 5~8 ms」。
//
// 只做建议，不能自动注入：`route-exclude-address` **强于所有规则**，网段一旦排除，
// 域名、进程、端口规则对它全部失效，所以必须由用户逐条采纳并留下归属记录。

public struct DirectExclusionProposal: Equatable {
    public let cidr: String
    public let rule: String
    public let order: Int
    public init(cidr: String, rule: String, order: Int) {
        self.cidr = cidr; self.rule = rule; self.order = order
    }
}

public struct DirectExclusionRejection: Equatable {
    public enum Reason: String, Equatable {
        /// 排除非 DIRECT 的网段等于把代理流量改成直连。
        case notDirect
        /// `/0`：排除它等于关掉 TUN。
        case defaultRoute
        /// 与 fake-ip 段相交：198.18.x 不可路由，排除它会断网。
        case fakeIPRange
        /// 链路专用前缀（回环/多播/链路本地）：排除没有收益，还会掩盖共存逻辑。
        case linkOnly
        /// 与本机直连网段相交：本来就直连。
        case localSubnet
        /// 更早的 IP 型规则以非 DIRECT 动作覆盖了它，first-match 下它不会走 DIRECT。
        case shadowed
        case unparsable
        case overCap
    }
    public let cidr: String
    public let rule: String
    public let reason: Reason
    public init(cidr: String, rule: String, reason: Reason) {
        self.cidr = cidr; self.rule = rule; self.reason = reason
    }
}

public struct DirectExclusionPlan: Equatable {
    public var proposals: [DirectExclusionProposal]
    public var rejections: [DirectExclusionRejection]
    /// 排除生效后，这些网段上不再被应用的非 DIRECT 规则条数。
    /// 无法静态判定具体会命中哪条，只能给出规模。
    public var blastRadius: Int
    public init(proposals: [DirectExclusionProposal] = [],
                rejections: [DirectExclusionRejection] = [],
                blastRadius: Int = 0) {
        self.proposals = proposals; self.rejections = rejections; self.blastRadius = blastRadius
    }
}

public enum DirectExclusionPlanner {

    /// mihomo 会把每一条都装成一条路由，上限用于避免路由表膨胀。
    public static let maxEntries = 256

    /// - Parameters:
    ///   - rules: 必须按 first-match 顺序。
    ///   - localSubnets: 本机直连网段（`PeerRouteGuard.localSubnetOwners()` 的键）。
    ///   - ipRuleSetNames: `behavior: ipcidr` 的 rule-provider 名，见 `ipRuleSetNames(inYAML:)`。
    public static func plan(rules: [RuleNode],
                            localSubnets: [String] = [],
                            ipRuleSetNames: Set<String> = [],
                            cap: Int = maxEntries) -> DirectExclusionPlan {

        var proposals: [DirectExclusionProposal] = []
        var rejections: [DirectExclusionRejection] = []
        var seen = Set<String>()
        var blast = 0
        // 更早的非 DIRECT IP 网段。
        var shadows: [String] = []
        // 求不出交集、只能视为「遮蔽一切」的规则序号；只影响排在它后面的规则。
        var blanketShadowOrder: Int? = nil

        func ruleText(_ r: RuleNode) -> String {
            let target = r.proxyGroup ?? r.action.rawValue
            return r.type == .match ? "\(r.type.rawValue),\(target)"
                                   : "\(r.type.rawValue),\(r.match),\(target)"
        }

        for (idx, rule) in rules.enumerated() where rule.isEnabled {
            if rule.action != .direct { blast += 1 }

            switch rule.type {
            case .ipCidr, .ipCidr6:
                guard rule.action == .direct else {
                    shadows.append(rule.match)
                    continue
                }
                let cidr = rule.match.trimmingCharacters(in: .whitespaces)
                guard RouteTable.IPPrefix(cidr) != nil else {
                    rejections.append(.init(cidr: cidr, rule: ruleText(rule), reason: .unparsable))
                    continue
                }
                if let reason = hardRejection(cidr, localSubnets: localSubnets) {
                    rejections.append(.init(cidr: cidr, rule: ruleText(rule), reason: reason))
                    continue
                }
                if let shadowAt = blanketShadowOrder, shadowAt < idx {
                    rejections.append(.init(cidr: cidr, rule: ruleText(rule), reason: .shadowed))
                    continue
                }
                if shadows.contains(where: { RouteTable.overlaps($0, cidr) }) {
                    rejections.append(.init(cidr: cidr, rule: ruleText(rule), reason: .shadowed))
                    continue
                }
                guard !seen.contains(cidr) else { continue }
                if proposals.count >= cap {
                    rejections.append(.init(cidr: cidr, rule: ruleText(rule), reason: .overCap))
                    continue
                }
                seen.insert(cidr)
                proposals.append(.init(cidr: cidr, rule: ruleText(rule), order: idx))

            case .ipSuffix, .ipAsn, .geoip, .srcIpCidr:
                // 这些规则能按 IP 命中，但 `match` 不是 CIDR，静态求不出交集。非 DIRECT 时按「遮蔽一切」处理：
                // 宁可不给建议，也不能给出会改变代理行为的建议。
                if rule.action != .direct { blanketShadowOrder = blanketShadowOrder ?? idx }

            case .ruleSet:
                // 只有 ipcidr 型 rule-provider 能按 IP 匹配，其余视为域名型，只计入爆炸半径。
                if rule.action != .direct, ipRuleSetNames.contains(rule.match) {
                    blanketShadowOrder = blanketShadowOrder ?? idx
                }

            default:
                break
            }
        }

        return DirectExclusionPlan(proposals: proposals.sorted { $0.order < $1.order },
                                   rejections: rejections,
                                   blastRadius: blast)
    }

    /// 只看地址本身、与规则顺序无关的硬闸门。
    public static func hardRejection(_ cidr: String, localSubnets: [String]) -> DirectExclusionRejection.Reason? {
        guard let prefix = RouteTable.IPPrefix(cidr) else { return .unparsable }
        if prefix.length == 0 { return .defaultRoute }
        if RouteTable.overlaps(cidr, "198.18.0.0/15") { return .fakeIPRange }
        // mihomo 的默认 v6 fake-ip 段。排除它会让 v6 客户端拿到不可路由的假地址而断网。
        // 这里不读 config，所以自定义的 fake-ip-range6 不受保护。
        if RouteTable.overlaps(cidr, "fdfe:dcba:9876::/64") { return .fakeIPRange }
        if CoexistenceProvenance.isProtectiveExclusion(cidr) { return .linkOnly }
        if localSubnets.contains(where: { RouteTable.overlaps($0, cidr) }) { return .localSubnet }
        return nil
    }

    /// `behavior: ipcidr` 的 rule-provider 名字。这类 RULE-SET 能按 IP 匹配，但网段在 provider
    /// 文件里，静态求不出交集；以非 DIRECT 动作排在前面时只能视为「遮蔽一切」。
    public static func ipRuleSetNames(inYAML text: String) -> Set<String> {
        var names = Set<String>()
        var inBlock = false
        var current: String?
        for raw in text.components(separatedBy: .newlines) {
            let line = raw
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty || trimmed.hasPrefix("#") { continue }
            let indent = line.prefix(while: { $0 == " " }).count
            let isTopLevel = indent == 0 && !trimmed.hasPrefix("-")
            if isTopLevel {
                inBlock = trimmed.hasPrefix("rule-providers:")
                current = nil
                continue
            }
            guard inBlock else { continue }
            if indent == 2, trimmed.hasSuffix(":") {
                current = String(trimmed.dropLast()).trimmingCharacters(in: .whitespaces)
                continue
            }
            if indent >= 4, let name = current, trimmed.hasPrefix("behavior:") {
                let value = trimmed.dropFirst("behavior:".count).trimmingCharacters(in: .whitespaces)
                if value == "ipcidr" { names.insert(name) }
            }
        }
        return names
    }

    /// 只保留在当前规则下仍然成立的采纳项，否则规则改了，路由还会按旧决定排除。
    public static func effective(accepted: [String], plan: DirectExclusionPlan) -> [String] {
        let allowed = Set(plan.proposals.map(\.cidr))
        return accepted.filter { allowed.contains($0) }.sorted()
    }
}
