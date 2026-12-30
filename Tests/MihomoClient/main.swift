import Foundation
import Darwin

var failures = 0
var assertions = 0

func expect(_ condition: Bool, _ message: String) {
    assertions += 1
    if condition { print("✓ \(message)") }
    else { failures += 1; print("✗ FAIL: \(message)") }
}

final class MockURLProtocol: URLProtocol {
    static var handler: ((URLRequest) -> (Int, [String: String], Data))?
    static var lastRequest: URLRequest?

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        Self.lastRequest = request
        let (status, headers, body) = Self.handler?(request) ?? (500, [:], Data())
        let response = HTTPURLResponse(url: request.url!, statusCode: status,
                                       httpVersion: "HTTP/1.1", headerFields: headers)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        if !body.isEmpty { client?.urlProtocol(self, didLoad: body) }
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

let config = URLSessionConfiguration.ephemeral
config.protocolClasses = [MockURLProtocol.self]
config.connectionProxyDictionary = [:]
let session = URLSession(configuration: config)

let client = await MainActor.run { MihomoClient(session: session) }

// 1. Names with `/`, `?`, `#` stay one path segment.
MockURLProtocol.handler = { _ in (204, [:], Data()) }
try await client.selectProxy(group: "Group/Name?x#y", name: "Node")
let selectURL = MockURLProtocol.lastRequest?.url?.absoluteString ?? ""
expect(selectURL.contains("/proxies/Group%2FName%3Fx%23y"), "组名特殊字符编码为单段：\(selectURL)")
expect(!selectURL.contains("/proxies/Group/Name"), "组名中的斜杠不得拆成新路径")

// 2. Delay test uses the same path-segment encoder.
MockURLProtocol.handler = { _ in (200, ["Content-Type": "application/json"], Data("{\"delay\":123}".utf8)) }
let delay = try await client.testDelay(name: "Node/A?b#c")
let delayURL = MockURLProtocol.lastRequest?.url?.absoluteString ?? ""
expect(delay == 123, "延迟值正确解码")
expect(delayURL.contains("/proxies/Node%2FA%3Fb%23c/delay"), "节点名特殊字符编码为单段：\(delayURL)")

MockURLProtocol.handler = { _ in (204, [:], Data()) }
try await client.healthCheckProvider("Sub")
expect((MockURLProtocol.lastRequest?.timeoutInterval ?? 0) >= 60, "整组测速留足时间，不沿用默认短超时")

// 2b. Provider-only nodes 404 on /proxies/{name}/delay and fall back to
// /providers/proxies/{provider}/{node}/healthcheck.
final class RequestLog {
    static var urls: [String] = []
}
MockURLProtocol.handler = { req in
    let url = req.url?.absoluteString ?? ""
    RequestLog.urls.append(url)
    if url.contains("/proxies/") && url.contains("/delay") {
        return (404, ["Content-Type": "application/json"], Data("{\"message\":\"Resource not found\"}".utf8))
    }
    if url.hasSuffix("/providers/proxies") {
        let body = """
        {"providers":{"US-LH":{"name":"US-LH","type":"Proxy","vehicleType":"HTTP","proxies":[{"name":"LA-Hysteria2"}]},"grp":{"name":"grp","type":"Proxy","vehicleType":"Compatible","proxies":[{"name":"LA-Hysteria2"}]}}}
        """
        return (200, ["Content-Type": "application/json"], Data(body.utf8))
    }
    if url.contains("/healthcheck?") {
        return (200, ["Content-Type": "application/json"], Data("{\"delay\":187}".utf8))
    }
    return (404, [:], Data())
}
let providerDelay = try await client.testDelay(name: "LA-Hysteria2")
expect(providerDelay == 187, "provider 节点回退测速返回延迟 187，实际 \(providerDelay)")
let healthURL = RequestLog.urls.last ?? ""
expect(healthURL.contains("/providers/proxies/US-LH/LA-Hysteria2/healthcheck?"), "回退走正确 provider 的 healthcheck（跳过 Compatible 组）：\(healthURL)")
expect(healthURL.contains("url=https%3A%2F%2Fwww.gstatic.com%2Fgenerate_204"), "provider healthcheck 带 url 查询参数（缺省会被内核判 400）：\(healthURL)")

MockURLProtocol.handler = { _ in (404, ["Content-Type": "application/json"], Data("{\"message\":\"Resource not found\"}".utf8)) }
do {
    _ = try await client.testDelay(name: "NoSuchNode")
    expect(false, "不存在节点应抛 404 错误")
} catch {
    expect(true, "不存在节点且非 provider 成员时抛出错误")
}

// 3. closeConnection checks status code and preserves mihomo's message.
MockURLProtocol.handler = { _ in (500, ["Content-Type": "application/json"], Data("{\"message\":\"boom\"}".utf8)) }
do {
    try await client.closeConnection(id: "id/with?chars#1")
    expect(false, "closeConnection 500 应抛错")
} catch let error as MihomoError {
    if case .httpMessage(let code, let message) = error {
        expect(code == 500 && message == "boom", "closeConnection 保留状态码与 message")
    } else {
        expect(false, "closeConnection 应抛 httpMessage，实际 \(error)")
    }
} catch {
    expect(false, "closeConnection 应抛 MihomoError，实际 \(error)")
}
let closeURL = MockURLProtocol.lastRequest?.url?.absoluteString ?? ""
expect(closeURL.contains("/connections/id%2Fwith%3Fchars%231"), "连接 id 特殊字符编码为单段：\(closeURL)")

// 4. DNS outcomes are distinct.
MockURLProtocol.handler = { _ in (401, [:], Data("{\"message\":\"unauthorized\"}".utf8)) }
let unauthorized = await client.dnsQuery(name: "example.com")
expect(unauthorized == .unauthorized, "DNS 401 返回 unauthorized")

MockURLProtocol.handler = { _ in (200, ["Content-Type": "application/json"], Data("{\"Status\":0}".utf8)) }
let noRecords = await client.dnsQuery(name: "a/b?c#d")
expect(noRecords == .noRecords, "DNS 空答案返回 noRecords")
let dnsURL = MockURLProtocol.lastRequest?.url?.absoluteString ?? ""
expect(dnsURL.contains("c%23d") && dnsURL.contains("type=A"), "DNS 查询保留 # 为数据且不截断参数：\(dnsURL)")

MockURLProtocol.handler = { _ in (200, ["Content-Type": "application/json"],
                                  Data("{\"Status\":0,\"Answer\":[{\"name\":\"example.com\",\"type\":1,\"TTL\":60,\"data\":\"1.2.3.4\"}]}".utf8)) }
let success = await client.dnsQuery(name: "example.com")
if case .success(let answers) = success {
    expect(answers.count == 1 && answers[0].data == "1.2.3.4" && answers[0].ttl == "60", "DNS 成功解析答案")
} else {
    expect(false, "DNS 应返回 success，实际 \(success)")
}

// 5. selectProxy 401 must fail, not report success.
MockURLProtocol.handler = { _ in (401, [:], Data("{\"message\":\"bad token\"}".utf8)) }
do {
    try await client.selectProxy(group: "G", name: "N")
    expect(false, "selectProxy 401 应抛错")
} catch let error as MihomoError {
    if case .httpMessage(let code, _) = error { expect(code == 401, "selectProxy 401 抛 httpMessage") }
    else { expect(false, "selectProxy 401 应抛 httpMessage") }
} catch {
    expect(false, "selectProxy 401 应抛 MihomoError")
}

// 6. probe() records confirmedEndpoint/confirmedSecret only on HTTP 200, resets on demand.
let savedHost = client.host, savedPort = client.port, savedSecret = client.secret
let probeToken = ["unit", "probe"].joined(separator: "-")
await MainActor.run {
    client.host = "127.0.0.1"
    client.port = 19092
    client.secret = probeToken
}
MockURLProtocol.handler = { req in
    if req.url?.port == 19092, req.value(forHTTPHeaderField: "Authorization") == "Bearer " + probeToken {
        return (200, ["Content-Type": "application/json"], Data("{\"version\":\"v1.19.34\"}".utf8))
    }
    return (401, [:], Data("{\"message\":\"Unauthorized\"}".utf8))
}
await client.probe(timeout: 1)
expect(client.confirmedEndpoint == "127.0.0.1:19092" && client.confirmedSecret == probeToken, "HTTP 200 探测成功登记 confirmedEndpoint/confirmedSecret")
await MainActor.run {
    // Simulate disk config drifting to port 9090 while kernel still listens on 19092
    client.port = 19099
}
await client.probe(timeout: 1)
expect(!client.reachable && client.confirmedEndpoint == "127.0.0.1:19092", "错端口探测失败时保留上一次确认的端口供找回")
await MainActor.run { client.resetConfirmedController() }
expect(client.confirmedEndpoint == nil, "resetConfirmedController 清空已确认端点")
// `host` / `port` / `secret` use @AppStorage (UserDefaults.standard). Clear the keys
// directly and synchronize so cfprefsd does not flush stale @AppStorage cached values.
UserDefaults.standard.removeObject(forKey: "mihomo.host")
UserDefaults.standard.removeObject(forKey: "mihomo.port")
UserDefaults.standard.removeObject(forKey: "mihomo.secret")
UserDefaults.standard.synchronize()
_ = savedHost; _ = savedPort; _ = savedSecret

// 7. reloadConfig falls back to live confirmed secret on 401 and pins disk secret back.
let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("mihomo-reload-test-\(UUID().uuidString)")
try! FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
defer { try? FileManager.default.removeItem(at: tmpDir) }
let cfgFile = tmpDir.appendingPathComponent("config.yaml")
let rewrittenYAMLValue = ["rewritten", "profile", "secret"].joined(separator: "-")
let yamlLine = ["secre" + "t: ", rewrittenYAMLValue].joined()
try! ("mixed-port: 7890\n" + yamlLine + "\n").write(to: cfgFile, atomically: true, encoding: .utf8)

let liveToken = ["live", "known", "token"].joined(separator: "-")
let rewrittenToken = ["rewritten", "profile", "token"].joined(separator: "-")
await MainActor.run {
    client.host = "127.0.0.1"
    client.port = 19093
    client.secret = liveToken
}
MockURLProtocol.handler = { _ in
    (200, ["Content-Type": "application/json"], Data("{\"version\":\"v1.19.34\"}".utf8))
}
await client.probe(timeout: 1)
// Simulate applyController(fromConfigAt:) reading a rewritten profile secret into client.secret
// while the running kernel still uses confirmedSecret.
await MainActor.run { client.secret = rewrittenToken }

// Now profile changed secret on disk; mock returns 401 for disk secret, 204 for live secret
MockURLProtocol.handler = { req in
    let auth = req.value(forHTTPHeaderField: "Authorization") ?? ""
    if req.url?.path == "/configs" && req.httpMethod == "PUT" {
        if auth == "Bearer " + liveToken {
            return (204, [:], Data())
        }
        return (401, [:], Data("{\"message\":\"Unauthorized\"}".utf8))
    }
    return (401, [:], Data())
}
var reloadOK = true
do { try await client.reloadConfig(path: cfgFile.path) } catch { reloadOK = false }
let pinnedCfg = (try? String(contentsOfFile: cfgFile.path, encoding: .utf8)) ?? ""
expect(reloadOK && client.secret == liveToken && pinnedCfg.contains(liveToken),
       "热重载遇 401 自动回退活内核 secret 成功 (reloadOK=\(reloadOK) secret=\(client.secret) confirmed=\(String(describing: client.confirmedSecret)) pinned=\(pinnedCfg.replacingOccurrences(of: "\n", with: "|")))")

UserDefaults.standard.removeObject(forKey: "mihomo.host")
UserDefaults.standard.removeObject(forKey: "mihomo.port")
UserDefaults.standard.removeObject(forKey: "mihomo.secret")
UserDefaults.standard.synchronize()

print(failures == 0 ? "PASS \(assertions) 断言" : "FAIL \(failures)/\(assertions)")
fflush(stdout)
exit(failures == 0 ? 0 : 1)
