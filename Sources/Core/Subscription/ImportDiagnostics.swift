import Foundation

/// 把「内核的英文报错 / 抓取失败 / 格式识别结果」翻译成中文诊断。
///
/// 旧实现的现状：内核明明返回了精确到行号的错误
/// （`yaml: line 2: did not find expected '-' indicator`），`setConfig` 把它
/// 塞进 toast，界面 `lineLimit(2)` 一截，用户只看到半句英文就拿到「已回滚」。
/// 这里做三件事：拆出**行号**、给出**人能懂的病因**、给出**下一步动作**。
///
/// 纯逻辑：无 UI、无进程、无网络。回归 `Tests/ImportDiagnostics`。
public enum ImportDiagnostics {

    public struct Diagnosis: Equatable {
        public var title: String
        /// 一句话结论（列表/提示条里显示这一句）。
        public var summary: String
        /// 内核报错里的行号（1-based，可空）。
        public var lineNumber: Int?
        /// 出错那一行的内容（已脱敏 + 截断）。
        public var lineExcerpt: String?
        /// 内容开头几行（识别失败时用来说明「你拿到的是什么」）。
        public var detail: String?
        /// 内核原文（诊断弹窗里原样展示，便于搜索/反馈）。
        public var rawMessage: String?
        /// 下一步该做什么。
        public var suggestion: String

        public init(title: String,
                    summary: String,
                    lineNumber: Int? = nil,
                    lineExcerpt: String? = nil,
                    detail: String? = nil,
                    rawMessage: String? = nil,
                    suggestion: String) {
            self.title = title
            self.summary = summary
            self.lineNumber = lineNumber
            self.lineExcerpt = lineExcerpt
            self.detail = detail
            self.rawMessage = rawMessage
            self.suggestion = suggestion
        }

        /// 提示条用的单行文本（标题 + 结论，不再重复原文）。
        public var headline: String {
            summary.isEmpty ? title : "\(title)：\(summary)"
        }
    }

    // MARK: - 内核报错 → 中文诊断

    /**
     翻译 `mihomo -t` / `PUT /configs` / `PUT /providers/proxies/<name>` 的错误文本。

     - Parameters:
       - message: 内核返回的原始错误（logfmt、YAML 报错或 provider 报错均可）。
       - lineText: 可选。给出行号时回取该行原文，用于在弹窗里高亮。
     */
    public static func translateKernel(_ message: String,
                                       lineText: ((Int) -> String?)? = nil) -> Diagnosis {
        let raw = message.trimmingCharacters(in: .whitespacesAndNewlines)
        let firstLine = raw.components(separatedBy: "\n").first ?? raw
        let lower = raw.lowercased()
        let line = lineNumber(in: raw)
        let excerpt = line.flatMap { lineText?($0) }
            .map { String(SecretMask.apply($0).prefix(160)) }

        func make(_ title: String, _ summary: String, _ suggestion: String) -> Diagnosis {
            Diagnosis(
                title: title,
                summary: summary,
                lineNumber: line,
                lineExcerpt: excerpt,
                rawMessage: raw,
                suggestion: suggestion
            )
        }

        let lineLabel = line.map { "第 \($0) 行" } ?? ""

        // YAML 语法类（占实际故障的绝大多数）
        if lower.contains("did not find expected '-' indicator") {
            return make(
                "\(lineLabel.isEmpty ? "YAML 列表写法不合法" : lineLabel + "的列表写法不合法")",
                "这一行的 `-`（列表项）缩进没和同级其它项对齐，导致整份文件解析失败。",
                "打开「编辑 YAML」把第 \(line ?? 0) 行开头的 `-` 与同级项对齐；YAML 只能用空格，不能用 Tab。"
            )
        }
        if lower.contains("mapping values are not allowed in this context") {
            return make(
                "\(lineLabel.isEmpty ? "值里有未加引号的冒号" : lineLabel + "有未加引号的冒号")",
                "YAML 把值里的 `: ` 当成了新键的开始；节点名/规则名里带冒号必须整体加引号。",
                "把第 \(line ?? 0) 行冒号后的整个值用双引号包起来，例如 `name: \"HK 01: 倍率 0.5\"`。"
            )
        }
        if lower.contains("found a tab character") || lower.contains("cannot start any token") {
            return make(
                "\(lineLabel.isEmpty ? "缩进里混进了 Tab" : lineLabel + "用了 Tab 缩进")",
                "YAML 不允许用 Tab 做缩进，一个 Tab 就会让整个文件解析失败。",
                "把第 \(line ?? 0) 行的 Tab 全部换成空格（通常 2 个空格一级）。"
            )
        }
        if lower.contains("did not find expected key") || lower.contains("could not find expected ':'") {
            return make(
                "\(lineLabel.isEmpty ? "这一行缺少键名或冒号" : lineLabel + "缺少键名或冒号")",
                "内核在这一行期待「键: 值」，但拿到的是别的东西（常见于粘贴时少了换行或冒号）。",
                "对照第 \(line ?? 0) 行补上 `键:`；不确定时点「编辑 YAML」查看上下文。"
            )
        }
        if lower.contains("cannot unmarshal !!str") {
            return make(
                "内容不是 YAML（更像网页或纯文本）",
                "内核把整段内容当成一个字符串，说明订阅地址返回的不是配置文件。",
                "确认链接指向订阅而不是网站首页；机场请复制「Clash 订阅」地址，必要时带 token。"
            )
        }
        if lower.contains("must have a `proxies` field") || lower.contains("must have a 'proxies' field") {
            return make(
                "这不是 mihomo 配置（缺少 proxies 字段）",
                "返回值像是 sing-box / v2ray 的原始 JSON，mihomo 无法当成节点列表使用。",
                "在订阅源里把格式切成 Clash / mihomo；或在本应用里用「订阅」入口添加，由我们转换。"
            )
        }
        if lower.contains("unsupported proxy type") || lower.contains("unsupported rule type")
            || (lower.contains("proxy type") && lower.contains("not found")) {
            return make(
                "订阅里有本内核不支持的协议或规则",
                "配置里出现了当前内核版本不认识的类型，整份配置会被拒绝。",
                "升级内核后再试；若仍失败，换一个提供兼容协议的订阅源。"
            )
        }
        // 网络 / GeoIP / 规则集下载失败：这类错误常被内核挂在某条规则后（如 rules[99] [GEOIP,...]），
        // 用户会被「行号 + rules[...]」误导去改规则语法。只要报文中出现明确的下载/DNS/出网失败词，
        // 一律归为「网络或出网口问题」，绝不是 YAML 规则写法错误。
        let isMmdbFailure = lower.contains("can't download mmdb")
            || lower.contains("cannot download mmdb")
            || lower.contains("mmdb invalid")
            || lower.contains("can't initial geoip")
        let isTransportFailure = lower.contains("no such host")
            || lower.contains("i/o timeout")
            || lower.contains("connection refused")
            || lower.contains("dial tcp")
            || lower.contains("dial udp")
            || lower.contains("dns resolve failed")
            || lower.contains("network is unreachable")
            || lower.contains("all dns requests failed")
            || lower.contains("tls handshake")
            || (lower.contains("eof") && (lower.contains("download") || lower.contains("http") || lower.contains("get \"")))
        if isMmdbFailure || isTransportFailure {
            if isMmdbFailure {
                return make(
                    "GeoIP 数据库下载失败（网络 / 出网口问题）",
                    "内核需要下载 MMDB 格式的 GeoIP 库才能启用 GEOIP 规则，但当前无法联网下载（如 dns resolve failed / EOF）。这不是规则写法错误。",
                    "1) 检查本机网络连接；2) 若这份配置是从其他电脑导出的，检查首部的 `interface-name` 是否写死了原电脑的网卡名（如 en1）而本机默认网卡是别的（如 en0）——删除该行 interface-name 让内核自动选网卡后重试。"
                )
            }
            return make(
                "下载节点或规则数据失败（网络问题）",
                "内核在联网拉取订阅、规则集或 geo 数据时连不上服务器（DNS 解析失败 / 连接超时 / 出网被拒），这不是配置写法错误。",
                "1) 确认本机网络与 DNS 可用；2) 若配置写有 `interface-name: xxx`（常见于从其他电脑导出的配置），确认该网卡在每台目标机器上都真实有网，或删除该行让内核自动探测出网口。"
            )
        }
        if lower.contains("unauthorized") || lower.contains("authentication")
            || lower.contains("secret") && lower.contains("not match") {
            return make(
                "内核接口鉴权失败",
                "控制端口拒绝了这次请求，通常是 secret 不一致。",
                "重开应用让内核重启一次；仍失败请在设置页检查控制器配置。"
            )
        }
        if lower.contains("initial proxy provider") || lower.contains("proxy provider") {
            return make(
                "订阅内容无法被内核解析",
                firstLine.count > 160 ? String(firstLine.prefix(160)) + "…" : firstLine,
                "该订阅返回的内容不是内核认识的格式；改用「订阅」入口添加，让应用先识别再写入。"
            )
        }

        // 兜底：原文照给，别假装知道病因。
        return make(
            "配置无法被内核接受",
            firstLine.count > 160 ? String(firstLine.prefix(160)) + "…" : firstLine,
            "打开「编辑 YAML」按提示检查；也可以把这段原文反馈给开发者。"
        )
    }

    // MARK: - 工具

    /// 检查 `interface-name` 是否绑定了与当前默认出网口不同（或不存在）的网卡（跨机器导入常见陷阱）。
    /// 入参传解析出的 `interface-name` 值；nil / 空 / 与默认出网口一致返回 nil。
    public static func interfaceNameMismatchWarning(
        interfaceName raw: String?,
        defaultInterface: String?,
        activeUpInterfaces: Set<String>
    ) -> String? {
        guard let value = raw?.trimmingCharacters(in: .whitespaces), !value.isEmpty else { return nil }
        if value == defaultInterface { return nil }
        if !activeUpInterfaces.contains(value) {
            return "配置写死了出网网卡 `interface-name: \(value)`，但当前电脑没有这张可用的活跃网卡（本机默认出网是 \(defaultInterface ?? "自动探测")）。这会让内核无法出网并导致 GeoIP/订阅下载失败，建议在编辑器里删除该行 `interface-name` 后重新校验。"
        }
        return "配置指定了出网网卡 `interface-name: \(value)`，而当前电脑默认出网网卡是 \(defaultInterface ?? "自动探测")。若 \(value) 不是你本机正在上网的网卡，建议在编辑器里删除该行让内核自动选网卡。"
    }

    // MARK: - 识别结果 → 中文诊断

    public static func message(for sniff: SubscriptionSniff.Result,
                               asProfile: Bool = true) -> Diagnosis {
        switch sniff.kind {
        case .empty:
            return Diagnosis(
                title: "订阅返回了空内容",
                summary: "服务器返回 0 字节，常见于限流、链接失效或需要 token。",
                suggestion: "稍后重试；或到机场后台重新复制订阅地址。"
            )
        case .htmlPage:
            return Diagnosis(
                title: "链接返回的是网页，不是配置",
                summary: "订阅地址返回了 HTML 页面，通常是登录页、错误页或防盗链拦截。",
                detail: sniff.detail,
                suggestion: sniff.hint ?? "在浏览器打开该链接确认；机场请复制「Clash 订阅」地址。"
            )
        case .singboxJSON:
            return Diagnosis(
                title: "这是 sing-box 配置，mihomo 不认",
                summary: "JSON 里是 sing-box 的 outbounds/inbounds，不是 Clash 的 proxies。",
                detail: sniff.detail,
                suggestion: sniff.hint ?? "在机场后台把订阅格式切成 Clash / mihomo。"
            )
        case .surgeLike:
            return Diagnosis(
                title: "这是 Surge / Quantumult X 格式",
                summary: "这类格式（`[Proxy]` 段、`名称 = ss, ...`）mihomo 不能直接读。",
                detail: sniff.detail,
                suggestion: sniff.hint ?? "在机场后台切换为 Clash / mihomo 订阅。"
            )
        case .shareLinks:
            if asProfile {
                return Diagnosis(
                    title: "这是节点链接列表，不是完整配置",
                    summary: "里面有节点（\(sniff.isBase64 ? "base64 编码的" : "")链接），但没有 Clash 的配置骨架。",
                    suggestion: "改用「订阅」入口添加（可自动更新）；或在这里转换成本地配置导入。"
                )
            }
            return Diagnosis(
                title: "已识别为节点链接列表",
                summary: "内容是可转换的节点链接列表\(sniff.isBase64 ? "（base64 编码）" : "")。",
                suggestion: "下一步会把链接转换成 Clash 配置。"
            )
        case .mihomoYAML:
            return Diagnosis(
                title: "这是 Clash 配置",
                summary: "顶层键齐全，可以导入。",
                suggestion: ""
            )
        case .unknownText:
            return Diagnosis(
                title: "无法识别这份内容",
                summary: sniff.reason,
                detail: sniff.detail,
                suggestion: sniff.hint ?? "确认链接没有指向登录页；在机场后台重新复制订阅地址。"
            )
        }
    }

    // MARK: - 抓取失败 → 中文诊断

    public static func fetchFailure(_ failure: SubscriptionFetchFailure) -> Diagnosis {
        switch failure {
        case .badURL:
            return Diagnosis(title: "订阅链接无效",
                             summary: failure.message,
                             suggestion: "链接需要以 http:// 或 https:// 开头，直接粘贴机场给的完整地址。")
        case .transport(let kind):
            let suggestion: String
            switch kind {
            case .offline: suggestion = "连接网络后重试。"
            case .dns: suggestion = "检查域名是否写错；该域名可能只在开启代理后可访问。"
            case .tls: suggestion = "服务器证书异常；若使用自建面板，检查 HTTPS 配置。"
            case .timeout: suggestion = "服务器响应慢或被墙；稍后重试或换线路。"
            case .refused: suggestion = "服务器拒绝连接；确认地址端口与协议（http/https）一致。"
            case .other: suggestion = "稍后重试；若持续失败请在浏览器打开该链接确认。"
            }
            return Diagnosis(title: "下载订阅失败", summary: failure.message, suggestion: suggestion)
        case .http(let code):
            let suggestion: String
            switch code {
            case 401, 403: suggestion = "链接可能需要 token 或已过期；回机场后台重新复制订阅地址。"
            case 404: suggestion = "链接不存在；确认没有手工改动路径。"
            case 429: suggestion = "请求过于频繁，等几分钟再试。"
            case 500...599: suggestion = "服务器端出错，与本地配置无关；稍后重试。"
            default: suggestion = "确认链接可用；必要时在浏览器打开验证。"
            }
            return Diagnosis(title: "下载订阅失败", summary: failure.message, suggestion: suggestion)
        case .emptyBody:
            return Diagnosis(title: "订阅返回空内容",
                             summary: failure.message,
                             suggestion: "稍后重试；或到机场后台重新复制订阅地址。")
        case .tooLarge(let bytes):
            return Diagnosis(title: "订阅体积异常",
                             summary: failure.message,
                             suggestion: "订阅通常小于 1 MB（本次 \(bytes / 1024) KB）；该链接可能返回了压缩包或页面。")
        case .undecodable:
            return Diagnosis(title: "内容不是文本",
                             summary: failure.message,
                             suggestion: "确认链接指向订阅而不是压缩包/图片；尝试在浏览器打开。")
        case .unreadable:
            return Diagnosis(title: "读取文件失败",
                             summary: failure.message,
                             suggestion: "确认文件仍在原位置、有读取权限，编码为 UTF-8 / GBK。")
        }
    }

    // MARK: - 工具

    /// 从内核报错里取第一个 `line N` 的行号（1-based）。
    public static func lineNumber(in message: String) -> Int? {
        guard let regex = try? NSRegularExpression(pattern: #"line (\d+)"#) else { return nil }
        let range = NSRange(message.startIndex..., in: message)
        guard let match = regex.firstMatch(in: message, range: range),
              match.numberOfRanges > 1,
              let valueRange = Range(match.range(at: 1), in: message),
              let value = Int(message[valueRange]) else { return nil }
        return value
    }

    /// 取第 `line` 行（1-based）的内容，脱敏 + 截断。
    public static func excerpt(line: Int, in text: String, maxLength: Int = 160) -> String? {
        guard line > 0 else { return nil }
        let lines = SubscriptionSniff.normalize(text).components(separatedBy: "\n")
        guard line <= lines.count else { return nil }
        let stripped = lines[line - 1].trimmingCharacters(in: .whitespaces)
        guard !stripped.isEmpty else { return nil }
        return String(SecretMask.apply(stripped).prefix(maxLength))
    }
}
