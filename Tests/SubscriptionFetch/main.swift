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
    struct Stub {
        let status: Int
        let headers: [String: String]
        let chunks: [Data]
        let error: Error?
    }
    static var stub: Stub?

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let stub = Self.stub else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        let response = HTTPURLResponse(url: request.url!, statusCode: stub.status,
                                       httpVersion: "HTTP/1.1", headerFields: stub.headers)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        for chunk in stub.chunks { client?.urlProtocol(self, didLoad: chunk) }
        if let error = stub.error {
            client?.urlProtocol(self, didFailWithError: error)
        } else {
            client?.urlProtocolDidFinishLoading(self)
        }
    }

    override func stopLoading() {}
}

func makeConfig() -> URLSessionConfiguration {
    let c = URLSessionConfiguration.ephemeral
    c.protocolClasses = [MockURLProtocol.self]
    c.connectionProxyDictionary = [:]
    return c
}

func runFetch(maxBytes: Int) async -> Result<RawPayload, SubscriptionFetchFailure> {
    await SubscriptionFetch.fetch("https://example.invalid/sub", configuration: makeConfig(), maxBytes: maxBytes)
}

// 1. Content-Length precheck aborts before reading the body.
MockURLProtocol.stub = .init(status: 200, headers: ["Content-Length": "2048"], chunks: [], error: nil)
let overLength = await runFetch(maxBytes: 1024)
if case .failure(.tooLarge(let bytes)) = overLength {
    expect(bytes == 2048, "Content-Length 超限时报告真实长度")
} else {
    expect(false, "Content-Length 超限应返回 tooLarge")
}

// 2. Chunked body without Content-Length is counted while streaming.
MockURLProtocol.stub = .init(status: 200, headers: ["Transfer-Encoding": "chunked"],
                             chunks: [Data(repeating: 0x61, count: 600), Data(repeating: 0x62, count: 600)],
                             error: nil)
let overChunks = await runFetch(maxBytes: 1000)
if case .failure(.tooLarge(let bytes)) = overChunks {
    expect(bytes == 1200, "无 Content-Length 的分块超限被中止")
} else {
    expect(false, "分块超限应返回 tooLarge")
}

// 3. Chunked body under the limit decodes normally.
MockURLProtocol.stub = .init(status: 200, headers: ["Transfer-Encoding": "chunked"],
                             chunks: [Data("hello ".utf8), Data("world".utf8)], error: nil)
let okChunks = await runFetch(maxBytes: 1000)
if case .success(let payload) = okChunks {
    expect(payload.text == "hello world" && payload.byteCount == 11, "分块正常内容可解码")
} else {
    expect(false, "分块正常内容应成功")
}

// 4. A 1 MB response below the 4 MB cap is unaffected.
let oneMB = Data(repeating: 0x61, count: 1024 * 1024)
MockURLProtocol.stub = .init(status: 200, headers: [:], chunks: [oneMB], error: nil)
let bigOK = await runFetch(maxBytes: SubscriptionFetch.maxBytes)
if case .success(let payload) = bigOK {
    expect(payload.byteCount == 1024 * 1024, "1 MB 正常响应不受上限影响")
} else {
    expect(false, "1 MB 正常响应应成功")
}

// 5. Non-2xx is classified before decoding.
MockURLProtocol.stub = .init(status: 401, headers: [:], chunks: [Data("unauthorized".utf8)], error: nil)
let unauthorized = await runFetch(maxBytes: 1000)
if case .failure(.http(let code)) = unauthorized {
    expect(code == 401, "401 保留 HTTP 状态码")
} else {
    expect(false, "401 应返回 .http(401)")
}

// 6. Empty body stays distinguishable.
MockURLProtocol.stub = .init(status: 200, headers: [:], chunks: [], error: nil)
let empty = await runFetch(maxBytes: 1000)
if case .failure(.emptyBody) = empty {
    expect(true, "空响应返回 emptyBody")
} else {
    expect(false, "空响应应返回 emptyBody")
}


// 7. UA 与直连失败回退策略
expect(SubscriptionFetch.userAgent.contains("clash.meta") && SubscriptionFetch.userAgent.contains("mihomo"), "UA 同时含 clash.meta 与 mihomo 标识")
expect(SubscriptionFetch.shouldRetryViaSystemProxy(.transport(.dns)), "DNS 失败允许走系统代理回退")
expect(SubscriptionFetch.shouldRetryViaSystemProxy(.transport(.timeout)), "超时允许走系统代理回退")
expect(SubscriptionFetch.shouldRetryViaSystemProxy(.http(403)), "403 风控拦截允许走系统代理回退")
expect(!SubscriptionFetch.shouldRetryViaSystemProxy(.http(401)), "401 token 失效不走系统代理重试")
expect(!SubscriptionFetch.shouldRetryViaSystemProxy(.badURL), "链接格式错误不走系统代理重试")

let retryOutcome = await SubscriptionFetch.fetchWithProxyFallback("https://example.invalid/x", attempt: { _, cfg in
    if cfg == nil { return .failure(.transport(.dns)) }
    return .success(RawPayload(text: "proxies: []", status: 200, byteCount: 12, encoding: "UTF-8"))
})
if case .success(let p) = retryOutcome {
    expect(p.route == .systemProxy && p.text == "proxies: []", "直连 DNS 失败后系统代理重试成功并标记 systemProxy 路径")
} else {
    expect(false, "直连失败后回退应返回成功")
}

let directPreferred = await SubscriptionFetch.fetchWithProxyFallback("https://example.invalid/x", attempt: { _, cfg in
    if cfg == nil { return .success(RawPayload(text: "ok", status: 200, byteCount: 2, encoding: "UTF-8")) }
    return .failure(.transport(.other))
})
if case .success(let p) = directPreferred {
    expect(p.route == .direct, "直连成功时不走系统代理（直连优先）")
} else {
    expect(false, "直连成功应直接返回")
}

print(failures == 0 ? "PASS \(assertions) 断言" : "FAIL \(failures)/\(assertions)")
fflush(stdout)
exit(failures == 0 ? 0 : 1)
