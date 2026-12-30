import Foundation

// MARK: - 网关 DNS 监听的真实体检
// 用真实 DNS 查询判断网关是否健康，不解析 `netstat` 输出：macOS 27.3 上从 App 里 fork 的
// netstat 输出 0 字节，会被误判成「没监听」。一个 NOERROR 应答同时证明监听存在且解析路径通；
// SERVFAIL/NXDOMAIN 一律不算健康。
//
// 只有「配置里的网关声明丢了」允许重载内核。探测不到应答只报告：重载会丢掉全部在途连接，
// 却修不了端口被占用、内核还没绑好或上游解析失败。

/// 「配置声明了网关」的唯一口径。
let kGatewayDNSListen = "0.0.0.0:53"

/// 一次地址级探测的结果，和它的地址绑在一起（日志/归因都要能指名道姓）。
struct GatewayDNSObservation: Equatable {
    let address: String
    let outcome: DNSProbe.Outcome
}

enum GatewayDNSVerdict: Equatable {
    case healthy(lanAddresses: [String])
    /// 配置里的网关声明丢了（`allow-lan` 关 / `dns.listen` 不是 0.0.0.0:53）。
    case declarationDrift(allowLan: Bool, dnsListen: String?)
    /// 声明在，但局域网地址上没有 NOERROR 应答。
    ///   - `gotReply`：有字节回来但 RCODE≠0（SERVFAIL 等）→ DNS 活着，上游/规则坏了
    ///   - `loopbackAnswered`：127.0.0.1:53 拿到 NOERROR → 内核 DNS 活着，
    ///     只是没在局域网地址上应答（监听范围/端口占用）
    case lanUnanswered(lanAddresses: [String], gotReply: Bool, loopbackAnswered: Bool)
    /// 探测没能得出结论（没有可探测的物理网卡地址等）：不打任何结论，也不动内核。
    case undetermined(String)

    /// 唯一允许重载内核的分支。新增结论默认不允许：重载修不了端口占用，只会再断一次网。
    var allowsKernelReload: Bool {
        if case .declarationDrift = self { return true }
        return false
    }

    var isHealthy: Bool {
        if case .healthy = self { return true }
        return false
    }
}

enum GatewayDNSCheck {
    /// - Parameters:
    ///   - allowLan / dnsListen: 取自配置文件，不是运行态。
    ///   - lan: 每个局域网 IPv4 地址各一条观测；空表示没有可探测地址。
    ///   - loopback: 对 127.0.0.1:53 的观测，用来区分「内核 DNS 死了」和「内核 DNS 活着但没绑在
    ///     LAN 地址上」。
    static func evaluate(allowLan: Bool,
                         dnsListen: String?,
                         lan: [GatewayDNSObservation],
                         loopback: DNSProbe.Outcome) -> GatewayDNSVerdict {
        // 声明优先：声明丢了是唯一可修的漂移，且不依赖任何探测。
        guard allowLan, dnsListen == kGatewayDNSListen else {
            return .declarationDrift(allowLan: allowLan, dnsListen: dnsListen)
        }
        // 2. 没有可探测的局域网地址 → 不下结论，绝不因为「探不到」去动内核。
        guard !lan.isEmpty else {
            return .undetermined("没有可探测的局域网 IPv4 地址")
        }
        // 3. 任何一个局域网地址拿到 NOERROR 就算健康：wildcard 监听对所有
        //    局域网地址一视同仁，某个地址不答通常是对端网络策略，不是监听问题。
        let answered = lan.filter { $0.outcome == .valid }.map(\.address)
        if !answered.isEmpty {
            return .healthy(lanAddresses: answered)
        }
        return .lanUnanswered(
            lanAddresses: lan.map(\.address),
            gotReply: lan.contains { $0.outcome != .never },
            loopbackAnswered: loopback == .valid
        )
    }
}

// MARK: - 唯一的 socket 半边

/// 与 `AppModel.probeLocalDNS53Once` 口径一致但故意不复用：那条路径每次写系统 DNS 前都要跑，
/// 改动风险高；这里只服务诊断。
enum GatewayDNSProbe {
    /// `queryName` 默认走 fake-ip 覆盖内的名字，健康路径由 mihomo 本地应答，不依赖上游可达性。
    /// `host` 只接受地址字面量；超时返回 `.never`。
    nonisolated static func probe(host: String,
                                  port: UInt16 = 53,
                                  queryName: String = DNSProbe.probeHost,
                                  timeout: TimeInterval = 1.2) async -> DNSProbe.Outcome {
        await Task.detached(priority: .utility) { () -> DNSProbe.Outcome in
            let p = DNSProbe(txID: UInt16.random(in: 0x0101...0xfffe))
            let query = p.query(host: queryName)

            var addr = sockaddr_in()
            addr.sin_family = sa_family_t(AF_INET)
            addr.sin_port = in_port_t(port).bigEndian
            guard inet_pton(AF_INET, host, &addr.sin_addr) == 1 else { return .never }

            let fd = socket(AF_INET, SOCK_DGRAM, 0)
            guard fd >= 0 else { return .never }
            defer { close(fd) }
            var tv = timeval(tv_sec: Int(max(0, timeout)),
                             tv_usec: suseconds_t(max(0, timeout - floor(timeout)) * 1_000_000))
            setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

            let sent = query.withUnsafeBytes { raw -> Int in
                withUnsafePointer(to: &addr) { aptr -> Int in
                    aptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                        sendto(fd, raw.baseAddress, query.count, 0, sa,
                               socklen_t(MemoryLayout<sockaddr_in>.size))
                    }
                }
            }
            guard sent == query.count else { return .never }

            var buf = [UInt8](repeating: 0, count: 512)
            let n = withUnsafeMutablePointer(to: &addr) { aptr -> Int in
                aptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                    var len = socklen_t(MemoryLayout<sockaddr_in>.size)
                    return recvfrom(fd, &buf, buf.count, 0, sa, &len)
                }
            }
            guard n > 0 else { return .never }
            return p.validate(response: Data(buf[0..<n]))
        }.value
    }
}
