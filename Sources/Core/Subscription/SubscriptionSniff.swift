import Foundation

/// 判定「用户导入的这份东西到底是什么」，并且给出**人能读懂的理由**。
///
/// 为什么需要它：旧实现只有 `contains(":")`（配置页预览闸门）与
/// `looksLikeMihomoConfig`（`ConfigStore.updateRemote` 的 6 个顶层键）两道粗糙判据。
/// 订阅源返回登录页、sing-box JSON、Surge 配置时一律落到「不是 YAML / 更新失败」，
/// 用户不知道该改什么 —— 这正是首次使用被阻断的地方。
///
/// 纯逻辑：无网络、无文件、无 MainActor。回归 `Tests/SubscriptionSniff`。
public enum SubscriptionSniff {

    public enum Kind: String, Equatable {
        /// mihomo / Clash 配置（YAML）。
        case mihomoYAML
        /// 节点链接列表（`ss://` / `vmess://` …），可能整段 base64。
        case shareLinks
        /// sing-box 配置（JSON）。
        case singboxJSON
        /// Surge / Quantumult X / Loon 这类订阅格式。
        case surgeLike
        /// 服务器返回的网页（登录页、错误页、CDN 拦截页）。
        case htmlPage
        /// 文本但不是上面任何一种。
        case unknownText
        /// 0 字节。
        case empty
    }

    public struct Result: Equatable {
        public var kind: Kind
        /// 一句话说清这是什么（可直接给用户看）。
        public var reason: String
        /// 下一步该做什么（可空）。
        public var hint: String?
        /// 内容开头几行（已脱敏、截断），用于诊断弹窗。
        public var detail: String?
        /// 是否经过 base64 解码才认出来。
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

    /// Clash / mihomo 的顶层键。
    ///
    /// 故意比旧口径（`proxies` / `proxy-groups` / `rules` / `mixed-port` / `port` /
    /// `socks-port`）宽：只有 `proxy-providers` 的订阅、只有 `rule-providers` 的
    /// 规则订阅、纯 `dns` / `tun` / `listeners` 配置都是合法配置，旧口径会把它们
    /// 判成「不是配置」，于是合法订阅被判「更新失败」。
    static let topLevelKeys: Set<String> = [
        // 代理与规则结构
        "proxies", "proxy-groups", "proxy-providers", "rule-providers", "rules",
        "sub-rules",
        // 入站端口（包含 http-port 等此前漏掉导致最小配置被判死的键）
        "mixed-port", "port", "http-port", "socks-port", "redir-port", "tproxy-port",
        "ss-config", "vmess-config", "tuic-server", "iptables", "listeners",
        // 入站与访问控制
        "allow-lan", "bind-address", "ipv6", "authentication", "skip-auth-prefixes",
        "lan-allowed-ips", "lan-disallowed-ips", "inbound-tfo", "inbound-mptcp",
        // 运行模式与行为
        "mode", "log-level", "keep-alive-interval", "disable-keep-alive", "unified-delay",
        "tcp-concurrent", "find-process-mode", "global-client-fingerprint", "etag-support",
        // 控制面与外部资源
        "external-controller", "external-controller-routing-mark", "external-controller-pipe",
        "external-controller-unix", "external-ui", "external-ui-name", "external-ui-url",
        "external-doh-server", "secret", "interface-name", "routing-mark",
        // 子系统配置块
        "dns", "hosts", "tun", "sniffer", "profile", "ntp", "experiment",
        // Geo 数据
        "geodata-mode", "geodata-loader", "geo-auto-update", "geo-update-interval", "geox-url",
    ]

    // MARK: - 归一化

    /// 去掉 BOM、统一换行。
    ///
    /// 内核自己容忍 BOM（实测 1.19.34 `-t` 通过），但 App 侧的顶层键扫描不容忍：
    /// 带 BOM 的合法配置会在 `looksLikeMihomoConfig` 那里被判「不是配置」，
    /// 表现为「更新失败」而内容完全正常。
    public static func normalize(_ raw: String) -> String {
        // 必须按 unicode scalar 处理，不能用 `contains("\r")`：
        // Swift 的 String 把 "\r\n" 当成**一个** Character（grapheme cluster），
        // 于是 `"a\r\n".contains("\r")` 是 false，`replacingOccurrences(of: "\r")`
        // 也一个都替换不掉——第一版实现就是这么静默失效的（回归当场抓住）。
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

    /// 顶层键扫描。与 `ConfigStore.looksLikeMihomoConfig` 同源（它现在委托到这里）。
    ///
    /// 只认**0 缩进**的 `key:` 行与流式根对象；缩进里的同名键（`proxy-providers`
    /// 的 `type:`、规则的 `name:`）不参与判定。
    public static func isClashConfig(_ raw: String) -> Bool {
        let text = normalize(raw)
        for line in text.components(separatedBy: "\n") {
            let stripped = line.trimmingCharacters(in: .whitespaces)
            guard !stripped.isEmpty, !stripped.hasPrefix("#") else { continue }

            if stripped.hasPrefix("{") {
                // 流式根对象 `{proxies: [...]}` 或 `{"proxies": [...]}` 也是合法 Clash YAML。
                for key in flowRootKeys(stripped) where topLevelKeys.contains(key) { return true }
                continue
            }
            // 缩进行是嵌套键，不是顶层键（0 缩进序列项 `- name:` 也不是顶层键）。
            guard !line.hasPrefix(" "), !line.hasPrefix("\t") else { continue }
            guard !stripped.hasPrefix("-"), !stripped.hasPrefix("---") else { continue }
            if let key = mappingKey(in: stripped), topLevelKeys.contains(key) { return true }
        }
        return false
    }

    /// Extract an unquoted mapping key from a `key: value` line (supports quoted keys
    /// like `"proxies":` / `'proxies':` and `key:value` without space — YAML flow-less
    /// JSON-style block mappings). nil when the line has no top-level colon delimiter.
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

    /// 判断一段「未被规则识别」的文本是否仍像 YAML 结构（而非纯散文或乱码）：
    /// 若像，则交给内置 mihomo `-t` 做权威裁决，不再由行扫描一票否决。
    public static func looksLikeStructuredYAML(_ raw: String) -> Bool {
        let text = normalize(raw).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !text.hasPrefix("<") else { return false }
        if text.hasPrefix("{") || text.hasPrefix("[") { return true }
        // 至少两行形如 `某键: 值` 或包含顶层块头 + 缩进行。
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

    /// 内容里是否含节点链接（等价于 `NodeSubscription.detect == .shareLinks`，但不抛）。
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

    /// 内容开头几行：脱敏 + 截断，用于诊断弹窗（避免把节点密码打到界面上）。
    static func previewLines(_ text: String, limit: Int = 3) -> String? {
        let lines = text.components(separatedBy: "\n")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
            .prefix(limit)
            .map { String(SecretMask.apply($0).prefix(80)) }
        return lines.isEmpty ? nil : lines.joined(separator: "\n")
    }
}

/// 把可能含凭据的文本打码，用于把**内容摘录**展示在界面上。
///
/// 只做展示脱敏，不参与判定；因此宁可多打一点：节点链接整段、查询串里的
/// token、YAML 里的 password/secret 行、超长 base64 串都遮掉。
public enum SecretMask {
    public static func apply(_ text: String) -> String {
        var masked = text
        // 节点链接：保留协议名，抹掉 UUID/密码/参数
        masked = masked.replacingOccurrences(
            of: #"(?im)^(\s*(?:ss|ssr|vmess|vless|trojan|hysteria2?|hy2|tuic)://)\S+"#,
            with: "$1***",
            options: .regularExpression
        )
        // 查询串里的凭据
        masked = masked.replacingOccurrences(
            of: #"(?i)([?&](?:token|key|secret|password|passwd|uuid|auth|code)=)[^&\s"]+"#,
            with: "$1***",
            options: .regularExpression
        )
        // YAML 里的凭据行
        masked = masked.replacingOccurrences(
            of: #"(?im)^(\s*(?:password|passwd|secret|token|uuid|auth|psk)\s*:\s*).+$"#,
            with: "$1***",
            options: .regularExpression
        )
        // 超长 base64 串（胜在保守：正常配置里不会有 60 字符不间断的 base64）
        masked = masked.replacingOccurrences(
            of: #"[A-Za-z0-9+/_\-]{60,}={0,2}"#,
            with: "***",
            options: .regularExpression
        )
        return masked
    }
}
