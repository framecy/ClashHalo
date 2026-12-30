import Foundation
import SystemConfiguration

public class ProxyManager {
    private static func log(_ msg: String) {
        NSLog("[ClashHalo Helper ProxyManager] %@", msg)
    }

    /// 确认 127.0.0.1:port 有内核在监听。mixed-port 没在监听时写系统代理，
    /// 等于把整机流量指进黑洞。
    private static func loopbackListenerAlive(port: Int) -> Bool {
        loopbackConnectError(port: port) == 0
    }

    /// 只有连接被明确拒绝才算无人监听；超时或本机资源不足时不能下结论，
    /// 否则会把别人正在用的代理当成残留。
    private static func loopbackPortIsDead(_ port: Int) -> Bool {
        loopbackConnectError(port: port) == ECONNREFUSED
    }

    /// 0 表示连上了；其余为 errno。
    private static func loopbackConnectError(port: Int) -> Int32 {
        guard port > 0, port <= 65535 else { return EINVAL }
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return errno }
        defer { close(fd) }
        // 非阻塞 connect + 0.5s poll 上限，连不上时不拖住 Helper 线程。
        let flags = fcntl(fd, F_GETFL, 0)
        guard flags >= 0 else { return errno }
        _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = UInt16(port).bigEndian
        addr.sin_addr = in_addr(s_addr: INADDR_LOOPBACK.bigEndian)
        let connectResult = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                connect(fd, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        if connectResult == 0 { return 0 }
        guard errno == EINPROGRESS else { return errno }
        var pfd = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
        guard poll(&pfd, 1, 500) > 0 else { return ETIMEDOUT }
        var soErr: Int32 = 0
        var len = socklen_t(MemoryLayout<Int32>.size)
        guard getsockopt(fd, SOL_SOCKET, SO_ERROR, &soErr, &len) == 0 else { return errno }
        return soErr
    }

    /// Apply system-proxy settings to every non-virtual active service and report
    /// a per-service outcome, so a partial result is never reported as success.
    @discardableResult
    public static func setSystemProxyDetailed(enabled: Bool, port: Int) -> SystemProxyApplyOutcome {
        let services = ProxyServicePlan.liveTargetServices()
        guard !services.isEmpty else {
            log("setSystemProxy: no network services")
            return .failed
        }
        if enabled {
            // 写之前确认端口有内核在监听，否则会把系统流量指进黑洞。
            guard loopbackListenerAlive(port: port) else {
                log("setSystemProxy: 拒绝写系统代理 — 127.0.0.1:\(port) 无监听（内核未起或端口不符），写下去会把系统流量指进黑洞")
                return .failed
            }
        }
        var okList: [String] = []
        var failedList: [String] = []
        for svc in services {
            let ok: Bool
            if enabled {
                // LAN/intranet/SD-WAN hosts must bypass the proxy: mihomo can't
                // route to them and they would surface as 502.
                //
                // On some macOS builds `-setwebproxy` does NOT flip the enable bit
                // by itself, so always follow with `-*proxystate on`.
                ok = run(["-setwebproxy", svc, "127.0.0.1", "\(port)"])
                    && run(["-setsecurewebproxy", svc, "127.0.0.1", "\(port)"])
                    && run(["-setsocksfirewallproxy", svc, "127.0.0.1", "\(port)"])
                    && run(["-setproxybypassdomains", svc] + kProxyBypassDomains)
                    && run(["-setwebproxystate", svc, "on"])
                    && run(["-setsecurewebproxystate", svc, "on"])
                    && run(["-setsocksfirewallproxystate", svc, "on"])
            } else {
                ok = run(["-setwebproxystate", svc, "off"])
                    && run(["-setsecurewebproxystate", svc, "off"])
                    && run(["-setsocksfirewallproxystate", svc, "off"])
            }
            if ok {
                okList.append(svc)
            } else {
                failedList.append(svc)
                log("setSystemProxy(\(enabled)) failed for service: \(svc)")
            }
        }
        let outcome = ProxyServicePlan.classify(succeeded: okList, failed: failedList)
        log("setSystemProxy(enabled: \(enabled), port: \(port)) ok=\(okList) failed=\(failedList)")
        return outcome
    }

    /// XPC-facing Bool: only full success maps to true, partial and failure are false.
    public static func setSystemProxy(enabled: Bool, port: Int) -> Bool {
        setSystemProxyDetailed(enabled: enabled, port: port).isSuccess
    }

    /// All enabled network services. DNS restore paths (unlike proxy writes)
    /// deliberately span every enabled service.
    /// 枚举失败会让死亡清理整体空转，所以重试一次，仍失败则打日志再返回 []。
    private static func enabledNetworkServices() -> [String] {
        var out = runOutput(["-listallnetworkservices"])
        if out == nil {
            // networksetup 会因 SC 动态存储锁竞争偶发超时。
            out = runOutput(["-listallnetworkservices"])
            if out == nil {
                log("enabledNetworkServices: -listallnetworkservices 两次均失败（超时/错误），枚举按空处理——死亡清理本轮将空转，GUI 侧 sweep 需兜底")
            }
        }
        guard let output = out else { return [] }
        return ProxyServicePlan.enabledServices(listOutput: output)
    }

    /// 读命令超时，须远低于 GUI 的 XPC 预算（proxy 为 15s）。
    /// 不可用于写命令：networksetup 写入被中途 terminate 会留下半提交状态。
    private static let cmdTimeout: TimeInterval = 1.2
    private static let writeCmdTimeout: TimeInterval = 5.0
    private static let restoreCmdTimeout: TimeInterval = 5.0

    /// 写命令执行器：失败立即重试一次。networksetup 写入幂等，重试安全。
    @discardableResult
    private static func run(_ args: [String], timeout: TimeInterval = writeCmdTimeout) -> Bool {
        if runOnce(args, timeout: timeout) { return true }
        log("networksetup 写入失败，重试一次: \(args.first ?? "?")")
        return runOnce(args, timeout: timeout)
    }

    private static func runOnce(_ args: [String], timeout: TimeInterval) -> Bool {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/sbin/networksetup")
        p.arguments = args
        p.standardOutput = Pipe(); p.standardError = Pipe()

        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.global())
        timer.schedule(deadline: .now() + timeout)
        timer.setEventHandler {
            if p.isRunning {
                p.terminate()
            }
        }

        do {
            try p.run()
            timer.resume()
            p.waitUntilExit()
            timer.cancel()
            return p.terminationStatus == 0
        } catch {
            timer.cancel()
            return false
        }
    }

    private static func runOutput(_ args: [String], timeout: TimeInterval = cmdTimeout) -> String? {
        return runOutput("/usr/sbin/networksetup", args, timeout: timeout)
    }

    private static func runOutput(_ binPath: String, _ args: [String], timeout: TimeInterval = cmdTimeout) -> String? {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: binPath)
        p.arguments = args
        let pipe = Pipe(); p.standardOutput = pipe; p.standardError = Pipe()

        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.global())
        timer.schedule(deadline: .now() + timeout)
        timer.setEventHandler {
            if p.isRunning {
                p.terminate()
            }
        }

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

    /// True when a local resolver (mihomo's redir-host listener, or the user's own
    /// AdGuard / dnsmasq) is alive on 127.0.0.1:53. Inconclusive errors count as
    /// alive, so we never clobber a resolver we cannot prove is dead.
    ///
    /// mihomo 的 DNS 监听是 UDP 优先，所以判死需要两条证据同时成立：TCP 明确
    /// 拒绝，**且** UDP 最小查询 300ms 内无应答。
    private static func isLoopbackDNSLive() -> Bool {
        if loopbackTCP53Connects() { return true }
        return loopbackUDP53Answers()
    }

    private static func loopbackTCP53Connects() -> Bool {
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_port = UInt16(53).bigEndian
        addr.sin_addr = in_addr(s_addr: INADDR_LOOPBACK.bigEndian)
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return true }
        defer { close(fd) }
        let r = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                connect(fd, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        if r == 0 { return true }
        switch errno {
        case ECONNREFUSED, EHOSTUNREACH, ENETUNREACH, EADDRNOTAVAIL: return false
        default: return true
        }
    }

    /// 发不出去或超时返回 false，是否判死由调用方结合 TCP 结果决定。
    private static func loopbackUDP53Answers() -> Bool {
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_port = UInt16(53).bigEndian
        addr.sin_addr = in_addr(s_addr: INADDR_LOOPBACK.bigEndian)
        let fd = socket(AF_INET, SOCK_DGRAM, 0)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        // 最小查询：root 的 A 记录，不需要真实域名，探测只关心有没有字节回来。
        let query: [UInt8] = [
            0x48, 0x41,             // ID
            0x01, 0x00,             // FLAGS: recursion desired
            0x00, 0x01,             // QDCOUNT = 1
            0x00, 0x00,             // ANCOUNT
            0x00, 0x00,             // NSCOUNT
            0x00, 0x00,             // ARCOUNT
            0x00,                   // QNAME: root
            0x00, 0x01,             // QTYPE = A
            0x00, 0x01              // QCLASS = IN
        ]
        let sent = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                query.withUnsafeBytes { buf in
                    sendto(fd, buf.baseAddress, buf.count, 0, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
        }
        guard sent == query.count else { return false }
        // 本机回环上活着的解析器应答在毫秒级。
        var tv = timeval(tv_sec: 0, tv_usec: 300_000)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        var buf = [UInt8](repeating: 0, count: 512)
        let n = recv(fd, &buf, buf.count, 0)
        return n > 0
    }

    public struct DNSRestoreReport {
        public var restored: [String] = []
        /// networksetup 写入失败的服务：原值保留，等 GUI 侧 sweep 续修
        public var failed: [String] = []
        /// 读不到 DNS 现状的服务：本轮完全没动过
        public var unreadable: [String] = []

        public var nothingToDo: Bool { restored.isEmpty && failed.isEmpty && unreadable.isEmpty }
        public var allClear: Bool { failed.isEmpty && unreadable.isEmpty }

        public var summary: String {
            if nothingToDo { return "无需还原（没有服务的 DNS 处于隧道钉扎或 loopback 死值状态）" }
            var parts: [String] = []
            if !restored.isEmpty { parts.append("已还原 [\(restored.joined(separator: ", "))]") }
            if !failed.isEmpty { parts.append("写入失败 [\(failed.joined(separator: ", "))]（原值保留，待 GUI sweep 续修）") }
            if !unreadable.isEmpty { parts.append("读取失败 [\(unreadable.joined(separator: ", "))]（本轮未动）") }
            return parts.joined(separator: "；")
        }
    }

    /// Restore DNS only for services pinned at the mihomo fake-ip gateway
    /// (198.18.x / 198.19.x) or at a dead loopback resolver, so a user's custom
    /// DNS is never clobbered.
    ///
    /// 故意不设公网 DNS 兜底：那会覆盖用户自己的 DNS。恢复失败时保留原值，
    /// 交 GUI 侧 sweep 续修。
    @discardableResult
    public static func restoreDNSIfTunnelPinned() -> DNSRestoreReport {
        var report = DNSRestoreReport()
        for svc in enabledNetworkServices() {
            guard let out = runOutput(["-getdnsservers", svc], timeout: restoreCmdTimeout) else {
                log("restoreDNSIfTunnelPinned: 读取 \(svc) DNS 失败（超时/错误），本服务本轮跳过，保留原值待 GUI sweep 续修")
                report.unreadable.append(svc)
                continue
            }
            let entries = out.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
            let tunnelPinned = entries.contains { $0.hasPrefix("198.18.") || $0.hasPrefix("198.19.") }
            // `127.0.0.1` is the redir-host mode's fingerprint. Reset it only
            // when nothing answers DNS on 127.0.0.1:53 anymore: a user-run
            // loopback resolver must be left alone.
            let loopbackDead = entries.contains { $0 == "127.0.0.1" } && !isLoopbackDNSLive()
            guard tunnelPinned || loopbackDead else { continue }
            let ok = run(["-setdnsservers", svc, "Empty"], timeout: restoreCmdTimeout)
            log("restoreDNSIfTunnelPinned: \(svc) was tunnel-pinned, reset \(ok ? "ok" : "FAILED（保留原值，待 GUI sweep 续修）")")
            if ok { report.restored.append(svc) } else { report.failed.append(svc) }
        }
        return report
    }

    /// True when the HTTP proxy is enabled and points to 127.0.0.1, i.e. "our" proxy.
    public static func readCurrentState() -> Bool {
        guard let dict = SCDynamicStoreCopyProxies(nil) as? [String: Any] else { return false }
        let httpOn = dict[kCFNetworkProxiesHTTPEnable as String] as? Int == 1
        let httpHost = dict[kCFNetworkProxiesHTTPProxy as String] as? String
        return httpOn && httpHost == "127.0.0.1"
    }

    /// Loopback proxies that may be switched off after the client died, on every enabled
    /// service including offline adapters. Queried via `networksetup` because the
    /// dynamic-store proxy snapshot is unreliable inside a root LaunchDaemon with no
    /// user session.
    public static func scanLeftoverProxies(ourPort: Int?) -> LoopbackProxyCleanup.Scan {
        LoopbackProxyCleanup.scan(
            services: enabledNetworkServices(), ourPort: ourPort,
            read: { service, kind in
                runOutput([kind.readCommand, service])
                    ?? runOutput([kind.readCommand, service], timeout: writeCmdTimeout)
            },
            isDead: loopbackPortIsDead)
    }

    /// Returns the targets that could not be switched off.
    public static func turnOff(_ targets: [LoopbackProxyCleanup.Target]) -> [LoopbackProxyCleanup.Target] {
        targets.filter { !run([$0.kind.stateCommand, $0.service, "off"]) }
    }

    /// Clean up TUN residual after mihomo exits.
    /// - Parameter downedOnly: Only neutralize interfaces that are not UP, so a
    ///   healthy co-resident VPN sharing 198.18.x (e.g. Shadowrocket) survives.
    /// - Parameter configTunDisabled: 只有显式传 `true`（已确认 config.yaml 的
    ///   tun.enable 非 true）才允许清理 UP 接口；`false` 与 `nil` 一律跳过。
    /// - Returns: 枚举失败，或已确证存在的目标清理失败时返回 false。
    @discardableResult
    public static func cleanupTUNResidual(downedOnly: Bool = false,
                                          configTunDisabled: Bool? = nil) -> Bool {
        let ifconfigOut = runGeneric("/sbin/ifconfig", ["-a"])
        guard let output = ifconfigOut else {
            log("cleanupTUNResidual: ifconfig failed")
            return false
        }

        var mihomoUtuns: [(iface: String, addr: String)] = []
        var currentIface: String?
        var currentIfaceUp = false
        for line in output.split(separator: "\n") {
            let s = String(line)
            if !s.hasPrefix("\t") && !s.hasPrefix(" "), s.contains(": flags=") {
                currentIface = String(s.prefix(while: { $0 != ":" }))
                if let lt = s.firstIndex(of: "<"), let gt = s.firstIndex(of: ">"), lt < gt {
                    let flags = s[s.index(after: lt)..<gt].split(separator: ",")
                    currentIfaceUp = flags.contains("UP")
                } else {
                    currentIfaceUp = false
                }
            }
            // fake-ip 段是 /15，198.18.x 与 198.19.x 两半都要认。
            if let iface = currentIface, iface.hasPrefix("utun"),
               (s.contains("198.18.") || s.contains("198.19.")), s.contains("inet ") {
                // 198.18.0.0/15 也被共存 VPN（Shadowrocket 等）使用，归属按
                // 「接口状态 + 设备名」判断：
                // • DOWN：一律可清。工作中的共存 VPN 隧道是 UP 的，DOWN 的只可能是残留。
                // • UP：只认固定设备名 kPinnedTunDevice。异名的可能是正在工作的共存
                //   VPN，误清会让它断网；漏清只是留下一个仍在应答 DNS 的隧道。
                if currentIfaceUp {
                    if downedOnly {
                        log("cleanupTUNResidual: skip \(iface) — still UP (downedOnly)")
                        continue
                    }
                    if iface != kPinnedTunDevice {
                        log("cleanupTUNResidual: skip \(iface) — UP 且非固定设备名 \(kPinnedTunDevice)，可能是共存 VPN 正在工作的隧道，宁漏不误伤")
                        continue
                    }
                    // 写点自证：UP 接口还须确认 config.yaml 里 tun.enable 非 true，
                    // 不能只依赖 GUI 侧的门。配置读不到（nil）也不清。
                    guard configTunDisabled == true else {
                        log("cleanupTUNResidual: skip \(iface) — UP 接口缺少「配置关」自证（config.yaml 读不到或 tun.enable=true），僵尸定义不成立，宁漏不误伤")
                        continue
                    }
                    log("cleanupTUNResidual: \(iface) UP 且为固定设备名且配置已关，按僵尸残留清理")
                }
                let parts = s.trimmingCharacters(in: .whitespaces).split(separator: " ")
                if let idx = parts.firstIndex(of: "inet"), idx + 1 < parts.count {
                    mihomoUtuns.append((iface: iface, addr: String(parts[idx + 1])))
                } else {
                    mihomoUtuns.append((iface: iface, addr: "198.18.0.1"))
                }
            }
        }

        guard !mihomoUtuns.isEmpty else {
            log("cleanupTUNResidual: no mihomo utun interfaces found")
            return true
        }

        let ifaceNames = mihomoUtuns.map(\.iface)
        log("cleanupTUNResidual: found mihomo utun interfaces: \(ifaceNames)")

        // 只聚合「目标已确证存在」的清理命令失败。探测性删除（接口作用域
        // default、/15 网段路由）的目标可能本就不存在，计入失败会让正常清理
        // 永远返回 false。
        var cleanupFailed = false

        // `route delete` 只认 `-ifscope`，`-interface` 是 add 的语义，用在 delete
        // 里会静默失败。`-ifscope` 又只覆盖接口作用域的 default，mihomo
        // auto-route 装的**全局** default 要单独删，且必须先确认它指向 mihomo
        // utun：en0 的合法默认路由必须在清理后存活。
        let v4DefaultOwner = currentDefaultRouteInterface(inet6: false)
        let v6DefaultOwner = currentDefaultRouteInterface(inet6: true)
        for (iface, _) in mihomoUtuns {
            // 条目可能不存在，失败不计入聚合。
            _ = runGeneric("/sbin/route", ["-n", "delete", "default", "-ifscope", iface])
            _ = runGeneric("/sbin/route", ["-n", "delete", "-inet6", "default", "-ifscope", iface])
            // 归属已确证，删除失败（含超时）是真实失败，计入聚合。
            if v4DefaultOwner == iface {
                let ok = runGenericChecked("/sbin/route", ["-n", "delete", "default"]).ok
                if !ok { cleanupFailed = true }
                log("cleanupTUNResidual: global default pointed at \(iface), delete \(ok ? "ok" : "FAILED")")
            }
            if v6DefaultOwner == iface {
                let ok = runGenericChecked("/sbin/route", ["-n", "delete", "-inet6", "default"]).ok
                if !ok { cleanupFailed = true }
                log("cleanupTUNResidual: global IPv6 default pointed at \(iface), delete \(ok ? "ok" : "FAILED")")
            }
        }

        // 网段路由可能不存在，失败不计入聚合。
        _ = runGeneric("/sbin/route", ["-n", "delete", "198.18.0.0/15"])

        // utun can't be `destroy`ed, but down + address removal makes the system
        // stop using it for DNS/routing. 接口与地址已确证存在，命令失败即真实失败。
        for (iface, addr) in mihomoUtuns {
            let downOK = runGenericChecked("/sbin/ifconfig", [iface, "down"]).ok
            let deleteOK = runGenericChecked("/sbin/ifconfig", [iface, "inet", addr, "delete"]).ok
            if downOK && deleteOK {
                log("cleanupTUNResidual: \(iface) down + deleted \(addr)")
            } else {
                cleanupFailed = true
                log("cleanupTUNResidual: \(iface) FAILED (down=\(downOK), delete \(addr)=\(deleteOK))")
            }
        }

        // 不可执行全局 `route -n flush`：它冲掉整张路由表，包括 Tailscale 等
        // 其他 VPN 的注入路由。这里只按接口作用域删 fake-ip 网段，条目可能不
        // 存在，失败不计入聚合。
        for (iface, _) in mihomoUtuns {
            _ = runGeneric("/sbin/route", ["-n", "delete", "198.18.0.0/15", "-ifscope", iface])
        }

        // 已知限制：split-route 模式下 mihomo 装的几百条非默认、非 198.18 网段的
        // 路由不逐条删除。`ifconfig down` 会清掉它们的 RTF_UP，查找会跳过它们并
        // 回落到物理网卡。逐条精确删需要 500+ 次进程生成，XPC 调用可能中途超时，
        // 留下半清理状态。
        log("cleanupTUNResidual: split 路由残留（如有）依赖 if_down 清 RTF_UP 惰性化，不逐条删除（已知设计限制）")

        // 返回 false 时由 GUI 侧 sweep 下轮续修。
        return !cleanupFailed
    }

    /// 当前全局默认路由指向的接口。返回 nil 表示归属不明，调用方须跳过全局
    /// default 的删除：宁可留一条惰性残留，也不能误删物理网卡的默认路由。
    private static func currentDefaultRouteInterface(inet6: Bool) -> String? {
        let args = inet6 ? ["-n", "get", "-inet6", "default"] : ["-n", "get", "default"]
        guard let out = runGeneric("/sbin/route", args) else { return nil }
        for line in out.split(separator: "\n") {
            let t = line.trimmingCharacters(in: .whitespaces)
            if t.hasPrefix("interface:") {
                let v = t.dropFirst("interface:".count).trimmingCharacters(in: .whitespaces)
                return v.isEmpty ? nil : v
            }
        }
        return nil
    }

    private static func runGeneric(_ executable: String, _ args: [String]) -> String? {
        runGenericChecked(executable, args).stdout
    }

    /// 同时回报退出状态：ifconfig down 成功时 stdout 为空，只看 stdout 无法判断
    /// 失败。超时被 terminate 同样计为失败。
    private static func runGenericChecked(_ executable: String, _ args: [String]) -> (stdout: String?, ok: Bool) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: executable)
        p.arguments = args
        let pipe = Pipe(); p.standardOutput = pipe; p.standardError = Pipe()

        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.global())
        timer.schedule(deadline: .now() + 5.0)
        timer.setEventHandler {
            if p.isRunning {
                log("runGeneric timeout: killing \(executable) \(args)")
                p.terminate()
            }
        }

        do {
            try p.run()
            timer.resume()
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            p.waitUntilExit()
            timer.cancel()
            return (String(data: data, encoding: .utf8), p.terminationStatus == 0)
        } catch {
            timer.cancel()
            return (nil, false)
        }
    }
}
