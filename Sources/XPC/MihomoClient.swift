import Foundation
import Combine
import SwiftUI

@MainActor final class MihomoClient: ObservableObject {
    static let shared = MihomoClient()

    @AppStorage("mihomo.host") var host: String = "127.0.0.1"
    @AppStorage("mihomo.port") var port: Int = 9092
    @AppStorage("mihomo.secret") var secret: String = "clashhalo"

    @Published var reachable = false
    @Published var version = "?"

    private var session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.httpShouldUsePipelining = true
        // 直连强制：系统代理开着时它指向 mihomo 自己，经代理访问控制器会把管理请求当
        // 代理流量转发，内核死后还会一直等到代理超时。
        config.connectionProxyDictionary = [:]
        return URLSession(configuration: config)
    }()

    init(session: URLSession? = nil) {
        if let session { self.session = session }
    }

    private var apiBase: String { "http://\(host):\(port)" }
    private var wsBase: String { "ws://\(host):\(port)" }

    /// Single path-segment encoder. `urlPathAllowed` keeps `/`, which would split a name into
    /// extra route segments; `%?#` are removed so names containing URL syntax survive.
    private static func pathSegment(_ raw: String) -> String {
        let allowed = CharacterSet.urlPathAllowed.subtracting(CharacterSet(charactersIn: "/%?#"))
        return raw.addingPercentEncoding(withAllowedCharacters: allowed) ?? raw
    }

    private static func queryValue(_ raw: String) -> String {
        let allowed = CharacterSet.urlQueryAllowed.subtracting(CharacterSet(charactersIn: "&=+#"))
        return raw.addingPercentEncoding(withAllowedCharacters: allowed) ?? raw
    }

    /// Single REST status gate: every call throws on non-2xx, carrying mihomo's
    /// `message` when the body has one.
    private func ensure2xx(_ response: URLResponse, data: Data = Data()) throws {
        guard let h = response as? HTTPURLResponse, !(200..<300).contains(h.statusCode) else { return }
        let message = ((try? JSONSerialization.jsonObject(with: data)) as? [String: Any])?["message"] as? String
        if let message, !message.isEmpty {
            throw MihomoError.httpMessage(h.statusCode, message)
        }
        throw MihomoError.http(h.statusCode)
    }

    // MARK: Controller discovery (B1)

    /// Discover the controller endpoint/secret from the kernel's config file. A bind address of
    /// 0.0.0.0/:: is normalized to loopback (you cannot connect to 0.0.0.0).
    func applyController(fromConfigAt path: String) {
        guard let text = try? String(contentsOfFile: path, encoding: .utf8) else { return }
        if let ec = Self.yamlScalar("external-controller", in: text),
           let colon = ec.lastIndex(of: ":") {
            var h = String(ec[..<colon]).trimmingCharacters(in: .whitespaces)
            if h.isEmpty || h == "0.0.0.0" || h == "::" || h == "[::]" { h = "127.0.0.1" }
            host = h
            if let p = Int(ec[ec.index(after: colon)...].trimmingCharacters(in: .whitespaces)) { port = p }
        }
        secret = Self.yamlScalar("secret", in: text) ?? ""
    }

    /// Minimal reader for a top-level `key: value` YAML scalar. Ignores nested keys; comment
    /// stripping and unquoting go through `YamlScalar`（`#` 前须有空白才是注释，否则含 # 的
    /// secret 会被截短）.
    private static func yamlScalar(_ key: String, in text: String) -> String? {
        for raw in text.split(separator: "\n", omittingEmptySubsequences: false) {
            let line = String(raw)
            guard !line.hasPrefix(" "), !line.hasPrefix("\t"), line.hasPrefix(key) else { continue }
            let after = line.dropFirst(key.count)
            guard after.first == ":" else { continue }
            let val = after.dropFirst().trimmingCharacters(in: .whitespaces)
            let parsed = YamlScalar.parse(val)
            let str: String
            switch parsed {
            case let s as String: str = s
            case let i as Int: str = String(i)      // 纯数字 secret 也是合法字符串
            case let b as Bool: str = String(b)
            default: str = YamlScalar.stripInlineComment(val)
            }
            return str.isEmpty ? nil : str
        }
        return nil
    }

    // MARK: REST

    private func request(_ path: String, method: String = "GET", body: Data? = nil) -> URLRequest? {
        guard let url = URL(string: apiBase + path) else { return nil }
        var r = URLRequest(url: url)
        r.httpMethod = method
        r.timeoutInterval = 6
        if !secret.isEmpty { r.setValue("Bearer \(secret)", forHTTPHeaderField: "Authorization") }
        if let body { r.httpBody = body; r.setValue("application/json", forHTTPHeaderField: "Content-Type") }
        return r
    }

    private func get<T: Decodable>(_ path: String) async throws -> T {
        guard let req = request(path) else { throw MihomoError.badURL }
        let (data, resp) = try await session.data(for: req)
        try ensure2xx(resp, data: data)
        return try autoreleasepool {
            // JSONDecoder is NOT thread-safe: HTTP responses and WebSocket callbacks decode
            // concurrently, so never cache one in a global static.
            try JSONDecoder().decode(T.self, from: data)
        }
    }

    func fetchVersion() async throws -> MihomoVersion { try await get("/version") }
    func fetchProxies() async throws -> ProxiesPayload { try await get("/proxies") }
    func fetchRules() async throws -> RulesPayload { try await get("/rules") }
    func fetchProviders() async throws -> ProvidersPayload { try await get("/providers/proxies") }
    func fetchRuleProviders() async throws -> RuleProvidersPayload { try await get("/providers/rules") }

    /// Force-update a subscription (proxy provider). 必须检查状态码：mihomo 在上游订阅拉取
    /// 失败时回的是 5xx 响应体，不是连接错误。
    func updateProvider(_ name: String) async throws {
        guard var req = request("/providers/proxies/\(Self.pathSegment(name))", method: "PUT") else { throw MihomoError.badURL }
        // 更新会等待远端订阅下载，不能沿用本地状态轮询的 6 秒超时。
        req.timeoutInterval = 60
        let (respData, resp) = try await session.data(for: req)
        if let h = resp as? HTTPURLResponse, !(200..<300).contains(h.statusCode) {
            // 订阅内容坏了时 mihomo 回 503 + `{"message": "yaml: line 3: …"}`，
            // 只有这行正文能告诉用户哪里错。
            let message = ((try? JSONSerialization.jsonObject(with: respData)) as? [String: Any])?["message"] as? String
            if let message, !message.isEmpty {
                throw MihomoError.provider(message)
            }
            throw MihomoError.http(h.statusCode)
        }
    }

    func healthCheckProvider(_ name: String) async throws {
        guard var req = request("/providers/proxies/\(Self.pathSegment(name))/healthcheck") else { throw MihomoError.badURL }
        // 内核测完整组才应答；30 个不通的节点实测要 15 秒，默认的 6 秒必然误判。
        req.timeoutInterval = 60
        let (data, resp) = try await session.data(for: req)
        // 401/404 等失败必须可分辨，不能把错误响应当「已触发」。
        try ensure2xx(resp, data: data)
    }

    func updateRuleProvider(_ name: String) async throws {
        guard var req = request("/providers/rules/\(Self.pathSegment(name))", method: "PUT") else { throw MihomoError.badURL }
        req.timeoutInterval = 60
        let (data, resp) = try await session.data(for: req)
        try ensure2xx(resp, data: data)
    }

    /// Resolve a name via the kernel's DNS. The outcome distinguishes auth
    /// failure, timeout and a legitimate empty answer instead of collapsing
    /// all three into an empty dictionary.
    func dnsQuery(name: String, type: String = "A") async -> DNSQueryOutcome {
        guard let req = request("/dns/query?name=\(Self.queryValue(name))&type=\(Self.queryValue(type))") else {
            return .error("无效的 API 地址")
        }
        do {
            let (data, resp) = try await session.data(for: req)
            if let h = resp as? HTTPURLResponse {
                if h.statusCode == 401 || h.statusCode == 403 { return .unauthorized }
                if !(200..<300).contains(h.statusCode) {
                    let message = ((try? JSONSerialization.jsonObject(with: data)) as? [String: Any])?["message"] as? String
                    return .error(message ?? "HTTP \(h.statusCode)")
                }
            }
            let json = autoreleasepool {
                (try? JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
            }
            if let answers = json["Answer"] as? [[String: Any]], !answers.isEmpty {
                let parsed = answers.map { item in
                    DNSQueryAnswer(
                        name: "\(item["name"] ?? "")",
                        type: "\(item["type"] ?? "")",
                        ttl: item["TTL"].map { "\($0)" } ?? "",
                        data: "\(item["data"] ?? "")")
                }
                return .success(parsed)
            }
            if let message = json["message"] as? String, !message.isEmpty {
                return .error(message)
            }
            return .noRecords
        } catch {
            let ns = error as NSError
            if ns.domain == NSURLErrorDomain, ns.code == NSURLErrorTimedOut { return .timeout }
            return .error(error.localizedDescription)
        }
    }

    func fetchConfigs() async throws -> [String: Any] {
        guard let req = request("/configs") else { throw MihomoError.badURL }
        let (data, resp) = try await session.data(for: req)
        // 非 200（例如 401）的 body 是错误 JSON，不能当成一份没有 tun/dns 键的配置返回。
        if let h = resp as? HTTPURLResponse, h.statusCode != 200 {
            throw MihomoError.http(h.statusCode)
        }
        return autoreleasepool {
            (try? JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
        }
    }

    func selectProxy(group: String, name: String) async throws {
        let body = try JSONEncoder().encode(["name": name])
        guard let req = request("/proxies/\(Self.pathSegment(group))", method: "PUT", body: body) else { throw MihomoError.badURL }
        let (data, resp) = try await session.data(for: req)
        // mihomo 成功回 204；401/400（节点不存在）必须抛错。
        try ensure2xx(resp, data: data)
    }

    func testDelay(name: String) async throws -> Int {
        let query = "timeout=8000&url=https%3A%2F%2Fwww.gstatic.com%2Fgenerate_204"
        let path = "/proxies/\(Self.pathSegment(name))/delay?\(query)"
        func getDelay(_ p: String) async throws -> DelayResult {
            guard var req = request(p) else { throw MihomoError.badURL }
            req.timeoutInterval = 12
            let (data, resp) = try await session.data(for: req)
            try ensure2xx(resp, data: data)
            return try JSONDecoder().decode(DelayResult.self, from: data)
        }
        do {
            let r = try await getDelay(path)
            return r.delay
        } catch let error as MihomoError {
            guard Self.isNotFound(error) else { throw error }
        }
        // Nodes defined only inside `proxy-providers` are NOT in mihomo's `/proxies` table,
        // so `/proxies/{name}/delay` returns 404 even though the node is live. Measure
        // through `/providers/proxies/{provider}/{node}/healthcheck` instead.
        guard let provider = try await providerName(containingNode: name) else {
            throw MihomoError.httpMessage(404, "节点或策略组不存在：\(name)")
        }
        let providerPath = "/providers/proxies/\(Self.pathSegment(provider))/\(Self.pathSegment(name))/healthcheck?\(query)"
        let r = try await getDelay(providerPath)
        return r.delay
    }

    private static func isNotFound(_ error: Error) -> Bool {
        guard case let error as MihomoError = error else { return false }
        switch error {
        case .http(404), .httpMessage(404, _): return true
        default: return false
        }
    }

    private func providerName(containingNode name: String) async throws -> String? {
        let payload: ProvidersPayload = try await get("/providers/proxies")
        for (key, entry) in payload.providers.sorted(by: { $0.key < $1.key }) {
            // `default` and per-group `Compatible` providers mirror group
            // members (already covered by `/proxies`); only real node providers
            // serve `/healthcheck` for their children.
            guard entry.vehicleType.lowercased() != "compatible" else { continue }
            if entry.proxies?.contains(where: { $0.name == name }) == true {
                return key
            }
        }
        return nil
    }

    func patchConfig(_ patch: [String: Any]) async throws {
        let data = try JSONSerialization.data(withJSONObject: patch)
        guard let req = request("/configs", method: "PATCH", body: data) else { throw MihomoError.badURL }
        let (respData, resp) = try await session.data(for: req)
        guard let h = resp as? HTTPURLResponse, h.statusCode >= 400 else { return }
        // mihomo 的 4xx 正文里有拒绝原因，必须带出来。204 只表示请求被接受，不代表已生效。
        let body = (try? JSONSerialization.jsonObject(with: respData)) as? [String: Any]
        let message = body?["message"] as? String
        throw MihomoError.reload("PATCH /configs 被拒（HTTP \(h.statusCode)）"
                                 + (message.map { "：\($0)" } ?? "，无错误正文"))
    }

    /// Reload config from a file path (force). Surfaces mihomo's error message
    /// (e.g. a bad proxy-group reference) instead of silently "succeeding".
    func reloadConfig(path: String) async throws {
        let data = try JSONSerialization.data(withJSONObject: ["path": path])
        let (respData, status) = try await performReloadRequest(data: data, authSecret: secret)
        if status == 401 || status == 403 {
            // The live kernel never rotates its secret on hot reload, but a profile edit may
            // have written a new `secret:` into config.yaml. Retry with the known live secret.
            if let liveAuthSecret = confirmedSecret, liveAuthSecret != secret {
                let (retryData, retryStatus) = try await performReloadRequest(data: data, authSecret: liveAuthSecret)
                if retryStatus < 400 {
                    secret = liveAuthSecret
                    // Keep the disk secret in sync with the live kernel, so later
                    // applyController calls do not revert to the rewritten one.
                    if let text = try? String(contentsOfFile: path, encoding: .utf8) {
                        let pinned = YamlScalar.applyingScalars(["secret": liveAuthSecret], to: text)
                        if pinned != text {
                            try? pinned.write(toFile: path, atomically: true, encoding: .utf8)
                        }
                    }
                    return
                }
                let msg = (try? JSONSerialization.jsonObject(with: retryData) as? [String: Any])?["message"] as? String
                throw MihomoError.reload(msg ?? "HTTP \(retryStatus)")
            }
        }
        if status >= 400 {
            let msg = (try? JSONSerialization.jsonObject(with: respData) as? [String: Any])?["message"] as? String
            throw MihomoError.reload(msg ?? "HTTP \(status)")
        }
    }

    private func performReloadRequest(data: Data, authSecret: String) async throws -> (Data, Int) {
        guard let url = URL(string: apiBase + "/configs?force=true") else { throw MihomoError.badURL }
        var req = URLRequest(url: url)
        req.httpMethod = "PUT"
        req.httpBody = data
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if !authSecret.isEmpty {
            req.setValue("Bearer \(authSecret)", forHTTPHeaderField: "Authorization")
        }
        // Force-reload may synchronously download geodata / rule-providers.
        req.timeoutInterval = 60
        let (respData, resp) = try await session.data(for: req)
        let status = (resp as? HTTPURLResponse)?.statusCode ?? 0
        return (respData, status)
    }

    func closeAllConnections() async throws {
        guard let req = request("/connections", method: "DELETE") else { throw MihomoError.badURL }
        let (data, resp) = try await session.data(for: req)
        // 401 回的是错误 JSON 而不是连接错误，不检查会误报「已断开所有连接」。
        try ensure2xx(resp, data: data)
    }

    func closeConnection(id: String) async throws {
        guard let req = request("/connections/\(Self.pathSegment(id))", method: "DELETE") else { throw MihomoError.badURL }
        let (data, resp) = try await session.data(for: req)
        try ensure2xx(resp, data: data)
    }

    func fetchConnectionsSnapshot() async throws -> ConnectionsSnapshot {
        guard let req = request("/connections", method: "GET") else { throw MihomoError.badURL }
        let (data, resp) = try await session.data(for: req)
        // 先判状态码：401 的 body 是错误 JSON，解码它只会得到含糊的 DecodingError。
        try ensure2xx(resp, data: data)
        // Largest and most frequent decode in the app; the pool drains JSONDecoder's
        // temporaries here instead of letting them pile up in the caller's run-loop pool.
        return try autoreleasepool {
            try JSONDecoder().decode(ConnectionsSnapshot.self, from: data)
        }
    }

    func flushDnsCache() async throws {
        guard let req = request("/cache/dns/flush", method: "POST") else { throw MihomoError.badURL }
        let (data, resp) = try await session.data(for: req)
        try ensure2xx(resp, data: data)
    }

    func flushFakeIpCache() async throws {
        guard let req = request("/cache/fakeip/flush", method: "POST") else { throw MihomoError.badURL }
        let (data, resp) = try await session.data(for: req)
        try ensure2xx(resp, data: data)
    }

    /// 最近一次探测失败的原因。`secret` 不匹配（401）与内核没起来（连接被拒）的处置完全
    /// 不同，日志里必须能分辨。不用 `@Published`：探测是高频路径，原因只需要进日志。
    private(set) var lastProbeError: String?
    var lastProbeErrorOverride: String? {
        get { lastProbeError }
        set { lastProbeError = newValue }
    }
    /// Endpoint and secret that the running kernel actually accepted with HTTP 200.
    /// `config.yaml` may have been rewritten, but `PUT /configs?force=true` does NOT rebind the
    /// REST listener or rotate the running secret, so hot reloads must pin these values.
    private(set) var confirmedEndpoint: String?
    private(set) var confirmedSecret: String?

    /// Call whenever the kernel process is stopped or about to be replaced, so
    /// `confirmedEndpoint` never describes a previous process.
    func resetConfirmedController() {
        confirmedEndpoint = nil
        confirmedSecret = nil
    }

    func probe(timeout: TimeInterval = 1.0) async {
        guard let url = URL(string: apiBase + "/version") else {
            reachable = false
            lastProbeError = "无效的 API 地址（\(apiBase)）"
            return
        }
        let probedSecret = secret
        let probedHost = host
        let probedPort = port
        var r = URLRequest(url: url)
        r.timeoutInterval = timeout
        if !probedSecret.isEmpty { r.setValue("Bearer \(probedSecret)", forHTTPHeaderField: "Authorization") }

        do {
            let (data, resp) = try await session.data(for: r)
            // 401 的 body 是错误 JSON，直接解码会丢掉“密钥不匹配”这个原因。
            // 只在确实是 HTTP 响应且非 200 时判错。
            if let h = resp as? HTTPURLResponse, h.statusCode != 200 {
                throw MihomoError.http(h.statusCode)
            }
            let v = try autoreleasepool {
                try JSONDecoder().decode(MihomoVersion.self, from: data)
            }
            // 只有端口与密钥在请求期间没变过时，才登记为已确认的控制面。
            if port == probedPort, host == probedHost, secret == probedSecret {
                confirmedEndpoint = "\(probedHost):\(probedPort)"
                confirmedSecret = probedSecret
            }
            version = v.version
            reachable = true
            lastProbeError = nil
        } catch {
            reachable = false
            lastProbeError = Self.probeFailureReason(error)
            // 内核退出后不能保留上一次的版本号。
            // 等值短路：version 已经是 "?" 时不触发 @Published 重绘。
            if version != "?" { version = "?" }
        }
    }

    private static func probeFailureReason(_ error: Error) -> String {
        if let m = error as? MihomoError {
            if case .http(let code) = m {
                if code == 401 || code == 403 {
                    return "HTTP \(code)（API 密钥不匹配 / 未授权）"
                }
                return "HTTP \(code)"
            }
            if case .httpMessage(let code, let message) = m {
                if code == 401 || code == 403 {
                    return "HTTP \(code)（API 密钥不匹配 / 未授权）：\(message)"
                }
                return "HTTP \(code)：\(message)"
            }
            return m.errorDescription ?? "未知错误"
        }
        let ns = error as NSError
        guard ns.domain == NSURLErrorDomain else { return error.localizedDescription }
        switch ns.code {
        case NSURLErrorTimedOut:                     return "请求超时（\(ns.code)）"
        case NSURLErrorCannotConnectToHost,
             NSURLErrorNetworkConnectionLost:        return "连接被拒 / 内核未启动（\(ns.code)）"
        case NSURLErrorNotConnectedToInternet:       return "网络不可用（\(ns.code)）"
        case NSURLErrorCancelled:                    return "探测被取消（\(ns.code)）"
        default:                                     return "网络错误（\(ns.code)）"
        }
    }

    func probe() async {
        await probe(timeout: 1.0)
    }

    // MARK: WebSocket streams

    private func wsURL(_ path: String) -> URL? {
        var s = wsBase + path
        if !secret.isEmpty {
            // token 必须百分号编码：裸 `#` 会被当成 URL fragment 截断，`&=` 会拆分查询参数，
            // Go 的 query 解析把 `+` 读成空格。
            let allowed = CharacterSet.urlQueryAllowed.subtracting(CharacterSet(charactersIn: "&=+"))
            let enc = secret.addingPercentEncoding(withAllowedCharacters: allowed) ?? secret
            s += (path.contains("?") ? "&" : "?") + "token=\(enc)"
        }
        return URL(string: s)
    }

    func stream<T: Decodable>(_ path: String, type: T.Type, onValue: @escaping @Sendable (T) -> Void) -> WSHandle {
        let handle = WSHandle()
        connectStream(path, type: type, handle: handle, onValue: onValue)
        return handle
    }

    /// Raw-Data WebSocket stream: the caller can fingerprint the payload and skip decoding an
    /// unchanged snapshot (mihomo pushes the full list on every message, not just on change).
    func streamRaw(_ path: String, onValue: @escaping @Sendable (Data) -> Void) -> WSHandle {
        let handle = WSHandle()
        connectStreamRaw(path, handle: handle, onValue: onValue)
        return handle
    }

    private func connectStream<T: Decodable>(_ path: String, type: T.Type, handle: WSHandle, onValue: @escaping @Sendable (T) -> Void) {
        guard let url = wsURL(path) else { return }
        let task = session.webSocketTask(with: url)
        handle.task = task
        task.resume()
        handle.armHeartbeat()
        receiveLoop(task: task, path: path, type: T.self, handle: handle, onValue: onValue)
    }

    /// nonisolated because the WebSocket completion handler runs off the main actor.
    private nonisolated func receiveLoop<T: Decodable>(task: URLSessionWebSocketTask, path: String, type: T.Type, handle: WSHandle, onValue: @escaping @Sendable (T) -> Void) {
        task.receive { [weak self] result in
            guard let self, !handle.cancelled else { return }
            switch result {
            case .success(let msg):
                autoreleasepool {
                    if case .string(let s) = msg, let data = s.data(using: .utf8),
                       let v = try? JSONDecoder().decode(T.self, from: data) {
                        onValue(v)
                    }
                }
                self.receiveLoop(task: task, path: path, type: T.self, handle: handle, onValue: onValue)
            case .failure:
                // Reconnect only if the API is reachable: after sleep/wake all streams fail
                // at once, and reconnecting blindly creates a storm of WebSocket connections.
                // Otherwise wait with backoff.
                Task { @MainActor in
                    try? await Task.sleep(nanoseconds: 2_000_000_000)
                    guard !handle.cancelled else { return }
                    if self.reachable {
                        self.connectStream(path, type: T.self, handle: handle, onValue: onValue)
                    } else {
                        self.retryWhenReachable(handle: handle, delay: 5) {
                            self.connectStream(path, type: T.self, handle: handle, onValue: onValue)
                        }
                    }
                }
            }
        }
    }

    /// 指数退避等待内核恢复（5s 起步、翻倍、60s 封顶），恢复即重建流。重建或回收流的一方
    /// 会 cancel 旧 handle，本循环醒来后即退出，不会与新流叠加。
    private func retryWhenReachable(handle: WSHandle, delay: TimeInterval,
                                    reconnect: @escaping @MainActor () -> Void) {
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            guard let self, !handle.cancelled else { return }
            if self.reachable {
                reconnect()
            } else {
                self.retryWhenReachable(handle: handle, delay: min(delay * 2, 60),
                                        reconnect: reconnect)
            }
        }
    }

    private func connectStreamRaw(_ path: String, handle: WSHandle, onValue: @escaping @Sendable (Data) -> Void) {
        guard let url = wsURL(path) else { return }
        let task = session.webSocketTask(with: url)
        handle.task = task
        task.resume()
        handle.armHeartbeat()
        receiveLoopRaw(task: task, path: path, handle: handle, onValue: onValue)
    }

    private nonisolated func receiveLoopRaw(task: URLSessionWebSocketTask, path: String, handle: WSHandle, onValue: @escaping @Sendable (Data) -> Void) {
        task.receive { [weak self] result in
            guard let self, !handle.cancelled else { return }
            switch result {
            case .success(let msg):
                autoreleasepool {
                    switch msg {
                    case .string(let s):
                        if let d = s.data(using: .utf8) { onValue(d) }
                    case .data(let d):
                        onValue(d)
                    @unknown default:
                        break
                    }
                }
                self.receiveLoopRaw(task: task, path: path, handle: handle, onValue: onValue)
            case .failure:
                // 与 receiveLoop 相同：可达即重建，不可达退避等待。
                Task { @MainActor in
                    try? await Task.sleep(nanoseconds: 2_000_000_000)
                    guard !handle.cancelled else { return }
                    if self.reachable {
                        self.connectStreamRaw(path, handle: handle, onValue: onValue)
                    } else {
                        self.retryWhenReachable(handle: handle, delay: 5) {
                            self.connectStreamRaw(path, handle: handle, onValue: onValue)
                        }
                    }
                }
            }
        }
    }
}

final class WSHandle: @unchecked Sendable {
    var task: URLSessionWebSocketTask?
    var cancelled = false {
        didSet { if cancelled { pingTimer?.invalidate(); pingTimer = nil } }
    }
    /// Heartbeat: `URLSessionWebSocketTask.receive` has no timeout, so a half-open connection
    /// after sleep/wake neither delivers messages nor fails. A periodic ping turns it into a
    /// send failure, which takes the normal reconnect path.
    var pingTimer: Timer?
    private let pingInterval: TimeInterval = 20

    func armHeartbeat() {
        pingTimer?.invalidate()
        let t = Timer.scheduledTimer(withTimeInterval: pingInterval, repeats: true) { [weak self] _ in
            guard let self, !self.cancelled, let task = self.task else { return }
            task.sendPing { [weak self] error in
                guard let self, !self.cancelled else { return }
                if error != nil {
                    self.pingTimer?.invalidate()
                    task.cancel(with: .goingAway, reason: nil)
                }
            }
        }
        pingTimer = t
    }

    func cancel() {
        cancelled = true
        pingTimer?.invalidate(); pingTimer = nil
        task?.cancel(with: .goingAway, reason: nil)
    }
}
