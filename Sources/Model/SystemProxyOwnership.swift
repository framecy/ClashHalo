import Foundation
import SystemConfiguration

/// 系统代理的归属判定：只清理属于本实例、或已经指向死端口的回环代理。
enum SystemProxyOwnership {
    private static let protocols: [(enable: CFString, host: CFString, port: CFString)] = [
        (kCFNetworkProxiesHTTPEnable, kCFNetworkProxiesHTTPProxy, kCFNetworkProxiesHTTPPort),
        (kCFNetworkProxiesHTTPSEnable, kCFNetworkProxiesHTTPSProxy, kCFNetworkProxiesHTTPSPort),
        (kCFNetworkProxiesSOCKSEnable, kCFNetworkProxiesSOCKSProxy, kCFNetworkProxiesSOCKSPort)
    ]

    /// 已启用且指向本机回环的代理端口，按 HTTP / HTTPS / SOCKS 顺序。
    static func loopbackPorts(in proxies: [String: Any]) -> [Int] {
        protocols.compactMap { p in
            guard (proxies[p.enable as String] as? Int) == 1,
                  let host = proxies[p.host as String] as? String,
                  ["127.0.0.1", "localhost", "::1"].contains(host),
                  let port = proxies[p.port as String] as? Int else { return nil }
            return port
        }
    }

    /// 应当关闭代理的服务。无人监听的回环端口必然不通，不论谁写的都可以清；
    /// 有人监听且不是本实例端口的，属于其他代理应用，不得触碰。
    static func clearableServices(_ configs: [(service: String, proxies: [String: Any])],
                                  ourPort: Int, isListening: (Int) -> Bool) -> [String] {
        configs.filter { config in
            loopbackPorts(in: config.proxies).contains { $0 == ourPort || !isListening($0) }
        }.map(\.service)
    }

    /// 当前网络位置下所有已启用服务的代理设置，**包括此刻没有连接的网卡**。
    static func currentConfigurations() -> [(service: String, proxies: [String: Any])] {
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

/// 「断网 / 内核退出时自动关掉的代理，条件恢复后要不要自动打开」。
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
