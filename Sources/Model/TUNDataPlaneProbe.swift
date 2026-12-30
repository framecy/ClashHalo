import Foundation

// MARK: - TUN data-plane probe
//
// `configd` can detach and re-attach `utun100` underneath mihomo, leaving it with
// a dead file descriptor. The interface and route tables still look healthy, but
// every packet is dropped, so "interface exists" does not prove the data plane works.

struct DNSProbe {
    let txID: UInt16

    /// Hostname used by the data-plane probe.
    ///
    /// Do not use a `*.local` name here. Names in the fake-ip-filter (`+.local`, `+.lan`,
    /// `+.home`, …) are resolved against real upstream DNS, so the result would depend on
    /// upstream reachability instead of the tunnel. This name is in no filter list, so
    /// mihomo answers it from local state with NOERROR. `.invalid` is reserved by RFC 2606.
    static let probeHost = "probe.dsh.invalid"

    func query(host: String = DNSProbe.probeHost) -> Data {
        var d = Data()
        d.append(UInt8(txID >> 8)); d.append(UInt8(txID & 0xff))
        d.append(0x01); d.append(0x00)
        d.append(0x00); d.append(0x01)
        d.append(0x00); d.append(0x00)
        d.append(0x00); d.append(0x00)
        d.append(0x00); d.append(0x00)
        for label in host.split(separator: ".") {
            d.append(UInt8(label.utf8.count))
            d.append(contentsOf: label.utf8)
        }
        d.append(0x00)
        d.append(0x00); d.append(0x01)
        d.append(0x00); d.append(0x01)
        return d
    }

    /// Decide whether `response` is a valid DNS reply to *this* probe.
    ///
    /// Only NOERROR counts. mihomo's dns-hijack answers SERVFAIL even when every lookup
    /// fails, so SERVFAIL is the signature of an outage, not proof of life. NXDOMAIN is
    /// rejected too: a probe host blackholed by a rule would otherwise look healthy.
    /// Returns `never` for empty/truncated packets so a timeout is not confused with a
    /// malformed-but-present reply.
    enum Outcome: Equatable { case valid, never, malformed, mismatch, refused }
    func validate(response: Data) -> Outcome {
        guard response.count >= 12 else { return response.isEmpty ? .never : .malformed }
        let rTx = (UInt16(response[0]) << 8) | UInt16(response[1])
        guard rTx == txID else { return .mismatch }
        // QR is the high bit of byte 2.
        let qr = (response[2] & 0x80) != 0
        guard qr else { return .malformed }
        // RCODE is the low nibble of byte 3.
        let rcode = response[3] & 0x0f
        guard rcode == 0 else { return .refused }
        return .valid
    }
}

/// 真实出口验收里的 DNS 分类，只用于诊断，不用于判失败。
///
/// fake-ip 模式下 `/dns/query` 对普通域名本来就会返回 198.18.x 假地址。
/// 把它当成「上游 DNS 失败」会让 TUN 开启验收反复回退，永远开不起来；
/// 真正的判据只能是端到端 HTTPS。
enum TUNPublicEgressGate {
    enum DNSVerdict: Equatable {
        /// NOERROR 且至少一条非 fake-ip 的 IPv4 A 记录，说明上游真的解析过。
        case realAnswers
        /// NOERROR 但只有 fake-ip 段地址 —— fake-ip 正常，不构成失败证据。
        case fakeIPAnswers
        /// SERVFAIL / 空答案 / 结构不合法 —— 解析链路确实坏了。
        case broken
    }

    static func classify(_ payload: [String: Any]) -> DNSVerdict {
        guard (payload["Status"] as? Int) == 0 else { return .broken }
        guard let answers = payload["Answer"] as? [[String: Any]], !answers.isEmpty else {
            return .broken
        }
        var sawValid = false
        for entry in answers {
            guard let raw = entry["A"] as? String else { continue }
            let octets = raw.split(separator: ".").compactMap { UInt32($0) }
            guard octets.count == 4, octets.allSatisfy({ $0 <= 255 }) else { continue }
            sawValid = true
            if !(octets[0] == 198 && (octets[1] == 18 || octets[1] == 19)) {
                return .realAnswers
            }
        }
        return sawValid ? .fakeIPAnswers : .broken
    }

    /// 只有真实 A 记录算「上游确实解析过」。
    static func dnsSucceeded(_ payload: [String: Any]) -> Bool {
        classify(payload) == .realAnswers
    }
}

/// Decides whether a probe reply proves that **our** tunnel is alive, as opposed to
/// any resolver on the machine answering. mihomo's `dns-hijack` (`any:53`) answers
/// whatever lands on it, so a well-formed reply alone proves nothing.
///
/// The probe pins egress with `IP_BOUND_IF` and compares the reply's destination address
/// (`IP_RECVDSTADDR`) with the bound interface's own address. Do not use `IP_RECVIF`: for UDP
/// on macOS it reports a garbage index. An unattributed reply is rejected, because a false
/// "dead" costs one self-heal cycle while a false "alive" hides the blackhole.
enum TUNProbeReplyGate {

    enum Verdict: Equatable {
        case admissible
        /// Reply landed on an address the pinned interface does not own.
        case wrongAddress(expected: String, actual: String)
        /// Reply carried no destination report — never counts.
        case unattributed
        /// The probe was not pinned to an interface address, so every reply is
        /// inadmissible: the caller must resolve the address before probing.
        case notPinned
    }

    static func verdict(boundAddress: String?,
                        replyDestination: String?) -> Verdict {
        guard let bound = boundAddress, !bound.isEmpty else { return .notPinned }
        guard let actual = replyDestination, !actual.isEmpty else { return .unattributed }
        // Compare exactly: two different local addresses are two different devices.
        return actual == bound ? .admissible : .wrongAddress(expected: bound, actual: actual)
    }

    static func admits(boundAddress: String?, replyDestination: String?) -> Bool {
        verdict(boundAddress: boundAddress, replyDestination: replyDestination) == .admissible
    }
}

/// Sliding-window failure counter.
///
/// `record(success:)` returns true (recover now) when the failures among the last
/// `window` outcomes reach `failThreshold`. A single success does not clear the
/// window: a half-dead fd can still answer the occasional probe.
struct TUNDataPlaneHealthState {
    /// Outcomes of the last `window` probes, oldest-first. `true` = answered.
    private var window: [Bool] = []
    private let capacity: Int
    private let failThreshold: Int

    /// Failures currently inside the window, not a consecutive run.
    private(set) var consecutiveFailures: Int = 0

    /// 交替形态闩锁：threshold-1 补触发对当前窗口只生效一次，reset() 解除。
    private var alternateTripLatch = false

    /// Historical alias kept for call-site logging; equals `failThreshold`.
    var threshold: Int { failThreshold }

    /// - Parameters:
    ///   - threshold: mapped to `failThreshold`.
    ///   - window: ring-buffer capacity (default 6, about two probe cycles).
    ///   - failThreshold: failures-in-window needed to trip recovery
    ///     (default 4: tolerates up to 2 transient successes out of 6).
    init(threshold: Int = 4, window: Int = 6, failThreshold: Int? = nil) {
        self.capacity = max(2, window)
        self.failThreshold = max(1, failThreshold ?? max(1, threshold))
    }

    /// Record one attempt; `true` means recover now.
    ///
    /// A success never clears the window by itself. The caller clears it with `reset()`
    /// after a completed recovery, or once a full probe cycle comes back healthy.
    @discardableResult
    mutating func record(success: Bool) -> Bool {
        window.append(success)
        if window.count > capacity { window.removeFirst() }
        // Recompute after every push so a failure dropping off the ring is subtracted.
        consecutiveFailures = window.filter { !$0 }.count
        // Only a failure can trip recovery: a healthy probe landing on a window that
        // already holds enough failures must not announce the same fault again.
        guard !success else { return false }
        // Trip only when the count reaches the threshold; later failures must not
        // re-trip, because the orchestrator has already acted.
        if consecutiveFailures == failThreshold { return true }
        // 半死 fd 可能严格成败交替，窗口失败数永远停在 failThreshold-1，主条件与
        // allHealthy 都不成立。因此满窗 + 失败数达 threshold-1 + 本条是失败时也触发。
        // 闩锁保证同一窗口只触发一次，否则每隔一条失败就会重复拉起 recovery。
        if !alternateTripLatch, window.count == capacity,
           consecutiveFailures == failThreshold - 1 {
            alternateTripLatch = true
            return true
        }
        return false
    }

    /// True when the window is full and every entry is a success. The orchestrator
    /// clears the ring only then, so one lucky success cannot erase a bad burst.
    var allHealthy: Bool {
        !window.isEmpty && window.count == capacity && window.allSatisfy { $0 }
    }

    mutating func reset() {
        window.removeAll(keepingCapacity: true)
        consecutiveFailures = 0
        alternateTripLatch = false
    }
}

enum TUNProbeSchedule {
    /// 稳定窗内的请求顺延到窗口结束，而不是丢弃；持锁时只接受稍后执行的请求，
    /// 到点由执行方再次检查锁。返回 nil 表示本次不排程。
    static func delay(requested: TimeInterval, settleRemaining: TimeInterval, busy: Bool) -> TimeInterval? {
        let delay = settleRemaining > 0 ? max(requested, settleRemaining + 0.5) : requested
        return busy && delay <= 0 ? nil : delay
    }
}
