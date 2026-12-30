import Foundation

// MARK: - 连接页「一键独立制裁」的规则决策
//
// 这一键直接改用户的 config.yaml，写错字段要等 reload 失败或流量走错才暴露，
// 所以决策放在可单独测试的纯逻辑里，UI 只把结果交给「备份 → 校验 → reload → 失败回滚」事务。

enum QuickRuleKind: String, CaseIterable {
    case direct
    case reject
    case processGroup
}

/// 一条连接里可用于生成规则的证据。
///
/// `host` 是展示用主机名（可能是 `?`）。fake-ip 下域名连接的 `dstIP` 常为空，
/// 真实地址在 `remoteDestination`。
struct QuickRuleContext: Equatable {
    var host: String
    var dstIP: String
    var remoteDestination: String
    var process: String
    /// 该连接当前命中的策略组（`chains.last`）。
    var group: String
    var availableGroups: [String]
}

struct QuickRulePlan: Equatable {
    let type: MihomoRuleType
    let match: String
    let action: RuleAction
    let proxyGroup: String?
    /// 同类型同匹配、行为不同、应被本次操作替换掉的旧规则 id。
    /// 替换而不是并列，避免留下一条永远不生效的副本。
    let replaceIDs: [UUID]
    /// 已有等价规则：不写盘、只断开连接。
    let isNoop: Bool
}

enum QuickRule {

    /// 与 `Chains.last` 同源的内置项，不是策略组。
    static let builtinActions: Set<String> = ["DIRECT", "REJECT", "REJECT-DROP", "PASS", "COMPATIBLE"]

    static func target(_ c: QuickRuleContext) -> (type: MihomoRuleType, match: String)? {
        let host = c.host.trimmingCharacters(in: .whitespaces)
        let dst = c.dstIP.trimmingCharacters(in: .whitespaces)
        let remote = c.remoteDestination.trimmingCharacters(in: .whitespaces)

        // `?` 是字段缺失占位，`—` 是进程占位——都不是可写进规则的目标。
        let plausibleHost = !host.isEmpty && host != "?" && host != "—"

        // host 本身是 IP：必须写 IP-CIDR，不能写域名后缀。
        if plausibleHost, isIPAddress(host) { return ipRule(host) }

        // host 与 dstIP 不同才说明这是域名。
        if plausibleHost, host != dst { return (.domainSuffix, host) }

        // 裸 IP 连接。remoteDestination 可能带端口（v4 `ip:port`、v6 `[v6]:port`），
        // 必须先剥端口再判定，否则会写出带括号的坏 CIDR。
        for ip in [dst, remote] {
            let host = hostWithoutPort(ip)
            if !host.isEmpty && host != "?" && isIPAddress(host) { return ipRule(host) }
        }
        return nil
    }

    /// v6 裸地址至少有两个冒号，所以只剥「恰好一个冒号」的 v4 形态，不会误伤。
    static func hostWithoutPort(_ s: String) -> String {
        let t = s.trimmingCharacters(in: .whitespaces)
        if t.hasPrefix("[") {
            guard let close = t.firstIndex(of: "]") else { return t }
            return String(t[t.index(after: t.startIndex)..<close])
        }
        if t.filter({ $0 == ":" }).count == 1, let colon = t.firstIndex(of: ":") {
            return String(t[..<colon])
        }
        return t
    }

    /// v4 必须写 `IP-CIDR`，v6 才写 `IP-CIDR6`：写反了整条规则无效。
    /// 前缀必须显式：v6 裸 IP 不带 /128 会被内核拒绝。
    private static func ipRule(_ ip: String) -> (type: MihomoRuleType, match: String) {
        if ip.contains(":") {
            // isIPAddress 对 v6 很宽松，可能放进已带前缀的 CIDR，不能重复叠加。
            return (.ipCidr6, ip.contains("/") ? ip : "\(ip)/128")
        }
        return (.ipCidr, "\(ip)/32")
    }

    static func processTarget(_ c: QuickRuleContext) -> (match: String, group: String)? {
        let raw = c.process.trimmingCharacters(in: .whitespaces)
        guard !raw.isEmpty, raw != "—" else { return nil }
        // PROCESS-NAME 匹配的是可执行文件名；`process` 有时是带路径的全名。
        let name = (raw as NSString).lastPathComponent
        guard !name.isEmpty else { return nil }

        let group = c.group.trimmingCharacters(in: .whitespaces)
        guard !group.isEmpty, group != "?",
              !builtinActions.contains(group.uppercased()),
              c.availableGroups.contains(group) else { return nil }
        return (name, group)
    }

    /// 生成决策；`nil` 表示这一键在界面上应当置灰。
    static func plan(_ kind: QuickRuleKind,
                     context c: QuickRuleContext,
                     existing: [RuleNode]) -> QuickRulePlan? {
        let type: MihomoRuleType
        let match: String
        let action: RuleAction
        let group: String?

        switch kind {
        case .direct, .reject:
            guard let t = target(c) else { return nil }
            type = t.type
            match = t.match
            action = (kind == .direct) ? .direct : .reject
            group = nil
        case .processGroup:
            guard let p = processTarget(c) else { return nil }
            type = .processName
            match = p.match
            action = .proxy
            group = p.group
        }

        let same = existing.filter { $0.type == type && $0.match == match }
        let equivalent = same.first {
            $0.isEnabled && $0.action == action && normalizedGroup($0) == group
        }
        if equivalent != nil {
            return QuickRulePlan(type: type, match: match, action: action, proxyGroup: group,
                                 replaceIDs: [], isNoop: true)
        }
        return QuickRulePlan(type: type, match: match, action: action, proxyGroup: group,
                             replaceIDs: same.map(\.id), isNoop: false)
    }

    /// 规则当前指向的目标，用于同一键连点两次时不重复写盘。
    static func normalizedGroup(_ node: RuleNode) -> String? {
        node.action == .proxy ? node.proxyGroup : nil
    }

    /// 严格四段十进制 IPv4：不能用 `Int(p)` 判定，它会放行 "+1" 与 "01"，
    /// 写出的 `IP-CIDR,+1.x.x.x/32` 会被内核拒载。v6 口径宽松，由 ipRule 补 /128。
    /// 本文件独立编译进 quickrule-tests，不能引用 DeviceIdentity 的同名判定。
    static func isIPAddress(_ s: String) -> Bool {
        if s.contains(":") { return s.contains("::") || s.filter { $0 == ":" }.count >= 2 }
        let parts = s.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4 else { return false }
        return parts.allSatisfy(isStrictIPv4Octet)
    }

    private static func isStrictIPv4Octet(_ p: Substring) -> Bool {
        guard (1...3).contains(p.count),
              p.allSatisfy({ $0.isASCII && $0.isNumber }) else { return false }
        if p.count > 1, p.first == "0" { return false }
        return (0...255).contains(Int(p) ?? -1)
    }
}
