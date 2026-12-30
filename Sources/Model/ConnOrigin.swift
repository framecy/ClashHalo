import Foundation

// MARK: - 连接「来源」判定
// 不能只看 `sourceIP`：TUN 模式下 mihomo 对本机进程上报的 `sourceIP` 是 fake-ip 网关地址
// `198.18.0.0`，要结合入站名 `inboundName` 判断：
//   - TUN：`DEFAULT-TUN` + `198.18.0.0`（本机进程）或局域网设备真实地址（跨三层时可能拿不到）
//   - 混合/HTTP/SOCKS 端口：`DEFAULT-MIXED` 等 + `127.0.0.1`（本机）或局域网地址
//   - listener 端口转发：`inboundName` 即 listener 的 `name`
//   - 内核内部连接：两者都是空串。判不出就说「未知来源」，不猜。

enum ConnOriginKind: String, Equatable {
    case local
    case lan
    /// 本机之外的公网对端（对外开放监听端口时才会出现）。
    case external
    /// 内核没给够证据（老连接 / 内部连接）。
    case unknown
}

/// `inbound` 与 `peer` 分开保存，让 UI 能分两行展示，测试能分别断言。
struct ConnOrigin: Equatable {
    let kind: ConnOriginKind
    /// 对端标识：局域网/外部为 IP，本机为空串（本机用进程名标识）。
    let peer: String
    /// 归一化后的入站名，可能带端口；空串表示内核未提供。
    let inbound: String

    func title(process: String) -> String {
        switch kind {
        case .local:
            let p = process.trimmingCharacters(in: .whitespaces)
            let name = (p.isEmpty || p == "—") ? "未知进程" : p
            return "本机 · \(name)"
        case .lan:
            return "局域网 · \(peer)"
        case .external:
            return "外部 · \(peer)"
        case .unknown:
            return "未知来源"
        }
    }

    /// 连接表「来源」列用的短标签。本机不带进程名，进程有自己的列。
    var shortLabel: String {
        switch kind {
        case .local:    return "本机"
        case .lan:      return "局域网 · \(peer)"
        case .external: return "外部 · \(peer)"
        case .unknown:  return "未知"
        }
    }

    /// 第二行：入站证据；未知来源且有源地址时补上源地址，那是它唯一的证据。
    func subtitle(sourceIP: String) -> String {
        let src = sourceIP.trimmingCharacters(in: .whitespaces)
        if inbound.isEmpty {
            if kind == .unknown, !src.isEmpty, !ConnOriginClassifier.isFakeIP(src) {
                return "源 \(src)"
            }
            return "内核未提供入站信息"
        }
        if kind == .unknown, !src.isEmpty, !ConnOriginClassifier.isFakeIP(src) {
            return "\(inbound) · 源 \(src)"
        }
        return inbound
    }
}

enum ConnOriginClassifier {

    /// 自定义 listener 名原样保留，那是用户自己起的名字。
    ///
    /// `portIsListen` 决定要不要拼上 `inboundPort`：TUN 的 `inboundPort` 是每条连接在隧道里的
    /// 源端口，不是监听端口；只有端口型入站的才是真正的监听端口。
    private static let knownInbounds: [String: (label: String, portIsListen: Bool)] = [
        "DEFAULT-TUN": ("TUN 入站", false),
        "DEFAULT-MIXED": ("混合端口", true),
        "DEFAULT-SOCKS": ("SOCKS 端口", true),
        "DEFAULT-HTTP": ("HTTP 端口", true),
        "DEFAULT-TPROXY": ("透明代理入站", true),
        "DEFAULT-REDIR": ("重定向入站", true),
    ]

    /// `localIPs` 是本机所有网卡地址（不含环回），由调用方传入以保持本函数纯净。
    static func classify(inboundName: String?,
                         inboundPort: String?,
                         sourceIP: String?,
                         localIPs: Set<String>) -> ConnOrigin {
        let inbound = normalizeInbound(inboundName, port: inboundPort)
        let src = (sourceIP ?? "").trimmingCharacters(in: .whitespaces)

        // 没有源地址：内核只给了入站（或什么都没给）——归属判不出，但入站证据保留。
        // `0.0.0.0` / `::` 是「任意地址」占位，不是某台设备的地址，同样落到未知。
        guard !src.isEmpty, src != "0.0.0.0", src != "::" else {
            return ConnOrigin(kind: .unknown, peer: "", inbound: inbound)
        }
        // 环回、fake-ip、本机网卡地址 → 本机进程。fake-ip 必须先于「私有地址」判断，
        // 否则 198.18.0.0 会被当成局域网设备。
        if isLoopback(src) || isFakeIP(src) || localIPs.contains(src) {
            return ConnOrigin(kind: .local, peer: "", inbound: inbound)
        }
        if isPrivate(src) {
            return ConnOrigin(kind: .lan, peer: src, inbound: inbound)
        }
        return ConnOrigin(kind: .external, peer: src, inbound: inbound)
    }

    // MARK: - 归一化

    static func normalizeInbound(_ name: String?, port: String?) -> String {
        let raw = (name ?? "").trimmingCharacters(in: .whitespaces)
        guard !raw.isEmpty else { return "" }
        guard let known = knownInbounds[raw.uppercased()] else { return raw }
        // 端口 0 是内核「没有端口」的占位，不是真实监听端口。
        let p = (port ?? "").trimmingCharacters(in: .whitespaces)
        if known.portIsListen, !p.isEmpty, p != "0" {
            return "\(known.label) \(p)"
        }
        return known.label
    }

    // MARK: - 地址分类

    /// mihomo 默认 fake-ip 段 `198.18.0.0/15`（v4）与 `fdfe:dcba:9876::1/126`（v6）。
    ///
    /// `fake-ip-range6` 可被配置改掉，这里读不到配置，只认内核默认值；改过的用户会看到
    /// v6 fake 地址显示为「局域网」。
    static func isFakeIP(_ ip: String) -> Bool {
        if ip.contains(":") {
            return ip.lowercased().hasPrefix("fdfe:dcba:9876:")
        }
        let parts = ip.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4, let a = Int(parts[0]), let b = Int(parts[1]) else { return false }
        return a == 198 && (b == 18 || b == 19)
    }

    static func isLoopback(_ ip: String) -> Bool {
        ip == "::1" || ip.hasPrefix("127.")
    }

    /// 私有/链路本地：10/8、172.16/12、192.168/16、169.254/16、IPv6 fe80::/10 与 fc00::/7。
    static func isPrivate(_ ip: String) -> Bool {
        if ip.contains(":") {
            let lower = ip.lowercased()
            return lower.hasPrefix("fe8") || lower.hasPrefix("fe9")
                || lower.hasPrefix("fea") || lower.hasPrefix("feb")
                || lower.hasPrefix("fc") || lower.hasPrefix("fd")
        }
        let parts = ip.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4,
              let a = Int(parts[0]), let b = Int(parts[1]) else { return false }
        if a == 10 { return true }
        if a == 172, (16...31).contains(b) { return true }
        if a == 192, b == 168 { return true }
        if a == 169, b == 254 { return true }
        return false
    }
}
