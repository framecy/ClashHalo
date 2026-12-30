import Foundation

/// TUN 系统 DNS 重定向的地址换算。
///
/// 配置里的 `tun.inet4-address` 是前缀（mihomo 默认 `198.18.0.0/30`），
/// 不能切掉 `/30` 就当网关写进系统 DNS。
enum TUNDNSAddress {

    /// 配置里没有可用前缀时的兜底网关。
    static let defaultFakeIPGateway = "198.18.0.1"

    /// 取 IPv4 前缀的第一个主机地址：`198.18.0.0/30` → `198.18.0.1`。
    ///
    /// 无前缀的裸地址是用户指定的具体地址，`/31` 与 `/32` 的每个地址都是主机
    /// （RFC 3021），这两种都原样返回。不是合法 IPv4 前缀时返回 nil，由调用方兜底。
    static func firstHostAddress(inPrefix raw: String) -> String? {
        let parts = raw.split(separator: "/", maxSplits: 1).map(String.init)
        // "" and "/30" can split to no components, so indexing parts[0] would trap,
        // and a config value is user-editable text.
        guard let address = parts.first, !address.isEmpty else { return nil }
        let octets = address.split(separator: ".").compactMap { UInt32($0) }
        guard octets.count == 4, octets.allSatisfy({ $0 <= 255 }) else { return nil }

        // Check the separator, not the split result: `split` drops empty subsequences,
        // so "198.18.0.0/" would otherwise pass as a bare address.
        guard raw.contains("/") else { return address }

        // A malformed or out-of-range prefix returns nil rather than the raw address.
        guard parts.count == 2, let prefix = Int(parts[1]), (0...32).contains(prefix) else {
            return nil
        }

        // Advancing inside a /31 or /32 would step outside the prefix.
        guard prefix <= 30 else { return address }

        // `~UInt32(0) << 32` is undefined; /0 needs its mask stated literally.
        let mask: UInt32 = prefix == 0 ? 0 : ~UInt32(0) << (32 - prefix)
        let network = octets.reduce(UInt32(0)) { ($0 << 8) | $1 } & mask
        let host = network &+ 1
        return "\((host >> 24) & 0xFF).\((host >> 16) & 0xFF).\((host >> 8) & 0xFF).\(host & 0xFF)"
    }

    /// 列表为空或不可解析时返回兜底网关。返回值会直接落到
    /// `networksetup -setdnsservers`，写错就是全网解析黑洞。
    static func gateway(fromInet4Addresses addrs: [String]) -> String {
        guard let first = addrs.first, let gateway = firstHostAddress(inPrefix: first) else {
            return defaultFakeIPGateway
        }
        return gateway
    }

    /// 首选路径：以内核真正绑在 utun 上的地址为准。
    ///
    /// mihomo 完全无视 `tun.inet4-address`（PATCH、写进 config.yaml 后重载都不生效，
    /// 非法值也不报错），实际绑定的是 `.0`，而按配置前缀只会算出 `.1`。
    /// - Parameter observed: 接口当前持有的 IPv4 地址（`getifaddrs` 得来）。
    /// - Parameter inet4Addresses: 配置里的 `tun.inet4-address`，仅在观测落空时兜底。
    static func gateway(observed: [String], fromInet4Addresses addrs: [String]) -> String {
        // 不能用 `isAnswerableHost` 过滤：接口持有的正是 `.0`，过滤会丢掉唯一的真实观测。
        // 决定可达性的是路由而不是主机位，所以这里只做格式校验，
        // 可达性交给 `routedInto` / `shouldRedirectSystemDNS` 判断。
        if let live = observed.first(where: { isPlausibleIPv4($0) }) {
            return live
        }
        return gateway(fromInet4Addresses: addrs)
    }

    /// 只校验地址格式（四段、每段 0…255），不判可达性。
    static func isPlausibleIPv4(_ address: String) -> Bool {
        let octets = address.split(separator: ".").compactMap { UInt32($0) }
        guard octets.count == 4 else { return false }
        // `compactMap` 会吞掉非数字段，段数校验足以拦住 "1.2.3.4x"。
        return octets.allSatisfy { $0 <= 255 }
    }

    /// 该地址是否被路由进我们的隧道，这是真正的可达性判据。
    ///
    /// 接口自己的地址 `.0` 会落到默认路由，而没有任何接口配置的 `.1` 才被 auto-route 的
    /// `198.18.0.0/15` 送进 utun100。所以要看该地址此刻走哪个接口，
    /// 这同时覆盖「隧道没起来」和「路由被别的进程抢走」两种故障。
    static func routedInto(_ routedInterface: String?, tunnel: String?) -> Bool {
        guard let routedInterface, let tunnel else { return false }
        return routedInterface == tunnel
    }

    /// 是否属于 fake-ip 网段（`198.18.0.0/15`，mihomo 的默认 `dns.fake-ip-range`）。
    ///
    /// 这一段里的系统 DNS 只在 TUN 开启时才有意义；TUN 关闭时没有路由，查询必然超时，
    /// 所以地址本身就是残留的充分证据，不需要依赖任何标志位。
    static func isFakeIPResolver(_ server: String) -> Bool {
        let octets = server.split(separator: ".").compactMap { UInt32($0) }
        guard octets.count == 4, octets.allSatisfy({ $0 <= 255 }) else { return false }
        return octets[0] == 198 && (octets[1] == 18 || octets[1] == 19)
    }

    /// 某个服务上的 fake-ip 残留是否该由我们清除。
    ///
    /// 有来源证据的是我们写的；默认服务是当前解析路径，残留就是现成故障：两者都清。
    /// 其余服务上的残留在没有别的内核隧道时是死地址，照清；共存代理开着时那一段可能属它所有，
    /// 必须确认该地址没有路由进对方隧道才清，否则用户切到该服务时会全网解析黑洞。
    /// `residueRoutedIntoOtherTunnel` 为 `nil` 表示调用方没有取证，此时有共存隧道就不动。
    static func shouldSweepResidueOn(hasProvenance: Bool,
                                     isDefaultService: Bool,
                                     otherTunnelIsUp: Bool,
                                     residueRoutedIntoOtherTunnel: Bool? = nil) -> Bool {
        if hasProvenance || isDefaultService { return true }
        if otherTunnelIsUp {
            guard let routed = residueRoutedIntoOtherTunnel else { return false }
            return !routed
        }
        return true
    }

    /// 系统 DNS 重定向是否该写入。三条前提缺一即是全网解析黑洞：
    ///
    /// 1. 接口存在，否则那个地址没有任何路由；
    /// 2. 地址被路由进隧道（见 `routedInto`），不能用主机位是否全 0 判断；
    /// 3. 隧道里真的有 DNS：TUN 开着而 `dns.enable: false` 时所有查询都是 SERVFAIL。
    static func shouldRedirectSystemDNS(dnsEnabled: Bool,
                                        interfacePresent: Bool,
                                        gateway: String,
                                        routedInterface: String? = nil,
                                        tunnel: String? = nil) -> Bool {
        guard interfacePresent else { return false }
        guard isPlausibleIPv4(gateway) else { return false }
        // fail-closed：只要调用方给出了路由证据（哪怕某一侧是 nil），就必须证明
        // 「出口 == 自家隧道」。用 `if let` 解包会让 nil 悄悄跳过检查。
        if routedInterface != nil || tunnel != nil {
            guard routedInto(routedInterface, tunnel: tunnel) else { return false }
        }
        return dnsEnabled
    }

    /// 主机位是否不为 0 / 255。只为兼容既有测试与调用点保留，不要用于可达性判断：
    /// 活体隧道上 `198.18.0.0` 应答正常，这里却返回 false。
    /// 可达性请用 `routedInto(_:tunnel:)`。
    static func isAnswerableHost(_ address: String) -> Bool {
        let octets = address.split(separator: ".").compactMap { UInt32($0) }
        guard octets.count == 4, octets.allSatisfy({ $0 <= 255 }) else { return false }
        // 按 /30 语义判定：198.18.0.0/30 的 .0 与 .3 分别是网络/广播地址。
        let last = octets[3]
        if last == 0 { return false }
        if last == 255 { return false }
        return true
    }
}
