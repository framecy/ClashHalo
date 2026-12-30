import Foundation
import SwiftUI

// MARK: - View models

struct ProxyGroup: Identifiable, Equatable {
    let id: String
    let name: String
    let type: String
    var now: String
    let all: [String]
    var selectable: Bool { type == "Selector" || type == "Fallback" }
}

struct Node: Identifiable, Equatable {
    let id: String
    let name: String
    let type: String
    var delayState: DelayStateMachine
    /// Legacy bridge: >0 ok, -2 peer-only sentinel, 0 not current.
    var delay: Int {
        get { delayState.delay }
        set { delayState.applyCompatibilityDelay(newValue) }
    }
    var delayStatus: DelayState { delayState.state }
    var lastTestedAt: Date? { delayState.lastTestedAt }
    var lastKnownDelay: Int? { delayState.lastKnownDelay }

    init(id: String, name: String, type: String, delay: Int = 0) {
        self.id = id
        self.name = name
        self.type = type
        self.delayState = DelayStateMachine(delay: delay)
    }
}

struct Conn: Identifiable, Equatable {
    let id: String
    let host: String
    let dstIP: String
    let srcIP: String
    let port: String
    let network: String
    let process: String
    let processPath: String
    /// Raw mihomo chains array, leaf first.
    let chains: [String]
    let chain: String
    let group: String
    let node: String
    let rule: String
    let ruleType: String
    var up: Int64
    var down: Int64
    var upRate: Int64
    var downRate: Int64
    let start: String
    // MARK: 决策链证据（来自 `metadata`，此前整体丢弃）
    // 仅供连接详情展示，不参与判断。
    // TUN 下 `sourceIP` 恒为 fake-ip 网关 198.18.0.0，只有 `inboundName` 能区分本机进程与局域网设备。
    // 域名连接的 `destinationIP` 常为空，真实地址在 `remoteDestination`。
    let inboundName: String
    let inboundPort: String
    let dnsMode: String
    let sniffHost: String
    let remoteDestination: String
    let providerChain: String
    var category: String {
        TrafficClassifier.category(chains: chains).rawValue
    }
}

struct Log: Identifiable {
    let id: Int
    let time: String
    let level: String
    let text: String
}

struct GatewayDevice: Identifiable, Equatable {
    var id: String { ip }
    let ip: String
    var activeConnections: Int
    var uploadRate: Int64
    var downloadRate: Int64
    var totalUpload: Int64
    var totalDownload: Int64
    var firstSeen: Date
    var lastSeen: Date
    // 拿不到就是 nil，界面显示「未知」。
    var identity: DeviceIdentity? = nil
    var mac: String { identity?.mac ?? "" }
    var vendor: String { identity?.vendor ?? "" }
    var deviceType: String { identity?.deviceType ?? "" }
    var identitySummary: String { identity?.summary ?? "" }
    var durationString: String {
        let secs = Int(lastSeen.timeIntervalSince(firstSeen))
        if secs < 60 { return "\(secs)s" }
        if secs < 3600 { return "\(secs/60)m \(secs%60)s" }
        return "\(secs/3600)h \((secs%3600)/60)m"
    }
}

enum ToastKind: Equatable {
    case info, ok, warn, error
}

struct ToastPayload: Equatable {
    let text: String
    let kind: ToastKind
}

// MARK: - AppModel

// MARK: - Config profiles (multi-config management)

struct Profile: Identifiable, Codable {
    let id: String
    var name: String
    var source: String
    var url: String?
    var importedAt: Date
    var updatedAt: Date
    /// `nil` for legacy manifests, treated as applied. `false` means imported but not yet
    /// pushed to the running kernel.
    var isApplied: Bool? = nil
    /// Hash of the YAML last sent to `engine.setConfig`. Re-activating identical content skips the reload.
    var appliedHash: String? = nil
}

extension Profile {
    var needsApply: Bool { isApplied == false }
}



// MARK: - Traffic history (persisted per-day category + hourly totals)



// MARK: - SD-WAN network scanning (read-only, no root)

enum IfaceKind: String {
    case physical = "物理网卡", proxyTun = "代理 TUN", tailscale = "Tailscale"
    case zerotier = "ZeroTier", oray = "蒲公英", otherTun = "虚拟接口", loopback = "环回"
    var sdwan: Bool { self == .tailscale || self == .zerotier || self == .oray }
}

struct NetIface: Identifiable {
    let id: String
    var name: String { id }
    let ipv4: [String]
    let isUp: Bool
    let kind: IfaceKind
    var primaryIP: String { ipv4.first ?? "—" }
}

struct RouteEntry {
    let dest: String
    let gateway: String
    let iface: String
    let flags: String
}

struct RouteConflict {
    let sdwanRoute: String
    let sdwanIface: String
    let tunRoute: String
    let tunIface: String
    var shadowCIDR: String { tunRoute }
}

// `kPinnedTunDevice` (declared in `HelperProtocol.swift`) gives our TUN a fixed name.
// 198.18/15 is a convention, not an allocation: other proxies also use 198.18.0.1, so the
// address alone cannot identify our interface. An index in creation order also changes
// whenever other tunnels churn, which breaks `#utunN` pins in config.yaml.
// 100 sits far above the indices macOS assigns on its own.

enum NetScanner {
    // MARK: - Interface enumeration

    /// True while this build asks the kernel for `kPinnedTunDevice`. While it holds, a 198.18 utun
    /// under another name may belong to a different proxy app and must never be torn down as residue.
    ///
    /// This flag and `tunCache` are @MainActor because `mihomoTunInterface` suspends internally;
    /// off-main access would be a data race.
    @MainActor static var pinnedDeviceActive = false

    static func interfaces() -> [NetIface] {
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0, let first = head else { return [] }
        defer { freeifaddrs(head) }
        var ips: [String: [String]] = [:]
        var flags: [String: Int32] = [:]
        var order: [String] = []
        var p: UnsafeMutablePointer<ifaddrs>? = first
        while let cur = p {
            let nm = String(cString: cur.pointee.ifa_name)
            if flags[nm] == nil { flags[nm] = Int32(cur.pointee.ifa_flags); order.append(nm) }
            if let a = cur.pointee.ifa_addr, a.pointee.sa_family == sa_family_t(AF_INET) {
                var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                getnameinfo(a, socklen_t(a.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST)
                ips[nm, default: []].append(String(cString: host))
            }
            p = cur.pointee.ifa_next
        }
        return order.compactMap { nm -> NetIface? in
            let f = flags[nm] ?? 0
            let up = (f & Int32(IFF_UP)) != 0 && (f & Int32(IFF_RUNNING)) != 0
            let addrs = ips[nm] ?? []
            let kind = classify(name: nm, flags: f, ips: addrs)
            if kind == .loopback { return nil }
            if addrs.isEmpty && !nm.hasPrefix("utun") { return nil }
            return NetIface(id: nm, ipv4: addrs, isUp: up, kind: kind)
        }
    }

    private static func classify(name: String, flags: Int32, ips: [String]) -> IfaceKind {
        if (flags & Int32(IFF_LOOPBACK)) != 0 { return .loopback }
        let isTun = name.hasPrefix("utun") || (flags & Int32(IFF_POINTOPOINT)) != 0
        if isTun {
            for ip in ips {
                if ip.hasPrefix("198.18.") || ip.hasPrefix("198.19.") { return .proxyTun }
                if isCGNAT(ip) { return .tailscale }
                if ip.hasPrefix("10.147.") { return .zerotier }
            }
            return .otherTun
        }
        if name.hasPrefix("en") || name.hasPrefix("bridge") { return .physical }
        return .otherTun
    }

    /// 物理网卡的 IPv4，即局域网客户端会把 DNS/网关指向的地址，用于诊断本机对外的 53 端口。
    /// 排除 169.254/16：那是 DHCP 失败时的自配地址，客户端不会指向它。
    static func lanIPv4Addresses() -> [String] {
        interfaces()
            .filter { $0.kind == .physical && $0.isUp }
            .flatMap(\.ipv4)
            .filter { !$0.hasPrefix("169.254.") }
    }

    private static func isCGNAT(_ ip: String) -> Bool {
        let p = ip.split(separator: ".")
        guard p.count == 4, p[0] == "100", let o2 = Int(p[1]) else { return false }
        return o2 >= 64 && o2 <= 127
    }

    // MARK: - Route table parsing

    static func allRoutes() async -> [RouteEntry] {
        await Task.detached(priority: .userInitiated) {
            let task = Process()
            task.executableURL = URL(fileURLWithPath: "/usr/sbin/netstat")
            task.arguments = ["-rn", "-f", "inet"]
            let pipe = Pipe(); task.standardOutput = pipe; task.standardError = Pipe()
            do {
                try task.run()
                let data = pipe.fileHandleForReading.readDataToEndOfFile()
                task.waitUntilExit()
                let out = String(data: data, encoding: .utf8) ?? ""
                var rows: [RouteEntry] = []
                for line in out.split(separator: "\n") {
                    let cols = line.split(whereSeparator: { $0 == " " || $0 == "\t" }).map(String.init)
                    // Columns: Destination Gateway Flags [Refs Use] Netif [Expire]
                    guard cols.count >= 4 else { continue }
                    let dest = cols[0]; let gw = cols[1]; let flags = cols[2]
                    if dest == "Destination" || dest == "Internet:" { continue }
                    // Not `cols.last`: link-local ARP rows end with an Expire column rendered as `!`.
                    guard let iface = RouteTable.parse(netstat: String(line)).first?.interface
                    else { continue }
                    rows.append(RouteEntry(dest: dest, gateway: gw, iface: iface, flags: flags))
                }
                return rows
            } catch { return [] }
        }.value
    }

    /// 返回**全部** utun 的路由，包含同机 Tailscale/ZeroTier/Oray，不做身份过滤。
    /// 要判断隧道是不是本 App 的，必须用 `ownMihomoTunInterface()`。
    static func tunRoutes() async -> [(dest: String, iface: String)] {
        let all = await allRoutes()
        return all.filter { $0.iface.hasPrefix("utun") }.map { ($0.dest, $0.iface) }
    }

    // MARK: - CIDR overlap detection

    /// Delegates to `RouteTable`, the same parsing the Helper uses before `route add`/`route delete`.
    /// A second copy could disagree about which prefix a route covers.
    static func parseCIDR(_ dest: String) -> (UInt32, Int)? {
        RouteTable.parseCIDR(dest)
    }

    /// Canonical `a.b.c.d/len` form of a netstat destination, which prints abbreviated (`100.64/10`, `1`).
    static func normalizedCIDR(_ dest: String) -> String? {
        RouteTable.normalizedCIDR(dest)
    }

    static func cidrsOverlap(_ a: String, _ b: String) -> Bool {
        guard let (aBase, aLen) = parseCIDR(a),
              let (bBase, bLen) = parseCIDR(b) else { return false }
        if aLen == 0 || bLen == 0 { return true }
        let aMask: UInt32 = 0xFFFFFFFF << (32 - aLen)
        if (bBase & aMask) == (aBase & aMask) { return true }
        let bMask: UInt32 = 0xFFFFFFFF << (32 - bLen)
        if (aBase & bMask) == (bBase & bMask) { return true }
        return false
    }

    // MARK: - Conflict detection

    /// A route that cannot shadow anything and must be kept out of the comparison:
    ///  * The default route (prefix 0) is the least specific entry, so it never beats a peer's
    ///    prefix, yet `cidrsOverlap` reports it as overlapping everything.
    ///  * Scoped routes (`I` flag) only apply to traffic already bound to that interface.
    ///    NetworkExtension VPNs such as Tailscale's macOS app install a scoped default routinely.
    private static func isNonShadowing(_ route: RouteEntry) -> Bool {
        if route.flags.contains("I") { return true }
        guard let (_, prefix) = parseCIDR(route.dest) else { return true }
        return prefix == 0
    }

    /// A peer route that cannot be shadowed. Scoped routes (`I` flag) are outside longest-prefix
    /// competition, so no prefix of ours can mask them. Link-only prefixes are never a peer's to
    /// carry: listing one as a conflict would invite the repair button to hand broadcast or
    /// multicast to a tunnel.
    private static func isUnshadowable(_ route: RouteEntry) -> Bool {
        if route.flags.contains("I") { return true }
        guard let cidr = normalizedCIDR(route.dest) else { return true }
        return PeerRouteGuard.linkOnlyPrefixes.contains { RouteTable.overlaps(cidr, $0) }
    }

    /// A *foreign* tunnel holding the unscoped default route. Our own TUN is excluded because
    /// auto-route installs a default by design.
    ///
    /// This app cannot fix it; the remedy is on the other tunnel. Turning our own `auto-route` off
    /// would leave TUN up with no routes, i.e. no network.
    static func foreignDefaultRouteHolder() async -> String? {
        // Identity-strict: taking a foreign proxy's tunnel for ours would compare that tunnel against
        // itself and never report the real conflict.
        let mine = await ownMihomoTunInterface()
        return await allRoutes().first {
            $0.dest == "default"
                && $0.iface.hasPrefix("utun")
                && $0.iface != mine
                && !$0.flags.contains("I")
        }?.iface
    }

    static func conflictingRoutes() async -> [RouteConflict] {
        let all = await allRoutes()
        let ifaces = interfaces()

        // Only our own TUN. `kind == .proxyTun` also matches a co-resident proxy's 198.18 tunnel, and
        // the offered repair (`route-exclude-address`) cannot influence another app's routes.
        let tunIfaceNames: Set<String> = await ownMihomoTunInterface().map { [$0] } ?? []
        let sdwanIfaceNames = Set(ifaces.filter { $0.kind.sdwan }.map { $0.id })

        let tunRoutes = all.filter { tunIfaceNames.contains($0.iface) }
        let sdwanRoutes = all.filter { sdwanIfaceNames.contains($0.iface) }

        var conflicts: [RouteConflict] = []
        for sdwan in sdwanRoutes where !isUnshadowable(sdwan) {
            for tun in tunRoutes where !isNonShadowing(tun) {
                if cidrsOverlap(sdwan.dest, tun.dest) {
                    if let (_, sdwanPfx) = parseCIDR(sdwan.dest),
                       let (_, tunPfx) = parseCIDR(tun.dest),
                       tunPfx <= sdwanPfx {
                        let conflict = RouteConflict(
                            sdwanRoute: sdwan.dest,
                            sdwanIface: sdwan.iface,
                            tunRoute: tun.dest,
                            tunIface: tun.iface
                        )
                        if !conflicts.contains(where: { $0.sdwanRoute == conflict.sdwanRoute && $0.sdwanIface == conflict.sdwanIface }) {
                            conflicts.append(conflict)
                        }
                    }
                }
            }
        }
        return conflicts
    }

    /// A zombie utun left by a crashed mihomo can keep its 198.18 address but has no routes.
    /// Returning it would pin system DNS at 198.18.0.1 on a dead interface, so several candidates
    /// are arbitrated by the route table. Without route evidence the first candidate is returned:
    /// a missed teardown is preferred to wrongly declaring the interface gone.
    /// - Parameter maxAge: nil results are cached too, so the TUN bring-up wait loop passes a near-zero value.
    @MainActor static func mihomoTunInterface(maxAge: TimeInterval = 1.5) async -> String? {
        // Avoids repeated getifaddrs/route forks when callers stack up.
        if let cached = tunCache, Date().timeIntervalSince(cached.at) < maxAge {
            return cached.name
        }
        let name = await mihomoTunInterfaceUncached()
        tunCache = (name, Date())
        return name
    }

    @MainActor private static var tunCache: (name: String?, at: Date)?

    /// Synchronous sibling of `mihomoTunInterface()` for callers that cannot await.
    /// Deliberately bypasses `tunCache`: the caller needs the interface state as it is now, and
    /// `interfaces()` is a single `getifaddrs` call without a fork.
    @MainActor static func mihomoTunInterfaceSync() -> String? {
        let candidates = interfaces().filter { $0.kind == .proxyTun }
        if candidates.isEmpty { return nil }
        if pinnedDeviceActive, let exact = candidates.first(where: { $0.id == kPinnedTunDevice }) {
            return exact.id
        }
        return candidates.first?.id
    }

    /// Which interface the kernel would send traffic for `ip` out of. Synchronous and fork-free
    /// (one `RTM_GET` on a PF_ROUTE socket), unlike `routeTargetInterface(_:)`.
    /// With TUN up, 198.18.0.1 resolves to utun100; with TUN down it resolves to en0.
    static func routedInterface(for ip: String) -> String? {
        let s = socket(PF_ROUTE, SOCK_RAW, 0)
        guard s >= 0 else { return nil }
        defer { close(s) }

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        guard inet_pton(AF_INET, ip, &addr.sin_addr) == 1 else { return nil }

        var msg = rt_msghdr()
        msg.rtm_msglen = UInt16(MemoryLayout<rt_msghdr>.size + MemoryLayout<sockaddr_in>.size)
        msg.rtm_version = UInt8(RTM_VERSION)
        msg.rtm_type = UInt8(RTM_GET)
        msg.rtm_flags = Int32(RTF_UP)
        msg.rtm_addrs = Int32(RTA_DST)   // without this the kernel answers nothing
        msg.rtm_seq = 1

        var buf = [UInt8]()
        withUnsafeBytes(of: msg) { buf.append(contentsOf: $0) }
        withUnsafeBytes(of: addr) { buf.append(contentsOf: $0) }
        guard buf.withUnsafeBytes({ write(s, $0.baseAddress, buf.count) }) > 0 else { return nil }

        var reply = [UInt8](repeating: 0, count: 4096)
        guard read(s, &reply, reply.count) > 0 else { return nil }
        let hdr = reply.withUnsafeBytes { $0.load(as: rt_msghdr.self) }
        if hdr.rtm_errno != 0 { return nil }
        let idx = Int(hdr.rtm_index)
        guard idx != 0 else { return nil }
        return interfaceName(index: idx)
    }

    private static func interfaceName(index: Int) -> String? {
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0, let first = head else { return nil }
        defer { freeifaddrs(head) }
        var seen = Set<String>()
        var p: UnsafeMutablePointer<ifaddrs>? = first
        while let cur = p {
            let nm = String(cString: cur.pointee.ifa_name)
            if !seen.contains(nm), let ia = cur.pointee.ifa_addr,
               ia.pointee.sa_family == sa_family_t(AF_LINK) {
                seen.insert(nm)
                let link = ia.withMemoryRebound(to: sockaddr_dl.self, capacity: 1) { $0.pointee }
                if Int(link.sdl_index) == index { return nm }
            }
            p = cur.pointee.ifa_next
        }
        return nil
    }

    /// Call before a decisive re-check: a negative result is cached like any other, so a retry
    /// within the TTL would just re-read the same `nil`.
    @MainActor static func invalidateTunCache() { tunCache = nil }

    /// Identity-strict variant of `mihomoTunInterface()`: returns our tunnel only when it has the
    /// pinned device name.
    ///
    /// `mihomoTunInterface()` answers liveness and tolerates a renamed device. Use this one for
    /// ownership questions (route conflicts, residue sweeps), where a co-resident proxy's 198.18
    /// tunnel must never be claimed. Falls back to the liveness lookup when the pin is not active.
    @MainActor static func ownMihomoTunInterface(maxAge: TimeInterval = 1.5) async -> String? {
        guard pinnedDeviceActive else { return await mihomoTunInterface(maxAge: maxAge) }
        let candidates = interfaces().filter { $0.kind == .proxyTun }
        guard let ours = candidates.first(where: { $0.id == kPinnedTunDevice }) else {
            return nil
        }
        return ours.id
    }

    @MainActor private static func mihomoTunInterfaceUncached() async -> String? {
        let ifaces = interfaces()
        let candidates = ifaces.filter { $0.kind == .proxyTun }
        if candidates.isEmpty { return nil }
        if pinnedDeviceActive, let exact = candidates.first(where: { $0.id == kPinnedTunDevice }) {
            return exact.id
        }
        // The kernel can ignore or rename the device and still bring up a healthy tunnel. Returning nil
        // here would be destructive: callers read nil as "TUN is gone", and the auto-teardown paths
        // would disable a working tunnel. So fall through to the heuristics below. Ownership checks
        // (`upDetachedMihomoTun`, `ownMihomoTunInterface`) stay name-gated.
        if candidates.count == 1 {
            // Declare a zombie only when the interface is down AND 198.18.0.1 routes elsewhere. Trusting a
            // zombie would pin system DNS at 198.18.0.1 on a dead interface. Requiring both criteria covers
            // the window right after enabling, when the interface is up but routes are not injected yet; the
            // worst case is a missed teardown this tick, not a wrong one.
            let only = candidates[0]
            if !only.isUp,
               case let resolved = await routeTargetInterface("198.18.0.1"),
               resolved != only.id {
                return nil
            }
            return only.id
        }
        let routes = await allRoutes()
        let routed = Set(routes.map { $0.iface })
        if let live = candidates.first(where: { routed.contains($0.id) }) {
            return live.id
        }
        return candidates.first?.id
    }

    /// True if a 198.18/198.19 utun still exists but is DOWN. Gates the privileged
    /// `cleanupTUNResidual` call, so it only fires when there is real residue.
    ///
    /// Deliberately not gated on `kPinnedTunDevice`: a co-resident proxy's TUN is UP while in use
    /// and never matches, but our own unpinned residue does, and it leaves the system resolver
    /// pinned at 198.18.0.1 with no DNS.
    static func hasDownedMihomoTun() -> Bool {
        interfaces().contains { $0.kind == .proxyTun && !$0.isUp }
    }

    /// The pinned TUN device is still UP and still owns routes while TUN is logically off. The kernel
    /// then re-injects its own DIRECT output through the tunnel, and the watchdogs gated on `tunOn`
    /// do not see it.
    ///
    /// Matches the pinned name only, because a co-resident proxy on the same range is UP while it
    /// works. Requiring a route skips bring-up/down windows, when nothing is being diverted yet.
    @MainActor static func upDetachedMihomoTun() async -> String? {
        guard pinnedDeviceActive else { return nil }
        guard let iface = interfaces().first(where: {
            $0.kind == .proxyTun && $0.isUp && $0.id == kPinnedTunDevice
        }) else { return nil }
        let routes = await allRoutes()
        return routes.contains { $0.iface == iface.id } ? iface.id : nil
    }

    /// Interface the kernel routes `ip` through, via unprivileged `route -n get`; nil on failure.
    static func routeTargetInterface(_ ip: String) async -> String? {
        await Task.detached(priority: .userInitiated) {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/sbin/route")
            p.arguments = ["-n", "get", ip]
            let pipe = Pipe(); p.standardOutput = pipe; p.standardError = Pipe()
            do { try p.run() } catch { return nil }
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            p.waitUntilExit()
            guard let out = String(data: data, encoding: .utf8) else { return nil }
            for line in out.split(separator: "\n") {
                let t = line.trimmingCharacters(in: .whitespaces)
                if t.hasPrefix("interface:") {
                    let name = t.dropFirst("interface:".count).trimmingCharacters(in: .whitespaces)
                    if !name.isEmpty { return name }
                }
            }
            return nil
        }.value
    }

}

// MARK: - Formatting helpers (single source of truth)

func fmtRate(_ b: Double) -> String {
    if b >= 1_000_000 { return String(format: "%.1f MB/s", b / 1_000_000) }
    if b >= 1_000 { return String(format: "%.0f KB/s", b / 1_000) }
    return String(format: "%.0f B/s", b)
}
func fmtBytes(_ b: Double) -> String {
    if b >= 1_000_000_000 { return String(format: "%.2f GB", b / 1_000_000_000) }
    if b >= 1_000_000 { return String(format: "%.1f MB", b / 1_000_000) }
    if b >= 1_000 { return String(format: "%.0f KB", b / 1_000) }
    return "\(Int(b)) B"
}
func fmtDelay(_ ms: Int) -> String {
    // The peer-only sentinel is not a measured RTT and must not render as a dash.
    if ms == TailscaleLatency.peerOnlySentinel { return "对等" }
    return ms > 0 ? "\(ms)" : "—"
}
func delayColor(_ ms: Int) -> Color {
    if ms == TailscaleLatency.peerOnlySentinel { return DS.Palette.info }
    return ms <= 0 ? .secondary : ms < 100 ? DS.Palette.ok : ms < 250 ? DS.Palette.warn : DS.Palette.error
}
/// Labels use the darker variants, which clear body-text contrast on Light surfaces.
/// Dots and lines use `delayColor`.
func delayTextColor(_ ms: Int) -> Color {
    if ms == TailscaleLatency.peerOnlySentinel { return DS.Palette.infoText }
    return ms <= 0 ? .secondary : ms < 100 ? DS.Palette.okText : ms < 250 ? DS.Palette.warnText : DS.Palette.errorText
}
func modeLabel(_ m: String) -> String { ["rule":"规则","global":"全局","direct":"直连"][m] ?? m }

// MARK: - Extensions

extension Color {
    init(hex: String) {
        let hex = hex.trimmingCharacters(in: CharacterSet.alphanumerics.inverted)
        var int: UInt64 = 0
        Scanner(string: hex).scanHexInt64(&int)
        let a, r, g, b: UInt64
        switch hex.count {
        case 3:
            (a, r, g, b) = (255, (int >> 8) * 17, (int >> 4 & 0xF) * 17, (int & 0xF) * 17)
        case 6:
            (a, r, g, b) = (255, int >> 16, int >> 8 & 0xFF, int & 0xFF)
        case 8:
            (a, r, g, b) = (int >> 24, int >> 16 & 0xFF, int >> 8 & 0xFF, int & 0xFF)
        default:
            (a, r, g, b) = (1, 1, 1, 0)
        }
        self.init(.sRGB, red: Double(r) / 255, green: Double(g) / 255, blue: Double(b) / 255, opacity: Double(a) / 255)
    }
}
