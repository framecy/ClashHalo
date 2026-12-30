import Foundation

/// 判定用户导入的内容是什么，并给出用户能读懂的理由。纯逻辑，无网络与文件访问。
public enum SubscriptionSniff {

    public enum Kind: String, Equatable {
        case mihomoYAML
        case shareLinks
        case singboxJSON
        case surgeLike
        case htmlPage
        case unknownText
        case empty
    }

    public struct Result: Equatable {
        public var kind: Kind
        public var reason: String
        public var hint: String?
        public var detail: String?
        public var isBase64: Bool

        public init(kind: Kind,
                    reason: String,
                    hint: String? = nil,
                    detail: String? = nil,
                    isBase64: Bool = false) {
            self.kind = kind
            self.reason = reason
            self.hint = hint
            self.detail = detail
            self.isBase64 = isBase64
        }
    }

    /// Clash / mihomo 的顶层键。故意取得宽：只含 `proxy-providers`、`rule-providers`
    /// 或 `dns` / `tun` / `listeners` 的内容也是合法配置，漏掉会让合法订阅被判「更新失败」。
    static let topLevelKeys: Set<String> = [
        "proxies", "proxy-groups", "proxy-providers", "rule-providers", "rules",
        "sub-rules",
        "mixed-port", "port", "http-port", "socks-port", "redir-port", "tproxy-port",
        "ss-config", "vmess-config", "tuic-server", "iptables", "listeners",
        "allow-lan", "bind-address", "ipv6", "authentication", "skip-auth-prefixes",
        "lan-allowed-ips", "lan-disallowed-ips", "inbound-tfo", "inbound-mptcp",
        "mode", "log-level", "keep-alive-interval", "disable-keep-alive", "unified-delay",
        "tcp-concurrent", "find-process-mode", "global-client-fingerprint", "etag-support",
        "external-controller", "external-controller-routing-mark", "external-controller-pipe",
        "external-controller-unix", "external-ui", "external-ui-name", "external-ui-url",
        "external-doh-server", "secret", "interface-name", "routing-mark",
        "dns", "hosts", "tun", "sniffer", "profile", "ntp", "experiment",
        "geodata-mode", "geodata-loader", "geo-auto-update", "geo-update-interval", "geox-url",
    ]

    // MARK: - 归一化

    /// 去掉 BOM、统一换行。内核容忍 BOM，但 App 侧的顶层键扫描不容忍，
    /// 不去掉会把合法配置判成「不是配置」。
    public static func normalize(_ raw: String) -> String {
        // 必须按 unicode scalar 处理：Swift 把 "\r\n" 当成**一个** Character，
        // `contains("\r")` 与 `replacingOccurrences(of: "\r")` 都匹配不到它。
        var scalars = Array(raw.unicodeScalars)
        if scalars.first?.value == 0xFEFF { scalars.removeFirst() }
        var out = String.UnicodeScalarView()
        var index = 0
        while index < scalars.count {
            let scalar = scalars[index]
            if scalar.value == 13 {  // CR
                out.append("\n")
                if index + 1 < scalars.count, scalars[index + 1].value == 10 {  // CRLF
                    index += 2
                } else {
                    index += 1
                }
                continue
            }
            out.append(scalar)
            index += 1
        }
        return String(out)
    }

    // MARK: - 判定

    public static func detect(_ raw: String) -> Result {
        let text = normalize(raw)
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return Result(kind: .empty, reason: "内容为空（0 字节）")
        }

        if trimmed.hasPrefix("<") {
            return Result(
                kind: .htmlPage,
                reason: "返回的是网页（HTML/XML），不是配置",
                hint: "在浏览器打开该链接，确认是否需要登录或 token；机场请复制「Clash 订阅」地址，而不是面板地址",
                detail: previewLines(text)
            )
        }

        if trimmed.hasPrefix("{") || trimmed.hasPrefix("[") {
            if isSingboxJSON(trimmed) {
                return Result(
                    kind: .singboxJSON,
                    reason: "这是 sing-box 配置（JSON），mihomo 不认",
                    hint: "在机场后台把订阅格式切成 Clash / mihomo（Stash 也能直接用）",
                    detail: previewLines(text)
                )
            }
        }

        if isClashConfig(text) {
            return Result(kind: .mihomoYAML, reason: "Clash / mihomo 配置")
        }

        if NodeSubscription.isShareLink(trimmed) || NodeSubscription.containsShareLink(text) {
            return Result(kind: .shareLinks, reason: "节点链接列表")
        }

        // base64 编码的链接列表：可带换行、可缺 padding
        if let decoded = NodeSubscription.decodeBase64(trimmed),
           NodeSubscription.containsShareLink(decoded) {
            return Result(kind: .shareLinks, reason: "Base64 编码的节点链接列表", isBase64: true)
        }

        if looksLikeSurge(text) {
            return Result(
                kind: .surgeLike,
                reason: "这是 Surge / Quantumult X / Loon 格式",
                hint: "在机场后台把订阅格式切成 Clash / mihomo，再复制订阅链接",
                detail: previewLines(text)
            )
        }

        return Result(
            kind: .unknownText,
            reason: "无法识别这份内容（不是 Clash 配置，也不是节点链接列表）",
            hint: "确认链接没有指向登录页或空白页；在机场后台重新复制「Clash 订阅」地址",
            detail: previewLines(text)
        )
    }

    /// 只认 0 缩进的 `key:` 行与流式根对象，缩进里的同名键不参与判定。
    public static func isClashConfig(_ raw: String) -> Bool {
        let text = normalize(raw)
        for line in text.components(separatedBy: "\n") {
            let stripped = line.trimmingCharacters(in: .whitespaces)
            guard !stripped.isEmpty, !stripped.hasPrefix("#") else { continue }

            if stripped.hasPrefix("{") {
                for key in flowRootKeys(stripped) where topLevelKeys.contains(key) { return true }
                continue
            }
            // 缩进行是嵌套键；0 缩进的序列项 `- name:` 也不是顶层键。
            guard !line.hasPrefix(" "), !line.hasPrefix("\t") else { continue }
            guard !stripped.hasPrefix("-"), !stripped.hasPrefix("---") else { continue }
            if let key = mappingKey(in: stripped), topLevelKeys.contains(key) { return true }
        }
        return false
    }

    /// Mapping key of a `key: value` line, without quotes; `key:value` without a space also counts.
    /// nil when the line has no top-level colon.
    static func mappingKey(in line: String) -> String? {
        let s = line.trimmingCharacters(in: .whitespaces)
        if s.hasPrefix("\"") || s.hasPrefix("'") {
            let q = s.first!
            var i = s.index(after: s.startIndex)
            var key = ""
            while i < s.endIndex {
                let ch = s[i]
                if ch == "\\" && q == "\"" {
                    let n = s.index(after: i)
                    guard n < s.endIndex else { return nil }
                    key.append(s[n]); i = s.index(after: n); continue
                }
                if ch == q {
                    if q == "'" {
                        let n = s.index(after: i)
                        if n < s.endIndex && s[n] == "'" {
                            key.append("'"); i = s.index(after: n); continue
                        }
                    }
                    let rest = s[s.index(after: i)...].drop(while: { $0 == " " || $0 == "\t" })
                    guard rest.first == ":" else { return nil }
                    return key
                }
                key.append(ch)
                i = s.index(after: i)
            }
            return nil
        }
        guard let colon = s.firstIndex(of: ":") else { return nil }
        let key = String(s[..<colon]).trimmingCharacters(in: .whitespaces)
        guard !key.isEmpty, !key.contains(" "), !key.contains("#") else { return nil }
        return key
    }

    private static func flowRootKeys(_ s: String) -> [String] {
        var keys: [String] = []
        var current = ""
        var quote: Character?
        var escaped = false
        var expectingKey = true
        for ch in s {
            if let q = quote {
                if escaped { current.append(ch); escaped = false; continue }
                if q == "\"" && ch == "\\" { escaped = true; continue }
                if ch == q { quote = nil; continue }
                current.append(ch)
                continue
            }
            if ch == "\"" || ch == "'" {
                quote = ch
                if expectingKey { current = "" }
                continue
            }
            if expectingKey {
                if ch == "{" { current = ""; continue }
                if ch == ":" {
                    let k = current.trimmingCharacters(in: .whitespaces)
                    if !k.isEmpty { keys.append(k) }
                    current = ""
                    expectingKey = false
                } else {
                    current.append(ch)
                }
            } else {
                if ch == "," || ch == "}" { expectingKey = true; current = "" }
            }
        }
        return keys
    }

    /// 未被识别但仍像 YAML 结构的文本，要交给内置 mihomo `-t` 裁决，不由行扫描一票否决。
    public static func looksLikeStructuredYAML(_ raw: String) -> Bool {
        let text = normalize(raw).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !text.hasPrefix("<") else { return false }
        if text.hasPrefix("{") || text.hasPrefix("[") { return true }
        var kvLines = 0
        var hasIndentedChild = false
        for line in text.components(separatedBy: "\n").prefix(80) {
            let t = line.trimmingCharacters(in: .whitespaces)
            if t.isEmpty || t.hasPrefix("#") { continue }
            if line.hasPrefix(" ") || line.hasPrefix("\t") { hasIndentedChild = true }
            if mappingKey(in: line) != nil { kvLines += 1 }
        }
        return kvLines >= 2 || (kvLines >= 1 && hasIndentedChild)
    }

    /// 等价于 `NodeSubscription.detect == .shareLinks`。
    public static func hasShareLinks(_ raw: String) -> Bool {
        let text = normalize(raw)
        if NodeSubscription.containsShareLink(text) { return true }
        return NodeSubscription.decodeBase64(text.trimmingCharacters(in: .whitespacesAndNewlines))
            .map(NodeSubscription.containsShareLink) ?? false
    }

    // MARK: - 内部判定

    private static func isSingboxJSON(_ trimmed: String) -> Bool {
        guard let data = trimmed.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return false
        }
        if object["outbounds"] != nil || object["inbounds"] != nil { return true }
        if object["log"] != nil, object["dns"] != nil,
           object["route"] != nil || object["experimental"] != nil {
            return true
        }
        return false
    }

    private static func looksLikeSurge(_ text: String) -> Bool {
        let section = #"(?m)^\s*\[(General|Proxy|Proxy Group|Rule|MITM|Host|Server)\]"#
        if text.range(of: section, options: .regularExpression) != nil { return true }
        // Surge / Loon 的一行一节点：`HK 01 = ss, host, 443, ...`
        let inline = #"(?m)^\s*[^\s#\[][^=\n]*=\s*(ss|ssr|vmess|trojan|vless|hysteria2?|tuic|shadowsocks)\s*,"#
        return text.range(of: inline, options: .regularExpression, range: nil) != nil
    }

    static func previewLines(_ text: String, limit: Int = 3) -> String? {
        let lines = text.components(separatedBy: "\n")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
            .prefix(limit)
            .map { String(SecretMask.apply($0).prefix(80)) }
        return lines.isEmpty ? nil : lines.joined(separator: "\n")
    }
}

/// 对展示在界面上的内容摘录脱敏。不参与判定，所以宁可多遮。
public enum SecretMask {
    public static func apply(_ text: String) -> String {
        var masked = text
        masked = masked.replacingOccurrences(
            of: #"(?im)^(\s*(?:ss|ssr|vmess|vless|trojan|hysteria2?|hy2|tuic)://)\S+"#,
            with: "$1***",
            options: .regularExpression
        )
        masked = masked.replacingOccurrences(
            of: #"(?i)([?&](?:token|key|secret|password|passwd|uuid|auth|code)=)[^&\s"]+"#,
            with: "$1***",
            options: .regularExpression
        )
        masked = masked.replacingOccurrences(
            of: #"(?im)^(\s*(?:password|passwd|secret|token|uuid|auth|psk)\s*:\s*).+$"#,
            with: "$1***",
            options: .regularExpression
        )
        // 超长 base64 串：正常配置里不会有 60 字符不间断的 base64。
        masked = masked.replacingOccurrences(
            of: #"[A-Za-z0-9+/_\-]{60,}={0,2}"#,
            with: "***",
            options: .regularExpression
        )
        return masked
    }
}
