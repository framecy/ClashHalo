import Foundation

/// 开启网关前的原始配置，关闭时据此还原。按原文保存每个键，原本没写的键还原为「没写」。
/// 必须落盘：只放内存会在 App 重启后丢失，关闭网关就无法收回局域网访问。
struct GatewaySnapshot: Codable, Equatable {
    static let dnsListen = "0.0.0.0:53"

    private static let topKeys = ["allow-lan", "bind-address", "skip-auth-prefixes"]
    private static let dnsKeys = ["enable", "listen", "enhanced-mode"]
    /// 决定局域网能否访问的键无条件还原；其余键若已被用户改过则保留用户的值。
    private static let mandatory: Set<String> = ["allow-lan", "bind-address", "dns.listen"]

    private let original: [String: [String]]
    private let applied: [String: [String]]

    init(original: String, applied: String) {
        self.original = Self.nodes(in: original)
        self.applied = Self.nodes(in: applied)
    }

    func restoring(_ text: String) -> String {
        let current = Self.nodes(in: text)
        var next = text
        for key in Self.topKeys + Self.dnsKeys.map({ "dns." + $0 })
        where Self.mandatory.contains(key) || current[key] == applied[key] {
            next = Self.setting(key, to: original[key], in: next)
        }
        return next
    }

    /// 没有快照时（旧版本开启的网关）的保守收尾：关掉局域网访问与 LAN DNS 监听。
    static func closingWithoutSnapshot(_ text: String, defaultListen: String) -> String {
        var next = YamlScalar.applyingScalars(["allow-lan": false], to: text)
        if declaresLANDNS(next) {
            next = YamlScalar.applyingScalars(["dns": ["listen": defaultListen]], to: next)
        }
        return next
    }

    static func declaresLANDNS(_ text: String) -> Bool {
        YamlScalar.nestedScalar(in: text, block: "dns", key: "listen") == dnsListen
    }

    static func declaresGateway(_ text: String) -> Bool {
        declaresLANDNS(text) && YamlConfigBlocks.parse(text)["allow-lan"] as? Bool == true
    }

    /// 运行中的内核是否确实按还原后的配置收回了局域网访问。
    ///
    /// 内核接口既不返回也不能单独修改 DNS 监听地址，所以只有整份重载成功才可信；
    /// 即使用户原本就允许局域网连接，重载失败也可能还留着网关的 DNS 监听。
    static func closeConfirmed(restored: String, reloaded: Bool, live: [String: Any]?) -> Bool {
        guard reloaded, let liveAllowLan = live?["allow-lan"] as? Bool else { return false }
        let wanted = YamlConfigBlocks.parse(restored)
        let allowLan = wanted["allow-lan"] as? Bool ?? false
        guard liveAllowLan == allowLan else { return false }
        return !allowLan || live?["bind-address"] as? String ?? "*" == wanted["bind-address"] as? String ?? "*"
    }

    // MARK: 持久化

    private static let pendingKey = "net.gateway.closePending"

    /// 磁盘已还原，但内核还没确认加载；由后续刷新继续重试。
    static func isClosePending(in store: UserDefaults = .standard) -> Bool { store.bool(forKey: pendingKey) }

    static func setClosePending(_ pending: Bool, in store: UserDefaults = .standard) {
        if pending { store.set(true, forKey: pendingKey) } else { store.removeObject(forKey: pendingKey) }
    }

    private static let storeKey = "net.gateway.snapshot"

    static func load(from store: UserDefaults = .standard) -> GatewaySnapshot? {
        store.data(forKey: storeKey).flatMap { try? JSONDecoder().decode(GatewaySnapshot.self, from: $0) }
    }

    func save(to store: UserDefaults = .standard) {
        if let data = try? JSONEncoder().encode(self) { store.set(data, forKey: Self.storeKey) }
    }

    static func clear(in store: UserDefaults = .standard) { store.removeObject(forKey: storeKey) }

    // MARK: 节点读写

    private static func nodes(in text: String) -> [String: [String]] {
        var lines = text.components(separatedBy: "\n")
        var out: [String: [String]] = [:]
        for key in topKeys {
            guard let i = YamlConfigBlocks.index(of: key, in: lines) else { continue }
            out[key] = Array(lines[i..<YamlConfigBlocks.nodeEnd(at: i, indent: 0, in: lines)])
        }
        guard YamlConfigBlocks.normalizeToBlock("dns", in: &lines),
              let dns = YamlConfigBlocks.index(of: "dns", in: lines) else { return out }
        for key in dnsKeys {
            guard let r = YamlConfigBlocks.childRange(parent: dns, key: key, in: lines) else { continue }
            let level = YamlConfigBlocks.indent(lines[r.lowerBound])
            out["dns." + key] = lines[r].map { String($0.dropFirst(min(level, YamlConfigBlocks.indent($0)))) }
        }
        return out
    }

    private static func setting(_ path: String, to node: [String]?, in text: String) -> String {
        let isDNS = path.hasPrefix("dns.")
        let key = isDNS ? String(path.dropFirst(4)) : path
        guard let node else {
            return isDNS ? YamlConfigBlocks.removingChild(key, of: "dns", from: text)
                         : YamlConfigBlocks.removingTopLevel(key, from: text)
        }
        // 先写占位值拿到正确的位置与缩进，再换回原文。
        let staged = YamlScalar.applyingScalars(isDNS ? ["dns": [key: 0]] : [key: 0], to: text)
        var lines = staged.components(separatedBy: "\n")
        if isDNS {
            guard let dns = YamlConfigBlocks.index(of: "dns", in: lines),
                  let r = YamlConfigBlocks.childRange(parent: dns, key: key, in: lines) else { return text }
            let pad = String(repeating: " ", count: YamlConfigBlocks.indent(lines[r.lowerBound]))
            lines.replaceSubrange(r, with: node.map { pad + $0 })
        } else {
            guard let i = YamlConfigBlocks.index(of: key, in: lines) else { return text }
            lines.replaceSubrange(i..<YamlConfigBlocks.nodeEnd(at: i, indent: 0, in: lines), with: node)
        }
        return lines.joined(separator: "\n")
    }
}
