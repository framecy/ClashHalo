import Foundation
import Darwin
import CryptoKit

/// Single source of truth for the privileged helper version, compiled into
/// both the Helper binary and the main app so the two cannot drift.
/// An installed Helper is only replaced when the version compares higher, so a
/// Helper-side fix that ships without a bump never reaches existing installs.
public let kSharedHelperVersion = "1.0.37"

// MARK: - Helper client trust requirement

/// Environment key the GUI writes into the LaunchDaemon plist. The Helper reads
/// it at startup and requires the signed client to carry this Team ID. Local
/// ad-hoc builds omit it and keep the identifier-only requirement (dev only).
public let kClashHaloTeamIDEnvKey = "CLASHHALO_TEAM_ID"

/// Build one requirement string for both `SMAuthorizedClients` and the runtime
/// `SecCodeCheckValidity` check, so the two cannot drift apart.
public func helperClientRequirement(teamID: String?) -> String {
    let identifier = "identifier \"com.clashhalo.app\""
    guard let raw = teamID?.trimmingCharacters(in: .whitespacesAndNewlines),
          !raw.isEmpty,
          raw.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber) }) else {
        return identifier
    }
    return "anchor apple generic and \(identifier) and certificate leaf[subject.OU] = \"\(raw)\""
}

/// True when the requirement pins Apple's anchor and a Team ID. Decides whether
/// the Helper refuses legacy install roots such as /Volumes.
public func helperRequirementIsHardened(_ requirement: String) -> Bool {
    requirement.contains("anchor apple generic")
        && requirement.contains("certificate leaf[subject.OU]")
}

/// The utun name mihomo is asked to take. Shared with the Helper so it can tell
/// a route our own TUN grabbed (ours to correct) from one another tunnel owns
/// (never ours to touch).
public let kPinnedTunDevice = "utun100"

/// Reads the kernel routing table precisely enough to tell "this prefix is
/// routed" from "something answers for an address inside it".
///
/// `route -n get <addr>` answers as long as *any* route matches, including the
/// default route, so a reply is not proof that the prefix is installed. Every
/// check here compares the matched route's destination *and* mask.
public enum RouteTable {

    public struct Entry: Equatable {
        public let cidr: String
        public let interface: String
        public let flags: String
        public let gateway: String
        /// Scoped routes (`RTF_IFSCOPE`) only apply to traffic already bound to
        /// the interface, so they do not answer "what carries this prefix".
        public var isScoped: Bool { flags.contains("I") }
        /// Shape of a route installed as `route add -net X -interface utunN`: the
        /// Gateway column repeats the interface name. A tunnel's *own* routes name
        /// their link instead (`link#32`), so this decides whether a route was
        /// added by this app and is ours to withdraw.
        public var isInterfaceRoute: Bool { gateway == interface }
    }

    /// Parse `netstat -rn -f inet` into entries with canonical CIDRs.
    ///
    /// `route -n get` cannot replace this: for a route whose gateway is a link
    /// (`2/7 link#42 utun8`, the shape of a tunnel's auto-route aggregates) it
    /// answers `destination: default`, so an installed prefix looks absent.
    public static func parse(netstat output: String) -> [Entry] {
        output.split(separator: "\n").compactMap { line in
            let cols = line.split(whereSeparator: { $0 == " " || $0 == "\t" }).map(String.init)
            guard cols.count >= 4, cols[0] != "Destination", cols[0] != "Internet:",
                  let iface = interfaceColumn(cols), let cidr = normalizedCIDR(cols[0])
            else { return nil }
            return Entry(cidr: cidr, interface: iface, flags: cols[2], gateway: cols[1])
        }
    }

    /// Read the live IPv4 route table directly from the kernel via
    /// `sysctl(NET_RT_DUMP)`. Forking `netstat` instead can stall for 5 s while
    /// the route table is changing.
    /// Returns `nil` if the kernel query fails so callers skip auditing instead
    /// of treating a read failure as an empty routing table.
    public static func currentOrNil() -> [Entry]? {
        var mib: [Int32] = [CTL_NET, PF_ROUTE, 0, AF_INET, NET_RT_DUMP, 0]
        var needed = 0
        guard sysctl(&mib, 6, nil, &needed, nil, 0) == 0, needed > 0 else {
            NSLog("[ClashHalo] RouteTable.currentOrNil: sysctl size failed (errno=%d)", errno)
            return nil
        }
        var buf = [UInt8](repeating: 0, count: needed)
        guard sysctl(&mib, 6, &buf, &needed, nil, 0) == 0 else {
            NSLog("[ClashHalo] RouteTable.currentOrNil: sysctl data failed (errno=%d)", errno)
            return nil
        }

        let rtaxMax = 8
        let rtaxDst = 0
        let rtaxGateway = 1
        let rtaxNetmask = 2
        let rtfHost: Int32 = 0x4
        let rtfGateway: Int32 = 0x2
        let rtfStatic: Int32 = 0x800
        let rtfIfScope: Int32 = 0x1000000
        let rtfUp: Int32 = 0x1

        func roundUp(_ len: Int) -> Int {
            let size = MemoryLayout<UInt32>.size
            return len > 0 ? (1 + ((len - 1) | (size - 1))) : size
        }

        var entries = [Entry]()
        buf.withUnsafeBytes { raw in
            var offset = 0
            while offset + MemoryLayout<rt_msghdr>.size <= needed {
                let rtm = raw.load(fromByteOffset: offset, as: rt_msghdr.self)
                let msglen = Int(rtm.rtm_msglen)
                if msglen <= 0 || offset + msglen > needed { break }

                var saOffset = offset + MemoryLayout<rt_msghdr>.size
                var dstIP: UInt32?
                var maskIP: UInt32?
                var gatewayStr = ""

                for i in 0..<rtaxMax {
                    guard (rtm.rtm_addrs & (1 << i)) != 0 else { continue }
                    if saOffset + 2 > offset + msglen { break }
                    let saLen = Int(raw.load(fromByteOffset: saOffset, as: UInt8.self))
                    let saFamily = raw.load(fromByteOffset: saOffset + 1, as: UInt8.self)

                    if i == rtaxDst && saFamily == UInt8(AF_INET)
                        && saOffset + MemoryLayout<sockaddr_in>.size <= offset + msglen {
                        let sin = raw.load(fromByteOffset: saOffset, as: sockaddr_in.self)
                        dstIP = UInt32(bigEndian: sin.sin_addr.s_addr)
                    } else if i == rtaxNetmask && saOffset + 4 <= offset + msglen {
                        var bytes = [UInt8](repeating: 0, count: 4)
                        let copyLen = min(max(0, saLen - 4), 4)
                        for b in 0..<copyLen {
                            bytes[b] = raw.load(fromByteOffset: saOffset + 4 + b, as: UInt8.self)
                        }
                        maskIP = (UInt32(bytes[0]) << 24) | (UInt32(bytes[1]) << 16)
                            | (UInt32(bytes[2]) << 8) | UInt32(bytes[3])
                    } else if i == rtaxGateway {
                        if saFamily == UInt8(AF_INET)
                            && saOffset + MemoryLayout<sockaddr_in>.size <= offset + msglen {
                            let sin = raw.load(fromByteOffset: saOffset, as: sockaddr_in.self)
                            let ip = UInt32(bigEndian: sin.sin_addr.s_addr)
                            gatewayStr = "\((ip >> 24) & 0xFF).\((ip >> 16) & 0xFF).\((ip >> 8) & 0xFF).\(ip & 0xFF)"
                        } else if saFamily == UInt8(AF_LINK) && saOffset + 8 <= offset + msglen {
                            let sdlIndex = raw.load(fromByteOffset: saOffset + 2, as: UInt16.self)
                            let sdlNlen = Int(raw.load(fromByteOffset: saOffset + 5, as: UInt8.self))
                            if sdlNlen > 0 && saOffset + 8 + sdlNlen <= offset + msglen {
                                let nameBytes = (0..<sdlNlen).map {
                                    raw.load(fromByteOffset: saOffset + 8 + $0, as: UInt8.self)
                                }
                                gatewayStr = String(bytes: nameBytes, encoding: .utf8) ?? "link#\(sdlIndex)"
                            } else {
                                gatewayStr = "link#\(sdlIndex)"
                            }
                        }
                    }
                    saOffset += roundUp(saLen)
                }

                var ifBuf = [CChar](repeating: 0, count: Int(IF_NAMESIZE))
                let ifName = if_indextoname(UInt32(rtm.rtm_index), &ifBuf).map { String(cString: $0) } ?? ""

                if let dst = dstIP, !ifName.isEmpty {
                    let isHost = (rtm.rtm_flags & rtfHost) != 0
                    let prefixLen: Int
                    if isHost {
                        prefixLen = 32
                    } else if let m = maskIP {
                        prefixLen = m.nonzeroBitCount
                    } else {
                        prefixLen = 32
                    }
                    let base = prefixLen == 0 ? 0 : (dst & (0xFFFFFFFF << (32 - prefixLen)))
                    let cidr = "\((base >> 24) & 0xFF).\((base >> 16) & 0xFF).\((base >> 8) & 0xFF).\(base & 0xFF)/\(prefixLen)"

                    var flags = ""
                    if (rtm.rtm_flags & rtfUp) != 0 { flags.append("U") }
                    if (rtm.rtm_flags & rtfGateway) != 0 { flags.append("G") }
                    if isHost { flags.append("H") }
                    if (rtm.rtm_flags & rtfStatic) != 0 { flags.append("S") }
                    if (rtm.rtm_flags & rtfIfScope) != 0 { flags.append("I") }

                    entries.append(Entry(cidr: cidr, interface: ifName, flags: flags, gateway: gatewayStr))
                }
                offset += msglen
            }
        }
        return entries
    }

    public static func current() -> [Entry] {
        currentOrNil() ?? []
    }

    /// The `Netif` column. Not simply the last one: rows can carry a trailing
    /// `Expire` column that renders as `!` (`169.254 link#7 UCS en0 !`).
    /// The interface is the last token after the flags that contains a letter
    /// (rules out numeric expiry and IP gateways) and no `:` or `#` (rules out
    /// MAC and `link#N` gateways).
    private static func interfaceColumn(_ cols: [String]) -> String? {
        cols.dropFirst(3).last { token in
            token.rangeOfCharacter(from: .letters) != nil
                && !token.contains(":") && !token.contains("#")
        }
    }

    /// The interface carrying exactly `cidr`, nil when the table has no such
    /// entry. A wider route that merely covers the prefix is not a match.
    public static func interface(exactly cidr: String) -> String? {
        interface(exactly: cidr, in: current())
    }

    public static func interface(exactly cidr: String, in table: [Entry]) -> String? {
        guard let want = normalizedCIDR(cidr) else { return nil }
        return table.first { $0.cidr == want && !$0.isScoped }?.interface
    }

    /// `netstat` destination → canonical `a.b.c.d/len`.
    ///
    /// The destination is abbreviated to the octets its mask covers, and `/len`
    /// appears only when the mask is *not* the natural one for that many
    /// octets: `192.168.30` is `192.168.30.0/24`, `126` is `126.0.0.0/8`, while
    /// `100.64/10` states its own length. Four octets without a length are a host route.
    public static func normalizedCIDR(_ dest: String) -> String? {
        guard let (base, len) = parseCIDR(dest) else { return nil }
        let o = [(base >> 24) & 0xFF, (base >> 16) & 0xFF, (base >> 8) & 0xFF, base & 0xFF]
        return "\(o[0]).\(o[1]).\(o[2]).\(o[3])/\(len)"
    }

    /// `(network base, prefix length)` for a route-table destination or a plain
    /// CIDR. `default` → `(0, 0)`.
    public static func parseCIDR(_ dest: String) -> (UInt32, Int)? {
        if dest == "default" { return (0, 0) }
        let parts = dest.split(separator: "/", maxSplits: 1)
        let stated = parts.count == 2 ? Int(parts[1]) : nil
        let octets = parts[0].split(separator: ".").map(String.init)
        guard !octets.isEmpty, octets.count <= 4 else { return nil }
        let padded = octets + Array(repeating: "0", count: 4 - octets.count)
        guard let ip = ipToUInt32(padded.joined(separator: ".")) else { return nil }
        let len = stated ?? (octets.count < 4 ? octets.count * 8 : 32)
        guard (0...32).contains(len) else { return nil }
        let mask: UInt32 = len == 0 ? 0 : (0xFFFFFFFF << (32 - len))
        return (ip & mask, len)
    }

    private static func ipToUInt32(_ ip: String) -> UInt32? {
        let parts = ip.split(separator: ".").compactMap { UInt32($0) }
        guard parts.count == 4, parts.allSatisfy({ $0 <= 255 }) else { return nil }
        return (parts[0] << 24) | (parts[1] << 16) | (parts[2] << 8) | parts[3]
    }

    /// A prefix of either family, as network bytes plus a length.
    ///
    /// The IPv4 path keeps its own `parseCIDR` because it also has to undo
    /// netstat's destination abbreviation (`100.64/10`, `126`), a v4-only notation.
    public struct IPPrefix: Equatable {
        public let bytes: [UInt8]      // 4 for v4, 16 for v6
        public let length: Int
        public var isV6: Bool { bytes.count == 16 }

        /// Parse a CIDR of either family. IPv6 goes through `inet_pton`, so `::`
        /// compression and other textual forms are handled by the system.
        public init?(_ cidr: String) {
            if cidr.contains(":") {
                let parts = cidr.split(separator: "/", maxSplits: 1)
                let len = parts.count == 2 ? Int(parts[1]) : 128
                guard let len, (0...128).contains(len) else { return nil }
                var addr = in6_addr()
                guard String(parts[0]).withCString({ inet_pton(AF_INET6, $0, &addr) }) == 1
                else { return nil }
                var raw = withUnsafeBytes(of: addr) { Array($0) }
                guard raw.count == 16 else { return nil }
                Self.maskInPlace(&raw, length: len)
                self.bytes = raw
                self.length = len
            } else {
                guard let (base, len) = RouteTable.parseCIDR(cidr) else { return nil }
                self.bytes = [UInt8((base >> 24) & 0xFF), UInt8((base >> 16) & 0xFF),
                              UInt8((base >> 8) & 0xFF), UInt8(base & 0xFF)]
                self.length = len
            }
        }

        private static func maskInPlace(_ b: inout [UInt8], length: Int) {
            for i in 0..<b.count {
                let bitsBefore = i * 8
                if bitsBefore >= length { b[i] = 0 }
                else if bitsBefore + 8 > length {
                    b[i] &= UInt8(truncatingIfNeeded: 0xFF << (8 - (length - bitsBefore)))
                }
            }
        }

        /// True when the first `n` bits of both addresses agree.
        fileprivate func sharesPrefix(_ other: IPPrefix, bits n: Int) -> Bool {
            guard bytes.count == other.bytes.count else { return false }
            let whole = n / 8, rest = n % 8
            for i in 0..<whole where bytes[i] != other.bytes[i] { return false }
            guard rest > 0 else { return true }
            let m = UInt8(truncatingIfNeeded: 0xFF << (8 - rest))
            return (bytes[whole] & m) == (other.bytes[whole] & m)
        }
    }

    /// A prefix whose actual carrier disagrees with what the coexistence plan
    /// says should carry it.
    public struct Drift: Equatable {
        public enum Kind: Equatable {
            /// Our own TUN has taken a prefix that belongs to a peer.
            case hijackedByOurTun
            case missing
        }
        public let cidr: String
        public let expected: String
        public let actual: String?
        public let kind: Kind

        public init(cidr: String, expected: String, actual: String?, kind: Kind) {
            self.cidr = cidr; self.expected = expected
            self.actual = actual; self.kind = kind
        }
    }

    /// Compare a plan's route ownership against a route table.
    ///
    /// A prefix carried by some *third* interface is deliberately left alone:
    /// overriding another owner's routing decision tears down peer tunnels.
    /// Known limitation: this also exempts a *stale* carrier, e.g. the peer's
    /// previous utun still UP after a renumber, which black-holes the prefix.
    public static func drift(expected: [String: String],
                             in table: [Entry],
                             pinned: String = kPinnedTunDevice) -> [Drift] {
        guard !expected.isEmpty else { return [] }
        var carrier = [String: String]()
        for e in table where !e.isScoped && carrier[e.cidr] == nil {
            carrier[e.cidr] = e.interface
        }
        return expected.compactMap { cidr, want -> Drift? in
            guard let have = carrier[cidr] else {
                return Drift(cidr: cidr, expected: want, actual: nil, kind: .missing)
            }
            guard have != want, have == pinned else { return nil }
            return Drift(cidr: cidr, expected: want, actual: have, kind: .hijackedByOurTun)
        }.sorted { $0.cidr < $1.cidr }
    }

    /// Prefixes of different families never overlap: an IPv6 prefix cannot be
    /// contained in an IPv4 one, and treating an unparseable pair as "overlapping"
    /// would make the guard reject prefixes at random.
    public static func overlaps(_ a: String, _ b: String) -> Bool {
        guard let pa = IPPrefix(a), let pb = IPPrefix(b) else { return false }
        guard pa.isV6 == pb.isV6 else { return false }
        if pa.length == 0 || pb.length == 0 { return true }
        return pa.sharesPrefix(pb, bits: min(pa.length, pb.length))
    }
}

/// The single rule deciding whether a prefix may be routed into a peer tunnel.
///
/// Compiled into both the GUI (decides what to *ask* for) and the privileged
/// helper (decides what to *install*). A prefix that gets past them can point
/// the local LAN, multicast or broadcast at a peer's utun.
public enum PeerRouteGuard {

    /// Link-scoped prefixes that can never be carried by a tunnel. Routing them
    /// into a utun takes mDNS/Bonjour, DHCP and SSDP off the local segment.
    /// The IPv6 entries matter even though route harvesting is IPv4-only: users
    /// hand-write `fe80::/10` and `ff00::/8` into `route-exclude-address`, and
    /// `isProtectiveExclusion` must recognise them or a withdrawal deletes them.
    public static let linkOnlyPrefixes = [
        "0.0.0.0/8",
        "127.0.0.0/8",
        "169.254.0.0/16",
        "224.0.0.0/4",
        "255.255.255.255/32",
        "::/128",             // unspecified
        "::1/128",
        "fe80::/10",          // link-local (AWDL / Handoff live here)
        "ff00::/8"            // multicast
    ]

    /// True when `cidr` must never point at a peer tunnel: it is link-only, or it
    /// overlaps a directly attached subnet. Directly attached always wins, even
    /// when a peer (a subnet router on the same segment) advertises the local LAN.
    public static func isForbidden(_ cidr: String, localSubnets: [String]) -> Bool {
        if linkOnlyPrefixes.contains(where: { RouteTable.overlaps(cidr, $0) }) { return true }
        return localSubnets.contains(where: { RouteTable.overlaps(cidr, $0) })
    }

    /// `cidr → interface` for every directly-attached subnet. The owner matters
    /// when a tunnel route over such a subnet is withdrawn: the prefix has to end
    /// up back on the NIC that actually reaches it.
    public static func localSubnetOwners() -> [String: String] {
        var out: [String: String] = [:]
        forEachAttachedSubnet { cidr, iface in
            if out[cidr] == nil { out[cidr] = iface }
        }
        return out
    }

    /// Subnets this host is directly attached to, in `a.b.c.d/len` form, from
    /// `getifaddrs`. Tunnels are skipped so a peer cannot make its own prefixes
    /// look locally attached.
    public static func localAttachedSubnets() -> [String] {
        var out = Set<String>()
        forEachAttachedSubnet { cidr, _ in out.insert(cidr) }
        return out.sorted()
    }

    private static func forEachAttachedSubnet(_ body: (String, String) -> Void) {
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0, let first = head else { return }
        defer { freeifaddrs(head) }
        var p: UnsafeMutablePointer<ifaddrs>? = first
        while let cur = p {
            defer { p = cur.pointee.ifa_next }
            let name = String(cString: cur.pointee.ifa_name)
            guard !name.hasPrefix("utun"), !name.hasPrefix("lo") else { continue }
            let flags = Int32(cur.pointee.ifa_flags)
            guard (flags & Int32(IFF_LOOPBACK)) == 0,
                  (flags & Int32(IFF_POINTOPOINT)) == 0,
                  (flags & Int32(IFF_UP)) != 0 else { continue }
            guard let a = cur.pointee.ifa_addr, let m = cur.pointee.ifa_netmask,
                  a.pointee.sa_family == m.pointee.sa_family else { continue }

            switch Int32(a.pointee.sa_family) {
            case AF_INET:
                let addr = a.withMemoryRebound(to: sockaddr_in.self, capacity: 1) {
                    UInt32(bigEndian: $0.pointee.sin_addr.s_addr)
                }
                let mask = m.withMemoryRebound(to: sockaddr_in.self, capacity: 1) {
                    UInt32(bigEndian: $0.pointee.sin_addr.s_addr)
                }
                let len = mask.nonzeroBitCount
                guard len > 0, len < 32, mask == (UInt32.max << (32 - len)) else { continue }
                let base = addr & mask
                body("\((base >> 24) & 255).\((base >> 16) & 255).\((base >> 8) & 255).\(base & 255)/\(len)",
                     name)

            case AF_INET6:
                let addr = a.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) {
                    withUnsafeBytes(of: $0.pointee.sin6_addr) { Array($0) }
                }
                let mask = m.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) {
                    withUnsafeBytes(of: $0.pointee.sin6_addr) { Array($0) }
                }
                guard addr.count == 16, mask.count == 16 else { continue }
                let len = mask.reduce(0) { $0 + $1.nonzeroBitCount }
                // Contiguous, non-host masks only.
                guard len > 0, len < 128 else { continue }
                let whole = len / 8, rest = len % 8
                var expected = [UInt8](repeating: 0, count: 16)
                for i in 0..<whole { expected[i] = 0xFF }
                if rest > 0 { expected[whole] = UInt8(truncatingIfNeeded: 0xFF << (8 - rest)) }
                guard mask == expected else { continue }
                // Link-local is per-interface, never a routable attached subnet;
                // admitting it would let `isForbidden` reject every v6 prefix.
                guard !(addr[0] == 0xFE && (addr[1] & 0xC0) == 0x80) else { continue }
                let base = zip(addr, expected).map { $0 & $1 }
                var buf = base
                var out = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
                guard inet_ntop(AF_INET6, &buf, &out, socklen_t(INET6_ADDRSTRLEN)) != nil
                else { continue }
                body("\(String(cString: out))/\(len)", name)

            default:
                continue
            }
        }
    }
}

/// System-proxy bypass domains — single source of truth shared by the Helper
/// binary, the local shell fallback, and the GUI-side self-healing reconcile.
///
/// macOS bypass matching uses shell-style wildcards per host/IP, so each private
/// octet-prefix needs an explicit entry. The CGNAT block (100.64.0.0/10) spans
/// 64 octets (64..127).
public let kProxyBypassDomains: [String] = {
    var list = ["localhost", "127.0.0.1", "*.local", "10.*", "192.168.*", "169.254.*"]
    list += (16...31).map { "172.\($0).*" }
    list += (64...127).map { "100.\($0).*" }
    // Tailscale control plane, DERP relays and MagicDNS. Sending them through
    // mihomo routinely times out the QUIC probe and tailscaled flaps, so the
    // bypass is unconditional.
    //
    // This covers the **system proxy only**. TUN traffic is carved out by
    // `tun.route-exclude-address`, so an entry here is not a TUN fix.
    list += ["*.tailscale.com", "100.100.100.100"]
    return list
}()

// MARK: - System-proxy service plan (shared by Helper, GUI fallback, tests)

/// Three-way result of applying system-proxy settings. Only `.full` may be
/// surfaced as success; partial coverage must reach the user as a warning,
/// because some uplinks stay direct.
public enum SystemProxyApplyOutcome: Equatable {
    case full
    case partial(ok: [String], failed: [String])
    case failed

    /// Full only. This Bool crosses the XPC wire, and callers may treat it as
    /// "the system proxy is on".
    public var isSuccess: Bool {
        if case .full = self { return true }
        return false
    }
}

/// Single source of truth for *which* network services the system proxy is
/// written to, and how `-get*proxy` readback parses. Shared by the Helper and
/// the GUI fallback so both configure the same services.
public enum ProxyServicePlan {

    /// VPN / virtual client services we never touch: configuring them often
    /// fails, and a proxy pointing into another tunnel's userspace helper is wrong.
    public static let skipSubstrings = [
        "shadowrocket", "wireguard", "tailscale", "zerotier", "oray",
        "utun", "vpn", "ipsec", "l2tp", "pptp", "cisco", "openvpn",
        "clash", "surge", "quantumult", "v2ray"
    ]

    public static func isSkippableService(_ name: String) -> Bool {
        let lower = name.lowercased()
        return skipSubstrings.contains { lower.contains($0) }
    }

    /// Parse `networksetup -listnetworkserviceorder` output into
    /// (service, device) pairs.
    ///
    /// The hardware-port line `(Hardware Port: Wi-Fi, Device: en0)` also starts
    /// with "(", so it must be matched BEFORE the generic `(1) Wi-Fi` service
    /// line. Otherwise no service ever pairs with a device.
    public static func serviceDevicePairs(orderOutput: String) -> [(service: String, device: String)] {
        var pairs: [(service: String, device: String)] = []
        var currentService: String? = nil
        for line in orderOutput.split(separator: "\n") {
            let s = String(line).trimmingCharacters(in: .whitespaces)
            if s.isEmpty { continue }
            if s.hasPrefix("(Hardware Port:") {
                defer { currentService = nil }
                guard let svc = currentService, !svc.isEmpty else { continue }
                guard let devRange = s.range(of: "Device:"),
                      let endBracket = s.lastIndex(of: ")"),
                      devRange.upperBound < endBracket else { continue }
                let dev = s[devRange.upperBound..<endBracket]
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if !dev.isEmpty { pairs.append((service: svc, device: dev)) }
                continue
            }
            if s.hasPrefix("(") {
                if let closeIdx = s.firstIndex(of: ")") {
                    // "(*) Name" is a *disabled* service and can never be a proxy target.
                    let ordinal = s[s.index(after: s.startIndex)..<closeIdx]
                        .trimmingCharacters(in: .whitespaces)
                    if ordinal == "*" { currentService = nil }
                    else {
                        let name = s[s.index(after: closeIdx)...]
                            .trimmingCharacters(in: .whitespaces)
                        currentService = name.isEmpty ? nil : name
                    }
                }
            }
        }
        return pairs
    }

    /// Parse `networksetup -listallnetworkservices` output into enabled
    /// service names (drops the header line and `*`-disabled entries).
    public static func enabledServices(listOutput: String) -> [String] {
        listOutput.split(separator: "\n").compactMap { line -> String? in
            let s = String(line)
            if s.hasPrefix("An asterisk") { return nil }
            if s.hasPrefix("*") { return nil }
            let t = s.trimmingCharacters(in: .whitespaces)
            return t.isEmpty ? nil : t
        }
    }

    /// Parse `networksetup -getwebproxy`-style readback into its three fields.
    public static func parseGetProxyOutput(_ output: String) -> (enabled: Bool, host: String?, port: Int?) {
        var enabled = false, host: String? = nil, port: Int? = nil
        for line in output.split(separator: "\n") {
            let t = line.trimmingCharacters(in: .whitespaces)
            if t.hasPrefix("Enabled:") { enabled = t.hasSuffix("Yes") }
            if t.hasPrefix("Server:") {
                host = t.dropFirst("Server:".count).trimmingCharacters(in: .whitespaces)
            }
            if t.hasPrefix("Port:") {
                port = Int(t.dropFirst("Port:".count).trimmingCharacters(in: .whitespaces))
            }
        }
        return (enabled, host, port)
    }

    /// Non-virtual *active* services (active link or an IPv4 address), falling back
    /// to non-virtual enabled services when activity probing yields nothing.
    /// Deliberately no count cap: a cap leaves Ethernet / USB-LAN uplinks uncovered.
    public static func targetServices(orderOutput: String?,
                                      listOutput: String?,
                                      deviceActive: (String) -> Bool) -> [String] {
        var seen = Set<String>()
        var services = serviceDevicePairs(orderOutput: orderOutput ?? "")
            .filter { deviceActive($0.device) }
            .map { $0.service }
            .filter { !isSkippableService($0) }
            .filter { seen.insert($0).inserted }
        if services.isEmpty {
            seen.removeAll()
            services = enabledServices(listOutput: listOutput ?? "")
                .filter { !isSkippableService($0) }
                .filter { seen.insert($0).inserted }
        }
        // Users mean Wi-Fi / Ethernet by "system proxy".
        let preferred = services.filter {
            let l = $0.lowercased()
            return l.contains("wi-fi") || l.contains("wifi") || l.contains("ethernet") || l.contains("以太网")
        }
        return preferred.isEmpty ? services : preferred + services.filter { !preferred.contains($0) }
    }

    public static func classify(succeeded: [String], failed: [String]) -> SystemProxyApplyOutcome {
        if !succeeded.isEmpty && failed.isEmpty { return .full }
        if succeeded.isEmpty { return .failed }
        return .partial(ok: succeeded, failed: failed)
    }

    // MARK: live probes (fork networksetup / ifconfig; used by Helper *and* GUI)

    /// 5 s cap per probe: read-only, but networksetup can stall behind the
    /// configd lock and callers (XPC reply, main-actor fallback) have budgets.
    private static let probeTimeout: TimeInterval = 5.0

    private static func runProbe(_ bin: String, _ args: [String]) -> String? {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: bin)
        p.arguments = args
        let pipe = Pipe(); p.standardOutput = pipe; p.standardError = Pipe()
        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.global())
        timer.schedule(deadline: .now() + probeTimeout)
        timer.setEventHandler { if p.isRunning { p.terminate() } }
        do {
            try p.run()
            timer.resume()
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            p.waitUntilExit()
            timer.cancel()
            return String(data: data, encoding: .utf8)
        } catch {
            timer.cancel()
            return nil
        }
    }

    public static func deviceIsActive(_ device: String) -> Bool {
        guard !device.isEmpty else { return false }
        guard let out = runProbe("/sbin/ifconfig", [device]) else { return false }
        return out.contains("status: active") || out.contains("inet ")
    }

    /// Cached because enumeration forks networksetup twice plus ifconfig per
    /// service (~0.3–0.7 s) and a single toggle needs it more than once.
    /// `forceFresh` bypasses the cache for diagnostic reads.
    private static let targetCacheTTL: TimeInterval = 15
    private static var cacheLock = NSLock()
    private static var cachedTargets: (at: Date, services: [String]) = (.distantPast, [])

    @discardableResult
    public static func liveTargetServices(forceFresh: Bool = false) -> [String] {
        cacheLock.lock()
        if !forceFresh, Date().timeIntervalSince(cachedTargets.at) < targetCacheTTL {
            cacheLock.unlock()
            return cachedTargets.services
        }
        cacheLock.unlock()
        let services = liveTargetServicesUncached()
        cacheLock.lock()
        cachedTargets = (Date(), services)
        cacheLock.unlock()
        return services
    }

    private static func liveTargetServicesUncached() -> [String] {
        targetServices(
            orderOutput: runProbe("/usr/sbin/networksetup", ["-listnetworkserviceorder"]),
            listOutput: runProbe("/usr/sbin/networksetup", ["-listallnetworkservices"]),
            deviceActive: deviceIsActive
        )
    }
}

// MARK: - Helper input validation

/// Decides which loopback proxies the Helper may switch off after its client died.
/// Judged per service and per protocol, so another proxy app's settings survive
/// even on a service that also carries ours.
public enum LoopbackProxyCleanup {
    public enum ProxyKind: String, CaseIterable {
        case http = "webproxy"
        case https = "securewebproxy"
        case socks = "socksfirewallproxy"

        public var readCommand: String { "-get" + rawValue }
        public var stateCommand: String { "-set" + rawValue + "state" }
    }

    public struct Target: Equatable {
        public let service: String
        public let kind: ProxyKind
        public let port: Int

        public init(service: String, kind: ProxyKind, port: Int) {
            self.service = service
            self.kind = kind
            self.port = port
        }
    }

    public struct Scan: Equatable {
        public var targets: [Target] = []
        /// Services with a setting that could not be read; left untouched.
        public var unreadable: [String] = []

        public init() {}
    }

    /// - Parameter ourPort: The port this Helper last wrote, nil when it restarted
    ///   and forgot. Then only dead ports qualify: they are broken no matter who set
    ///   them, while a live one may belong to another proxy app.
    /// - Parameter isDead: Must return true only when nothing is proven to listen.
    public static func scan(services: [String], ourPort: Int?,
                            read: (String, ProxyKind) -> String?,
                            isDead: (Int) -> Bool) -> Scan {
        var result = Scan()
        var deadPorts: [Int: Bool] = [:]
        for service in services {
            for kind in ProxyKind.allCases {
                guard let output = read(service, kind) else {
                    if !result.unreadable.contains(service) { result.unreadable.append(service) }
                    continue
                }
                let proxy = ProxyServicePlan.parseGetProxyOutput(output)
                guard proxy.enabled, let port = proxy.port,
                      ["127.0.0.1", "::1", "localhost"].contains(proxy.host ?? "") else { continue }
                if port != ourPort {
                    // The probe is IPv4 only, so it says nothing about a listener on ::1.
                    guard proxy.host == "127.0.0.1" else { continue }
                    let dead = deadPorts[port] ?? isDead(port)
                    deadPorts[port] = dead
                    guard dead else { continue }
                }
                result.targets.append(Target(service: service, kind: kind, port: port))
            }
        }
        return result
    }
}

/// Strict shapes for values crossing the XPC boundary into `route`/`ifconfig`.
/// This is the last gate that keeps a malformed request from becoming a
/// surprising shell argument.
public enum RouteInputValidator {
    public static func isValidIPv4CIDR(_ raw: String) -> Bool {
        let parts = raw.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 2,
              let length = Int(parts[1]),
              (0...32).contains(length),
              String(length) == String(parts[1]) else { return false }
        let octets = parts[0].split(separator: ".", omittingEmptySubsequences: false)
        guard octets.count == 4 else { return false }
        for octet in octets {
            guard !octet.isEmpty, octet.count <= 3,
                  octet.allSatisfy({ $0.isASCII && $0.isNumber }) else { return false }
            if octet.count > 1, octet.first == "0" { return false }
            guard let value = Int(octet), (0...255).contains(value) else { return false }
        }
        return true
    }

    public static func isValidInterfaceName(_ raw: String) -> Bool {
        let name = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard name == raw, !name.isEmpty, name.count <= 16 else { return false }
        let pattern = "^(utun[0-9]+|en[0-9]+|pdp_ip[0-9]+|bridge[0-9]+|anpi[0-9]+|awdl[0-9]+|llw[0-9]+|XHC[0-9]+)$"
        return name.range(of: pattern, options: .regularExpression) != nil
    }
}

// MARK: - Root kernel trust store

/// Gives files a root kernel created in the user's data directory back to the user.
/// Otherwise the next user-mode kernel can read but not write them, and silently
/// loses store-selected, GEO, subscription and rule-set updates.
///
/// Root walks a directory the user controls, so a planted link must never redirect
/// the ownership change to a system file. Every entry is opened without following
/// links and changed through that descriptor. Files with more than one hard link,
/// set-id files, files others cannot read and other volumes are skipped; a root
/// kernel creates none of these (it writes 0644 files and 0755 directories).
public enum DataDirectoryOwnership {
    public struct Report: Equatable {
        public var scanned = 0
        public var repaired = 0
        public var skipped = 0
        public var failed = 0
        /// False when the time or depth limit stopped the walk early.
        public var complete = true

        public init() {}
    }

    private static let maxDepth = 24

    /// Changes the owner only, never the group. Returns nil when `path` cannot be
    /// opened as a directory without following any symbolic link.
    public static func repair(path: String, owner: uid_t, within seconds: TimeInterval,
                              changeOwner: (Int32, uid_t) -> Int32 = { fchown($0, $1, gid_t.max) }) -> Report? {
        let fd = open(path, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW_ANY)
        guard fd >= 0 else { return nil }
        var info = stat()
        guard fstat(fd, &info) == 0 else { close(fd); return nil }
        var report = Report()
        walk(directory: fd, info: info, device: info.st_dev, owner: owner, depth: 0,
             deadline: Date().addingTimeInterval(seconds), report: &report, changeOwner: changeOwner)
        return report
    }

    /// Takes ownership of `directory` and closes it.
    private static func walk(directory: Int32, info: stat, device: dev_t, owner: uid_t, depth: Int,
                             deadline: Date, report: inout Report, changeOwner: (Int32, uid_t) -> Int32) {
        fix(directory, info: info, owner: owner, report: &report, changeOwner: changeOwner)
        guard depth < maxDepth, let stream = fdopendir(directory) else {
            close(directory)
            report.complete = false
            return
        }
        defer { closedir(stream) }
        while let entry = readdir(stream) {
            guard Date() < deadline else { report.complete = false; return }
            let name = withUnsafePointer(to: &entry.pointee.d_name) {
                $0.withMemoryRebound(to: CChar.self, capacity: Int(NAME_MAX) + 1) { String(cString: $0) }
            }
            guard name != ".", name != ".." else { continue }
            // Check the type before opening: opening a device or FIFO can have side effects.
            var before = stat()
            guard fstatat(directory, name, &before, AT_SYMLINK_NOFOLLOW) == 0 else { continue }
            let kind = before.st_mode & S_IFMT
            guard kind == S_IFDIR || (kind == S_IFREG && before.st_uid != owner) else { continue }
            let fd = openat(directory, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
            guard fd >= 0 else { report.failed += 1; continue }
            var opened = stat()
            guard fstat(fd, &opened) == 0, opened.st_dev == device else {
                close(fd)
                report.skipped += 1
                continue
            }
            if opened.st_mode & S_IFMT == S_IFDIR {
                walk(directory: fd, info: opened, device: device, owner: owner, depth: depth + 1,
                     deadline: deadline, report: &report, changeOwner: changeOwner)
            } else {
                fix(fd, info: opened, owner: owner, report: &report, changeOwner: changeOwner)
                close(fd)
            }
        }
    }

    private static func fix(_ fd: Int32, info: stat, owner: uid_t, report: inout Report,
                            changeOwner: (Int32, uid_t) -> Int32) {
        report.scanned += 1
        guard info.st_uid != owner else { return }
        let kind = info.st_mode & S_IFMT
        let safe = info.st_mode & (S_ISUID | S_ISGID) == 0 && info.st_mode & S_IROTH != 0
            && (kind == S_IFDIR || (kind == S_IFREG && info.st_nlink == 1))
        guard safe else { report.skipped += 1; return }
        if changeOwner(fd, owner) == 0 { report.repaired += 1 } else { report.failed += 1 }
    }
}

/// Finds this app's own kernel processes. Matched by executable path, never by
/// name: a `mihomo` started by another client or by the user is not ours.
///
/// `nil` always means "could not look", never "nothing is running". Treating a
/// failed lookup as an empty table makes a live kernel look stopped.
public enum KernelProcessTable {
    public struct Entry: Equatable, Sendable {
        public let pid: Int32
        public let uid: UInt32
        public let path: String
        public let residentBytes: Int64
        public var isRoot: Bool { uid == 0 }

        public init(pid: Int32, uid: UInt32, path: String, residentBytes: Int64 = 0) {
            self.pid = pid
            self.uid = uid
            self.path = path
            self.residentBytes = residentBytes
        }
    }

    public static let userKernelSuffix = "/Library/Application Support/ClashHalo/bin/mihomo"

    /// A user-mode kernel, or a root kernel. The Helper never executes the user's
    /// binary as root: it runs a verified copy from its own repository, so matching
    /// only the user path misses every root kernel. Suffix, because the home path can
    /// be reported in its firmlinked `/System/Volumes/Data/Users/...` form.
    public static func isManagedKernel(_ path: String) -> Bool {
        path.hasSuffix(userKernelSuffix) || path.hasPrefix(KernelTrust.rootRepoDirectory + "/")
    }

    /// Parses `ps -o pid=,uid=,rss=,comm=`; `ps` reports rss in KB. The path is the whole remainder of the row,
    /// because it can contain spaces. No row at all means the output is unusable:
    /// a real table always has at least launchd.
    public static func parse(_ output: String) -> [Entry]? {
        let entries = output.split(separator: "\n").compactMap { row -> Entry? in
            let fields = row.split(separator: " ", maxSplits: 3, omittingEmptySubsequences: true)
            guard fields.count == 4, let pid = Int32(fields[0]), let uid = UInt32(fields[1]),
                  let kilobytes = Int64(fields[2]) else { return nil }
            return Entry(pid: pid, uid: uid, path: String(fields[3].drop { $0 == " " }),
                         residentBytes: kilobytes * 1024)
        }
        return entries.isEmpty ? nil : entries
    }

    public static func snapshot(ps: String = "/bin/ps") -> [Entry]? {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: ps)
        p.arguments = ["-axww", "-o", "pid=,uid=,rss=,comm="]
        let out = Pipe()
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        do { try p.run() } catch { return nil }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        guard p.terminationStatus == 0 else { return nil }
        return parse(String(decoding: data, as: UTF8.self))
    }

    public static func managed(in table: [Entry], kernelPath: String? = nil) -> [Entry] {
        table.filter { $0.path == kernelPath || isManagedKernel($0.path) }
    }

    /// Root kernels the Helper started. Only these may be signalled as root.
    public static func helperOwned(in table: [Entry]) -> [Entry] {
        table.filter { $0.isRoot && $0.path.hasPrefix(KernelTrust.rootRepoDirectory + "/") }
    }

    /// Polls until `scan` proves that nothing is left. A failed lookup keeps polling,
    /// so the caller still runs its forced stop when the deadline passes.
    public static func waitUntilGone(within seconds: TimeInterval,
                                     scan: () async -> [Entry]?) async -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while true {
            if let found = await scan(), found.isEmpty { return true }
            if Date() >= deadline { return false }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
    }
}

/// The single place that knows how a kernel binary is allowed to become root.
/// Official hashes live in a root-owned manifest installed with the Helper;
/// custom hashes live in a separate root-owned trust record written only after
/// the signed GUI reports an explicit user confirmation.
public enum KernelTrust {
    public static let officialManifestPath = "/Library/PrivilegedHelperTools/com.clashhalo.kernel-manifest.json"
    public static let customTrustPath = "/Library/PrivilegedHelperTools/com.clashhalo.kernel-trust.json"
    public static let rootRepoDirectory = "/Library/PrivilegedHelperTools/ClashHalo/kernels"

    public struct Entry: Codable, Equatable {
        public let sha256: String
        public let version: String
        public let source: String
        public let trustedAt: String?

        public init(sha256: String, version: String, source: String, trustedAt: String? = nil) {
            self.sha256 = sha256
            self.version = version
            self.source = source
            self.trustedAt = trustedAt
        }
    }

    public struct FileVerification: Equatable {
        public let ok: Bool
        public let reason: String
        public init(ok: Bool, reason: String) {
            self.ok = ok
            self.reason = reason
        }
    }

    public static func normalizeSHA256(_ raw: String) -> String? {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if s.hasPrefix("sha256:") { s = String(s.dropFirst("sha256:".count)) }
        guard s.count == 64, s.allSatisfy({ $0.isASCII && ($0.isNumber || ("a"..."f").contains($0)) }) else {
            return nil
        }
        return s
    }

    public static func sha256(ofFileAt path: String) -> String? {
        guard let handle = FileHandle(forReadingAtPath: path) else { return nil }
        defer { try? handle.close() }
        var hasher = SHA256()
        while true {
            let chunk: Data?
            do { chunk = try handle.read(upToCount: 1024 * 1024) } catch { return nil }
            guard let chunk, !chunk.isEmpty else { break }
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    public static func readEntries(at path: String) -> [Entry] {
        guard let data = FileManager.default.contents(atPath: path),
              let entries = try? JSONDecoder().decode([Entry].self, from: data) else { return [] }
        return entries.compactMap { e in
            guard let hash = normalizeSHA256(e.sha256) else { return nil }
            return Entry(sha256: hash, version: e.version, source: e.source, trustedAt: e.trustedAt)
        }
    }

    @discardableResult
    public static func writeEntries(_ entries: [Entry], to path: String) -> Bool {
        let cleaned = Dictionary(grouping: entries.compactMap { e -> Entry? in
            guard let hash = normalizeSHA256(e.sha256) else { return nil }
            return Entry(sha256: hash, version: e.version, source: e.source, trustedAt: e.trustedAt)
        }, by: { $0.sha256 }).compactMapValues { $0.last }
        let sorted = cleaned.values.sorted { $0.sha256 < $1.sha256 }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? encoder.encode(sorted) else { return false }
        let fm = FileManager.default
        let dir = (path as NSString).deletingLastPathComponent
        try? fm.createDirectory(atPath: dir, withIntermediateDirectories: true,
                                attributes: [.posixPermissions: 0o755])
        guard fm.createFile(atPath: path, contents: data,
                            attributes: [.posixPermissions: 0o644]) else { return false }
        if getuid() == 0 {
            _ = chown(path, 0, 0)
            _ = chmod(path, 0o644)
        }
        return true
    }

    public static func isTrusted(hash: String, in entries: [Entry]) -> Bool {
        guard let normalized = normalizeSHA256(hash) else { return false }
        return entries.contains { normalizeSHA256($0.sha256) == normalized }
    }

    /// Merge incoming official entries into existing ones. Overwriting the
    /// manifest with only the bundled hash would drop every kernel version the
    /// user downloaded and trusted, and root start would then be rejected.
    public static func mergedEntries(existing: [Entry], incoming: [Entry]) -> [Entry] {
        var byHash: [String: Entry] = [:]
        for entry in existing {
            guard let hash = normalizeSHA256(entry.sha256) else { continue }
            byHash[hash] = Entry(sha256: hash, version: entry.version,
                                 source: entry.source, trustedAt: entry.trustedAt)
        }
        for entry in incoming {
            guard let hash = normalizeSHA256(entry.sha256) else { continue }
            byHash[hash] = Entry(sha256: hash, version: entry.version,
                                 source: entry.source, trustedAt: entry.trustedAt)
        }
        return byHash.values.sorted { $0.sha256 < $1.sha256 }
    }

    public static func rootRepoPath(for hash: String) -> String? {
        guard let normalized = normalizeSHA256(hash) else { return nil }
        return rootRepoDirectory + "/\(normalized)/mihomo"
    }

    public static func isPathInsideRootRepo(_ path: String) -> Bool {
        let root = (rootRepoDirectory as NSString).resolvingSymlinksInPath
        let resolved = (path as NSString).resolvingSymlinksInPath
        return resolved == root || resolved.hasPrefix(root + "/")
    }

    /// Root execution requires a root-owned, non-group/other-writable regular
    /// file whose bytes match the approved hash. Symlinks are rejected before
    /// resolving so a root-owned symlink cannot redirect the spawn target.
    public static func verifyRootOwnedExecutable(path: String, expectedSHA256: String) -> FileVerification {
        guard let expected = normalizeSHA256(expectedSHA256) else {
            return FileVerification(ok: false, reason: "哈希格式非法")
        }
        var st = stat()
        guard lstat(path, &st) == 0 else {
            return FileVerification(ok: false, reason: "文件不存在")
        }
        guard (st.st_mode & S_IFMT) == S_IFREG else {
            return FileVerification(ok: false, reason: "不是普通文件（拒绝符号链接）")
        }
        guard st.st_uid == 0 else {
            return FileVerification(ok: false, reason: "属主不是 root")
        }
        guard (st.st_mode & 0o022) == 0 else {
            return FileVerification(ok: false, reason: "组或其他用户可写")
        }
        guard (st.st_mode & 0o111) != 0 else {
            return FileVerification(ok: false, reason: "不可执行")
        }
        guard let actual = sha256(ofFileAt: path), actual == expected else {
            return FileVerification(ok: false, reason: "SHA-256 不匹配")
        }
        return FileVerification(ok: true, reason: "ok")
    }
}

@objc(HelperProtocol)
public protocol HelperProtocol {
    func getVersion(withReply reply: @escaping (String) -> Void)
    func setSystemProxy(enabled: Bool, port: Int, withReply reply: @escaping (Bool) -> Void)
    func startMihomo(binPath: String, homeDir: String, withReply reply: @escaping (Bool) -> Void)
    func stopMihomo(withReply reply: @escaping (Bool) -> Void)
    func setGatewayMode(enabled: Bool, withReply reply: @escaping (Bool) -> Void)
    func setupExcludeRoutes(_ routes: [String: String], withReply reply: @escaping (Bool) -> Void)
    func cleanupAllExcludeRoutes(withReply reply: @escaping (Bool) -> Void)
    /// Physically neutralize lingering mihomo utun residue (down + delete IP +
    /// route cleanup) after a TUN teardown the kernel did not reclaim.
    func cleanupTUNResidual(withReply reply: @escaping (Bool) -> Void)
    /// Register a verified kernel hash with the root-owned trust store. Official
    /// entries are recorded only after the GUI verified a release digest;
    /// custom entries only after the user explicitly accepted the risk.
    func registerKernelHash(_ sha256: String, version: String, source: String, custom: Bool,
                            withReply reply: @escaping (Bool) -> Void)
}
