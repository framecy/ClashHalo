import Foundation
import Darwin

// MCP 传输层回归：真实 UDS 监听 + 真实 HTTP 回环监听（临时端口），
// 验证 initialize / tools/call 往返、Bearer 认证、Host/Origin 守卫、会话头。
// 不触碰 AppModel、Keychain、系统代理或 TUN。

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

// MCPTransports 只需要 NetScanner.interfaces() 提供本机 IP；测试用空集即可。
struct NetIface {
    let ipv4: [String]
}
enum NetScanner {
    static func interfaces() -> [NetIface] { [] }
}

final class FakeProvider: MCPDataProvider, @unchecked Sendable {
    func status() async -> JSONValue {
        .object(["kernel_reachable": .bool(true), "tun_on": .bool(false), "probe": .string("transport-test")])
    }
    func healthReport() async -> JSONValue { .object(["warnings": .array([])]) }
    func listProfiles() async -> JSONValue { .object(["total": .int(0), "profiles": .array([])]) }
    func listProxyGroups() async -> JSONValue { .object(["total": .int(0), "groups": .array([])]) }
    func listNodes() async -> JSONValue { .object(["total": .int(0), "nodes": .array([])]) }
    func listRules(offset: Int, limit: Int) async -> JSONValue {
        .object(["total": .int(0), "offset": .int(Int64(offset)), "limit": .int(Int64(limit)), "rules": .array([])])
    }
    func listConnections(host: String?, offset: Int, limit: Int) async -> JSONValue {
        .object(["total": .int(0), "offset": .int(Int64(offset)), "limit": .int(Int64(limit)), "connections": .array([])])
    }
    func explainConnection(query: String) async -> JSONValue? { nil }
    func routeExclusions() async -> JSONValue { .object(["direct_exclude_active": .array([])]) }
    func dnsState() async -> JSONValue { .object(["active_owners": .array([])]) }
    func dnsQuery(name: String, type: String) async -> JSONValue { .object(["ok": .bool(true)]) }
    func tailLogs(lines: Int) async -> JSONValue { .object(["lines": .array([])]) }
    func validateRule(rule: String) async -> JSONValue { .object(["valid": .bool(true)]) }
    func simulateRuleMatch(host: String, ip: String?, port: Int?, process: String?) async -> JSONValue {
        .object(["matched": .bool(false)])
    }
    func testLatency(name: String) async -> JSONValue { .object(["ok": .bool(true)]) }
    func agentGuide() async -> String { "# guide" }
    func selectProxy(group: String, name: String) async -> JSONValue {
        .object([
            "state": .string("applied"),
            "verified": .object(["group": .string(group), "now": .string(name)]),
            "result": .object(["previous": .string("OLD")]),
            "undo": .object(["kind": .string("select_proxy"), "group": .string(group), "name": .string("OLD")])
        ])
    }
    func switchProfile(id: String) async -> JSONValue { .object(["state": .string("applied")]) }
    func setMode(mode: String) async -> JSONValue { .object(["state": .string("applied")]) }
    func refreshSubscription(name: String?) async -> JSONValue { .object(["state": .string("applied")]) }
    func closeConnections(id: String?, host: String?, all: Bool) async -> JSONValue { .object(["state": .string("applied")]) }
    func setSystemProxy(enabled: Bool) async -> JSONValue { .object(["state": .string("applied")]) }
    func applyRuleChange(action: String, rule: String) async -> JSONValue { .object(["state": .string("applied")]) }
    func performUndo(_ descriptor: JSONValue) async -> JSONValue {
        .object(["state": .string("applied"), "verified": .object(["undo_kind": descriptor["kind"] ?? .null])])
    }
    func setTun(enabled: Bool) async -> JSONValue {
        .object(["state": .string("applied"), "verified": .object(["tun_on": .bool(enabled)]),
                 "undo": .object(["kind": .string("set_tun"), "enabled": .bool(!enabled)])])
    }
    func setGateway(enabled: Bool) async -> JSONValue { .object(["state": .string("applied")]) }
    func restartKernel() async -> JSONValue {
        .object(["state": .string("applied"), "verified": .object(["kernel_reachable": .bool(true)])])
    }
    func healZombieTun() async -> JSONValue { .object(["state": .string("noop")]) }
    func adoptDirectExclusion(cidrs: [String]) async -> JSONValue { .object(["state": .string("applied")]) }
    func runSelfHeal() async -> JSONValue { .object(["state": .string("noop")]) }
}

// MARK: - POSIX helpers

func writeAll(_ fd: Int32, _ data: Data) -> Bool {
    data.withUnsafeBytes { raw -> Bool in
        guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return true }
        var off = 0
        while off < raw.count {
            let n = write(fd, base + off, raw.count - off)
            if n > 0 { off += n; continue }
            if errno == EINTR { continue }
            return false
        }
        return true
    }
}

func readAll(_ fd: Int32) -> Data {
    var out = Data()
    var buf = [UInt8](repeating: 0, count: 16 * 1024)
    while true {
        let n = buf.withUnsafeMutableBytes { read(fd, $0.baseAddress, $0.count) }
        if n <= 0 { break }
        out.append(contentsOf: buf[0..<n])
    }
    return out
}

func connectUnix(_ path: String) -> Int32 {
    let fd = socket(AF_UNIX, SOCK_STREAM, 0)
    guard fd >= 0 else { return -1 }
    var one: Int32 = 1
    setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
    var addr = sockaddr_un()
    addr.sun_family = sa_family_t(AF_UNIX)
    let bytes = Array(path.utf8)
    withUnsafeMutableBytes(of: &addr.sun_path) { raw in
        raw.copyBytes(from: bytes)
        raw[bytes.count] = 0
    }
    let rc = withUnsafePointer(to: &addr) { ptr in
        ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
        }
    }
    if rc != 0 { close(fd); return -1 }
    return fd
}

func freeLoopbackPort() -> Int {
    let fd = socket(AF_INET, SOCK_STREAM, 0)
    var addr = sockaddr_in()
    addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    addr.sin_family = sa_family_t(AF_INET)
    addr.sin_port = 0
    addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
    _ = withUnsafePointer(to: &addr) { ptr in
        ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
        }
    }
    var len = socklen_t(MemoryLayout<sockaddr_in>.size)
    _ = withUnsafeMutablePointer(to: &addr) { ptr in
        ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            getsockname(fd, $0, &len)
        }
    }
    let port = Int(UInt16(bigEndian: addr.sin_port))
    close(fd)
    return port
}

struct HTTPResult {
    let status: Int
    let headers: [String: String]
    let body: String
}

func httpRequest(port: Int, method: String = "POST", path: String = "/mcp",
                 headers: [String: String] = [:], body: String? = nil) -> HTTPResult? {
    let fd = socket(AF_INET, SOCK_STREAM, 0)
    guard fd >= 0 else { return nil }
    defer { close(fd) }
    var one: Int32 = 1
    setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
    var addr = sockaddr_in()
    addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    addr.sin_family = sa_family_t(AF_INET)
    addr.sin_port = in_port_t(port).bigEndian
    addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
    let rc = withUnsafePointer(to: &addr) { ptr in
        ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
        }
    }
    guard rc == 0 else { return nil }
    var all = ["Host": "127.0.0.1:\(port)"]
    for (k, v) in headers { all[k] = v }
    var req = "\(method) \(path) HTTP/1.1\r\n"
    for (k, v) in all { req += "\(k): \(v)\r\n" }
    req += "Connection: close\r\n"
    if let body { req += "Content-Length: \(body.utf8.count)\r\n" }
    req += "\r\n"
    if let body { req += body }
    guard writeAll(fd, Data(req.utf8)) else { return nil }
    let response = readAll(fd)
    guard let sep = response.range(of: Data("\r\n\r\n".utf8)) else { return nil }
    let head = String(data: response.subdata(in: response.startIndex..<sep.lowerBound), encoding: .utf8) ?? ""
    let bodyText = String(data: response.subdata(in: sep.upperBound..<response.endIndex), encoding: .utf8) ?? ""
    var lines = head.components(separatedBy: "\r\n")
    guard let statusLine = lines.first else { return nil }
    lines.removeFirst()
    let parts = statusLine.split(separator: " ")
    let status = parts.count >= 2 ? (Int(parts[1]) ?? 0) : 0
    var headersOut: [String: String] = [:]
    for line in lines {
        guard let colon = line.firstIndex(of: ":") else { continue }
        let k = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
        let v = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        headersOut[k] = v
    }
    return HTTPResult(status: status, headers: headersOut, body: bodyText)
}

func json(_ text: String) -> JSONValue? {
    guard let data = text.data(using: .utf8) else { return nil }
    return try? JSONValue.decode(data)
}

let tmpDir = "/tmp/clashhalo-mcp-" + String(UUID().uuidString.prefix(8))
try? FileManager.default.createDirectory(atPath: tmpDir, withIntermediateDirectories: true)

let provider = FakeProvider()
let token = MCPTokenCrypto.generateToken()
let tokenRecord = MCPTokenRecord(id: "tok-1", name: "test-phone", hash: MCPTokenCrypto.hash(token),
                                 scopes: ["observe", "simulate"], createdAt: Date().timeIntervalSince1970)
let writeToken = MCPTokenCrypto.generateToken()
let writeRecord = MCPTokenRecord(id: "tok-2", name: "test-writer", hash: MCPTokenCrypto.hash(writeToken),
                                 scopes: ["observe", "simulate", "operate"], createdAt: Date().timeIntervalSince1970)
let privToken = MCPTokenCrypto.generateToken()
let privRecord = MCPTokenRecord(id: "tok-3", name: "test-priv", hash: MCPTokenCrypto.hash(privToken),
                                scopes: ["observe", "simulate", "operate", "privileged"], createdAt: Date().timeIntervalSince1970)
let directory = MCPTokenDirectory(records: [tokenRecord, writeRecord, privRecord])
let policyBox = MCPWritePolicyBox(.confirm)
let core = MCPServerCore(catalog: MCPToolCatalog.default(), provider: provider,
                         serverInfo: MCPServerInfo(version: "test"), writePolicyBox: policyBox)

print("── 1. UDS 往返 ──")
do {
    let path = tmpDir + "/mcp.sock"
    let uds = MCPUDSServer(path: path, core: core)
    try uds.start()
    check(FileManager.default.fileExists(atPath: path), "UDS socket 已创建")
    let attrs = try? FileManager.default.attributesOfItem(atPath: path)
    let perms = (attrs?[.posixPermissions] as? NSNumber)?.intValue ?? 0
    checkEq(perms & 0o777, 0o600, "socket 权限 0600")

    let fd = connectUnix(path)
    check(fd >= 0, "UDS 可连接")
    if fd >= 0 {
        let initLine = "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{\"protocolVersion\":\"2025-06-18\"}}\n"
        _ = writeAll(fd, Data(initLine.utf8))
        var buffer = Data()
        var firstLine: String?
        let deadline = Date().addingTimeInterval(5)
        while Date() < deadline {
            var buf = [UInt8](repeating: 0, count: 4096)
            let n = buf.withUnsafeMutableBytes { read(fd, $0.baseAddress, $0.count) }
            if n <= 0 { break }
            buffer.append(contentsOf: buf[0..<n])
            if let nl = buffer.firstIndex(of: 0x0A) {
                firstLine = String(data: buffer.subdata(in: buffer.startIndex..<nl), encoding: .utf8)
                break
            }
        }
        let initResp = firstLine.flatMap { json($0) }
        checkEq(initResp?["result"]?["serverInfo"]?["name"]?.stringValue, "clashhalo", "UDS initialize 返回 serverInfo")

        if let nl = buffer.firstIndex(of: 0x0A) {
            buffer.removeSubrange(buffer.startIndex...nl)
        }
        let callLine = "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"tools/call\",\"params\":{\"name\":\"get_status\",\"arguments\":{}}}\n"
        _ = writeAll(fd, Data(callLine.utf8))
        var secondLine: String?
        let deadline2 = Date().addingTimeInterval(5)
        while Date() < deadline2 {
            var buf = [UInt8](repeating: 0, count: 4096)
            let n = buf.withUnsafeMutableBytes { read(fd, $0.baseAddress, $0.count) }
            if n <= 0 { break }
            buffer.append(contentsOf: buf[0..<n])
            if let nl = buffer.firstIndex(of: 0x0A) {
                secondLine = String(data: buffer.subdata(in: buffer.startIndex..<nl), encoding: .utf8)
                break
            }
        }
        let callResp = secondLine.flatMap { json($0) }
        checkEq(callResp?["result"]?["structuredContent"]?["probe"]?.stringValue, "transport-test", "UDS tools/call 返回数据")
        close(fd)
    }
    uds.stop()
    check(!FileManager.default.fileExists(atPath: path), "停止后清理 socket 文件")
}

print("── 2. HTTP 认证与守卫 ──")
do {
    let port = freeLoopbackPort()
    let http = MCPHTTPServer(port: port, allowLAN: false, core: core, tokens: directory, localIPs: { [] })
    try http.start()
    let initBody = "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{\"protocolVersion\":\"2025-06-18\"}}"

    let noAuth = httpRequest(port: port, body: initBody)
    checkEq(noAuth?.status, 401, "缺少 Bearer 令牌返回 401")
    check(noAuth?.headers["www-authenticate"]?.contains("Bearer") == true, "401 带 WWW-Authenticate")

    let badAuth = httpRequest(port: port, headers: ["Authorization": "Bearer wrong"], body: initBody)
    checkEq(badAuth?.status, 401, "错误令牌返回 401")

    let getMethod = httpRequest(port: port, method: "GET", headers: ["Authorization": "Bearer \(token)"])
    checkEq(getMethod?.status, 405, "GET 返回 405")

    let wrongPath = httpRequest(port: port, path: "/other", headers: ["Authorization": "Bearer \(token)"], body: initBody)
    checkEq(wrongPath?.status, 404, "未知路径返回 404")

    let badHost = httpRequest(port: port, headers: ["Authorization": "Bearer \(token)", "Host": "evil.example.com"], body: initBody)
    checkEq(badHost?.status, 403, "非法 Host 返回 403")

    let badOrigin = httpRequest(port: port, headers: ["Authorization": "Bearer \(token)", "Origin": "https://evil.example.com"], body: initBody)
    checkEq(badOrigin?.status, 403, "非法 Origin 返回 403")

    let ok = httpRequest(port: port, headers: ["Authorization": "Bearer \(token)"], body: initBody)
    checkEq(ok?.status, 200, "合法令牌 initialize 返回 200")
    let sessionID = ok?.headers["mcp-session-id"]
    check(sessionID?.isEmpty == false, "响应带 Mcp-Session-Id")
    let okJSON = ok.flatMap { json($0.body) }
    checkEq(okJSON?["result"]?["serverInfo"]?["name"]?.stringValue, "clashhalo", "HTTP initialize 返回 serverInfo")

    let callBody = "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"tools/call\",\"params\":{\"name\":\"get_status\",\"arguments\":{}}}"
    let call = httpRequest(port: port, headers: [
        "Authorization": "Bearer \(token)",
        "Mcp-Session-Id": sessionID ?? ""
    ], body: callBody)
    checkEq(call?.status, 200, "带会话头的 tools/call 返回 200")
    let callJSON = call.flatMap { json($0.body) }
    checkEq(callJSON?["result"]?["structuredContent"]?["probe"]?.stringValue, "transport-test", "HTTP tools/call 返回数据")

    // 伪造未初始化的 session 头不能跳过 initialize
    let fakeSession = httpRequest(port: port, headers: [
        "Authorization": "Bearer \(token)",
        "Mcp-Session-Id": "http-forged-session"
    ], body: callBody)
    checkEq(fakeSession?.status, 404, "HTTP 未知 Mcp-Session-Id 返回 404")

    // 另一个 token 复用同一个 session 头被拒绝（归属绑定在 token 级）
    let hijackedSession = httpRequest(port: port, headers: [
        "Authorization": "Bearer \(writeToken)",
        "Mcp-Session-Id": sessionID ?? ""
    ], body: callBody)
    checkEq(hijackedSession?.status, 404, "HTTP 跨 token 复用 Mcp-Session-Id 返回 404")

    let note = httpRequest(port: port, headers: [
        "Authorization": "Bearer \(token)",
        "Mcp-Session-Id": sessionID ?? ""
    ], body: "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/initialized\"}")
    checkEq(note?.status, 202, "通知返回 202")

    // P1: 只读令牌调用写工具 → 缺作用域
    let writeBody = "{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"tools/call\",\"params\":{\"name\":\"select_proxy\",\"arguments\":{\"group\":\"G\",\"name\":\"N\"}}}"
    let readOnlyWrite = httpRequest(port: port, headers: [
        "Authorization": "Bearer \(token)",
        "Mcp-Session-Id": sessionID ?? ""
    ], body: writeBody)
    let readOnlyJSON = readOnlyWrite.flatMap { json($0.body) }
    checkEq(readOnlyJSON?["error"]?["code"]?.intValue, JSONRPCErrorCode.forbidden, "只读令牌调用写工具返回 forbidden")

    // P1: operate 令牌 + confirm 策略 → -32010 + approval_id → 批准执行 → 回执/撤销
    let writeInit = httpRequest(port: port, headers: ["Authorization": "Bearer \(writeToken)"],
                                body: initBody)
    let writeSession = writeInit?.headers["mcp-session-id"] ?? ""
    let needApproval = httpRequest(port: port, headers: [
        "Authorization": "Bearer \(writeToken)",
        "Mcp-Session-Id": writeSession
    ], body: writeBody)
    let needJSON = needApproval.flatMap { json($0.body) }
    checkEq(needJSON?["error"]?["code"]?.intValue, JSONRPCErrorCode.approvalRequired, "HTTP 写操作在 confirm 策略下返回 -32010")
    let approvalID = needJSON?["error"]?["data"]?["approval_id"]?.stringValue ?? ""
    check(!approvalID.isEmpty, "HTTP -32010 带 approval_id")
    let resolved = await core.resolveApproval(id: approvalID, approved: true)
    checkEq(resolved?.status, .executed, "HTTP 审批批准后执行成功")
    let operationID = resolved?.operationID ?? ""
    let opBody = "{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"tools/call\",\"params\":{\"name\":\"get_operation\",\"arguments\":{\"operation_id\":\"\(operationID)\"}}}"
    let opResp = httpRequest(port: port, headers: [
        "Authorization": "Bearer \(writeToken)",
        "Mcp-Session-Id": writeSession
    ], body: opBody)
    let opJSON = opResp.flatMap { json($0.body) }
    checkEq(opJSON?["result"]?["structuredContent"]?["state"]?.stringValue, "applied", "HTTP get_operation 返回 applied 回执")

    let revertBody = "{\"jsonrpc\":\"2.0\",\"id\":5,\"method\":\"tools/call\",\"params\":{\"name\":\"revert_operation\",\"arguments\":{\"operation_id\":\"\(operationID)\"}}}"
    let revertNeed = httpRequest(port: port, headers: [
        "Authorization": "Bearer \(writeToken)",
        "Mcp-Session-Id": writeSession
    ], body: revertBody)
    let revertJSON = revertNeed.flatMap { json($0.body) }
    checkEq(revertJSON?["error"]?["code"]?.intValue, JSONRPCErrorCode.approvalRequired, "HTTP 撤销也需审批")
    let revertApprovalID = revertJSON?["error"]?["data"]?["approval_id"]?.stringValue ?? ""
    let revertResolved = await core.resolveApproval(id: revertApprovalID, approved: true)
    checkEq(revertResolved?.status, .executed, "HTTP 撤销批准后执行成功")
    let afterUndo = httpRequest(port: port, headers: [
        "Authorization": "Bearer \(writeToken)",
        "Mcp-Session-Id": writeSession
    ], body: opBody)
    let afterUndoJSON = afterUndo.flatMap { json($0.body) }
    checkEq(afterUndoJSON?["result"]?["structuredContent"]?["undone"]?.boolValue, true, "HTTP 撤销后原操作标记 undone")

    // P2: 特权工具审批
    let privInit = httpRequest(port: port, headers: ["Authorization": "Bearer \(privToken)"], body: initBody)
    let privSession = privInit?.headers["mcp-session-id"] ?? ""
    let tunBody = "{\"jsonrpc\":\"2.0\",\"id\":6,\"method\":\"tools/call\",\"params\":{\"name\":\"set_tun\",\"arguments\":{\"enabled\":true}}}"
    let tunNeed = httpRequest(port: port, headers: [
        "Authorization": "Bearer \(privToken)",
        "Mcp-Session-Id": privSession
    ], body: tunBody)
    let tunJSON = tunNeed.flatMap { json($0.body) }
    checkEq(tunJSON?["error"]?["code"]?.intValue, JSONRPCErrorCode.approvalRequired, "HTTP 特权工具在 confirm 策略下返回 -32010")
    let tunApproval = tunJSON?["error"]?["data"]?["approval_id"]?.stringValue ?? ""
    let tunResolved = await core.resolveApproval(id: tunApproval, approved: true)
    checkEq(tunResolved?.status, .executed, "HTTP 特权审批批准后执行")
    checkEq(tunResolved?.result?["verified"]?["tun_on"]?.boolValue, true, "HTTP 特权回执带验收证据")

    http.stop()
}

print("── 停止时断开已有连接 ──")
do {
    let path = tmpDir + "/stop.sock"
    let uds = MCPUDSServer(path: path, core: core)
    try uds.start()
    let fd = connectUnix(path)
    check(fd >= 0, "停止前可连接")
    var tv = timeval(tv_sec: 3, tv_usec: 0)
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
    _ = writeAll(fd, Data("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"ping\"}\n".utf8))
    var buf = [UInt8](repeating: 0, count: 4096)
    check(buf.withUnsafeMutableBytes { read(fd, $0.baseAddress, $0.count) } > 0, "停止前正常应答")
    uds.stop()
    _ = writeAll(fd, Data("{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"ping\"}\n".utf8))
    checkEq(buf.withUnsafeMutableBytes { read(fd, $0.baseAddress, $0.count) }, 0, "停止后已连接的客户端被断开")
    close(fd)

    try uds.start()
    let again = connectUnix(path)
    check(again >= 0, "同一监听器可以重新启动")
    if again >= 0 { close(again) }
    uds.stop()

    let idle = MCPConnectionRegistry()
    check(!idle.add(999), "停止状态不接受新连接")
}

print("── 审计日志大小上限 ──")
do {
    let path = tmpDir + "/audit.jsonl"
    let sink = MCPFileAuditSink(path: path, maxBytes: 2000)
    for i in 0..<60 {
        sink.record(MCPAuditEntry(session: "s", transport: "uds", client: nil, remote: false, method: "tools/call",
                                  tool: "get_status", scope: "observe", args: "\(i)", outcome: "ok", detail: nil, durationMs: 0))
    }
    sink.flush()
    func size(_ p: String) -> Int { ((try? FileManager.default.attributesOfItem(atPath: p))?[.size] as? NSNumber)?.intValue ?? -1 }
    check(size(path) > 0 && size(path) <= 2000, "当前日志不超过上限（\(size(path)) 字节）")
    check(size(path + ".1") > 0 && size(path + ".1") <= 2000, "只保留一份旧日志")
    let last = (try? String(contentsOfFile: path, encoding: .utf8))?.split(separator: "\n").last.flatMap { json(String($0)) }
    checkEq(last?["args"]?.stringValue, "59", "最新一条仍在当前日志")
    let perms = ((try? FileManager.default.attributesOfItem(atPath: path))?[.posixPermissions] as? NSNumber)?.intValue ?? 0
    checkEq(perms & 0o777, 0o600, "轮换后的日志仍为 0600")
}

try? FileManager.default.removeItem(atPath: tmpDir)

print("")
if failed == 0 {
    print("全部通过（\(total) 项断言）")
} else {
    print("\(failed) 项失败（共 \(total) 项断言）")
    exit(1)
}
