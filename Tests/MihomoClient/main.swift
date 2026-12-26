import Foundation
import Darwin

var failures = 0
var assertions = 0

func expect(_ condition: Bool, _ message: String) {
    assertions += 1
    if condition { print("✓ \(message)") }
    else { failures += 1; print("FAIL: \(message)") }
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

print(failures == 0 ? "PASS \(assertions) 断言" : "FAIL \(failures)/\(assertions)")
fflush(stdout)
exit(failures == 0 ? 0 : 1)
