import Foundation
import CoreFoundation

/// 下载订阅时的失败原因。逐项拆开，用户才能区分没网、被墙、链接过期与返回登录页；
/// 下一步建议由 `ImportDiagnostics.fetchFailure` 补上。
public enum SubscriptionFetchFailure: Error, Equatable {
    public enum Transport: String, Equatable {
        case offline
        case dns
        case tls
        case timeout
        case refused
        case other
    }

    case badURL
    case transport(Transport)
    case http(Int)
    case emptyBody
    case tooLarge(Int)
    case undecodable
    case unreadable

    public var message: String {
        switch self {
        case .badURL:
            return "链接无效：需要 http:// 或 https:// 开头"
        case .transport(let kind):
            switch kind {
            case .offline: return "网络未连接"
            case .dns: return "域名解析失败"
            case .tls: return "TLS 握手失败"
            case .timeout: return "下载超时（服务器无响应）"
            case .refused: return "连接被服务器拒绝"
            case .other: return "网络请求失败"
            }
        case .http(let code):
            switch code {
            case 401, 403: return "订阅需要 token 或已过期（HTTP \(code)）"
            case 404: return "订阅地址不存在（HTTP 404）"
            case 429: return "请求过于频繁（HTTP 429）"
            case 500...599: return "订阅服务器错误（HTTP \(code)）"
            default: return "订阅服务器返回 HTTP \(code)"
            }
        case .emptyBody:
            return "订阅返回空内容"
        case .tooLarge(let bytes):
            return "订阅内容过大（\(bytes / 1024 / 1024) MB）"
        case .undecodable:
            return "内容不是文本（可能是图片、压缩包或二进制）"
        case .unreadable:
            return "读取文件失败"
        }
    }
}

public enum SubscriptionFetchRoute: String, Equatable {
    case direct
    case systemProxy
    case localFile

    public var label: String {
        switch self {
        case .direct: return "直连"
        case .systemProxy: return "系统代理回退"
        case .localFile: return "本地文件"
        }
    }
}

public struct RawPayload: Equatable {
    public var text: String
    /// 0 表示本地文件。
    public var status: Int
    public var contentType: String?
    public var byteCount: Int
    public var finalURL: String?
    public var encoding: String
    public var route: SubscriptionFetchRoute

    public init(text: String,
                status: Int,
                contentType: String? = nil,
                byteCount: Int,
                finalURL: String? = nil,
                encoding: String,
                route: SubscriptionFetchRoute = .direct) {
        self.text = text
        self.status = status
        self.contentType = contentType
        self.byteCount = byteCount
        self.finalURL = finalURL
        self.encoding = encoding
        self.route = route
    }
}

/// 订阅 / 配置的唯一抓取入口。
///
/// 1. 默认直连，不继承系统代理：代理没起来或 TUN 半死时，经代理下载必失败。
/// 2. 必须带 UA：机场按 `clash.meta` 下发配置，不认识的 UA 会给 HTML 或空。
/// 3. 不能只认 UTF-8：不少面板返回 GBK / Unicode 文件。
public enum SubscriptionFetch {
    /// 机场按 UA 判断下发格式；这个值同时兼容「clash.meta 前缀」与
    /// 「clash / mihomo 子串」两类后端分流规则。
    public static let userAgent = "clash.meta/v1.19.34 mihomo"
    /// 正常机场订阅 < 1 MB；超过这个量级要么是配置带图，要么被打成了压缩包。
    public static let maxBytes = 4 * 1024 * 1024

    private static func makeConfiguration() -> URLSessionConfiguration {
        let configuration = URLSessionConfiguration.ephemeral
        // 直连：不继承系统代理
        configuration.connectionProxyDictionary = [:]
        configuration.timeoutIntervalForRequest = 30
        configuration.timeoutIntervalForResource = 60
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.urlCache = nil
        return configuration
    }

    /// `data(for:)` reads the whole response before any size check, so a huge response
    /// could exhaust memory. This loader checks Content-Length and every incoming chunk,
    /// and cancels immediately.
    private final class StreamingLoader: NSObject, URLSessionDataDelegate {
        typealias Completion = (Result<(Data, HTTPURLResponse), SubscriptionFetchFailure>) -> Void

        private let maxBytes: Int
        private let completion: Completion
        private let queue: OperationQueue
        private var session: URLSession?
        private var data = Data()
        private var response: HTTPURLResponse?
        private var failure: SubscriptionFetchFailure?
        private var finished = false

        init(maxBytes: Int, completion: @escaping Completion) {
            self.maxBytes = maxBytes
            self.completion = completion
            let q = OperationQueue()
            q.maxConcurrentOperationCount = 1
            self.queue = q
        }

        func start(request: URLRequest, configuration: URLSessionConfiguration) {
            let session = URLSession(configuration: configuration, delegate: self, delegateQueue: queue)
            self.session = session
            session.dataTask(with: request).resume()
        }

        private func finish(_ result: Result<(Data, HTTPURLResponse), SubscriptionFetchFailure>) {
            guard !finished else { return }
            finished = true
            session?.finishTasksAndInvalidate()
            session = nil
            completion(result)
        }

        private func fail(_ failure: SubscriptionFetchFailure) {
            guard !finished, self.failure == nil else { return }
            self.failure = failure
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask,
                        didReceive response: URLResponse,
                        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
            guard let http = response as? HTTPURLResponse else {
                fail(.transport(.other))
                completionHandler(.cancel)
                return
            }
            self.response = http
            guard (200..<300).contains(http.statusCode) else {
                fail(.http(http.statusCode))
                completionHandler(.cancel)
                return
            }
            if response.expectedContentLength > Int64(maxBytes) {
                fail(.tooLarge(Int(clamping: response.expectedContentLength)))
                completionHandler(.cancel)
                return
            }
            completionHandler(.allow)
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
            guard failure == nil, !finished else { return }
            if self.data.count + data.count > maxBytes {
                fail(.tooLarge(self.data.count + data.count))
                dataTask.cancel()
                return
            }
            self.data.append(data)
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
            if let failure {
                finish(.failure(failure))
                return
            }
            if let error {
                finish(.failure(SubscriptionFetch.transportFailure(error)))
                return
            }
            guard let response else {
                finish(.failure(.transport(.other)))
                return
            }
            guard !data.isEmpty else {
                finish(.failure(.emptyBody))
                return
            }
            finish(.success((data, response)))
        }
    }

    // MARK: - 下载

    public static func fetch(_ urlString: String,
                             configuration: URLSessionConfiguration? = nil,
                             maxBytes: Int = maxBytes) async -> Result<RawPayload, SubscriptionFetchFailure> {
        await fetchInternal(urlString, configuration: configuration, maxBytes: maxBytes, route: .direct)
    }

    /// 生产订阅入口：直连优先，遇到网络层失败或 403 时经系统代理重试一次。
    ///
    /// 机场订阅域名常在墙外或有 CDN 地域/风控拦截，本机有可用代理时回退才能导入。
    public static func fetchWithProxyFallback(
        _ urlString: String,
        maxBytes: Int = maxBytes,
        onRetryLog: ((String) -> Void)? = nil,
        attempt: ((String, URLSessionConfiguration?) async -> Result<RawPayload, SubscriptionFetchFailure>)? = nil
    ) async -> Result<RawPayload, SubscriptionFetchFailure> {
        let doAttempt: (String, URLSessionConfiguration?) async -> Result<RawPayload, SubscriptionFetchFailure> =
            attempt ?? { url, cfg in
                await fetch(url, configuration: cfg, maxBytes: maxBytes)
            }

        let first = await doAttempt(urlString, nil)
        if case .success = first { return first }

        if case .failure(let f1) = first, shouldRetryViaSystemProxy(f1) {
            onRetryLog?("订阅直连失败（\(f1.message)），正在经当前系统代理重试…")
            let proxiedConfig = makeSystemProxyConfiguration()
            let second = await doAttempt(urlString, proxiedConfig)
            switch second {
            case .success(var payload):
                payload.route = .systemProxy
                onRetryLog?("经系统代理重试成功（\(payload.byteCount) 字节）")
                return .success(payload)
            case .failure(let f2):
                onRetryLog?("系统代理重试也失败（\(f2.message)），保留首次直连原因")
                // 第二次的失败原因（例如代理活着但订阅 401）更贴近服务器真实回应；
                // 但第二次只是传输层失败而第一次有明确 HTTP 状态码时，保留第一次的结论。
                if case .transport = f2, case .http = f1 {
                    return .failure(f1)
                }
                return .failure(f2)
            }
        }
        return first
    }

    static func shouldRetryViaSystemProxy(_ failure: SubscriptionFetchFailure) -> Bool {
        switch failure {
        case .transport:
            return true
        case .http(let code):
            return code == 403
        default:
            return false
        }
    }

    private static func makeSystemProxyConfiguration() -> URLSessionConfiguration {
        let configuration = URLSessionConfiguration.default
        // nil = 跟随系统代理 / PAC
        configuration.connectionProxyDictionary = nil
        configuration.timeoutIntervalForRequest = 20
        configuration.timeoutIntervalForResource = 30
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.urlCache = nil
        return configuration
    }

    private static func fetchInternal(_ urlString: String,
                                      configuration: URLSessionConfiguration?,
                                      maxBytes: Int,
                                      route: SubscriptionFetchRoute) async -> Result<RawPayload, SubscriptionFetchFailure> {
        let trimmed = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmed),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = url.host, !host.isEmpty else {
            return .failure(.badURL)
        }

        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue("*/*", forHTTPHeaderField: "Accept")
        request.timeoutInterval = 30

        let config = configuration ?? makeConfiguration()
        let result: Result<(Data, HTTPURLResponse), SubscriptionFetchFailure> = await withCheckedContinuation { cont in
            let loader = StreamingLoader(maxBytes: maxBytes) { result in
                cont.resume(returning: result)
            }
            loader.start(request: request, configuration: config)
        }

        let data: Data
        let http: HTTPURLResponse
        switch result {
        case .success(let payload):
            (data, http) = payload
        case .failure(let failure):
            return .failure(failure)
        }
        guard !data.isEmpty else { return .failure(.emptyBody) }
        guard let decoded = decode(data),
              !decoded.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return .failure(.undecodable)
        }

        return .success(RawPayload(
            text: decoded.text,
            status: http.statusCode,
            contentType: http.value(forHTTPHeaderField: "Content-Type"),
            byteCount: data.count,
            finalURL: http.url?.absoluteString,
            encoding: decoded.encoding,
            route: route
        ))
    }

    /// 本地文件走同一套解码梯子，不能只认 UTF-8。
    public static func readLocal(_ url: URL) -> Result<RawPayload, SubscriptionFetchFailure> {
        guard let data = try? Data(contentsOf: url, options: .mappedIfSafe) else {
            return .failure(.unreadable)
        }
        guard !data.isEmpty else { return .failure(.emptyBody) }
        guard data.count <= maxBytes else { return .failure(.tooLarge(data.count)) }
        guard let decoded = decode(data) else { return .failure(.undecodable) }
        return .success(RawPayload(
            text: decoded.text,
            status: 0,
            byteCount: data.count,
            finalURL: url.absoluteString,
            encoding: decoded.encoding,
            route: .localFile
        ))
    }

    // MARK: - 解码

    public static func decode(_ data: Data) -> (text: String, encoding: String)? {
        guard !data.isEmpty else { return nil }

        let prefix = [UInt8](data.prefix(2))
        if prefix.count == 2 {
            if prefix[0] == 0xFF, prefix[1] == 0xFE,
               let text = String(data: data, encoding: .utf16LittleEndian) {
                return (text, "UTF-16LE")
            }
            if prefix[0] == 0xFE, prefix[1] == 0xFF,
               let text = String(data: data, encoding: .utf16BigEndian) {
                return (text, "UTF-16BE")
            }
        }

        if let text = String(data: data, encoding: .utf8), isPlausibleText(text) {
            return (text, "UTF-8")
        }
        for entry in legacyEncodings {
            if let text = String(data: data, encoding: entry.encoding), isPlausibleText(text) {
                return (text, entry.label)
            }
        }
        return nil
    }

    private static let legacyEncodings: [(encoding: String.Encoding, label: String)] = {
        var list: [(String.Encoding, String)] = []
        for (cfEncoding, label) in [
            (CFStringEncodings.GB_18030_2000, "GB18030"),
            (CFStringEncodings.GBK_95, "GBK"),
        ] {
            let nsEncoding = CFStringConvertEncodingToNSStringEncoding(
                CFStringEncoding(cfEncoding.rawValue)
            )
            list.append((String.Encoding(rawValue: nsEncoding), label))
        }
        return list
    }()

    /// 二进制被当成某种编码「成功」解码时，会产生大量控制字符；用这个闸门挡住。
    static func isPlausibleText(_ text: String) -> Bool {
        guard !text.isEmpty else { return false }
        var controls = 0
        var total = 0
        for scalar in text.unicodeScalars {
            total += 1
            let value = scalar.value
            if value < 9 || (value > 13 && value < 32) { controls += 1 }
        }
        guard total > 0 else { return false }
        return Double(controls) / Double(total) < 0.01
    }

    // MARK: - 内部

    private static func map(_ error: URLError) -> TransportKind {
        switch error.code {
        case .notConnectedToInternet, .networkConnectionLost, .dataNotAllowed,
             .internationalRoamingOff, .callIsActive:
            return .offline
        case .cannotFindHost, .dnsLookupFailed, .cannotConnectToHost:
            return .dns
        case .secureConnectionFailed, .serverCertificateUntrusted,
             .clientCertificateRejected, .clientCertificateRequired:
            return .tls
        case .timedOut:
            return .timeout
        case .resourceUnavailable, .cannotLoadFromNetwork:
            return .refused
        default:
            return .other
        }
    }

    static func transportFailure(_ error: Error) -> SubscriptionFetchFailure {
        if let urlError = error as? URLError { return .transport(map(urlError)) }
        let ns = error as NSError
        if ns.domain == NSURLErrorDomain {
            let code = URLError.Code(rawValue: ns.code)
            return .transport(map(URLError(code)))
        }
        return .transport(.other)
    }

    private typealias TransportKind = SubscriptionFetchFailure.Transport
}
