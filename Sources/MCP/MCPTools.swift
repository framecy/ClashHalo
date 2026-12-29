import Foundation
import Darwin

// MARK: - Data provider
//
// The tool layer never touches AppModel directly. The app supplies an
// implementation (`MCPAppFacade`) that snapshots state on the MainActor;
// tests supply a fake. Everything here stays Sendable and MainActor-free.

public protocol MCPDataProvider: AnyObject, Sendable {
    func status() async -> JSONValue
    func healthReport() async -> JSONValue
    func listProfiles() async -> JSONValue
    func listProxyGroups() async -> JSONValue
    func listNodes() async -> JSONValue
    func listRules(offset: Int, limit: Int) async -> JSONValue
    func listConnections(host: String?, offset: Int, limit: Int) async -> JSONValue
    func explainConnection(query: String) async -> JSONValue?
    func routeExclusions() async -> JSONValue
    func dnsState() async -> JSONValue
    func dnsQuery(name: String, type: String) async -> JSONValue
    func tailLogs(lines: Int) async -> JSONValue
    func validateRule(rule: String) async -> JSONValue
    func simulateRuleMatch(host: String, ip: String?, port: Int?, process: String?) async -> JSONValue
    func testLatency(name: String) async -> JSONValue
    func agentGuide() async -> String

    // P1 write operations. Each returns a payload object:
    // { state: "applied"|"noop"|"failed", verified, result, error?, undo? }.
    func selectProxy(group: String, name: String) async -> JSONValue
    func switchProfile(id: String) async -> JSONValue
    func setMode(mode: String) async -> JSONValue
    func refreshSubscription(name: String?) async -> JSONValue
    func closeConnections(id: String?, host: String?, all: Bool) async -> JSONValue
    func setSystemProxy(enabled: Bool) async -> JSONValue
    func applyRuleChange(action: String, rule: String) async -> JSONValue
    func performUndo(_ descriptor: JSONValue) async -> JSONValue

    // P2 privileged operations (scope: privileged).
    func setTun(enabled: Bool) async -> JSONValue
    func setGateway(enabled: Bool) async -> JSONValue
    func restartKernel() async -> JSONValue
    func healZombieTun() async -> JSONValue
    func adoptDirectExclusion(cidrs: [String]) async -> JSONValue
    func runSelfHeal() async -> JSONValue
}

// MARK: - Rule match simulator (best-effort, pure)

public enum MCPRuleSimulator {
    public struct Rule: Equatable, Sendable {
        public let type: String
        public let payload: String
        public let proxy: String

        public init(type: String, payload: String, proxy: String) {
            self.type = type
            self.payload = payload
            self.proxy = proxy
        }
    }

    public struct MatchResult: Equatable, Sendable {
        public let matched: Bool
        public let index: Int?
        public let type: String?
        public let payload: String?
        public let target: String?
        public let matchedBy: String?
        public let skippedTypes: [String]
    }

    /// Types this simulator cannot evaluate without the kernel's geodata /
    /// rule-providers. They are reported in `skipped_types` rather than
    /// silently treated as non-matches.
    private static let unsupportedTypes: Set<String> = [
        "GEOIP", "SRC-GEOIP", "GEOSITE", "RULE-SET", "IP-ASN", "SRC-IP-CIDR",
        "SRC-PORT", "IN-PORT", "DSCP", "NETWORK", "SUB-RULE", "AND", "OR", "NOT",
        "IP-SUFFIX"
    ]

    public static func match(rules: [Rule], host: String, ip: String?, port: Int?, process: String?) -> MatchResult {
        let h = host.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        var skipped = Set<String>()
        for (i, rule) in rules.enumerated() {
            let type = rule.type.trimmingCharacters(in: .whitespaces).uppercased()
            let payload = rule.payload.trimmingCharacters(in: .whitespaces)
            if unsupportedTypes.contains(type) {
                skipped.insert(type)
                continue
            }
            var matched = false
            switch type {
            case "MATCH":
                matched = true
            case "DOMAIN":
                matched = !h.isEmpty && h == payload.lowercased()
            case "DOMAIN-SUFFIX":
                let suffix = payload.lowercased().hasPrefix(".") ? String(payload.lowercased().dropFirst()) : payload.lowercased()
                matched = !h.isEmpty && (h == suffix || h.hasSuffix("." + suffix))
            case "DOMAIN-KEYWORD":
                matched = !h.isEmpty && !payload.isEmpty && h.contains(payload.lowercased())
            case "DOMAIN-WILDCARD":
                matched = !h.isEmpty && wildcardMatch(h, pattern: payload.lowercased())
            case "DOMAIN-REGEX":
                if !h.isEmpty, let re = try? NSRegularExpression(pattern: payload) {
                    let range = NSRange(h.startIndex..<h.endIndex, in: h)
                    matched = re.firstMatch(in: h, range: range) != nil
                }
            case "IP-CIDR":
                if let ip, let ok = cidrContains(payload, ip, expectV6: false) { matched = ok }
            case "IP-CIDR6":
                if let ip, let ok = cidrContains(payload, ip, expectV6: true) { matched = ok }
            case "PROCESS-NAME":
                if let process { matched = process.lowercased() == payload.lowercased() }
            case "PROCESS-PATH":
                if let process {
                    let p = process.lowercased()
                    let target = payload.lowercased()
                    matched = p == target || target.hasSuffix("/" + p)
                }
            case "PROCESS-NAME-WILDCARD":
                if let process { matched = wildcardMatch(process.lowercased(), pattern: payload.lowercased()) }
            case "PROCESS-NAME-REGEX":
                if let process, let re = try? NSRegularExpression(pattern: payload) {
                    let range = NSRange(process.startIndex..<process.endIndex, in: process)
                    matched = re.firstMatch(in: process, range: range) != nil
                }
            case "DST-PORT":
                if let port { matched = Int(payload) == port }
            default:
                skipped.insert(type)
            }
            if matched {
                return MatchResult(matched: true, index: i, type: rule.type, payload: rule.payload,
                                   target: rule.proxy, matchedBy: type, skippedTypes: skipped.sorted())
            }
        }
        return MatchResult(matched: false, index: nil, type: nil, payload: nil, target: nil,
                           matchedBy: nil, skippedTypes: skipped.sorted())
    }

    public static func wildcardMatch(_ text: String, pattern: String) -> Bool {
        let t = Array(text), p = Array(pattern)
        var ti = 0, pi = 0, star = -1, match = 0
        while ti < t.count {
            if pi < p.count && (p[pi] == "?" || p[pi] == t[ti]) {
                ti += 1; pi += 1
            } else if pi < p.count && p[pi] == "*" {
                star = pi; match = ti; pi += 1
            } else if star != -1 {
                pi = star + 1; match += 1; ti = match
            } else {
                return false
            }
        }
        while pi < p.count && p[pi] == "*" { pi += 1 }
        return pi == p.count
    }

    /// Returns nil when the CIDR / address cannot be parsed (not an IPv4/IPv6
    /// pair of the expected family).
    static func cidrContains(_ cidr: String, _ ip: String, expectV6: Bool) -> Bool? {
        let parts = cidr.split(separator: "/", maxSplits: 1).map(String.init)
        guard parts.count == 2, let prefix = Int(parts[1]) else { return nil }
        let network = parts[0]
        let isV4 = network.contains(".") && ip.contains(".") && !network.contains(":") && !ip.contains(":")
        if expectV6 && isV4 { return nil }
        let maxBits = isV4 ? 32 : 128
        guard prefix >= 0, prefix <= maxBits else { return nil }
        let family = isV4 ? AF_INET : AF_INET6
        var a = [UInt8](repeating: 0, count: 16)
        var b = [UInt8](repeating: 0, count: 16)
        guard inet_pton(family, network, &a) == 1, inet_pton(family, ip, &b) == 1 else { return nil }
        let fullBytes = prefix / 8
        let remBits = prefix % 8
        for i in 0..<fullBytes where a[i] != b[i] { return false }
        if remBits > 0 {
            let mask = UInt8(truncatingIfNeeded: 0xFF << (8 - remBits))
            if (a[fullBytes] & mask) != (b[fullBytes] & mask) { return false }
        }
        return true
    }
}

// MARK: - Schema helpers

enum MCPSchema {
    static func object(properties: [String: JSONValue] = [:], required: [String] = []) -> JSONValue {
        var o: [String: JSONValue] = [
            "type": .string("object"),
            "properties": .object(properties),
            "additionalProperties": .bool(false)
        ]
        if !required.isEmpty { o["required"] = .stringArray(required) }
        return .object(o)
    }

    static func string(_ desc: String) -> JSONValue {
        .object(["type": .string("string"), "description": .string(desc)])
    }

    static func integer(_ desc: String, minimum: Int? = nil, maximum: Int? = nil) -> JSONValue {
        var o: [String: JSONValue] = ["type": .string("integer"), "description": .string(desc)]
        if let minimum { o["minimum"] = .int(Int64(minimum)) }
        if let maximum { o["maximum"] = .int(Int64(maximum)) }
        return .object(o)
    }

    static func boolean(_ desc: String) -> JSONValue {
        .object(["type": .string("boolean"), "description": .string(desc)])
    }

    static func stringArray(_ desc: String) -> JSONValue {
        .object([
            "type": .string("array"),
            "items": .object(["type": .string("string")]),
            "description": .string(desc)
        ])
    }
}

enum MCPArgs {
    static func string(_ args: JSONValue, _ key: String) -> String? {
        guard let s = args[key]?.stringValue else { return nil }
        let trimmed = s.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    static func int(_ args: JSONValue, _ key: String) -> Int? {
        args[key]?.intValue
    }

    static func clampedInt(_ args: JSONValue, _ key: String, default def: Int, min lo: Int, max hi: Int) -> Int {
        let raw = args[key]?.intValue ?? def
        return Swift.max(lo, Swift.min(hi, raw))
    }
}

// MARK: - Tool catalog

public struct MCPTool: Sendable {
    public let definition: MCPToolDefinition
    public let handler: @Sendable (JSONValue, MCPDataProvider) async -> MCPToolResult

    public init(definition: MCPToolDefinition, handler: @escaping @Sendable (JSONValue, MCPDataProvider) async -> MCPToolResult) {
        self.definition = definition
        self.handler = handler
    }
}

public final class MCPToolCatalog: @unchecked Sendable {
    public let tools: [MCPTool]
    public let byName: [String: MCPTool]

    public init(tools: [MCPTool]) {
        self.tools = tools
        var map: [String: MCPTool] = [:]
        for tool in tools { map[tool.definition.name] = tool }
        self.byName = map
    }

    private static func make(_ name: String, _ title: String, _ description: String,
                             scope: MCPScope, annotations: MCPToolAnnotations = MCPToolAnnotations(),
                             properties: [String: JSONValue] = [:], required: [String] = [],
                             handler: @escaping @Sendable (JSONValue, MCPDataProvider) async -> MCPToolResult) -> MCPTool {
        MCPTool(
            definition: MCPToolDefinition(
                name: name, title: title, description: description,
                inputSchema: MCPSchema.object(properties: properties, required: required),
                annotations: annotations, scope: scope),
            handler: handler)
    }

    public static func `default`() -> MCPToolCatalog {
        let readOnly = MCPToolAnnotations(readOnlyHint: true, destructiveHint: false, idempotentHint: true, openWorldHint: false)
        let networked = MCPToolAnnotations(readOnlyHint: true, destructiveHint: false, idempotentHint: true, openWorldHint: true)
        let write = MCPToolAnnotations(readOnlyHint: false, destructiveHint: false, idempotentHint: true, openWorldHint: false)
        let writeNonIdempotent = MCPToolAnnotations(readOnlyHint: false, destructiveHint: false, idempotentHint: false, openWorldHint: false)
        let destructive = MCPToolAnnotations(readOnlyHint: false, destructiveHint: true, idempotentHint: false, openWorldHint: false)
        let revertAnno = MCPToolAnnotations(readOnlyHint: false, destructiveHint: true, idempotentHint: false, openWorldHint: false)
        let privWrite = MCPToolAnnotations(readOnlyHint: false, destructiveHint: false, idempotentHint: true, openWorldHint: false)
        let privDestructive = MCPToolAnnotations(readOnlyHint: false, destructiveHint: true, idempotentHint: false, openWorldHint: false)

        let tools: [MCPTool] = [
            make("get_status", "客户端状态",
                 "返回 ClashHalo 当前状态：内核可达性、模式、TUN/系统代理/网关开关、活动配置、Helper 与内核版本、内存与连接数。只读。",
                 scope: .observe, annotations: readOnly) { _, p in
                .ok(await p.status())
            },
            make("get_health_report", "健康体检",
                 "汇总观察到的健康信号：内核可达性、DNS 重定向账本、Helper 版本、内存与连接数，并给出 warnings。只读。",
                 scope: .observe, annotations: readOnly) { _, p in
                .ok(await p.healthReport())
            },
            make("list_profiles", "配置列表",
                 "列出本地配置（id、名称、来源、是否当前激活、是否待应用、更新时间）。不返回订阅 URL。",
                 scope: .observe, annotations: readOnly) { _, p in
                .ok(await p.listProfiles())
            },
            make("list_proxy_groups", "策略组列表",
                 "列出策略组：名称、类型、当前选中项与全部成员。",
                 scope: .observe, annotations: readOnly) { _, p in
                .ok(await p.listProxyGroups())
            },
            make("list_nodes", "节点列表",
                 "列出已知节点：名称、类型、延迟状态与最近延迟（ms）。",
                 scope: .observe, annotations: readOnly) { _, p in
                .ok(await p.listNodes())
            },
            make("list_rules", "规则列表",
                 "分页列出内核当前规则（type/payload/proxy/size）。offset 默认 0，limit 默认 50、最大 200。",
                 scope: .observe, annotations: readOnly,
                 properties: [
                    "offset": MCPSchema.integer("起始下标，默认 0", minimum: 0),
                    "limit": MCPSchema.integer("返回条数，默认 50，最大 200", minimum: 1, maximum: 200)
                 ]) { args, p in
                let offset = MCPArgs.clampedInt(args, "offset", default: 0, min: 0, max: 1_000_000)
                let limit = MCPArgs.clampedInt(args, "limit", default: 50, min: 1, max: 200)
                return .ok(await p.listRules(offset: offset, limit: limit))
            },
            make("list_connections", "连接列表",
                 "分页列出当前活动连接摘要（主机、目标、链路、规则、上下行字节与速率）。可按 host 子串过滤。会先执行 App 内存警卫。",
                 scope: .observe, annotations: readOnly,
                 properties: [
                    "host": MCPSchema.string("按主机名或目标 IP 子串过滤"),
                    "offset": MCPSchema.integer("起始下标，默认 0", minimum: 0),
                    "limit": MCPSchema.integer("返回条数，默认 50，最大 200", minimum: 1, maximum: 200)
                 ]) { args, p in
                let host = MCPArgs.string(args, "host")
                let offset = MCPArgs.clampedInt(args, "offset", default: 0, min: 0, max: 1_000_000)
                let limit = MCPArgs.clampedInt(args, "limit", default: 50, min: 1, max: 200)
                return .ok(await p.listConnections(host: host, offset: offset, limit: limit))
            },
            make("explain_connection", "解释一条连接",
                 "按连接 id 或主机名查找活动连接，返回其规则、链路、入站、DNS 模式、进程等证据字段。",
                 scope: .observe, annotations: readOnly,
                 properties: [
                    "id": MCPSchema.string("连接 id"),
                    "host": MCPSchema.string("主机名（精确或子串匹配）")
                 ]) { args, p in
                guard let query = MCPArgs.string(args, "id") ?? MCPArgs.string(args, "host") else {
                    return .error("缺少参数：需要 id 或 host")
                }
                if let found = await p.explainConnection(query: query) {
                    return .ok(found)
                }
                return .error("未找到匹配的活动连接：\(query)")
            },
            make("get_route_exclusions", "路由排除项",
                 "返回 tun.route-exclude-address 的当前活动条目与最近一次路由修复报告。只读。",
                 scope: .observe, annotations: readOnly) { _, p in
                .ok(await p.routeExclusions())
            },
            make("get_dns_state", "DNS 账本状态",
                 "返回系统 DNS 重定向账本（属主、pin 的服务、原快照、是否已确认）与 TUN/网关状态。只读。",
                 scope: .observe, annotations: readOnly) { _, p in
                .ok(await p.dnsState())
            },
            make("dns_query", "DNS 查询",
                 "通过 mihomo 内核的 /dns/query 查询一个域名（A/AAAA 等）。只读、会发网络请求。",
                 scope: .simulate, annotations: networked,
                 properties: [
                    "name": MCPSchema.string("要查询的域名"),
                    "type": MCPSchema.string("记录类型，默认 A")
                 ], required: ["name"]) { args, p in
                guard let name = MCPArgs.string(args, "name") else {
                    return .error("缺少参数：name")
                }
                let type = MCPArgs.string(args, "type") ?? "A"
                return .ok(await p.dnsQuery(name: name, type: type))
            },
            make("tail_logs", "应用日志尾部",
                 "读取 app.log 最后 N 行（默认 50，最大 200），返回前已做脱敏。",
                 scope: .observe, annotations: readOnly,
                 properties: [
                    "lines": MCPSchema.integer("返回行数，默认 50，最大 200", minimum: 1, maximum: 200)
                 ]) { args, p in
                let lines = MCPArgs.clampedInt(args, "lines", default: 50, min: 1, max: 200)
                return .ok(await p.tailLogs(lines: lines))
            },
            make("validate_rule", "校验规则行",
                 "解析并校验一条 mihomo 规则（如 DOMAIN-SUFFIX,example.com,Proxy）。复用客户端的规则校验器与目标存在性三态语义。",
                 scope: .simulate, annotations: readOnly,
                 properties: [
                    "rule": MCPSchema.string("完整 YAML 规则行（含 - 前缀），例如 - DOMAIN-SUFFIX,example.com,Proxy")
                 ], required: ["rule"]) { args, p in
                guard let rule = MCPArgs.string(args, "rule") else {
                    return .error("缺少参数：rule")
                }
                return .ok(await p.validateRule(rule: rule))
            },
            make("simulate_rule_match", "模拟规则匹配",
                 "按当前规则顺序近似匹配 host/ip/port/process，返回首个命中规则与未判定的规则类型。不替代内核真实判定。",
                 scope: .simulate, annotations: readOnly,
                 properties: [
                    "host": MCPSchema.string("目标域名"),
                    "ip": MCPSchema.string("目标 IP（可选）"),
                    "port": MCPSchema.integer("目标端口（可选）", minimum: 0, maximum: 65535),
                    "process": MCPSchema.string("进程名（可选）")
                 ], required: ["host"]) { args, p in
                guard let host = MCPArgs.string(args, "host") else {
                    return .error("缺少参数：host")
                }
                let ip = MCPArgs.string(args, "ip")
                let port = MCPArgs.int(args, "port")
                let process = MCPArgs.string(args, "process")
                return .ok(await p.simulateRuleMatch(host: host, ip: ip, port: port, process: process))
            },
            make("test_latency", "节点延迟测试",
                 "对指定节点或策略组发起一次延迟测速（经由内核；provider 内节点会自动走 provider 健康检查端点）。只读、会发网络请求。",
                 scope: .simulate, annotations: networked,
                 properties: [
                    "name": MCPSchema.string("节点或策略组名称")
                 ], required: ["name"]) { args, p in
                guard let name = MCPArgs.string(args, "name") else {
                    return .error("缺少参数：name")
                }
                let value = await p.testLatency(name: name)
                if value["ok"]?.boolValue == false {
                    return MCPToolResult(text: value.compactString(), structured: value, isError: true)
                }
                return .ok(value)
            },

            // ── P1 write tools (scope: operate) ────────────────────────────
            make("select_proxy", "切换节点",
                 "在策略组中选择一个节点。写入类工具，返回带 operation_id 的回执；可撤销（恢复原选中项）。",
                 scope: .operate, annotations: write,
                 properties: [
                    "group": MCPSchema.string("策略组名称"),
                    "name": MCPSchema.string("目标节点或子组名称")
                 ], required: ["group", "name"]) { args, p in
                guard let group = MCPArgs.string(args, "group"), let name = MCPArgs.string(args, "name") else {
                    return .error("缺少参数：group / name")
                }
                return .ok(await p.selectProxy(group: group, name: name))
            },
            make("switch_profile", "切换配置",
                 "把指定配置设为当前活动配置并重载内核。写入类工具，可撤销（切回原配置）。",
                 scope: .operate, annotations: write,
                 properties: [
                    "profile_id": MCPSchema.string("配置 id（来自 list_profiles）")
                 ], required: ["profile_id"]) { args, p in
                guard let id = MCPArgs.string(args, "profile_id") else {
                    return .error("缺少参数：profile_id")
                }
                return .ok(await p.switchProfile(id: id))
            },
            make("set_mode", "切换代理模式",
                 "切换 mihomo 运行模式：rule / global / direct。写入类工具，可撤销。",
                 scope: .operate, annotations: write,
                 properties: [
                    "mode": MCPSchema.string("rule / global / direct")
                 ], required: ["mode"]) { args, p in
                guard let mode = MCPArgs.string(args, "mode") else {
                    return .error("缺少参数：mode")
                }
                guard ["rule", "global", "direct"].contains(mode.lowercased()) else {
                    return .error("mode 只能是 rule / global / direct")
                }
                return .ok(await p.setMode(mode: mode.lowercased()))
            },
            make("refresh_subscription", "刷新订阅",
                 "刷新指定（或全部）订阅的节点。写入类工具，不可撤销。",
                 scope: .operate, annotations: writeNonIdempotent,
                 properties: [
                    "name": MCPSchema.string("订阅名（省略则刷新全部）")
                 ]) { args, p in
                .ok(await p.refreshSubscription(name: MCPArgs.string(args, "name")))
            },
            make("close_connections", "断开连接",
                 "断开指定连接、指定主机的活动连接，或全部活动连接。写入类工具，不可撤销。",
                 scope: .operate, annotations: destructive,
                 properties: [
                    "id": MCPSchema.string("连接 id"),
                    "host": MCPSchema.string("主机名（精确匹配 host 或目标 IP）"),
                    "all": MCPSchema.boolean("true 表示断开全部活动连接")
                 ]) { args, p in
                let id = MCPArgs.string(args, "id")
                let host = MCPArgs.string(args, "host")
                let all = args["all"]?.boolValue ?? false
                guard id != nil || host != nil || all else {
                    return .error("需要 id、host 或 all=true 之一")
                }
                return .ok(await p.closeConnections(id: id, host: host, all: all))
            },
            make("set_system_proxy", "开关系统代理",
                 "开启或关闭 macOS 系统代理。写入类工具，可撤销；来自远程会话的关闭请求强制 App 内确认（自锁保护）。",
                 scope: .operate, annotations: write,
                 properties: [
                    "enabled": MCPSchema.boolean("true 开启，false 关闭")
                 ], required: ["enabled"]) { args, p in
                guard let enabled = args["enabled"]?.boolValue else {
                    return .error("缺少参数：enabled（布尔）")
                }
                return .ok(await p.setSystemProxy(enabled: enabled))
            },
            make("apply_rule_change", "修改规则",
                 "向当前配置添加一条规则，或按 type+match+目标策略组精确删除匹配规则；校验后写入并重载内核，失败自动回滚。写入类工具，可撤销（删除按原位置完整恢复）。",
                 scope: .operate, annotations: writeNonIdempotent,
                 properties: [
                    "action": MCPSchema.string("add 或 remove"),
                    "rule": MCPSchema.string("完整 YAML 规则行（含 - 前缀），例如 - DOMAIN-SUFFIX,example.com,Proxy")
                 ], required: ["action", "rule"]) { args, p in
                guard let action = MCPArgs.string(args, "action"), let rule = MCPArgs.string(args, "rule") else {
                    return .error("缺少参数：action / rule")
                }
                guard ["add", "remove"].contains(action.lowercased()) else {
                    return .error("action 只能是 add 或 remove")
                }
                return .ok(await p.applyRuleChange(action: action.lowercased(), rule: rule))
            },
            make("revert_operation", "撤销操作",
                 "撤销一条可逆的写操作（由 operation_id 指定）。写入类工具；远程会话始终需要 App 内确认。",
                 scope: .operate, annotations: revertAnno,
                 properties: [
                    "operation_id": MCPSchema.string("要撤销的操作 id")
                 ], required: ["operation_id"]) { _, _ in
                // Handled by MCPServerCore, which owns the operation store.
                .error("handled by server core")
            },

            // ── P2 privileged tools (scope: privileged) ────────────────────
            make("set_tun", "开关 TUN",
                 "开启或关闭 TUN 模式（复用客户端的 TUN 状态机与重复开启闸门）。特权操作；可撤销；返回 TUN 接口与数据面探测等验收证据。",
                 scope: .privileged, annotations: privWrite,
                 properties: [
                    "enabled": MCPSchema.boolean("true 开启，false 关闭")
                 ], required: ["enabled"]) { args, p in
                guard let enabled = args["enabled"]?.boolValue else {
                    return .error("缺少参数：enabled（布尔）")
                }
                return .ok(await p.setTun(enabled: enabled))
            },
            make("set_gateway", "开关网关中枢",
                 "开启或关闭网关中枢（旁路由，需要 TUN 与特权服务）。特权操作；可撤销；返回 TUN/网关状态与网关 DNS 探测证据。",
                 scope: .privileged, annotations: privWrite,
                 properties: [
                    "enabled": MCPSchema.boolean("true 开启，false 关闭")
                 ], required: ["enabled"]) { args, p in
                guard let enabled = args["enabled"]?.boolValue else {
                    return .error("缺少参数：enabled（布尔）")
                }
                return .ok(await p.setGateway(enabled: enabled))
            },
            make("restart_kernel", "重启内核",
                 "按安全时序重启 mihomo 内核（系统代理临时挂起并在内核就绪后恢复，TUN 按原意图恢复）。特权操作；不可撤销；返回内核可达性/版本验收证据。",
                 scope: .privileged, annotations: privDestructive) { _, p in
                .ok(await p.restartKernel())
            },
            make("heal_zombie_tun", "僵尸 TUN 自愈",
                 "检测并清除「配置已关但固定 utun 仍 UP 且持路由」的僵尸 TUN（重启内核优先，残留再走特权物理清理）。特权操作；无僵尸时返回 noop。",
                 scope: .privileged, annotations: privWrite) { _, p in
                .ok(await p.healZombieTun())
            },
            make("adopt_direct_exclusion", "采纳直连网段排除",
                 "把当前规则建议中的直连 CIDR 显式采纳进 tun.route-exclude-address（经 RouteExclusionMerge 归属账本，TUN 开启时立即下发）。只接受建议器产出的 CIDR；可撤销。",
                 scope: .privileged, annotations: privWrite,
                 properties: [
                    "cidrs": MCPSchema.stringArray("要采纳的 CIDR 列表（必须来自直连排除建议）")
                 ], required: ["cidrs"]) { args, p in
                let cidrs = args["cidrs"]?.arrayValue?.compactMap { $0.stringValue } ?? []
                guard !cidrs.isEmpty else {
                    return .error("缺少参数：cidrs（非空字符串数组）")
                }
                return .ok(await p.adoptDirectExclusion(cidrs: cidrs))
            },
            make("run_self_heal", "运行自愈巡检",
                 "执行一轮自愈闭环：僵尸 TUN 检测与清除、TUN 数据面探测与重建、网关声明漂移修复；每项都带修复前后验收证据。特权操作。",
                 scope: .privileged, annotations: privWrite) { _, p in
                .ok(await p.runSelfHeal())
            },

            // ── P1 operation/approval inspection (read-only) ───────────────
            make("get_operation", "查询操作回执",
                 "按 operation_id 查询写操作回执：状态、验收证据、结果、是否可撤销、是否已撤销。",
                 scope: .observe, annotations: readOnly,
                 properties: [
                    "operation_id": MCPSchema.string("操作 id")
                 ], required: ["operation_id"]) { _, _ in
                .error("handled by server core")
            },
            make("list_operations", "操作历史",
                 "列出最近的写操作回执（新的在前）。",
                 scope: .observe, annotations: readOnly,
                 properties: [
                    "limit": MCPSchema.integer("返回条数，默认 20，最大 100", minimum: 1, maximum: 100)
                 ]) { _, _ in
                .error("handled by server core")
            },
            make("get_approval", "查询审批状态",
                 "查询写操作审批请求的状态（pending / executed / failed / denied / expired）与结果。",
                 scope: .observe, annotations: readOnly,
                 properties: [
                    "approval_id": MCPSchema.string("审批 id（来自 -32010 错误的 data.approval_id）")
                 ], required: ["approval_id"]) { _, _ in
                .error("handled by server core")
            }
        ]
        return MCPToolCatalog(tools: tools)
    }
}
