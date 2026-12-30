import Foundation

// MARK: - TUN coexistence
//
// mihomo's TUN takes over routing and DNS wholesale, so every other utun
// (Tailscale, ZeroTier, WireGuard, a corporate VPN) needs two things carved out:
// its prefixes in `tun.route-exclude-address`, and its domains in
// `dns.fake-ip-filter` plus its own resolver in `dns.nameserver-policy`.
// Without the DNS half, raw-IP access works while hostnames resolve to 198.18.x.

/// A non-mihomo virtual network sharing the machine, and what mihomo must yield
/// to it.
struct CoexistencePeer: Equatable {
    let id: String
    let displayName: String
    var interfaces: [String] = []
    /// CIDRs that must bypass TUN auto-route.
    var routeExcludes: [String] = []
    /// CIDR → owning interface. The privileged helper installs real static routes
    /// and needs the exact interface once a peer spans more than one utun.
    var routeOwners: [String: String] = [:]
    /// Must not be fake-ip'd. Always `+.`-prefixed for suffix matching.
    var dnsDomains: [String] = []
    var dnsResolvers: [String] = []
    /// 接口 → 该接口当前的 IPv4 地址。`routeOwners` 看不出接口地址变了：
    /// Tailscale 换节点后，静态路由若仍绑在旧地址上，所有 100.x 连接都会
    /// 报 `EADDRNOTAVAIL`。
    var interfaceAddresses: [String: [String]] = [:]
}

/// The concrete config deltas a set of peers requires.
struct CoexistencePlan: Equatable {
    var routeExcludes: [String] = []
    var fakeIPFilters: [String] = []
    var nameserverPolicy: [String: [String]] = [:]
    var peerNames: [String] = []

    var isEmpty: Bool {
        routeExcludes.isEmpty && fakeIPFilters.isEmpty && nameserverPolicy.isEmpty
    }

    var peerSummary: String {
        peerNames.isEmpty ? "无" : peerNames.joined(separator: "、")
    }

    /// Human-readable description of the DNS changes this plan wants.
    ///
    /// Reported rather than applied: `PATCH /configs` answers 204 for a `dns` body
    /// and then ignores it, and `GET /configs` returns an empty `dns` object, so a
    /// merge would overwrite the user's entries blindly. Rewriting config.yaml and
    /// reloading works, but drops in-flight connections and must not be implicit.
    var dnsAdvice: [String] {
        guard !fakeIPFilters.isEmpty || !nameserverPolicy.isEmpty else { return [] }
        var lines: [String] = []
        if !fakeIPFilters.isEmpty {
            lines.append("dns.fake-ip-filter 建议包含：\(fakeIPFilters.joined(separator: "、"))")
        }
        for (domain, resolvers) in nameserverPolicy.sorted(by: { $0.key < $1.key }) {
            lines.append("dns.nameserver-policy[\(domain)] 建议指向：\(resolvers.joined(separator: "、"))")
        }
        return lines
    }
}

enum Coexistence {

    // MARK: Vendor registry

    /// Knowledge a scan cannot recover: domain suffixes and resolvers.
    /// Route prefixes are listed only where the vendor's fixed allocation may
    /// not yet be in the route table when we look.
    struct Vendor {
        let id: String
        let displayName: String
        /// Daemon process names that prove this vendor is running. A matching IP
        /// range alone is not proof: 100.64/10 is carrier-grade NAT and a real ISP
        /// can hand it out.
        let processNames: [String]
        let matchesIP: (String) -> Bool
        let routeExcludes: [String]
        let dnsDomains: [String]
        let dnsResolvers: [String]
    }

    static let knownVendors: [Vendor] = [
        Vendor(
            id: "tailscale",
            displayName: "Tailscale",
            processNames: ["tailscaled", "Tailscale"],
            matchesIP: isCGNAT,
            // 100.64/10 is the tailnet; 100.100.100.100 is MagicDNS.
            routeExcludes: ["100.64.0.0/10", "100.100.100.100/32"],
            // Tailscale names are `<host>.<tailnet>.ts.net`, two labels before
            // the suffix, so a single-label `*.ts.net` never matches them.
            dnsDomains: ["+.ts.net"],
            dnsResolvers: ["100.100.100.100"]
        ),
        Vendor(
            id: "zerotier",
            displayName: "ZeroTier",
            processNames: ["zerotier-one", "ZeroTier"],
            matchesIP: { $0.hasPrefix("10.147.") },
            routeExcludes: ["10.147.0.0/16"],
            dnsDomains: [],
            dnsResolvers: []
        ),
        Vendor(
            id: "warp",
            displayName: "Cloudflare WARP",
            processNames: ["warp-svc", "CloudflareWARP"],
            matchesIP: { $0.hasPrefix("172.16.0.") },
            routeExcludes: [],
            dnsDomains: [],
            dnsResolvers: []
        ),
        Vendor(
            id: "wireguard",
            displayName: "WireGuard",
            processNames: ["wireguard-go", "wg-quick", "WireGuard"],
            matchesIP: { _ in false },
            routeExcludes: [],
            dnsDomains: [],
            dnsResolvers: []
        )
    ]

    static func isCGNAT(_ ip: String) -> Bool {
        let p = ip.split(separator: ".")
        guard p.count == 4, p[0] == "100", let o2 = Int(p[1]) else { return false }
        return o2 >= 64 && o2 <= 127
    }

    // MARK: Detection

    /// Identify every non-mihomo tunnel currently on the machine.
    ///
    ///   1. running daemon + matching interface IP  → named vendor, full plan
    ///   2. route-table footprint                   → generic peer, routes only
    static func detect() async -> [CoexistencePeer] {
        let ifaces = NetScanner.interfaces()
        let foreign = ifaces.filter { $0.id.hasPrefix("utun") && $0.kind != .proxyTun }
        guard !foreign.isEmpty else { return [] }

        let running = await runningProcessNames()
        // A peer may not claim subnets the machine is physically attached to.
        // This uses the same helper the privileged side enforces with, so what is
        // *asked* for and what gets *installed* cannot disagree.
        let localSubnets = PeerRouteGuard.localAttachedSubnets()
        let ownedRoutes = await routesByInterface(Set(foreign.map { $0.id }),
                                                  localSubnets: localSubnets)

        var peers: [String: CoexistencePeer] = [:]

        for iface in foreign {
            // macOS constantly creates and destroys its own utuns (iCloud Private
            // Relay, Wi-Fi Calling, Handoff) that carry no IPv4 address or route.
            // They can never contribute an exclusion and would only add phantom
            // peers. Widen this gate if detection becomes IPv6-aware.
            let ownsRoutes = !(ownedRoutes[iface.id] ?? []).isEmpty
            guard !iface.ipv4.isEmpty || ownsRoutes else { continue }

            let vendor = knownVendors.first { v in
                v.processNames.contains(where: running.contains)
                    && iface.ipv4.contains(where: v.matchesIP)
            }

            let key = vendor?.id ?? iface.id
            var peer = peers[key] ?? CoexistencePeer(
                id: key,
                displayName: vendor?.displayName ?? "虚拟接口 \(iface.id)"
            )
            peer.interfaces.append(iface.id)
            peer.interfaceAddresses[iface.id] = iface.ipv4.sorted()

            // Guard the routing half only. `routeOwners` becomes a real `route
            // add -interface utunN`, so multicast, broadcast and the local LAN
            // must never appear in it. They do belong in `routeExcludes` ("do
            // not pull this into the proxy TUN"): filtering that too lets
            // mihomo's own auto-route swallow multicast.
            func claim(_ cidr: String) {
                peer.routeExcludes.append(cidr)
                guard !PeerRouteGuard.isForbidden(cidr, localSubnets: localSubnets) else { return }
                peer.routeOwners[cidr] = iface.id
            }

            for ip in iface.ipv4 { claim("\(ip)/32") }
            for cidr in ownedRoutes[iface.id] ?? [] { claim(cidr) }

            if let v = vendor {
                for cidr in v.routeExcludes { claim(cidr) }
                peer.dnsDomains.append(contentsOf: v.dnsDomains)
                // Bind each resolver to the peer's own interface. TUN enable pins
                // mihomo's egress to the physical NIC via `interface-name`, so an
                // unqualified `100.100.100.100` is dialled from en0 and times out.
                // mihomo's `<server>#<interface>` form dials it on the right link.
                peer.dnsResolvers.append(contentsOf: v.dnsResolvers.map { "\($0)#\(iface.id)" })
            }
            peers[key] = peer
        }

        return peers.values
            .map { p in
                var p = p
                p.routeExcludes = Array(Set(p.routeExcludes)).sorted()
                p.dnsDomains = Array(Set(p.dnsDomains)).sorted()
                p.dnsResolvers = Array(Set(p.dnsResolvers)).sorted()
                return p
            }
            .sorted { $0.id < $1.id }
    }

    /// Every surviving entry can be installed by the privileged helper as a real,
    /// unscoped static route into the peer's interface, so these are refused:
    ///  * `default`: a peer claiming it is a conflict to report, not to accept.
    ///  * Interface-scoped routes (the `I` flag): they carry nothing globally, and
    ///    re-installing one unscoped hijacks that traffic, e.g. the machine's LAN.
    ///  * Link-only prefixes and directly attached subnets.
    private static func routesByInterface(_ ifaceNames: Set<String>,
                                          localSubnets: [String]) async -> [String: [String]] {
        var out: [String: [String]] = [:]
        for route in await NetScanner.allRoutes() where ifaceNames.contains(route.iface) {
            guard route.dest != "default", !route.dest.contains("0.0.0.0/0") else { continue }
            guard !route.flags.contains("I") else { continue }
            guard let cidr = NetScanner.normalizedCIDR(route.dest) else { continue }
            guard !PeerRouteGuard.isForbidden(cidr, localSubnets: localSubnets) else { continue }
            out[route.iface, default: []].append(cidr)
        }
        return out
    }

    private static func runningProcessNames() async -> Set<String> {
        await Task.detached(priority: .utility) {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/bin/ps")
            p.arguments = ["-axco", "command"]
            let pipe = Pipe(); p.standardOutput = pipe; p.standardError = Pipe()
            do { try p.run() } catch { return [] }
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            p.waitUntilExit()
            guard let out = String(data: data, encoding: .utf8) else { return [] }
            return Set(out.split(separator: "\n").map {
                $0.trimmingCharacters(in: .whitespaces)
            })
        }.value
    }

    // MARK: Planning

    /// Fold detected peers into the config deltas to apply. Pure.
    static func plan(_ peers: [CoexistencePeer]) -> CoexistencePlan {
        var plan = CoexistencePlan()
        var policy: [String: Set<String>] = [:]

        for peer in peers {
            plan.routeExcludes.append(contentsOf: peer.routeExcludes)
            plan.fakeIPFilters.append(contentsOf: peer.dnsDomains)
            guard !peer.dnsResolvers.isEmpty else { continue }
            for domain in peer.dnsDomains {
                policy[domain, default: []].formUnion(peer.dnsResolvers)
            }
        }

        plan.routeExcludes = Array(Set(plan.routeExcludes)).sorted()
        plan.fakeIPFilters = Array(Set(plan.fakeIPFilters)).sorted()
        plan.nameserverPolicy = policy.mapValues { $0.sorted() }
        plan.peerNames = peers.map(\.displayName).sorted()
        return plan
    }

    /// Flatten detected peers into the `CIDR → interface` map the privileged
    /// helper needs for real static routes.
    ///
    /// 两条隧道声明同一网段时首赢，「首」取自检测顺序而非仲裁，选错赢家就是
    /// 黑洞，`onConflict` 是留给排查的唯一线索。
    static func excludeRouteMap(_ peers: [CoexistencePeer],
                                onConflict: ((_ cidr: String, _ kept: String,
                                              _ droppedPeer: String, _ droppedIface: String) -> Void)? = nil) -> [String: String] {
        var acc = [String: String]()
        var winner = [String: String]()   // cidr → 首赢者 displayName（仅供冲突日志）
        for peer in peers {
            for (cidr, iface) in peer.routeOwners {
                guard let kept = acc[cidr] else {
                    acc[cidr] = iface
                    winner[cidr] = peer.displayName
                    continue
                }
                if kept != iface {
                    onConflict?(cidr, "\(winner[cidr] ?? "?")→\(kept)", peer.displayName, iface)
                }
            }
        }
        return acc
    }

    // MARK: Peer interface addresses

    static func peerAddressSnapshot(_ peers: [CoexistencePeer]) -> PeerAddressSnapshot {
        var snap = PeerAddressSnapshot()
        for peer in peers where !peer.interfaceAddresses.isEmpty {
            snap.byPeer[peer.id] = peer.interfaceAddresses
        }
        return snap
    }

    // MARK: Route-table drift

    /// One prefix whose actual carrier disagrees with the coexistence plan.
    ///
    /// `fingerprint(plan)` cannot see this: mihomo re-runs `auto-route` every time
    /// its TUN is rebuilt and swallows peer prefixes again while the set of peers
    /// stays the same. Only reading the route table reveals it.
    struct RouteDrift: Equatable, Identifiable {
        let inner: RouteTable.Drift
        var id: String { inner.cidr }
        var cidr: String { inner.cidr }
        var expected: String { inner.expected }

        var describe: String {
            switch inner.kind {
            case .hijackedByOurTun:
                return "\(inner.cidr) 被本机 TUN（\(inner.actual ?? "?")）抢占，应由 \(inner.expected) 承载"
            case .missing:
                return "\(inner.cidr) 无任何路由承载，应由 \(inner.expected) 承载"
            }
        }
    }

    /// Compare the plan's route ownership against the live table. Needs no
    /// privileges and no XPC connection, so it is cheap enough to run on a timer.
    static func auditRoutes(expected: [String: String]) -> [RouteDrift] {
        guard let table = RouteTable.currentOrNil() else { return [] }
        return RouteTable.drift(expected: expected, in: table)
            .map(RouteDrift.init)
    }

    // MARK: Advertised-but-absent peer subnets

    /// A subnet a peer tunnel says it carries, paired with what the local route
    /// table does about it. Route-table harvesting cannot see a missing subnet
    /// route: it looks identical to a peer that never advertised anything.
    struct PeerSubnetGap: Equatable, Identifiable {
        let cidr: String
        let peer: String
        /// nil when there is no matching route at all.
        let routedVia: String?
        let expected: String
        var id: String { cidr }
        var isMissing: Bool { routedVia == nil }
    }

    /// Subnets the tailnet advertises whose local route is missing or points
    /// somewhere other than Tailscale's own interface.
    ///
    /// Diagnostic only, never fed into `routeExcludes` or auto-installed. Excluding
    /// a prefix Tailscale is not carrying would send it out the physical NIC, and
    /// installing the route would duplicate what tailscaled manages.
    static func tailscaleSubnetGaps(interfaces: [NetIface],
                                    routes: [RouteEntry]) async -> [PeerSubnetGap] {
        guard let tsIface = interfaces.first(where: { $0.kind == .tailscale })?.id,
              let advertised = await tailscaleAdvertisedRoutes(), !advertised.isEmpty
        else { return [] }

        return advertised.compactMap { (cidr, peer) -> PeerSubnetGap? in
            let carrier = routes.first { r in
                NetScanner.normalizedCIDR(r.dest) == cidr && r.iface == tsIface
            }
            guard carrier == nil else { return nil }
            let other = routes.first { NetScanner.normalizedCIDR($0.dest) == cidr }
            return PeerSubnetGap(cidr: cidr, peer: peer,
                                 routedVia: other?.iface, expected: tsIface)
        }
        .sorted { $0.cidr < $1.cidr }
    }

    /// `(prefix, peer hostname)` for every subnet route the tailnet says is
    /// reachable, read from `tailscale status --json`.
    ///
    /// Returns nil, distinct from empty, when the CLI is absent or the daemon is
    /// not running, so callers can tell "advertises nothing" from "cannot ask".
    static func tailscaleAdvertisedRoutes() async -> [(cidr: String, peer: String)]? {
        guard let out = await runTailscale(["status", "--json"]),
              let root = try? JSONSerialization.jsonObject(with: out) as? [String: Any],
              let peers = root["Peer"] as? [String: Any] else { return nil }

        var result: [(String, String)] = []
        for value in peers.values {
            guard let peer = value as? [String: Any],
                  // PrimaryRoutes = subnet routes this peer is the elected carrier
                  // for. Non-primary advertisements would be false alarms.
                  let primary = peer["PrimaryRoutes"] as? [String] else { continue }
            let name = (peer["HostName"] as? String) ?? "未知节点"
            for cidr in primary where !cidr.contains(":") {   // IPv4 only for now
                result.append((cidr, name))
            }
        }
        return result
    }

    // MARK: Tailscale subnet-route repair

    /// Whether the local tailscaled accepts subnet routes (`--accept-routes`),
    /// read from `tailscale debug prefs`' `RouteAll`.
    ///
    /// nil = cannot ask, a distinct state from "off", so the UI never offers a
    /// repair it cannot justify.
    static func tailscaleAcceptsRoutes() async -> Bool? {
        guard let out = await runTailscale(["debug", "prefs"]) else { return nil }
        return TailscaleSubnetRouting.acceptsRoutes(inPrefsJSON: out)
    }

    /// Only flips tailscaled's own setting. Installing the routes is its job: a
    /// locally added route would be overwritten the next time it reconciles.
    /// The table update lands seconds after this returns, so callers rescan.
    static func setTailscaleAcceptRoutes(_ enabled: Bool) async -> Bool {
        let out = await runTailscale(["set", enabled ? "--accept-routes" : "--accept-routes=false"])
        return out != nil
    }

    /// CLI candidates: App Store/pkg builds ship the binary inside the bundle,
    /// Homebrew puts it on PATH.
    private static func tailscaleCLI() -> String? {
        [
            "/Applications/Tailscale.app/Contents/MacOS/Tailscale",
            "/usr/local/bin/tailscale",
            "/opt/homebrew/bin/tailscale"
        ].first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    private static func runTailscale(_ arguments: [String]) async -> Data? {
        guard let cli = tailscaleCLI() else { return nil }
        return await Task.detached(priority: .utility) {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: cli)
            p.arguments = arguments
            let pipe = Pipe(); p.standardOutput = pipe; p.standardError = Pipe()
            do { try p.run() } catch { return nil }
            let d = pipe.fileHandleForReading.readDataToEndOfFile()
            p.waitUntilExit()
            return p.terminationStatus == 0 ? d : nil
        }.value
    }

    // MARK: DNS resolver interface pinning

    /// A resolver whose `#interface` suffix in config.yaml no longer names the
    /// interface its peer is on. BSD hands out utun indices in creation order, so
    /// a hand-written `100.100.100.100#utun0` goes stale and every lookup for that
    /// peer times out.
    /// Repaired only on an explicit user action, because the repair rewrites
    /// config.yaml and reloads, which drops in-flight connections.
    struct ResolverDrift: Equatable, Identifiable {
        let resolver: String
        let from: String
        let to: String
        var id: String { resolver }
    }

    /// resolver address → interface it must be dialled on, read back out of the
    /// plan so file repair and runtime planning cannot disagree.
    static func resolverInterfaces(_ plan: CoexistencePlan) -> [String: String] {
        var out: [String: String] = [:]
        for entry in plan.nameserverPolicy.values.flatMap({ $0 }) {
            let parts = entry.split(separator: "#", maxSplits: 1)
            guard parts.count == 2 else { continue }
            out[String(parts[0])] = String(parts[1])
        }
        return out
    }

    /// Bindings on disk that point at the wrong interface. Resolvers with no
    /// detected peer are left alone: rewriting a pin for a VPN that is merely
    /// disconnected would destroy the correct value.
    static func resolverDrift(configured: [(resolver: String, iface: String)],
                              desired: [String: String]) -> [ResolverDrift] {
        var seen = Set<String>()
        return configured.compactMap { binding in
            guard let want = desired[binding.resolver], want != binding.iface,
                  seen.insert(binding.resolver).inserted else { return nil }
            return ResolverDrift(resolver: binding.resolver, from: binding.iface, to: want)
        }
    }

    /// Stable digest of a plan. Callers compare it against the last applied value
    /// to decide whether a PATCH is needed.
    ///
    /// 解析器的 `#utunN` 后缀不入指纹：utun 序号会随睡眠唤醒和隧道重建漂移，
    /// 入指纹会让每次换号都触发整块 `tun` PATCH 和全量路由重装，而 mihomo
    /// 本来就忽略运行时的 `dns` PATCH。
    static func fingerprint(_ plan: CoexistencePlan) -> String {
        let policy = plan.nameserverPolicy
            .sorted { $0.key < $1.key }
            .map { "\($0.key)=\(CoexistenceProvenance.resolverIdentity($0.value).joined(separator: ","))" }
            .joined(separator: ";")
        return [
            plan.routeExcludes.joined(separator: ","),
            plan.fakeIPFilters.joined(separator: ","),
            policy
        ].joined(separator: "|")
    }

    // MARK: Provenance-tracked merge

    static func mergePreservingUserEntries(field: String, desired: [String], in existing: [String]) -> [String] {
        CoexistenceProvenance.mergePreservingUserEntries(field: field, desired: desired, in: existing)
    }
    static func isProtectiveExclusion(_ cidr: String) -> Bool {
        CoexistenceProvenance.isProtectiveExclusion(cidr)
    }
    static func newlyInjected(desired: [String], existingBefore: [String]) -> [String] {
        CoexistenceProvenance.newlyInjected(desired: desired, existingBefore: existingBefore)
    }
    static func injectedRecord(_ field: String) -> [String] {
        CoexistenceProvenance.injectedRecord(field)
    }
    static func commitProvenance(field: String, injected: [String]) {
        CoexistenceProvenance.commitProvenance(field: field, injected: injected)
    }
    static func withdraw(field: String, from existing: [String]) -> [String] {
        CoexistenceProvenance.withdraw(field: field, from: existing)
    }
}
