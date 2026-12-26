// AppModel — central app state. Owns the MihomoClient, manages live data.
//
// Data sources:
//   - WebSocket /traffic     → live up/down (chart)
//   - WebSocket /connections → live connection list + totals + memory
//   - WebSocket /logs        → live log stream
//   - Poll /proxies (3s)     → groups, nodes, selections, latencies
//   - Poll /configs (3s)     → mode, ports, dns, tun

import Foundation
import SwiftUI

// MARK: - View models

struct ProxyGroup: Identifiable, Equatable {
    let id: String        // group name
    let name: String
    let type: String      // Selector / URLTest / Fallback / LoadBalance
    var now: String
    let all: [String]
    var selectable: Bool { type == "Selector" || type == "Fallback" }
}

struct Node: Identifiable, Equatable {
    let id: String        // proxy name
    let name: String
    let type: String      // Shadowsocks / Vmess / Direct / ...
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
    let network: String   // tcp / udp
    let process: String
    let processPath: String
    /// Raw mihomo chains array (leaf first). Kept so connection classification
    /// uses the same single source as history and dashboard aggregation.
    let chains: [String]
    let chain: String     // "GroupA → node"
    let group: String     // first chain element (policy group)
    let node: String      // last chain element (leaf proxy)
    let rule: String
    let ruleType: String
    var up: Int64
    var down: Int64
    var upRate: Int64     // bytes/s (diffed)
    var downRate: Int64
    let start: String
    // MARK: 决策链证据（来自 `metadata`，此前整体丢弃）
    //
    // 这些字段只供连接详情四段式展示，不参与任何判断逻辑；但它们是「这条连接
    // 从哪来、怎么解析、走哪出去」的唯一证据源：
    //   - `inboundName`：TUN 下 `sourceIP` 恒为 fake-ip 网关 198.18.0.0，
    //     只有入站名能区分本机进程与局域网设备（见 `ConnOrigin`）；
    //   - `dnsMode` / `sniffHost`：解析这一段；
    //   - `remoteDestination`：域名连接的 `destinationIP` 常为空，真实地址在这里；
    //   - `providerChain`：节点来自哪个订阅（`providerChains` 首个非空项）。
    let inboundName: String
    let inboundPort: String
    let dnsMode: String
    let sniffHost: String
    let remoteDestination: String
    let providerChain: String
    var category: String {  // direct / proxy / reject
        TrafficClassifier.category(chains: chains).rawValue
    }
}

struct Log: Identifiable {
    let id: Int
    let time: String
    let level: String     // info / warning / error / debug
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
    // 身份（来自 `DeviceIdentityResolver`）。拿不到就是 nil——界面显示「未知」，
    // 而不是留白让人以为坏了。解析与展示格式只有 `DeviceIdentity` 一处实现，
    // 这里只持有结果，避免两份「（推测）」文案漂移。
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

/// Semantic kind for the global toast channel (`AppModel.showToast`).
enum ToastKind: Equatable {
    case info, ok, warn, error
}

/// Single-slot toast payload. Identity is generation-free; replacement is
/// wholesale via `showToast` (old dismiss Task is cancelled).
struct ToastPayload: Equatable {
    let text: String
    let kind: ToastKind
}

// MARK: - AppModel

// MARK: - Config profiles (multi-config management)

struct Profile: Identifiable, Codable {
    let id: String
    var name: String
    var source: String       // "local" | "remote"
    var url: String?
    var importedAt: Date
    var updatedAt: Date
    /// NEW: profile lifecycle flag — `nil` for legacy manifests, treated as
    /// fully Applied to preserve the pre-isolation user experience.
    /// - `false` → imported but not yet pushed to the running kernel.
    /// - `true`  → successfully hot-reloaded into engine.config.yaml.
    var isApplied: Bool? = nil
    /// Hash of the YAML content last sent to `engine.setConfig`. Lets us
    /// skip reloads when a Profile is re-activated with identical content.
    var appliedHash: String? = nil
}

extension Profile {
    /// True when the profile has been imported but the kernel has not yet
    /// been told to use it. UI surfaces this as a "待应用" badge on the
    /// profile card and a primary "应用此配置" action button.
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
    let id: String          // interface name
    var name: String { id }
    let ipv4: [String]
    let isUp: Bool
    let kind: IfaceKind
    var primaryIP: String { ipv4.first ?? "—" }
}

/// A route table entry parsed from netstat -rn
struct RouteEntry {
    let dest: String       // destination CIDR e.g. "100.64/10" or "default"
    let gateway: String
    let iface: String
    let flags: String
}

/// Result of conflict detection: a SD-WAN route that is shadowed by TUN.
struct RouteConflict {
    let sdwanRoute: String    // e.g. "100.64/10"
    let sdwanIface: String    // e.g. "utun1" (Tailscale)
    let tunRoute: String      // e.g. "100/10" (the mihomo TUN route shadowing it)
    let tunIface: String      // e.g. "utun9"
    /// Human-readable CIDR form of the TUN shadow route.
    var shadowCIDR: String { tunRoute }
}

// `kPinnedTunDevice` — the utun name this app asks mihomo to take, instead of
// letting the kernel hand out the next free index — is declared in
// `Sources/XPC/HelperProtocol.swift`, the file both this target and the Helper
// binary compile, because the Helper needs the same name to tell a route our own
// TUN grabbed from one another tunnel owns.
//
// Two problems disappear with a fixed name. First, identity: the fake-ip range
// 198.18/15 is a *convention*, not an allocation — Shadowrocket and friends put
// their own TUN on 198.18.0.1, so the address alone cannot tell our interface
// from a co-resident proxy's (observed on this machine: mihomo stopped, yet a
// foreign `utun8` still carried 198.18.0.1). Second, stability: an index handed
// out in creation order changes whenever the tunnels around it churn, which is
// what makes hand-written `#utunN` pins in config.yaml rot across reboots.
//
// 100 sits far above the indices macOS assigns on its own (system tunnels and
// VPN clients occupy single digits / low teens), so it is free in practice.

enum NetScanner {
    // MARK: - Interface enumeration

    /// True while this build asks the kernel for `kPinnedTunDevice`. Set once at
    /// startup from the persisted fallback flag (see `AppModel.pinnedTunDevice`).
    ///
    /// When it holds, a 198.18 utun under any *other* name belongs to a different
    /// proxy app and must never be reported as ours — not as a live TUN, and
    /// above all not as residue to tear down.
    ///
    /// 2026-11-17 审查：本枚举的缓存（tunCache）与该旗标原先是无隔离的
    /// nonisolated static，线程安全只靠「调用方恰好在 MainActor」的隐含约定。
    /// 现已把触碰这两个状态的全员（含读写函数）标注 @MainActor，把约定变成
    /// 编译期防护——mihomoTunInterface 内部有 await 挂起点，未来任何非主线程
    /// 调用方都会当场编译报错而不是埋下数据竞争。
    @MainActor static var pinnedDeviceActive = false

    // System-proxy bypass domains live in `Sources/XPC/HelperProtocol.swift` as
    // `kProxyBypassDomains` (single source of truth shared by the XPC Helper,
    // the local fallback, and the GUI-side reconcile). This enum previously
    // held a duplicate copy that could drift; it was unreferenced and has been
    // removed. Reference `kProxyBypassDomains` directly — it is visible here
    // without import (same app-target compilation module).

    /// Enumerate IPv4 interfaces via getifaddrs (no shell, no privileges).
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

    /// 局域网客户端会把 DNS/网关指向的那些地址：物理网卡的 IPv4。
    ///
    /// 只用于「这台机器对外暴露的 53 端口到底答不答」这种诊断——网关模式下
    /// mihomo 绑的是 `0.0.0.0:53`，任何一张物理网卡的地址都应该能解析。
    /// 排除环回与链路本地（169.254/16：DHCP 失败时的自配地址，客户端不会指向它）。
    static func lanIPv4Addresses() -> [String] {
        interfaces()
            .filter { $0.kind == .physical && $0.isUp }
            .flatMap(\.ipv4)
            .filter { !$0.hasPrefix("169.254.") }
    }

    /// 100.64.0.0/10 carrier-grade NAT (Tailscale).
    private static func isCGNAT(_ ip: String) -> Bool {
        let p = ip.split(separator: ".")
        guard p.count == 4, p[0] == "100", let o2 = Int(p[1]) else { return false }
        return o2 >= 64 && o2 <= 127
    }

    // MARK: - Route table parsing

    /// Full IPv4 route table scan (netstat -rn -f inet). Returns all entries.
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
                    // Skip header lines
                    if dest == "Destination" || dest == "Internet:" { continue }
                    // Not `cols.last`: rows with a trailing Expire column render
                    // it as `!` for link-local ARP entries, which produced `!`
                    // as the interface name. See `RouteTable.parse`.
                    guard let iface = RouteTable.parse(netstat: String(line)).first?.interface
                    else { continue }
                    rows.append(RouteEntry(dest: dest, gateway: gw, iface: iface, flags: flags))
                }
                return rows
            } catch { return [] }
        }.value
    }

    /// Routes touching utun interfaces only (used by the SD-WAN topology view).
    ///
    /// 口径是**全部** utun，不是「属于本 App 的 TUN」。唯一调用点
    /// `SdwanPage.rescan()` 的三处消费者（拓扑连线、网络接口拓扑、UTUN 路由表）
    /// 都按出口接口分组，同机 Tailscale/ZeroTier/Oray 的路由本来就该与本 App 的
    /// 并列展示，所以这里不做身份过滤。这不是归属结论：要回答「这条隧道是不是
    /// mihomo 的」必须用 `ownMihomoTunInterface()`（`conflictingRoutes()` 即如此）。
    static func tunRoutes() async -> [(dest: String, iface: String)] {
        let all = await allRoutes()
        return all.filter { $0.iface.hasPrefix("utun") }.map { ($0.dest, $0.iface) }
    }

    // MARK: - CIDR overlap detection

    /// Parse a macOS netstat destination string into (baseAddress as UInt32, prefixLength).
    /// Handles: "default" -> (0, 0), "100.64/10" -> abbreviated, "192.168.1.0/24" -> full,
    /// bare host IPs, and single-octet shorthand like "100/10".
    /// Delegates to `RouteTable` — the same parsing the privileged Helper uses
    /// when it decides whether a prefix is already routed. Two copies of the
    /// netstat abbreviation rule would be two chances to disagree about which
    /// prefix a route covers, and the Helper acts on that answer with
    /// `route add`/`route delete`.
    static func parseCIDR(_ dest: String) -> (UInt32, Int)? {
        RouteTable.parseCIDR(dest)
    }

    /// Canonical `a.b.c.d/len` form of a route-table destination, which prints
    /// abbreviated (`100.64/10`, `1`). Returns nil when unparseable.
    static func normalizedCIDR(_ dest: String) -> String? {
        RouteTable.normalizedCIDR(dest)
    }

    /// Returns true if CIDR `a` overlaps with CIDR `b` (either contains or is contained).
    /// Two CIDRs overlap iff one's network contains the other's network base address.
    static func cidrsOverlap(_ a: String, _ b: String) -> Bool {
        guard let (aBase, aLen) = parseCIDR(a),
              let (bBase, bLen) = parseCIDR(b) else { return false }
        // default route overlaps everything
        if aLen == 0 || bLen == 0 { return true }
        // Check if A's network contains B's base: apply A's mask to B's base
        let aMask: UInt32 = 0xFFFFFFFF << (32 - aLen)
        if (bBase & aMask) == (aBase & aMask) { return true }
        // Check if B's network contains A's base: apply B's mask to A's base
        let bMask: UInt32 = 0xFFFFFFFF << (32 - bLen)
        if (aBase & bMask) == (bBase & bMask) { return true }
        return false
    }

    // MARK: - Conflict detection

    /// A route that cannot shadow anything, and must therefore be kept out of
    /// the comparison entirely.
    ///
    /// Two kinds, both of which produced blanket false positives:
    ///
    ///  * The **default route** (prefix 0). Longest-prefix-match makes it the
    ///    least specific entry there is, so it never beats a peer's /10 or /24 —
    ///    yet `cidrsOverlap` reports a 0-length prefix as overlapping everything
    ///    and `tunPfx <= sdwanPfx` is trivially true, which flagged *every* peer
    ///    route the moment our own auto-route installed its default.
    ///  * **Scoped routes** (`RTF_IFSCOPE`, the `I` flag). These only apply to
    ///    traffic already bound to that interface. NetworkExtension VPNs install
    ///    a scoped default as a matter of course — Tailscale's macOS app does —
    ///    so treating it as a hijack accused a well-behaved peer of stealing the
    ///    default route it had explicitly declined to steal.
    private static func isNonShadowing(_ route: RouteEntry) -> Bool {
        if route.flags.contains("I") { return true }
        guard let (_, prefix) = parseCIDR(route.dest) else { return true }
        return prefix == 0
    }

    /// A peer route that cannot *be* shadowed, and is therefore not a finding.
    ///
    /// Scoped routes are symmetric: an entry that only applies to traffic already
    /// bound to its interface is unreachable by longest-prefix competition, so no
    /// prefix of ours can mask it. `isNonShadowing` was applied to our side only,
    /// which left the peer side reporting exactly this shape — observed live:
    /// Tailscale's scoped `255.255.255.255/32` announced as "被 TUN 240.0.0/4
    /// 遮蔽". Nothing was masked and nothing needed repairing.
    ///
    /// Link-only prefixes are excluded for a second, stronger reason: they are
    /// never a peer's to carry (see `PeerRouteGuard.linkOnlyPrefixes`). Listing
    /// one as a conflict invites the repair button to hand broadcast or multicast
    /// to a tunnel — the precise fault the guard exists to prevent.
    private static func isUnshadowable(_ route: RouteEntry) -> Bool {
        if route.flags.contains("I") { return true }
        guard let cidr = normalizedCIDR(route.dest) else { return true }
        return PeerRouteGuard.linkOnlyPrefixes.contains { RouteTable.overlaps(cidr, $0) }
    }

    /// A *foreign* tunnel holding the unscoped default route.
    ///
    /// This is the only form of "someone took the default route" worth
    /// reporting: not our own TUN (auto-route installs one by design — flagging
    /// it made the page accuse itself the instant TUN came up), and not a scoped
    /// default (see `isNonShadowing`).
    ///
    /// Nothing in this app can fix it either, which is the point of separating
    /// it: the remedy is on the other tunnel, and the "repair" that used to be
    /// offered here — turning our own `auto-route` off — left TUN up with no
    /// routes at all, i.e. no network.
    static func foreignDefaultRouteHolder() async -> String? {
        // Identity-strict: this asks "which *other* tunnel holds the default
        // route?". Answering with a foreign proxy's own tunnel would make it
        // compare that tunnel against itself and never report the real conflict.
        let mine = await ownMihomoTunInterface()
        return await allRoutes().first {
            $0.dest == "default"
                && $0.iface.hasPrefix("utun")
                && $0.iface != mine
                && !$0.flags.contains("I")
        }?.iface
    }

    /// Detect SD-WAN routes that are shadowed by mihomo TUN auto-route prefixes.
    /// Returns list of conflicts, each describing which SD-WAN route is masked.
    static func conflictingRoutes() async -> [RouteConflict] {
        let all = await allRoutes()
        let ifaces = interfaces()

        // Only *our* TUN. `kind == .proxyTun` matches any interface in the
        // shared 198.18 fake-ip space, so a co-resident proxy app's tunnel used
        // to be analysed as if it were ours — the page then blamed this app for
        // shadowing (10 phantom conflicts against Shadowrocket's utun8 while our
        // own TUN was switched off) and offered a repair that injects
        // `route-exclude-address` into mihomo, which cannot influence another
        // app's routes at all.
        let tunIfaceNames: Set<String> = await ownMihomoTunInterface().map { [$0] } ?? []
        // Identify SD-WAN interface names (Tailscale, ZeroTier, etc.)
        let sdwanIfaceNames = Set(ifaces.filter { $0.kind.sdwan }.map { $0.id })

        // Gather TUN routes
        let tunRoutes = all.filter { tunIfaceNames.contains($0.iface) }
        // Gather SD-WAN routes
        let sdwanRoutes = all.filter { sdwanIfaceNames.contains($0.iface) }

        var conflicts: [RouteConflict] = []
        for sdwan in sdwanRoutes where !isUnshadowable(sdwan) {
            for tun in tunRoutes where !isNonShadowing(tun) {
                if cidrsOverlap(sdwan.dest, tun.dest) {
                    // Check if TUN route would win (shorter prefix = wider, takes priority
                    // in a split-tunnel scenario where mihomo injects many /3-/32 aggregates)
                    if let (_, sdwanPfx) = parseCIDR(sdwan.dest),
                       let (_, tunPfx) = parseCIDR(tun.dest),
                       tunPfx <= sdwanPfx {
                        let conflict = RouteConflict(
                            sdwanRoute: sdwan.dest,
                            sdwanIface: sdwan.iface,
                            tunRoute: tun.dest,
                            tunIface: tun.iface
                        )
                        // Deduplicate by sdwanRoute+sdwanIface pair
                        if !conflicts.contains(where: { $0.sdwanRoute == conflict.sdwanRoute && $0.sdwanIface == conflict.sdwanIface }) {
                            conflicts.append(conflict)
                        }
                    }
                }
            }
        }
        return conflicts
    }

    // Peer-tunnel exclusion moved to `Coexistence` (Coexistence.swift), which
    // covers the DNS layer as well and tracks what it injected so entries can be
    // withdrawn. The helpers that used to live here also asserted 100.64.0.0/10
    // for *any* utun present, which mislabelled unrelated tunnels as Tailscale
    // and pulled real carrier-grade-NAT traffic out of the proxy.

    /// Check if mihomo's TUN interface actually exists by scanning for a utun
    /// with the fake-ip range (198.18.x.x / 198.19.x.x per `classify`).
    ///
    /// Beyond a bare 198.18 match, this arbitrates among *multiple* proxyTun
    /// candidates by consulting the route table. A live mihomo TUN (auto-route)
    /// always has route entries pointing at its utun (default / fake-ip range /
    /// split 0.0.0.0/1 + 128.0.0.0/1). A zombie utun — left behind after mihomo
    /// crashed or rebuilt onto a new utun, but whose 198.18 address lingers —
    /// has no routes. Returning the zombie would make callers believe TUN is
    /// healthy, pinning system DNS at 198.18.0.1 on a dead interface → total
    /// DNS blackout. So with multiple candidates we pick the one the route table
    /// actually references.
    ///
    /// Conservative by design: with a single candidate we trust it as-is
    /// (no route scan → no netstat fork on the common 3 s poll, and never risk
    /// tearing down a healthy TUN on an API hiccup). With multiple candidates
    /// but no route evidence either way (e.g. netstat failed), we fall back to
    /// the first candidate rather than return nil — prefer a missed teardown
    /// this tick to wrongly declaring the interface gone.
    /// - Parameter maxAge: Cache tolerance. The default suits the periodic
    ///   health polls; the TUN bring-up wait loop passes a near-zero value so a
    ///   cached negative from just before the utun appeared doesn't stall the
    ///   enable flow ~1.5s (nil results are cached like any other).
    @MainActor static func mihomoTunInterface(maxAge: TimeInterval = 1.5) async -> String? {
        // Short TTL cache: refreshConfigs used to call this every 3s; even after
        // poll layering, verify paths can still stack. 1.5s is well under the
        // health-check period and avoids repeated getifaddrs/route forks.
        if let cached = tunCache, Date().timeIntervalSince(cached.at) < maxAge {
            return cached.name
        }
        let name = await mihomoTunInterfaceUncached()
        tunCache = (name, Date())
        return name
    }

    @MainActor private static var tunCache: (name: String?, at: Date)?

    /// Synchronous sibling of `mihomoTunInterface()` for callers that cannot
    /// await — notably `AppModel.tunnelDNSAddress()`, which is a plain `-> String`
    /// used at several decision points.
    ///
    /// Deliberately bypasses the 1.5 s `tunCache`: the whole point of the caller is
    /// to read the address the interface holds *now*, and a cached name from just
    /// before a bring-up would hand back stale interface state. `interfaces()` is
    /// one `getifaddrs` call with no fork, so the cost is acceptable at these
    /// call sites (config reconcile, TUN enable, health probe) — none of which are
    /// per-packet.
    ///
    /// Identity rule mirrors `mihomoTunInterfaceUncached()`: prefer the pinned
    /// device name, then the sole 198.18 candidate.
    @MainActor static func mihomoTunInterfaceSync() -> String? {
        let candidates = interfaces().filter { $0.kind == .proxyTun }
        if candidates.isEmpty { return nil }
        if pinnedDeviceActive, let exact = candidates.first(where: { $0.id == kPinnedTunDevice }) {
            return exact.id
        }
        return candidates.first?.id
    }

    /// Which interface the kernel would actually send traffic for `ip` out of.
    ///
    /// Synchronous and fork-free: a single `RTM_GET` round-trip on the kernel's
    /// routing socket (PF_ROUTE). The existing `routeTargetInterface(_:)` answers
    /// the same question but forks `/sbin/route` and is `async`, which cannot be
    /// used from the plain-`String` decision points that need this.
    ///
    /// The request must carry `rtm_addrs = RTA_DST`; with `rtm_addrs` left at 0
    /// Darwin returns nothing at all for every address (verified — all-nil
    /// results, which looks deceptively like "no route").
    ///
    /// Measured 2026-10-09 on a live tunnel, which is why this exists at all:
    ///   TUN up   → 198.18.0.0 → utun100, 198.18.0.1 → utun100
    ///   TUN down → 198.18.0.0 → en0,     198.18.0.1 → en0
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

    /// Map a kernel interface index to its BSD name via `getifaddrs` AF_LINK rows.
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

    /// Drop the cached interface lookup so the next `mihomoTunInterface()` does
    /// real work. Needed before a *decisive* re-check: a negative result is
    /// cached like any other, so a reconcile that runs within the TTL after a
    /// failed wait would just re-read that `nil` and reach the same verdict —
    /// which made the post-PATCH retry in `applyTUNState` a guaranteed no-op.
    @MainActor static func invalidateTunCache() { tunCache = nil }

    /// Identity-strict variant of `mihomoTunInterface()`: returns our tunnel
    /// **only** when it answers to the pinned device name.
    ///
    /// `mihomoTunInterface()` answers a liveness question ("is a mihomo TUN up?")
    /// and deliberately tolerates a kernel that renamed the device, because
    /// treating that as "missing" makes the auto-teardown sites disable a working
    /// tunnel. But some callers ask an *ownership* question instead — "is this
    /// 198.18 interface mine?" — and for those, a foreign proxy's tunnel must
    /// never be claimed:
    ///
    ///   • `conflictingRoutes()` blamed this app for shadowing routes when the
    ///     tunnel it was analysing belonged to Shadowrocket (10 phantom conflicts
    ///     while our own TUN was off) and offered a repair that injects
    ///     `route-exclude-address` into mihomo — which cannot influence another
    ///     app's routes at all.
    ///   • zombie/residue sweeps must not tear down a co-resident VPN's tunnel.
    ///
    /// Falls back to the sole candidate only when the pin is *not* active, i.e.
    /// when there is no name to be strict about.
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
        // With the device name pinned, identity is exact: our TUN is the one
        // called `kPinnedTunDevice`.
        if pinnedDeviceActive, let exact = candidates.first(where: { $0.id == kPinnedTunDevice }) {
            return exact.id
        }
        // The pin did not hold for this bring-up. Reporting the tunnel missing
        // here is *destructive*: every caller reads nil as liveness, and the two
        // auto-teardown sites (`refreshConfigs` B10, the 30 s `verifyTUNConfig`
        // probe) answer an absent tunnel by disabling a working one.
        //
        // Reproduced on this machine: with `device` unset, mihomo brought up a
        // fully healthy tunnel as `utun10` (ICMP 0% loss, DNS NOERROR), yet the
        // pinned lookup returned nil, so the app declared "TUN 接口丢失（可能与
        // 其他 utun 服务冲突）" and tore down a working tunnel. A kernel that
        // ignores or renames the device is not a conflict — the tunnel exists and
        // carries traffic.
        //
        // So fall through to the ordinary heuristics below rather than returning
        // nil. Identity stays strict exactly where it matters: `upDetachedMihomoTun`
        // (zombie residue) and the foreign-tunnel teardown decisions remain
        // name-gated, so a co-resident proxy's 198.18 utun is never claimed as
        // ours nor swept. Only the "is our TUN alive?" answer loosens.
        // (When several 198.18 utuns exist and none is ours we still cannot tell
        // which is ours, so the conservative paths below keep returning nil.)
        if candidates.count == 1 {
            // Single candidate — historically trusted as-is to avoid a netstat
            // fork on the common 3 s poll and to never wrongly tear down a healthy
            // TUN on an API hiccup (see the doc comment above).
            //
            // BUT: a zombie utun whose 198.18 address lingers after mihomo died,
            // with no other proxyTun candidate present, would be returned here
            // and pin system DNS at 198.18.0.1 on a dead interface → total DNS
            // blackout that no auto-teardown path would self-heal.
            //
            // Cheap conservative check before trusting it: `route -n get` the
            // fake-ip gateway 198.18.0.1 — a live mihomo TUN (auto-route) always
            // resolves it through its own utun. Require BOTH route divergence
            // (route-get's interface != the candidate) AND the candidate's flags
            // already down (IFF_UP/IFF_RUNNING cleared) before declaring it a
            // zombie. The dual criteria sidesteps the TUN-just-enabled race
            // window (route not yet injected but interface still up → still
            // trusted) and keeps the worst-case behavior "miss a teardown this
            // tick" rather than "wrongly tear down".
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

    /// True if a proxyTun utun bearing a mihomo 198.18/198.19 address still
    /// exists in the interface table but is already DOWN (IFF_UP/IFF_RUNNING
    /// cleared) — i.e. the zombie residue `mihomoTunInterface` would have
    /// declared gone. Synchronous (no fork): relies only on `interfaces()`'s
    /// getifaddrs flags. Used by the auto-teardown paths as the gate for the
    /// XPC `cleanupTUNResidual` fallback — so the privilege-required physical
    /// teardown (ifconfig down + delete IP + route flush) only fires when there
    /// is an actual residual mihomo utun to neutralize, never when a healthy
    /// TUN simply went away cleanly. This keeps the 198.18.x shared-address
    /// space safe for co-resident VPN apps (Shadowrocket etc.) that keep their
    /// own utun UP.
    /// Deliberately *not* gated on `kPinnedTunDevice`, unlike the live-interface
    /// lookup above. A co-resident proxy's TUN is UP while that app is using it,
    /// so it never matches here anyway — but our own residue from a build that
    /// predates the pin does, and that is precisely the case this self-heal
    /// exists for (a downed 198.18 utun leaves the system resolver pinned at
    /// 198.18.0.1 → total DNS blackout). Name-gating would trade a real recovery
    /// for a conflict that cannot occur.
    static func hasDownedMihomoTun() -> Bool {
        interfaces().contains { $0.kind == .proxyTun && !$0.isUp }
    }

    /// The mirror image of `hasDownedMihomoTun`: the pinned mihomo TUN device
    /// is still **UP and still owns routes** while TUN is logically off — the
    /// 2026-09-16 self-loop shape (`tun.enable: false`, yet `utun100` UP with
    /// 211 auto-route splits, the kernel re-injecting its own DIRECT output
    /// through the tunnel and inflating one connection to 10.8 TB of phantom
    /// bytes). A downed residue black-holes DNS; an UP residue actively
    /// *steals* traffic, and no existing guard sees it because every TUN
    /// watchdog is gated on `tunOn`.
    ///
    /// Identity is strict by design: pinned device name only. A co-resident
    /// proxy sharing the fake-ip range is UP while it is working, and it must
    /// never be the answer to this question — so when the pin is not active
    /// (older/fallback naming), return nil and let the data-plane probe own
    /// the config-on half of the problem. Requiring at least one route to
    /// point at the interface keeps a momentarily-route-less bring-up/down
    /// window out of scope: nothing is being diverted yet.
    @MainActor static func upDetachedMihomoTun() async -> String? {
        guard pinnedDeviceActive else { return nil }
        guard let iface = interfaces().first(where: {
            $0.kind == .proxyTun && $0.isUp && $0.id == kPinnedTunDevice
        }) else { return nil }
        let routes = await allRoutes()
        return routes.contains { $0.iface == iface.id } ? iface.id : nil
    }

    /// Resolve which interface the kernel routes `ip` through, via a read-only
    /// non-privileged `route -n get <ip>`. Returns the BSD interface name from the
    /// `interface:` line, or nil if route-get fails / the line is absent. Mirrors
    /// the parsing in `EngineControl.defaultInterface()`, kept here in NetScanner so
    /// the TUN-health probe stays self-contained.
    /// Internal (was private): `handleTUNLoopTrip` uses it as the route
    /// forensics step that separates a self-loop from a real push-heavy
    /// download — same question, one fork, one owner.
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
    // -2 is the peer-only tailscale sentinel (see TailscaleLatency). It is not
    // a measured RTT and must not render as a red dash.
    if ms == TailscaleLatency.peerOnlySentinel { return "对等" }
    return ms > 0 ? "\(ms)" : "—"
}
func delayColor(_ ms: Int) -> Color {
    if ms == TailscaleLatency.peerOnlySentinel { return DS.Palette.info }
    return ms <= 0 ? .secondary : ms < 100 ? DS.Palette.ok : ms < 250 ? DS.Palette.warn : DS.Palette.error
}
/// Text-safe latency color. Dots/lines keep the vivid `delayColor`; labels use
/// the darker semantic variants that clear body-text contrast on Light surfaces.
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
        case 3: // RGB (12-bit)
            (a, r, g, b) = (255, (int >> 8) * 17, (int >> 4 & 0xF) * 17, (int & 0xF) * 17)
        case 6: // RGB (24-bit)
            (a, r, g, b) = (255, int >> 16, int >> 8 & 0xFF, int & 0xFF)
        case 8: // ARGB (32-bit)
            (a, r, g, b) = (int >> 24, int >> 16 & 0xFF, int >> 8 & 0xFF, int & 0xFF)
        default:
            (a, r, g, b) = (1, 1, 1, 0)
        }
        self.init(.sRGB, red: Double(r) / 255, green: Double(g) / 255, blue: Double(b) / 255, opacity: Double(a) / 255)
    }
}
