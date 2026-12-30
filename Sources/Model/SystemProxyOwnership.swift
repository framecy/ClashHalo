import Foundation
import SystemConfiguration

/// 系统代理的归属判定：只清理属于本实例、或已经指向死端口的回环代理。
enum SystemProxyOwnership {
    typealias Target = LoopbackProxyCleanup.Target
    typealias Configuration = (service: String, proxies: [String: Any])

    private static let protocols: [(kind: LoopbackProxyCleanup.ProxyKind, enable: CFString, host: CFString, port: CFString)] = [
        (.http, kCFNetworkProxiesHTTPEnable, kCFNetworkProxiesHTTPProxy, kCFNetworkProxiesHTTPPort),
        (.https, kCFNetworkProxiesHTTPSEnable, kCFNetworkProxiesHTTPSProxy, kCFNetworkProxiesHTTPSPort),
        (.socks, kCFNetworkProxiesSOCKSEnable, kCFNetworkProxiesSOCKSProxy, kCFNetworkProxiesSOCKSPort)
    ]

    private static func enabledProxies(in config: Configuration) -> [(target: Target, host: String)] {
        protocols.compactMap { p in
            guard (config.proxies[p.enable as String] as? Int) == 1,
                  let host = config.proxies[p.host as String] as? String, !host.isEmpty else { return nil }
            let port = config.proxies[p.port as String] as? Int ?? 0
            return (Target(service: config.service, kind: p.kind, port: port), host)
        }
    }

    private static func isClearable(_ proxy: (target: Target, host: String), ourPort: Int,
                                    isDead: (Int) -> Bool) -> Bool {
        guard ["127.0.0.1", "localhost", "::1"].contains(proxy.host) else { return false }
        // 探测只走 IPv4，不能证明 ::1 上无人监听。
        return proxy.target.port == ourPort || (proxy.host == "127.0.0.1" && isDead(proxy.target.port))
    }

    /// 应当关闭的代理，精确到协议：同一网卡上可能混着其他应用的代理。
    /// - Parameter isDead: 只有确证无人监听才返回 true；探测超时不算，否则会关掉别人正在用的代理。
    static func clearableTargets(_ configs: [Configuration], ourPort: Int, isDead: (Int) -> Bool) -> [Target] {
        configs.flatMap(enabledProxies).filter { isClearable($0, ourPort: ourPort, isDead: isDead) }.map(\.target)
    }

    /// `services` 里是否有不归本实例清理的代理。Helper 的关闭会作用于整张网卡，有就不能调用它。
    static func hasForeignProxy(_ configs: [Configuration], services: [String], ourPort: Int,
                                isDead: (Int) -> Bool) -> Bool {
        configs.filter { services.contains($0.service) }.flatMap(enabledProxies)
            .contains { !isClearable($0, ourPort: ourPort, isDead: isDead) }
    }

    /// 当前网络位置下所有已启用服务的代理设置，**包括此刻没有连接的网卡**。
    static func currentConfigurations() -> [Configuration] {
        guard let prefs = SCPreferencesCreate(nil, "ClashHalo.proxy" as CFString, nil),
              let set = SCNetworkSetCopyCurrent(prefs),
              let services = SCNetworkSetCopyServices(set) as? [SCNetworkService] else { return [] }
        return services.compactMap { service in
            guard SCNetworkServiceGetEnabled(service),
                  let name = SCNetworkServiceGetName(service) as String?,
                  let proto = SCNetworkServiceCopyProtocol(service, kSCNetworkProtocolTypeProxies),
                  let proxies = SCNetworkProtocolGetConfiguration(proto) as? [String: Any] else { return nil }
            return (name, proxies)
        }
    }
}

/// 断网或内核退出时自动关掉的代理，条件恢复后要不要自动打开。
/// 用户一旦亲自操作过开关或停止内核，之前的自动恢复意图立即作废。
struct ProxyAutoRestore: Equatable {
    private(set) var pending = false

    mutating func autoDisabled() { pending = true }
    mutating func userDecided() { pending = false }
    mutating func restored() { pending = false }

    func shouldRestore(proxyOn: Bool, reachable: Bool, busy: Bool, online: Bool, sleeping: Bool) -> Bool {
        pending && !proxyOn && reachable && !busy && online && !sleeping
    }
}

/// 把异步应答收敛成一次同步结果：首个应答生效，超时视为失败。
final class SyncReply: @unchecked Sendable {
    private let lock = NSLock()
    private let done = DispatchSemaphore(value: 0)
    private var result: Bool?

    func finish(_ ok: Bool) {
        lock.lock()
        let first = result == nil
        if first { result = ok }
        lock.unlock()
        if first { done.signal() }
    }

    func wait(timeout: TimeInterval) -> Bool {
        guard done.wait(timeout: .now() + timeout) == .success else { return false }
        lock.lock()
        defer { lock.unlock() }
        return result ?? false
    }
}
