import Foundation

// MCP 核心纯逻辑回归：JSON-RPC / 令牌 / 策略 / 限流 / HTTP 守卫 / 脱敏 /
// 规则模拟 / 服务核心（初始化、工具、资源、提示词、审计、限流）。
// 不触碰 AppModel、Keychain、网络或系统状态。

var total = 0
var failed = 0

func check(_ cond: Bool, _ name: String) {
    total += 1
    if cond {
        print("  ✓ \(name)")
    } else {
        failed += 1
        print("  ✗ FAIL: \(name)")
    }
}

func checkEq<T: Equatable>(_ got: T, _ want: T, _ name: String) {
    total += 1
    if got == want {
        print("  ✓ \(name)")
    } else {
        failed += 1
        print("  ✗ FAIL: \(name) — got \(got), want \(want)")
    }
}

final class FakeProvider: MCPDataProvider, @unchecked Sendable {
    func status() async -> JSONValue {
        .object(["kernel_reachable": .bool(true), "tun_on": .bool(false)])
    }
    func healthReport() async -> JSONValue {
        .object(["warnings": .array([])])
    }
    func listProfiles() async -> JSONValue {
        .object(["total": .int(1), "profiles": .array([.object(["name": .string("demo")])])])
    }
    func listProxyGroups() async -> JSONValue {
        .object(["total": .int(0), "groups": .array([])])
    }
    func listNodes() async -> JSONValue {
        .object(["total": .int(0), "nodes": .array([])])
    }
    func listRules(offset: Int, limit: Int) async -> JSONValue {
        .object(["total": .int(0), "offset": .int(Int64(offset)), "limit": .int(Int64(limit)), "rules": .array([])])
    }
    func listConnections(host: String?, offset: Int, limit: Int) async -> JSONValue {
        .object(["total": .int(0), "offset": .int(Int64(offset)), "limit": .int(Int64(limit)), "connections": .array([])])
    }
    func explainConnection(query: String) async -> JSONValue? {
        query == "example.com" ? .object(["host": .string("example.com"), "rule": .string("MATCH")]) : nil
    }
    func routeExclusions() async -> JSONValue {
        .object(["direct_exclude_active": .array([])])
    }
    func dnsState() async -> JSONValue {
        .object(["active_owners": .array([])])
    }
    func dnsQuery(name: String, type: String) async -> JSONValue {
        .object(["ok": .bool(true), "status": .string("success"), "name": .string(name), "type": .string(type)])
    }
    func tailLogs(lines: Int) async -> JSONValue {
        .object(["lines": .array([])])
    }
    func validateRule(rule: String) async -> JSONValue {
        .object(["valid": .bool(true), "rule": .string(rule)])
    }
    func simulateRuleMatch(host: String, ip: String?, port: Int?, process: String?) async -> JSONValue {
        .object(["matched": .bool(host.hasSuffix("example.com"))])
    }
    func testLatency(name: String) async -> JSONValue {
        if failLatency { return .object(["ok": .bool(false), "name": .string(name), "error": .string("404")]) }
        return .object(["ok": .bool(true), "name": .string(name), "delay_ms": .int(42)])
    }
    var failLatency = false
    func agentGuide() async -> String { "# guide" }

    private let lock = NSLock()
    private var undos: [JSONValue] = []
    private var selectCalls = 0
    var forceFailure = false

    func selectCallCount() -> Int {
        lock.lock()
        defer { lock.unlock() }
        return selectCalls
    }

    private func recordSelectCall() {
        lock.lock()
        selectCalls += 1
        lock.unlock()
    }

    func undoLog() -> [JSONValue] {
        lock.lock()
        defer { lock.unlock() }
        return undos
    }

    func selectProxy(group: String, name: String) async -> JSONValue {
        recordSelectCall()
        try? await Task.sleep(nanoseconds: 80_000_000)
        if forceFailure {
            return .object(["state": .string("failed"), "error": .string("select failed")])
        }
        return .object([
            "state": .string("applied"),
            "verified": .object(["group": .string(group), "now": .string(name)]),
            "result": .object(["previous": .string("OLD")]),
            "undo": .object(["kind": .string("select_proxy"), "group": .string(group), "name": .string("OLD")])
        ])
    }
    func switchProfile(id: String) async -> JSONValue {
        .object([
            "state": .string("applied"),
            "verified": .object(["active_profile_id": .string(id)]),
            "result": .object(["previous_profile_id": .string("prev")]),
            "undo": .object(["kind": .string("switch_profile"), "profile_id": .string("prev")])
        ])
    }
    func setMode(mode: String) async -> JSONValue {
        .object([
            "state": .string("applied"),
            "verified": .object(["mode": .string(mode)]),
            "result": .object(["previous_mode": .string("rule")]),
            "undo": .object(["kind": .string("set_mode"), "mode": .string("rule")])
        ])
    }
    func refreshSubscription(name: String?) async -> JSONValue {
        .object(["state": .string("applied"), "verified": .object(["provider_issues_empty": .bool(true)]), "result": .object(["requested": name.map { .string($0) } ?? .string("all")])])
    }
    func closeConnections(id: String?, host: String?, all: Bool) async -> JSONValue {
        if !all && id == nil && host == nil {
            return .object(["state": .string("failed"), "error": .string("no target")])
        }
        return .object(["state": .string("applied"), "verified": .object(["closed": .int(1)]), "result": .object([:])])
    }
    func setSystemProxy(enabled: Bool) async -> JSONValue {
        .object([
            "state": .string("applied"),
            "verified": .object(["system_proxy_on": .bool(enabled)]),
            "result": .object(["previous": .bool(!enabled)]),
            "undo": .object(["kind": .string("set_system_proxy"), "enabled": .bool(!enabled)])
        ])
    }
    func applyRuleChange(action: String, rule: String) async -> JSONValue {
        .object([
            "state": .string("applied"),
            "verified": .object(["rule_type": .string("DOMAIN")]),
            "result": .object(["action": .string(action), "rule": .string(rule)]),
            "undo": .object(["kind": .string("apply_rule_change"), "action": .string(action == "add" ? "remove" : "add"), "rule": .string(rule)])
        ])
    }
    func performUndo(_ descriptor: JSONValue) async -> JSONValue {
        lock.lock()
        undos.append(descriptor)
        lock.unlock()
        return .object([
            "state": .string("applied"),
            "verified": .object(["undo_kind": descriptor["kind"] ?? .null]),
            "result": .object(["undone": .bool(true)])
        ])
    }

    func setTun(enabled: Bool) async -> JSONValue {
        .object([
            "state": .string("applied"),
            "verified": .object(["tun_on": .bool(enabled), "interface": enabled ? .string("utun100") : .null]),
            "result": .object(["previous": .bool(!enabled)]),
            "undo": .object(["kind": .string("set_tun"), "enabled": .bool(!enabled)])
        ])
    }
    func setGateway(enabled: Bool) async -> JSONValue {
        .object([
            "state": .string("applied"),
            "verified": .object(["gateway_mode_on": .bool(enabled), "dns_listen": .string("0.0.0.0:53")]),
            "result": .object(["previous": .bool(!enabled)]),
            "undo": .object(["kind": .string("set_gateway"), "enabled": .bool(!enabled)])
        ])
    }
    func restartKernel() async -> JSONValue {
        .object([
            "state": .string("applied"),
            "verified": .object(["kernel_reachable": .bool(true), "kernel_version": .string("v-test")]),
            "result": .object(["restarted": .bool(true)])
        ])
    }
    func healZombieTun() async -> JSONValue {
        .object([
            "state": .string("noop"),
            "verified": .object(["zombie_tun": .bool(false)]),
            "result": .object(["detected": .bool(false)])
        ])
    }
    func adoptDirectExclusion(cidrs: [String]) async -> JSONValue {
        .object([
            "state": .string("applied"),
            "verified": .object(["active": .stringArray(cidrs)]),
            "result": .object(["added": .stringArray(cidrs)]),
            "undo": .object(["kind": .string("direct_exclusions"), "accepted": .array([])])
        ])
    }
    func runSelfHeal() async -> JSONValue {
        .object([
            "state": .string("noop"),
            "verified": .object(["checks": .array([])]),
            "result": .object(["actions": .array([]), "resolved": .bool(true)])
        ])
    }
}

final class FakeAuditSink: MCPAuditSink, @unchecked Sendable {
    private let lock = NSLock()
    private var entries: [MCPAuditEntry] = []
    func record(_ entry: MCPAuditEntry) {
        lock.lock()
        entries.append(entry)
        lock.unlock()
    }
    func snapshot() -> [MCPAuditEntry] {
        lock.lock()
        defer { lock.unlock() }
        return entries
    }
}

final class FakeApprovalSink: MCPApprovalSink, @unchecked Sendable {
    private let lock = NSLock()
    private var views: [MCPApprovalView] = []
    func requestApproval(_ approval: MCPApprovalView) {
        lock.lock()
        views.append(approval)
        lock.unlock()
    }
    func snapshot() -> [MCPApprovalView] {
        lock.lock()
        defer { lock.unlock() }
        return views
    }
}

func toolCallLine(_ id: Int, _ name: String, _ args: String = "{}") -> String {
    "{\"jsonrpc\":\"2.0\",\"id\":\(id),\"method\":\"tools/call\",\"params\":{\"name\":\"\(name)\",\"arguments\":\(args)}}"
}

func decodeResponse(_ line: String?) -> JSONValue? {
    guard let line, let data = line.data(using: .utf8) else { return nil }
    return try? JSONValue.decode(data)
}

print("── 1. JSONValue 往返 ──")
do {
    let value: JSONValue = .object([
        "a": .int(1),
        "b": .double(1.5),
        "c": .bool(true),
        "d": .string("x/y"),
        "e": .null,
        "f": .array([.int(1), .string("z")])
    ])
    let data = try value.encodedData()
    let back = try JSONValue.decode(data)
    checkEq(back, value, "对象编码/解码往返一致")
    checkEq(value["a"]?.intValue, 1, "intValue 读取")
    checkEq(value["d"]?.stringValue, "x/y", "stringValue 读取")
    checkEq(value["c"]?.boolValue, true, "boolValue 读取")
    checkEq(value["f"]?[1]?.stringValue, "z", "数组下标读取")
    checkEq((try? JSONValue.decode(Data("{\"n\":2}".utf8)))?["n"]?.intValue, 2, "解析 JSON 数字")
}

print("── 2. JSON-RPC 解析 ──")
do {
    let req = JSONRPC.parseObject(.object(["jsonrpc": .string("2.0"), "id": .string("1"), "method": .string("ping")]))
    if case .request(let r) = req {
        checkEq(r.method, "ping", "请求 method 解析")
        check(!r.isNotification, "带 id 是请求")
    } else { check(false, "请求应解析成功") }
    let note = JSONRPC.parseObject(.object(["jsonrpc": .string("2.0"), "method": .string("notifications/initialized")]))
    if case .request(let r) = note {
        check(r.isNotification, "无 id 是通知")
    } else { check(false, "通知应解析成功") }
    let bad = JSONRPC.parseObject(.object(["jsonrpc": .string("2.0"), "id": .int(1)]))
    if case .invalid(let id, _) = bad {
        checkEq(id, .int(1), "缺 method 判无效并保留 id")
    } else { check(false, "缺 method 应判无效") }
    let resp = JSONRPC.failure(id: .int(2), code: JSONRPCErrorCode.methodNotFound, message: "nope")
    checkEq(resp["error"]?["code"]?.intValue, -32601, "错误响应 code")
}

print("── 3. 令牌生成与校验 ──")
do {
    let token = MCPTokenCrypto.generateToken()
    check(token.hasPrefix("chm_"), "令牌前缀 chm_")
    check(token.count > 40, "令牌长度足够")
    let record = MCPTokenRecord(id: "t1", name: "phone", hash: MCPTokenCrypto.hash(token),
                                scopes: ["observe"], createdAt: 0)
    checkEq(MCPTokenCrypto.verify(token: token, records: [record])?.id, "t1", "正确令牌命中记录")
    check(MCPTokenCrypto.verify(token: token + "x", records: [record]) == nil, "错误令牌不命中")
    check(MCPTokenCrypto.verify(token: "", records: [record]) == nil, "空令牌不命中")
    check(MCPTokenCrypto.constantTimeEquals("abc", "abc"), "常量时间比较相等")
    check(!MCPTokenCrypto.constantTimeEquals("abc", "abd"), "常量时间比较不等")
    let dir = MCPTokenDirectory(records: [record])
    check(dir.verify(token: token) != nil, "目录校验通过")
    check(dir.snapshot().first?.lastUsedAt != nil, "校验后记录 lastUsedAt")
    dir.replace([])
    check(dir.verify(token: token) == nil, "撤销后校验失败")
}

print("── 4. 策略与自锁保护 ──")
do {
    let read = MCPPolicy.evaluate(toolName: "get_status", scope: .observe, isWrite: false, isRemote: true,
                                  writePolicy: .confirm, arguments: .object([:]), scopes: [.observe])
    check(read.allowed && !read.requiresApproval, "只读工具在远程无需确认")
    let denied = MCPPolicy.evaluate(toolName: "get_status", scope: .observe, isWrite: false, isRemote: false,
                                    writePolicy: .confirm, arguments: .object([:]), scopes: [.simulate])
    check(!denied.allowed, "缺少作用域被拒绝")
    let confirm = MCPPolicy.evaluate(toolName: "select_proxy", scope: .operate, isWrite: true, isRemote: false,
                                     writePolicy: .confirm, arguments: .object([:]), scopes: [.operate])
    check(confirm.allowed && confirm.requiresApproval, "confirm 策略下写操作需要确认")
    let trustedLocal = MCPPolicy.evaluate(toolName: "select_proxy", scope: .operate, isWrite: true, isRemote: false,
                                          writePolicy: .trusted, arguments: .object([:]), scopes: [.operate])
    check(trustedLocal.allowed && !trustedLocal.requiresApproval, "trusted 策略下本机写操作免确认")
    let remoteOff = MCPPolicy.evaluate(toolName: "set_tun", scope: .privileged, isWrite: true, isRemote: true,
                                       writePolicy: .trusted, arguments: .object(["enabled": .bool(false)]), scopes: [.privileged])
    check(remoteOff.allowed && remoteOff.requiresApproval, "远程关闭 TUN 即使 trusted 也需确认（自锁保护）")
    let remoteOn = MCPPolicy.evaluate(toolName: "set_tun", scope: .privileged, isWrite: true, isRemote: true,
                                      writePolicy: .trusted, arguments: .object(["enabled": .bool(true)]), scopes: [.privileged])
    check(remoteOn.allowed && remoteOn.requiresApproval, "远程开启 TUN（特权操作）始终需审批")
    let remoteRestart = MCPPolicy.evaluate(toolName: "restart_kernel", scope: .privileged, isWrite: true, isRemote: true,
                                           writePolicy: .trusted, arguments: .object([:]), scopes: [.privileged])
    check(remoteRestart.allowed && remoteRestart.requiresApproval, "远程重启内核需确认")
    check(MCPPolicy.isSelfLockoutRisk(toolName: "set_system_proxy", arguments: .object(["on": .bool(false)])), "关闭系统代理判自锁风险")
    check(!MCPPolicy.isSelfLockoutRisk(toolName: "get_status", arguments: .object([:])), "只读工具非自锁风险")
    let remotePriv = MCPPolicy.evaluate(toolName: "set_tun", scope: .privileged, isWrite: true, isRemote: true,
                                        writePolicy: .trusted, arguments: .object(["enabled": .bool(true)]), scopes: [.privileged])
    check(remotePriv.allowed && remotePriv.requiresApproval, "远程特权操作即使 trusted 也需审批（开启 TUN 亦然）")
    let localPrivTrusted = MCPPolicy.evaluate(toolName: "set_tun", scope: .privileged, isWrite: true, isRemote: false,
                                              writePolicy: .trusted, arguments: .object(["enabled": .bool(true)]), scopes: [.privileged])
    check(localPrivTrusted.allowed && !localPrivTrusted.requiresApproval, "本机 trusted 特权操作免确认")
}

print("── 5. 限流 ──")
do {
    let t0 = Date(timeIntervalSince1970: 1_800_000_000)
    var limiter = MCPRateLimiter(capacity: 2, refillPerSecond: 1, now: t0)
    check(limiter.allow(now: t0), "第 1 次放行")
    check(limiter.allow(now: t0), "第 2 次放行")
    check(!limiter.allow(now: t0), "容量用尽后拒绝")
    check(limiter.allow(now: t0.addingTimeInterval(1.0)), "补充 1 个令牌后放行")
    check(!limiter.allow(now: t0.addingTimeInterval(1.0)), "再次用尽后拒绝")
}

print("── 6. HTTP Host / Origin 守卫 ──")
do {
    check(MCPHTTPGuard.isAllowedHostHeader("127.0.0.1:39217", allowLAN: false, localIPs: []), "回环 Host 始终允许")
    check(MCPHTTPGuard.isAllowedHostHeader("localhost:39217", allowLAN: false, localIPs: []), "localhost 允许")
    check(!MCPHTTPGuard.isAllowedHostHeader("evil.example.com", allowLAN: false, localIPs: []), "非回环域名在仅回环时拒绝")
    check(!MCPHTTPGuard.isAllowedHostHeader("192.0.2.10:39217", allowLAN: false, localIPs: ["192.0.2.10"]), "未开 LAN 时局域网 IP 拒绝")
    check(MCPHTTPGuard.isAllowedHostHeader("192.0.2.10:39217", allowLAN: true, localIPs: ["192.0.2.10"]), "开 LAN 时本机局域网 IP 允许")
    check(!MCPHTTPGuard.isAllowedHostHeader("evil.example.com", allowLAN: true, localIPs: ["192.0.2.10"]), "DNS rebinding：域名 Host 在开 LAN 时仍拒绝")
    check(MCPHTTPGuard.isAllowedHostHeader("mac.local:39217", allowLAN: true, localIPs: []), "开 LAN 时 .local 允许")
    check(!MCPHTTPGuard.isAllowedHostHeader(nil, allowLAN: true, localIPs: []), "缺 Host 拒绝")
    check(MCPHTTPGuard.isAllowedOrigin(nil, allowLAN: false), "无 Origin 允许")
    check(MCPHTTPGuard.isAllowedOrigin("http://localhost:3000", allowLAN: false), "localhost Origin 允许")
    check(!MCPHTTPGuard.isAllowedOrigin("https://evil.example.com", allowLAN: true), "外部 Origin 拒绝")
    check(MCPHTTPGuard.hostWithoutPort("[::1]:39217") == "::1", "IPv6 Host 去端口")
}

print("── 7. 脱敏 ──")
do {
    let token = MCPTokenCrypto.generateToken()
    let text = "Authorization: Bearer \(token) url=https://example.com/sub?token=EXAMPLE_TOKEN&x=1 password=EXAMPLE_PASSWORD chm_0123456789abcdef"
    let redacted = MCPRedaction.redact(text)
    check(!redacted.contains(token), "Bearer 令牌被抹掉")
    check(!redacted.contains("EXAMPLE_PASSWORD"), "password 值被抹掉")
    check(!redacted.contains("EXAMPLE_TOKEN"), "查询参数 token 被抹掉")
    check(!redacted.contains("chm_0123456789abcdef"), "chm_ 令牌被抹掉")
    check(redacted.contains("https://example.com/sub"), "URL 主机与路径保留")
    let args = MCPRedaction.redactArgs(.object(["header": .string("Bearer abcdef123456"), "x": .string("ok")]))
    check(!args.contains("abcdef123456"), "审计参数脱敏")
}

print("── 8. 规则匹配模拟 ──")
do {
    let rules: [MCPRuleSimulator.Rule] = [
        .init(type: "GEOIP", payload: "CN", proxy: "DIRECT"),
        .init(type: "DOMAIN-SUFFIX", payload: "example.com", proxy: "Proxy"),
        .init(type: "IP-CIDR", payload: "10.0.0.0/8", proxy: "DIRECT"),
        .init(type: "PROCESS-NAME", payload: "claude", proxy: "AI"),
        .init(type: "DST-PORT", payload: "443", proxy: "HTTPS"),
        .init(type: "MATCH", payload: "", proxy: "DIRECT")
    ]
    let domain = MCPRuleSimulator.match(rules: rules, host: "api.example.com", ip: nil, port: nil, process: nil)
    check(domain.matched, "DOMAIN-SUFFIX 命中")
    checkEq(domain.index, 1, "命中下标正确")
    checkEq(domain.matchedBy, "DOMAIN-SUFFIX", "命中类型正确")
    check(domain.skippedTypes.contains("GEOIP"), "未判定类型列入 skippedTypes")
    let ip = MCPRuleSimulator.match(rules: rules, host: "internal", ip: "10.1.2.3", port: nil, process: nil)
    checkEq(ip.matchedBy, "IP-CIDR", "IP-CIDR 命中")
    let outside = MCPRuleSimulator.match(rules: rules, host: "internal", ip: "11.1.2.3", port: nil, process: nil)
    checkEq(outside.matchedBy, "MATCH", "不匹配的 IP 落到 MATCH")
    let process = MCPRuleSimulator.match(rules: rules, host: "x", ip: nil, port: nil, process: "claude")
    checkEq(process.matchedBy, "PROCESS-NAME", "PROCESS-NAME 命中")
    let port = MCPRuleSimulator.match(rules: rules, host: "x", ip: nil, port: 443, process: nil)
    checkEq(port.matchedBy, "DST-PORT", "DST-PORT 命中")
    let none = MCPRuleSimulator.match(rules: [.init(type: "DOMAIN", payload: "a.com", proxy: "P")],
                                      host: "b.com", ip: nil, port: nil, process: nil)
    check(!none.matched, "无 MATCH 且不命中时 matched=false")
    check(MCPRuleSimulator.wildcardMatch("api.example.com", pattern: "*.example.com"), "通配符匹配")
    check(!MCPRuleSimulator.wildcardMatch("example.com", pattern: "*.example.com"), "通配符不误配")
}

print("── 9. 服务核心 ──")
do {
    let provider = FakeProvider()
    let audit = FakeAuditSink()
    let core = MCPServerCore(
        catalog: MCPToolCatalog.default(),
        provider: provider,
        serverInfo: MCPServerInfo(version: "1.7.0"),
        auditSink: audit)
    let ctx = MCPSessionContext(id: "test-session", transport: "uds",
                                clientLabel: "test", scopes: [.observe, .simulate], isRemote: false)

    let initResp = decodeResponse(await core.handle(
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{\"protocolVersion\":\"2025-06-18\",\"clientInfo\":{\"name\":\"test\",\"version\":\"1\"}}}",
        context: ctx))
    checkEq(initResp?["result"]?["protocolVersion"]?.stringValue, "2025-06-18", "initialize 协商协议版本")
    checkEq(initResp?["result"]?["serverInfo"]?["name"]?.stringValue, "clashhalo", "serverInfo 名称")
    check(initResp?["result"]?["instructions"]?.stringValue?.isEmpty == false, "initialize 返回 instructions")

    let note = await core.handle("{\"jsonrpc\":\"2.0\",\"method\":\"notifications/initialized\"}", context: ctx)
    check(note == nil, "通知不产生响应")

    let listResp = decodeResponse(await core.handle("{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"tools/list\"}", context: ctx))
    let toolNames = listResp?["result"]?["tools"]?.arrayValue?.compactMap { $0["name"]?.stringValue } ?? []
    check(toolNames.contains("get_status"), "tools/list 含 get_status")
    check(toolNames.contains("simulate_rule_match"), "tools/list 含 simulate_rule_match")
    check(!toolNames.contains("select_proxy") && !toolNames.contains("set_tun"), "observe/simulate 令牌的 tools/list 不泄露写/特权工具")
    check(toolNames.count < 32 && !toolNames.isEmpty, "tools/list 按 scope 过滤工具")
    check(listResp?["result"]?["tools"]?.arrayValue?.first?["annotations"]?["readOnlyHint"]?.boolValue == true, "工具带 readOnlyHint")

    let callResp = decodeResponse(await core.handle(
        "{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"tools/call\",\"params\":{\"name\":\"get_status\",\"arguments\":{}}}",
        context: ctx))
    checkEq(callResp?["result"]?["isError"]?.boolValue, false, "tools/call 成功 isError=false")
    checkEq(callResp?["result"]?["structuredContent"]?["kernel_reachable"]?.boolValue, true, "structuredContent 返回数据")
    check(audit.snapshot().contains { $0.tool == "get_status" && $0.outcome == "ok" }, "审计记录 tools/call")

    let missingArg = decodeResponse(await core.handle(
        "{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"tools/call\",\"params\":{\"name\":\"dns_query\",\"arguments\":{}}}",
        context: ctx))
    checkEq(missingArg?["result"]?["isError"]?.boolValue, true, "缺少参数返回工具错误")

    let unknownTool = decodeResponse(await core.handle(
        "{\"jsonrpc\":\"2.0\",\"id\":5,\"method\":\"tools/call\",\"params\":{\"name\":\"nope\"}}",
        context: ctx))
    checkEq(unknownTool?["error"]?["code"]?.intValue, JSONRPCErrorCode.invalidParams, "未知工具返回 invalidParams")

    let observeOnly = MCPSessionContext(id: "observe-only", transport: "http",
                                        tokenID: "tok", clientLabel: "phone", scopes: [.observe], isRemote: true)
    _ = await core.handle("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{\"protocolVersion\":\"2025-06-18\"}}", context: observeOnly)
    let forbidden = decodeResponse(await core.handle(
        "{\"jsonrpc\":\"2.0\",\"id\":6,\"method\":\"tools/call\",\"params\":{\"name\":\"test_latency\",\"arguments\":{\"name\":\"node\"}}}",
        context: observeOnly))
    checkEq(forbidden?["error"]?["code"]?.intValue, JSONRPCErrorCode.forbidden, "缺少 simulate 作用域被拒绝")

    let uninit = MCPSessionContext(id: "fresh", transport: "uds", scopes: [.observe], isRemote: false)
    let uninitResp = decodeResponse(await core.handle("{\"jsonrpc\":\"2.0\",\"id\":7,\"method\":\"tools/list\"}", context: uninit))
    checkEq(uninitResp?["error"]?["code"]?.intValue, JSONRPCErrorCode.notInitialized, "未 initialize 时拒绝工具调用")

    let resList = decodeResponse(await core.handle("{\"jsonrpc\":\"2.0\",\"id\":8,\"method\":\"resources/list\"}", context: ctx))
    let uris = resList?["result"]?["resources"]?.arrayValue?.compactMap { $0["uri"]?.stringValue } ?? []
    check(uris.contains("clashhalo://status"), "resources/list 含 status")
    let resRead = decodeResponse(await core.handle(
        "{\"jsonrpc\":\"2.0\",\"id\":9,\"method\":\"resources/read\",\"params\":{\"uri\":\"clashhalo://status\"}}",
        context: ctx))
    check(resRead?["result"]?["contents"]?[0]?["text"]?.stringValue?.contains("kernel_reachable") == true, "resources/read 返回内容")

    let promptList = decodeResponse(await core.handle("{\"jsonrpc\":\"2.0\",\"id\":10,\"method\":\"prompts/list\"}", context: ctx))
    let promptNames = promptList?["result"]?["prompts"]?.arrayValue?.compactMap { $0["name"]?.stringValue } ?? []
    check(promptNames.contains("diagnose_no_internet"), "prompts/list 含 diagnose_no_internet")
    let promptGet = decodeResponse(await core.handle(
        "{\"jsonrpc\":\"2.0\",\"id\":11,\"method\":\"prompts/get\",\"params\":{\"name\":\"why_blocked\",\"arguments\":{\"host\":\"a.com\"}}}",
        context: ctx))
    check(promptGet?["result"]?["messages"]?[0]?["content"]?["text"]?.stringValue?.contains("a.com") == true, "prompts/get 带参数展开")

    let batch = decodeResponse(await core.handle(
        "[{\"jsonrpc\":\"2.0\",\"id\":12,\"method\":\"ping\"},{\"jsonrpc\":\"2.0\",\"id\":13,\"method\":\"ping\"}]",
        context: ctx))
    checkEq(batch?.arrayValue?.count, 2, "批量请求返回两条响应")

    let parseError = decodeResponse(await core.handle("{not json", context: ctx))
    checkEq(parseError?["error"]?["code"]?.intValue, JSONRPCErrorCode.parseError, "非法 JSON 返回 parseError")

    // 限流：默认容量 20，连续 25 次调用后应出现 rate limited。
    var rateLimited = false
    for i in 0..<25 {
        let r = decodeResponse(await core.handle(
            "{\"jsonrpc\":\"2.0\",\"id\":\(100 + i),\"method\":\"tools/call\",\"params\":{\"name\":\"get_status\",\"arguments\":{}}}",
            context: ctx))
        if r?["error"]?["code"]?.intValue == JSONRPCErrorCode.serverError { rateLimited = true; break }
    }
    check(rateLimited, "超过速率限制返回 serverError")
}


print("── 10. P1 写工具 / 审批 / 回执 / 撤销 ──")
do {
    let provider = FakeProvider()
    let audit = FakeAuditSink()
    let approvals = FakeApprovalSink()
    let policy = MCPWritePolicyBox(.confirm)
    let core = MCPServerCore(catalog: MCPToolCatalog.default(), provider: provider,
                             serverInfo: MCPServerInfo(version: "test"),
                             writePolicyBox: policy, auditSink: audit, approvalSink: approvals)
    let ctx = MCPSessionContext(id: "write-confirm", transport: "http", clientLabel: "phone",
                                scopes: [.observe, .simulate, .operate], isRemote: true)
    _ = await core.handle("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{\"protocolVersion\":\"2025-06-18\"}}", context: ctx)

    let listResp = decodeResponse(await core.handle("{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"tools/list\"}", context: ctx))
    let names = listResp?["result"]?["tools"]?.arrayValue?.compactMap { $0["name"]?.stringValue } ?? []
    check(names.contains("select_proxy") && names.contains("revert_operation") && names.contains("get_approval"), "tools/list 含 P1 工具")

    // confirm 策略：写操作返回 -32010 + approval_id
    let needApproval = decodeResponse(await core.handle(
        toolCallLine(3, "select_proxy", "{\"group\":\"Proxy\",\"name\":\"NEW\"}"), context: ctx))
    checkEq(needApproval?["error"]?["code"]?.intValue, JSONRPCErrorCode.approvalRequired, "confirm 策略返回 -32010")
    let approvalID = needApproval?["error"]?["data"]?["approval_id"]?.stringValue ?? ""
    check(!approvalID.isEmpty, "错误 data 带 approval_id")
    check(approvals.snapshot().first?.summary.contains("Proxy") == true, "审批摘要包含策略组")
    check(audit.snapshot().contains { $0.outcome == "approval_required" }, "审计记录 approval_required")

    let pending = decodeResponse(await core.handle(toolCallLine(4, "get_approval", "{\"approval_id\":\"\(approvalID)\"}"), context: ctx))
    checkEq(pending?["result"]?["structuredContent"]?["status"]?.stringValue, "pending", "get_approval 返回 pending")

    let resolved = await core.resolveApproval(id: approvalID, approved: true)
    checkEq(resolved?.status, .executed, "批准后执行成功")
    let operationID = resolved?.operationID ?? ""
    check(!operationID.isEmpty, "批准后产生 operation_id")

    let approvedView = decodeResponse(await core.handle(toolCallLine(5, "get_approval", "{\"approval_id\":\"\(approvalID)\"}"), context: ctx))
    checkEq(approvedView?["result"]?["structuredContent"]?["status"]?.stringValue, "executed", "get_approval 返回 executed")
    checkEq(approvedView?["result"]?["structuredContent"]?["operation_id"]?.stringValue, operationID, "get_approval 带 operation_id")

    let opResp = decodeResponse(await core.handle(toolCallLine(6, "get_operation", "{\"operation_id\":\"\(operationID)\"}"), context: ctx))
    checkEq(opResp?["result"]?["structuredContent"]?["tool"]?.stringValue, "select_proxy", "get_operation 记录工具名")
    checkEq(opResp?["result"]?["structuredContent"]?["state"]?.stringValue, "applied", "get_operation 状态 applied")
    checkEq(opResp?["result"]?["structuredContent"]?["reversible"]?.boolValue, true, "操作可撤销")
    checkEq(opResp?["result"]?["structuredContent"]?["undone"]?.boolValue, false, "操作未撤销")

    // 撤销也要审批
    let revertNeed = decodeResponse(await core.handle(
        toolCallLine(7, "revert_operation", "{\"operation_id\":\"\(operationID)\"}"), context: ctx))
    checkEq(revertNeed?["error"]?["code"]?.intValue, JSONRPCErrorCode.approvalRequired, "confirm 策略下撤销也需审批")
    let revertApprovalID = revertNeed?["error"]?["data"]?["approval_id"]?.stringValue ?? ""
    let revertResolved = await core.resolveApproval(id: revertApprovalID, approved: true)
    checkEq(revertResolved?.status, .executed, "批准撤销后执行成功")
    let undone = decodeResponse(await core.handle(toolCallLine(8, "get_operation", "{\"operation_id\":\"\(operationID)\"}"), context: ctx))
    checkEq(undone?["result"]?["structuredContent"]?["undone"]?.boolValue, true, "原操作标记为已撤销")
    checkEq(provider.undoLog().first?["kind"]?.stringValue, "select_proxy", "撤销调用 provider.performUndo")
    checkEq(provider.undoLog().first?["name"]?.stringValue, "OLD", "撤销恢复原节点")

    // 拒绝：不执行、不产生操作
    let beforeDenied = decodeResponse(await core.handle(toolCallLine(9, "list_operations", "{\"limit\":100}"), context: ctx))
    let countBefore = beforeDenied?["result"]?["structuredContent"]?["total"]?.intValue ?? 0
    let denyReq = decodeResponse(await core.handle(
        toolCallLine(10, "set_mode", "{\"mode\":\"global\"}"), context: ctx))
    let denyID = denyReq?["error"]?["data"]?["approval_id"]?.stringValue ?? ""
    let denied = await core.resolveApproval(id: denyID, approved: false)
    checkEq(denied?.status, .denied, "拒绝后状态 denied")
    let afterDenied = decodeResponse(await core.handle(toolCallLine(11, "list_operations", "{\"limit\":100}"), context: ctx))
    checkEq(afterDenied?["result"]?["structuredContent"]?["total"]?.intValue, countBefore, "拒绝不产生新操作")

    // 作用域：只读令牌不能调用写工具
    let observeOnly = MCPSessionContext(id: "observe-only-write", transport: "http",
                                        tokenID: "tok", clientLabel: "phone", scopes: [.observe], isRemote: true)
    _ = await core.handle("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{\"protocolVersion\":\"2025-06-18\"}}", context: observeOnly)
    let forbidden = decodeResponse(await core.handle(
        toolCallLine(12, "select_proxy", "{\"group\":\"G\",\"name\":\"N\"}"), context: observeOnly))
    checkEq(forbidden?["error"]?["code"]?.intValue, JSONRPCErrorCode.forbidden, "缺 operate 作用域被拒绝")

    // trusted 本机：直接执行 + 回执 + 撤销
    let trustedProvider = FakeProvider()
    let trustedPolicy = MCPWritePolicyBox(.trusted)
    let trustedCore = MCPServerCore(catalog: MCPToolCatalog.default(), provider: trustedProvider,
                                    serverInfo: MCPServerInfo(version: "test"), writePolicyBox: trustedPolicy)
    let local = MCPSessionContext(id: "write-trusted", transport: "uds", clientLabel: "local-shim",
                                  scopes: [.observe, .simulate, .operate], isRemote: false)
    _ = await trustedCore.handle("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{\"protocolVersion\":\"2025-06-18\"}}", context: local)
    let direct = decodeResponse(await trustedCore.handle(
        toolCallLine(2, "select_proxy", "{\"group\":\"G\",\"name\":\"N\"}"), context: local))
    checkEq(direct?["result"]?["isError"]?.boolValue, false, "trusted 本机直接执行成功")
    let receipt = direct?["result"]?["structuredContent"]
    checkEq(receipt?["state"]?.stringValue, "applied", "回执 state=applied")
    checkEq(receipt?["reversible"]?.boolValue, true, "回执 reversible=true")
    checkEq(receipt?["verified"]?["now"]?.stringValue, "N", "回执带验收证据")
    let directOp = receipt?["operation_id"]?.stringValue ?? ""
    check(!directOp.isEmpty, "回执带 operation_id")

    let directRevert = decodeResponse(await trustedCore.handle(
        toolCallLine(3, "revert_operation", "{\"operation_id\":\"\(directOp)\"}"), context: local))
    checkEq(directRevert?["result"]?["structuredContent"]?["state"]?.stringValue, "applied", "trusted 本机直接撤销成功")
    let secondRevert = decodeResponse(await trustedCore.handle(
        toolCallLine(4, "revert_operation", "{\"operation_id\":\"\(directOp)\"}"), context: local))
    checkEq(secondRevert?["result"]?["isError"]?.boolValue, true, "重复撤销被拒绝")
    checkEq(trustedProvider.undoLog().count, 1, "撤销只执行一次")

    // 远程 + trusted：自锁风险操作仍需审批
    let remote = MCPSessionContext(id: "write-remote", transport: "http", clientLabel: "phone",
                                   scopes: [.observe, .simulate, .operate], isRemote: true)
    _ = await trustedCore.handle("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{\"protocolVersion\":\"2025-06-18\"}}", context: remote)
    let lockout = decodeResponse(await trustedCore.handle(
        toolCallLine(5, "set_system_proxy", "{\"enabled\":false}"), context: remote))
    checkEq(lockout?["error"]?["code"]?.intValue, JSONRPCErrorCode.approvalRequired, "远程关闭系统代理触发自锁保护")
    let remoteOn = decodeResponse(await trustedCore.handle(
        toolCallLine(6, "set_system_proxy", "{\"enabled\":true}"), context: remote))
    checkEq(remoteOn?["result"]?["structuredContent"]?["state"]?.stringValue, "applied", "远程开启系统代理直接执行")
    let remoteRevert = decodeResponse(await trustedCore.handle(
        toolCallLine(7, "revert_operation", "{\"operation_id\":\"\(remoteOn?["result"]?["structuredContent"]?["operation_id"]?.stringValue ?? "")\"}"), context: remote))
    checkEq(remoteRevert?["error"]?["code"]?.intValue, JSONRPCErrorCode.approvalRequired, "远程撤销始终需要审批")

    // 失败回执：不可撤销、isError=true
    trustedProvider.forceFailure = true
    let failed = decodeResponse(await trustedCore.handle(
        toolCallLine(8, "select_proxy", "{\"group\":\"G\",\"name\":\"N\"}"), context: local))
    checkEq(failed?["result"]?["isError"]?.boolValue, true, "失败写操作 isError=true")
    checkEq(failed?["result"]?["structuredContent"]?["state"]?.stringValue, "failed", "失败回执 state=failed")
    checkEq(failed?["result"]?["structuredContent"]?["reversible"]?.boolValue, false, "失败回执不可撤销")
    let failedOp = failed?["result"]?["structuredContent"]?["operation_id"]?.stringValue ?? ""
    let revertFailed = decodeResponse(await trustedCore.handle(
        toolCallLine(9, "revert_operation", "{\"operation_id\":\"\(failedOp)\"}"), context: local))
    checkEq(revertFailed?["result"]?["isError"]?.boolValue, true, "失败操作不可撤销")

    // 参数校验错误不产生操作记录
    let missing = decodeResponse(await trustedCore.handle(
        toolCallLine(10, "close_connections", "{}"), context: local))
    checkEq(missing?["result"]?["isError"]?.boolValue, true, "close_connections 缺参数返回工具错误")
    check(missing?["result"]?["structuredContent"] == nil, "参数校验错误不产生回执")

    let ops = decodeResponse(await trustedCore.handle(
        toolCallLine(11, "list_operations", "{\"limit\":100}"), context: local))
    let opTools = ops?["result"]?["structuredContent"]?["operations"]?.arrayValue?.compactMap { $0["tool"]?.stringValue } ?? []
    check(opTools.contains("select_proxy"), "list_operations 含写操作记录")
    check(!opTools.contains("close_connections"), "参数校验失败不进入操作历史")
}


print("── 11. P2 特权工具 / 审批 / 验收 ──")
do {
    // confirm 策略：本机特权操作需审批，批准后执行并带验收证据
    let provider = FakeProvider()
    let approvals = FakeApprovalSink()
    let auditSink = FakeAuditSink()
    let policy = MCPWritePolicyBox(.confirm)
    let core = MCPServerCore(catalog: MCPToolCatalog.default(), provider: provider,
                             serverInfo: MCPServerInfo(version: "test"),
                             writePolicyBox: policy, auditSink: auditSink, approvalSink: approvals)
    let local = MCPSessionContext(id: "p2-confirm", transport: "uds", clientLabel: "local-shim",
                                  scopes: [.observe, .simulate, .operate, .privileged], isRemote: false)
    _ = await core.handle("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{\"protocolVersion\":\"2025-06-18\"}}", context: local)
    let list = decodeResponse(await core.handle("{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"tools/list\"}", context: local))
    let names = list?["result"]?["tools"]?.arrayValue?.compactMap { $0["name"]?.stringValue } ?? []
    check(names.contains("set_tun") && names.contains("run_self_heal") && names.contains("adopt_direct_exclusion"), "tools/list 含 P2 特权工具")
    let tunTool = list?["result"]?["tools"]?.arrayValue?.first { $0["name"]?.stringValue == "set_tun" }
    checkEq(tunTool?["annotations"]?["readOnlyHint"]?.boolValue, false, "set_tun readOnlyHint=false")

    let need = decodeResponse(await core.handle(toolCallLine(3, "set_tun", "{\"enabled\":true}"), context: local))
    checkEq(need?["error"]?["code"]?.intValue, JSONRPCErrorCode.approvalRequired, "confirm 策略下 set_tun 返回 -32010")
    let aid = need?["error"]?["data"]?["approval_id"]?.stringValue ?? ""
    check(approvals.snapshot().last?.privileged == true, "审批视图标记 privileged")
    check(approvals.snapshot().last?.summary.contains("TUN") == true, "审批摘要说明 TUN")
    let resolved = await core.resolveApproval(id: aid, approved: true)
    checkEq(resolved?.status, .executed, "批准后 TUN 操作执行")
    let opID = resolved?.operationID ?? ""
    check(auditSink.snapshot().contains { $0.method == "approvals/resolve" && $0.scope == "privileged" && $0.outcome == "executed" }, "审批解析审计 scope=privileged")
    let op = decodeResponse(await core.handle(toolCallLine(4, "get_operation", "{\"operation_id\":\"\(opID)\"}"), context: local))?["result"]?["structuredContent"]
    checkEq(op?["state"]?.stringValue, "applied", "TUN 回执 state=applied")
    checkEq(op?["verified"]?["tun_on"]?.boolValue, true, "TUN 回执带验收证据")
    checkEq(op?["reversible"]?.boolValue, true, "TUN 回执可撤销")

    // trusted 本机：特权工具直接执行 + 验收
    let tProvider = FakeProvider()
    let tPolicy = MCPWritePolicyBox(.trusted)
    let tCore = MCPServerCore(catalog: MCPToolCatalog.default(), provider: tProvider,
                              serverInfo: MCPServerInfo(version: "test"), writePolicyBox: tPolicy)
    let tLocal = MCPSessionContext(id: "p2-trusted", transport: "uds", clientLabel: "local-shim",
                                   scopes: [.observe, .simulate, .operate, .privileged], isRemote: false)
    _ = await tCore.handle("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{\"protocolVersion\":\"2025-06-18\"}}", context: tLocal)
    let rk = decodeResponse(await tCore.handle(toolCallLine(2, "restart_kernel"), context: tLocal))?["result"]?["structuredContent"]
    checkEq(rk?["state"]?.stringValue, "applied", "restart_kernel 本机 trusted 直接执行")
    checkEq(rk?["verified"]?["kernel_reachable"]?.boolValue, true, "restart_kernel 带验收证据")
    checkEq(rk?["reversible"]?.boolValue, false, "restart_kernel 不可撤销")
    let heal = decodeResponse(await tCore.handle(toolCallLine(3, "heal_zombie_tun"), context: tLocal))?["result"]?["structuredContent"]
    checkEq(heal?["state"]?.stringValue, "noop", "heal_zombie_tun 无僵尸返回 noop")
    let adopt = decodeResponse(await tCore.handle(toolCallLine(4, "adopt_direct_exclusion", "{\"cidrs\":[\"203.0.113.0/24\"]}"), context: tLocal))?["result"]?["structuredContent"]
    checkEq(adopt?["state"]?.stringValue, "applied", "adopt_direct_exclusion 执行")
    checkEq(adopt?["reversible"]?.boolValue, true, "adopt_direct_exclusion 可撤销")
    let adoptOp = adopt?["operation_id"]?.stringValue ?? ""
    let undo = decodeResponse(await tCore.handle(toolCallLine(5, "revert_operation", "{\"operation_id\":\"\(adoptOp)\"}"), context: tLocal))?["result"]?["structuredContent"]
    checkEq(undo?["state"]?.stringValue, "applied", "直连排除撤销成功")
    checkEq(tProvider.undoLog().last?["kind"]?.stringValue, "direct_exclusions", "撤销调用 direct_exclusions undo")
    let sh = decodeResponse(await tCore.handle(toolCallLine(6, "run_self_heal"), context: tLocal))?["result"]?["structuredContent"]
    checkEq(sh?["state"]?.stringValue, "noop", "run_self_heal 无问题返回 noop")

    // 远程 privileged 即使 trusted 也需审批
    let remote = MCPSessionContext(id: "p2-remote", transport: "http", clientLabel: "phone",
                                   scopes: [.observe, .simulate, .operate, .privileged], isRemote: true)
    _ = await tCore.handle("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{\"protocolVersion\":\"2025-06-18\"}}", context: remote)
    let remoteTun = decodeResponse(await tCore.handle(toolCallLine(7, "set_tun", "{\"enabled\":true}"), context: remote))
    checkEq(remoteTun?["error"]?["code"]?.intValue, JSONRPCErrorCode.approvalRequired, "远程特权操作 trusted 也返回 -32010")
    let remoteHeal = decodeResponse(await tCore.handle(toolCallLine(8, "heal_zombie_tun"), context: remote))
    checkEq(remoteHeal?["error"]?["code"]?.intValue, JSONRPCErrorCode.approvalRequired, "远程 privileged 均需审批（heal_zombie_tun）")

    // 作用域：仅 operate 的令牌不能调用特权工具
    let noPriv = MCPSessionContext(id: "p2-operate-only", transport: "http", clientLabel: "phone",
                                   scopes: [.observe, .simulate, .operate], isRemote: false)
    _ = await tCore.handle("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{\"protocolVersion\":\"2025-06-18\"}}", context: noPriv)
    let denied = decodeResponse(await tCore.handle(toolCallLine(9, "restart_kernel"), context: noPriv))
    checkEq(denied?["error"]?["code"]?.intValue, JSONRPCErrorCode.forbidden, "缺少 privileged 作用域被拒绝")
}


print("── 12. 审批 TTL 过期与操作记录持久化 ──")
do {
    let tmp = NSTemporaryDirectory() + "/mcp-persist-" + UUID().uuidString.prefix(8) + ".json"
    defer { try? FileManager.default.removeItem(atPath: tmp) }
    let url = URL(fileURLWithPath: tmp)

    // TTL：0.3s 过期
    let core = MCPServerCore(catalog: MCPToolCatalog.default(), provider: FakeProvider(),
                             serverInfo: MCPServerInfo(version: "test"),
                             writePolicyBox: MCPWritePolicyBox(.confirm), approvalTTL: 0.3)
    let ctx = MCPSessionContext(id: "ttl", transport: "uds", scopes: [.observe, .simulate, .operate], isRemote: false)
    _ = await core.handle("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{\"protocolVersion\":\"2025-06-18\"}}", context: ctx)
    let need = decodeResponse(await core.handle(toolCallLine(2, "select_proxy", "{\"group\":\"G\",\"name\":\"N\"}"), context: ctx))
    let aid = need?["error"]?["data"]?["approval_id"]?.stringValue ?? ""
    check(!aid.isEmpty, "TTL 测试产生审批 id")
    try? await Task.sleep(nanoseconds: 450_000_000)
    let resolvedAfter = await core.resolveApproval(id: aid, approved: true)
    checkEq(resolvedAfter?.status, .expired, "过期审批不能再执行")
    let checkView = decodeResponse(await core.handle(toolCallLine(3, "get_approval", "{\"approval_id\":\"\(aid)\"}"), context: ctx))
    checkEq(checkView?["result"]?["structuredContent"]?["status"]?.stringValue, "expired", "get_approval 返回 expired")
    let expiredIds = await core.expireStaleApprovals()
    check(!expiredIds.contains(aid), "已终态审批不会重复触发过期清理")

    // 操作记录持久化：执行 + 撤销后重开 core 仍能读到操作历史与 undone 状态
    let policy = MCPWritePolicyBox(.trusted)
    let core1 = MCPServerCore(catalog: MCPToolCatalog.default(), provider: FakeProvider(),
                              serverInfo: MCPServerInfo(version: "test"),
                              writePolicyBox: policy, operationsFileURL: url)
    let tctx = MCPSessionContext(id: "persist", transport: "uds", scopes: [.observe, .simulate, .operate], isRemote: false)
    _ = await core1.handle("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{\"protocolVersion\":\"2025-06-18\"}}", context: tctx)
    let call = decodeResponse(await core1.handle(toolCallLine(2, "select_proxy", "{\"group\":\"G\",\"name\":\"N\"}"), context: tctx))
    let opID = call?["result"]?["structuredContent"]?["operation_id"]?.stringValue ?? ""
    check(FileManager.default.fileExists(atPath: tmp), "操作记录已写入磁盘文件")
    let attrs = try? FileManager.default.attributesOfItem(atPath: tmp)
    let perms = (attrs?[.posixPermissions] as? NSNumber)?.intValue ?? 0
    checkEq(perms & 0o777, 0o600, "操作记录文件权限 0600")

    // 撤销前重启 core：记录仍在
    let core2 = MCPServerCore(catalog: MCPToolCatalog.default(), provider: FakeProvider(),
                              serverInfo: MCPServerInfo(version: "test"),
                              writePolicyBox: policy, operationsFileURL: url)
    _ = await core2.handle("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{\"protocolVersion\":\"2025-06-18\"}}", context: tctx)
    let persisted = decodeResponse(await core2.handle(toolCallLine(3, "get_operation", "{\"operation_id\":\"\(opID)\"}"), context: tctx))?["result"]?["structuredContent"]
    checkEq(persisted?["state"]?.stringValue, "applied", "重启后仍能查到已应用操作")
    checkEq(persisted?["reversible"]?.boolValue, true, "重启后仍可撤销")
    checkEq(persisted?["undone"]?.boolValue, false, "重启后 undone=false")

    // 撤销后再重启 core：undone=true 持久保留
    let provider3 = FakeProvider()
    let core3 = MCPServerCore(catalog: MCPToolCatalog.default(), provider: provider3,
                              serverInfo: MCPServerInfo(version: "test"),
                              writePolicyBox: policy, operationsFileURL: url)
    _ = await core3.handle("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{\"protocolVersion\":\"2025-06-18\"}}", context: tctx)
    let rev = decodeResponse(await core3.handle(toolCallLine(4, "revert_operation", "{\"operation_id\":\"\(opID)\"}"), context: tctx))?["result"]?["structuredContent"]
    checkEq(rev?["state"]?.stringValue, "applied", "跨重启撤销原操作成功")
    let core4 = MCPServerCore(catalog: MCPToolCatalog.default(), provider: provider3,
                              serverInfo: MCPServerInfo(version: "test"),
                              writePolicyBox: policy, operationsFileURL: url)
    _ = await core4.handle("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{\"protocolVersion\":\"2025-06-18\"}}", context: tctx)
    let afterRev = decodeResponse(await core4.handle(toolCallLine(5, "get_operation", "{\"operation_id\":\"\(opID)\"}"), context: tctx))?["result"]?["structuredContent"]
    checkEq(afterRev?["undone"]?.boolValue, true, "撤销状态在重启后仍持久保留")
    let retryRev = decodeResponse(await core4.handle(toolCallLine(6, "revert_operation", "{\"operation_id\":\"\(opID)\"}"), context: tctx))?["result"]
    checkEq(retryRev?["isError"]?.boolValue, true, "重启后也不能重复撤销")
}

print("── 17. 安全边界加固（审批防重入 / 撤销权限与归属 / scope 与 token 撤销）──")
do {
    let provider = FakeProvider()
    let policy = MCPWritePolicyBox(.trusted)
    let core = MCPServerCore(catalog: MCPToolCatalog.default(), provider: provider,
                             serverInfo: MCPServerInfo(version: "test"), writePolicyBox: policy)

    // tools/list 全 scope 返回 32 个工具
    let fullCtx = MCPSessionContext(id: "sec-full", transport: "http", tokenID: "tok-1",
                                    clientLabel: "local", scopes: [.observe, .simulate, .operate, .privileged], isRemote: false)
    _ = await core.handle("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{\"protocolVersion\":\"2025-06-18\"}}", context: fullCtx)
    let allList = decodeResponse(await core.handle("{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"tools/list\",\"params\":{}}", context: fullCtx))
    checkEq(allList?["result"]?["tools"]?.arrayValue?.count, 32, "全 scope 时 tools/list 返回全部 32 个工具")

    // 审批并发重入：trusted 下用远程自锁操作（revert_operation 或 privileged）触发 -32010
    // 直接构造 confirm 策略 core 测并发批准
    let confirmCore = MCPServerCore(catalog: MCPToolCatalog.default(), provider: provider,
                                    serverInfo: MCPServerInfo(version: "test"), writePolicyBox: MCPWritePolicyBox(.confirm))
    _ = await confirmCore.handle("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{\"protocolVersion\":\"2025-06-18\"}}", context: fullCtx)
    let beforeCalls = provider.selectCallCount()
    let ap = decodeResponse(await confirmCore.handle(toolCallLine(3, "select_proxy", "{\"group\":\"G\",\"name\":\"N\"}"), context: fullCtx))
    let apID = ap?["error"]?["data"]?["approval_id"]?.stringValue ?? ""
    check(!apID.isEmpty, "并发测试拿到 approval_id")
    async let firstResolve = confirmCore.resolveApproval(id: apID, approved: true)
    async let secondResolve = confirmCore.resolveApproval(id: apID, approved: true)
    let resolvedPair = await [firstResolve, secondResolve]
    checkEq(resolvedPair.compactMap { $0?.status }.filter { $0 == .executed }.count, 1, "并发批准同一审批只有一次进入 executed")
    checkEq(provider.selectCallCount(), beforeCalls + 1, "并发批准不会把写工具执行两次")

    // privileged 操作由全权限 token 执行后，只有 operate 的 token 不能撤销
    let privWrite = decodeResponse(await core.handle(toolCallLine(4, "set_tun", "{\"enabled\":true}"), context: fullCtx))
    let tunOpID = privWrite?["result"]?["structuredContent"]?["operation_id"]?.stringValue ?? ""
    check(!tunOpID.isEmpty, "全权限 HTTP token 开启 TUN 产生 operation_id")

    let opOnlyCtx = MCPSessionContext(id: "sec-op", transport: "http", tokenID: "tok-2",
                                      clientLabel: "limited", scopes: [.observe, .operate], isRemote: false)
    _ = await core.handle("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{\"protocolVersion\":\"2025-06-18\"}}", context: opOnlyCtx)
    let crossGet = decodeResponse(await core.handle(toolCallLine(5, "get_operation", "{\"operation_id\":\"\(tunOpID)\"}"), context: opOnlyCtx))
    checkEq(crossGet?["result"]?["isError"]?.boolValue, true, "不同 HTTP token 不能读取他人操作回执")
    let crossRevert = decodeResponse(await core.handle(toolCallLine(6, "revert_operation", "{\"operation_id\":\"\(tunOpID)\"}"), context: opOnlyCtx))
    checkEq(crossRevert?["result"]?["isError"]?.boolValue, true, "operate token 不能撤销 privileged 操作（也不能撤销他人操作）")

    // 同 token 但去掉 privileged scope 后也拒绝撤销 privileged 原操作（归属与 scope 双重门）
    let sameTokOpOnly = MCPSessionContext(id: "sec-op2", transport: "http", tokenID: "tok-1",
                                          scopes: [.observe, .operate], isRemote: false)
    _ = await core.handle("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{\"protocolVersion\":\"2025-06-18\"}}", context: sameTokOpOnly)
    // 在同一 core 里先用全权限造一条记录，再用同 token 的缩减 session 撤销
    _ = await core.handle(toolCallLine(7, "select_proxy", "{\"group\":\"G\",\"name\":\"N2\"}"), context: fullCtx)
    let sameTokRevertPriv = decodeResponse(await core.handle(toolCallLine(8, "revert_operation", "{\"operation_id\":\"\(tunOpID)\"}"), context: sameTokOpOnly))
    checkEq(sameTokRevertPriv?["result"]?["isError"]?.boolValue, true, "同 token 缺少原操作 scope（privileged）时撤销被拒绝")

    // 正常撤销后回执不可再次作为撤销目标
    let revertSelf = decodeResponse(await core.handle(toolCallLine(9, "revert_operation", "{\"operation_id\":\"\(tunOpID)\"}"), context: fullCtx))
    let revertSelfID = revertSelf?["result"]?["structuredContent"]?["operation_id"]?.stringValue ?? ""
    checkEq(revertSelf?["result"]?["structuredContent"]?["reversible"]?.boolValue, false, "撤销产生的回执自身不可撤销（防循环链）")
    let undoRevert = decodeResponse(await core.handle(toolCallLine(10, "revert_operation", "{\"operation_id\":\"\(revertSelfID)\"}"), context: fullCtx))
    checkEq(undoRevert?["result"]?["isError"]?.boolValue, true, "撤销回执不能被 revert_operation 再撤销")

    // tokenDirectory 联动：HTTP 审批在等待期间 token 被撤销 → 拒绝执行
    let tokenDir = MCPTokenDirectory(records: [
        MCPTokenRecord(id: "tok-1", name: "p", hash: "h1", scopes: ["observe", "simulate", "operate"], createdAt: 0)
    ])
    let tokenCore = MCPServerCore(catalog: MCPToolCatalog.default(), provider: provider,
                                  serverInfo: MCPServerInfo(version: "test"), writePolicyBox: MCPWritePolicyBox(.confirm),
                                  tokenDirectory: tokenDir)
    _ = await tokenCore.handle("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{\"protocolVersion\":\"2025-06-18\"}}", context: fullCtx)
    let ap2 = decodeResponse(await tokenCore.handle(toolCallLine(11, "select_proxy", "{\"group\":\"G\",\"name\":\"N3\"}"), context: fullCtx))
    let ap2ID = ap2?["error"]?["data"]?["approval_id"]?.stringValue ?? ""
    tokenDir.replace([]) // revoke all tokens
    let deniedAfterRevoke = await tokenCore.resolveApproval(id: ap2ID, approved: true)
    checkEq(deniedAfterRevoke?.status, .denied, "审批等待期间 token 被撤销后，批准不会执行操作")

    // test_latency 失败时 isError == true
    provider.failLatency = true
    let simCtx = MCPSessionContext(id: "sec-sim", transport: "uds", scopes: [.observe, .simulate], isRemote: false)
    _ = await core.handle("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{\"protocolVersion\":\"2025-06-18\"}}", context: simCtx)
    let latFail = decodeResponse(await core.handle(toolCallLine(12, "test_latency", "{\"name\":\"LA-Hysteria2\"}"), context: simCtx))
    checkEq(latFail?["result"]?["isError"]?.boolValue, true, "test_latency 返回 ok:false 时 isError=true")

    // resources/read 缺 observe scope 被拒绝
    let privOnlyCtx = MCPSessionContext(id: "sec-privonly", transport: "uds", scopes: [.privileged], isRemote: false)
    _ = await core.handle("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{\"protocolVersion\":\"2025-06-18\"}}", context: privOnlyCtx)
    let resDenied = decodeResponse(await core.handle("{\"jsonrpc\":\"2.0\",\"id\":13,\"method\":\"resources/read\",\"params\":{\"uri\":\"clashhalo://status\"}}", context: privOnlyCtx))
    checkEq(resDenied?["error"]?["code"]?.intValue, JSONRPCErrorCode.forbidden, "缺 observe scope 读取 resources/read 返回 forbidden")

    // HTTP session 归属绑定：另一个 token 使用同一 session ID 被拒绝
    let tokenBCtx = MCPSessionContext(id: fullCtx.id, transport: "http", tokenID: "tok-B",
                                      scopes: [.observe, .operate], isRemote: false)
    let hijack = decodeResponse(await core.handle("{\"jsonrpc\":\"2.0\",\"id\":14,\"method\":\"tools/call\",\"params\":{\"name\":\"get_status\"}}", context: tokenBCtx))
    checkEq(hijack?["error"]?["code"]?.intValue, JSONRPCErrorCode.forbidden, "不同 tokenID 复用同一 session ID 被拒绝")

    // 严格 JSON-RPC 版本：缺 jsonrpc 字段返回 invalidRequest
    let noVer = decodeResponse(await core.handle("{\"id\":15,\"method\":\"ping\"}", context: fullCtx))
    checkEq(noVer?["error"]?["code"]?.intValue, JSONRPCErrorCode.invalidRequest, "缺 jsonrpc 字段判 invalidRequest")
}

print("── 18. 撤销定位 / 停止 / 审批上限 ──")
do {
    let initLine = "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{\"protocolVersion\":\"2025-06-18\"}}"
    func makeCore(_ policy: MCPWritePolicy, provider: FakeProvider = FakeProvider(), ttl: TimeInterval = 300) -> MCPServerCore {
        MCPServerCore(catalog: MCPToolCatalog.default(), provider: provider,
                      serverInfo: MCPServerInfo(version: "test"),
                      writePolicyBox: MCPWritePolicyBox(policy), approvalTTL: ttl)
    }
    func uds(_ id: String) -> MCPSessionContext {
        MCPSessionContext(id: id, transport: "uds", scopes: [.observe, .simulate, .operate], isRemote: false)
    }
    func http(_ id: String, token: String) -> MCPSessionContext {
        MCPSessionContext(id: id, transport: "http", tokenID: token, scopes: [.observe, .simulate, .operate], isRemote: false)
    }
    let select = "{\"group\":\"G\",\"name\":\"N\"}"

    // 记录满 200 条后撤销最早一条
    let provider = FakeProvider()
    let full = makeCore(.trusted, provider: provider)
    var ids: [String] = []
    for c in 0..<20 {
        let ctx = uds("fill-\(c)")
        _ = await full.handle(initLine, context: ctx)
        for i in 0..<10 {
            let r = decodeResponse(await full.handle(toolCallLine(i, "select_proxy", select), context: ctx))
            ids.append(r?["result"]?["structuredContent"]?["operation_id"]?.stringValue ?? "")
        }
    }
    checkEq(Set(ids).count, 200, "记录写满 200 条")
    let undoCtx = uds("undo")
    _ = await full.handle(initLine, context: undoCtx)
    let target = ids[1]
    let undoLine = toolCallLine(2, "revert_operation", "{\"operation_id\":\"\(target)\"}")
    let undone = decodeResponse(await full.handle(undoLine, context: undoCtx))
    checkEq(undone?["result"]?["structuredContent"]?["state"]?.stringValue, "applied", "撤销成功")
    func isUndone(_ id: String) async -> Bool? {
        decodeResponse(await full.handle(toolCallLine(3, "get_operation", "{\"operation_id\":\"\(id)\"}"), context: undoCtx))?["result"]?["structuredContent"]?["undone"]?.boolValue
    }
    checkEq(await isUndone(target), true, "已撤销标记落在被撤销的那条上")
    checkEq(await isUndone(ids[2]), false, "相邻记录不受影响")
    let undosBefore = provider.undoLog().count
    _ = await full.handle(undoLine, context: undoCtx)
    checkEq(provider.undoLog().count, undosBefore, "同一操作不会被撤销两次")

    // 停止
    let stopping = makeCore(.confirm)
    let stopCtx = uds("stop")
    _ = await stopping.handle(initLine, context: stopCtx)
    let need = decodeResponse(await stopping.handle(toolCallLine(2, "select_proxy", select), context: stopCtx))
    let pendingID = need?["error"]?["data"]?["approval_id"]?.stringValue ?? ""
    check(!pendingID.isEmpty, "停止前有一条待确认")
    stopping.shutdown()
    let late = decodeResponse(await stopping.handle(toolCallLine(3, "get_status"), context: stopCtx))
    checkEq(late?["error"]?["code"]?.intValue, JSONRPCErrorCode.serverError, "停止后不再执行请求")
    check(await stopping.resolveApproval(id: pendingID, approved: true) == nil, "停止后不再执行审批")

    // 单个客户端的待确认上限，处理一条后恢复
    let capped = makeCore(.confirm)
    let capCtx = uds("cap")
    _ = await capped.handle(initLine, context: capCtx)
    var approvals: [String] = []
    for i in 0..<15 {
        let r = decodeResponse(await capped.handle(toolCallLine(i, "select_proxy", select), context: capCtx))
        if let id = r?["error"]?["data"]?["approval_id"]?.stringValue { approvals.append(id) }
    }
    checkEq(approvals.count, MCPServerCore.maxPendingApprovalsPerClient, "单个客户端的待确认请求有上限")
    _ = await capped.resolveApproval(id: approvals[0], approved: false)
    let again = decodeResponse(await capped.handle(toolCallLine(99, "select_proxy", select), context: capCtx))
    checkEq(again?["error"]?["code"]?.intValue, JSONRPCErrorCode.approvalRequired, "处理一条后可以继续提交")

    // 全部客户端合计上限
    let global = makeCore(.confirm)
    var total = 0
    for c in 0..<8 {
        let ctx = uds("g-\(c)")
        _ = await global.handle(initLine, context: ctx)
        for i in 0..<10 {
            let r = decodeResponse(await global.handle(toolCallLine(i, "select_proxy", select), context: ctx))
            if r?["error"]?["code"]?.intValue == JSONRPCErrorCode.approvalRequired { total += 1 }
        }
    }
    checkEq(total, MCPServerCore.maxPendingApprovals, "所有客户端合计的待确认请求有上限")

    // 需要确认的请求也受限流；同一令牌换会话不重置额度
    let limited = makeCore(.confirm)
    var refused = 0
    for c in 0..<3 {
        let ctx = http("s-\(c)", token: "tok")
        _ = await limited.handle(initLine, context: ctx)
        for i in 0..<12 {
            let r = decodeResponse(await limited.handle(toolCallLine(i, "get_status"), context: ctx))
            if r?["error"]?["message"]?.stringValue == "rate limited" { refused += 1 }
        }
    }
    check(refused >= 10, "同一令牌多开会话共用限流额度（拒绝 \(refused) 次）")

    // 已处理的审批只保留最近一批
    let finished = makeCore(.confirm)
    var done: [String] = []
    for c in 0..<11 {
        let ctx = uds("f-\(c)")
        _ = await finished.handle(initLine, context: ctx)
        for i in 0..<10 {
            let r = decodeResponse(await finished.handle(toolCallLine(i, "select_proxy", select), context: ctx))
            let id = r?["error"]?["data"]?["approval_id"]?.stringValue ?? ""
            _ = await finished.resolveApproval(id: id, approved: false)
            done.append(id)
        }
    }
    check(await finished.resolveApproval(id: done[0], approved: true) == nil, "最早处理完的审批被清理")
    checkEq(await finished.resolveApproval(id: done[109], approved: true)?.status, .denied, "最近处理完的仍可查询")

    // 其他请求先清理掉的过期审批，界面仍会收到通知
    let expiring = makeCore(.confirm, ttl: 0.1)
    let expCtx = uds("exp")
    _ = await expiring.handle(initLine, context: expCtx)
    let soon = decodeResponse(await expiring.handle(toolCallLine(2, "select_proxy", select), context: expCtx))
    let soonID = soon?["error"]?["data"]?["approval_id"]?.stringValue ?? ""
    try? await Task.sleep(nanoseconds: 200_000_000)
    _ = await expiring.handle(toolCallLine(3, "get_approval", "{\"approval_id\":\"\(soonID)\"}"), context: expCtx)
    check(await expiring.expireStaleApprovals().contains(soonID), "被查询顺带清理的过期审批仍会通知界面")
    check(await expiring.expireStaleApprovals().isEmpty, "过期只通知一次")
}

print("")
if failed == 0 {
    print("全部通过（\(total) 项断言）")
} else {
    print("\(failed) 项失败（共 \(total) 项断言）")
    exit(1)
}
