import Foundation

/// 判断 utun 缺失是否算故障。`PUT /configs?force=true` 会拆掉旧 utun 再重建，中间有 1–3 秒没有
/// 接口，单次采样会把正常重载误判为接口丢失并关掉 TUN。因此要求持续缺失超过阈值，
/// 窗口内任何一次探到接口就撤销怀疑。
struct TunLossWindow: Equatable {

    enum Verdict: Equatable {
        case present
        /// 还没到判定时间：继续保持观察，不要动 TUN。
        case pending(elapsed: TimeInterval)
        /// 持续缺失已超过阈值：可以按故障处理了。
        case confirmed(seconds: TimeInterval)
    }

    /// 连续缺失多久才认账。重载窗口实测 1–3 秒，取 10 秒留足余量。
    let threshold: TimeInterval
    private(set) var firstMissedAt: Date?
    /// 应用声明「此前的接口缺失是预期内的」的截止时刻。
    ///
    /// 大配置重载或 geo 下载拖慢时，`PUT /configs` 可以跑十几秒，期间内核 API 仍能应答，
    /// 固定阈值挡不住。所以由发起重载的调用方显式声明。
    private(set) var disruptionHoldUntil: Date?

    init(threshold: TimeInterval = 10) {
        self.threshold = threshold
    }

    /// 声明从 `now` 起 `duration` 秒内的接口缺失属于预期（配置重载 / TUN 重建）。
    ///
    /// 只延长、不缩短，并发的两次重载不会砍掉彼此的免签期。免签不影响 `firstMissedAt`：
    /// 到期后仍缺失的，按真实缺失时长结案。
    mutating func expectDisruption(for duration: TimeInterval, at now: Date) {
        let until = now.addingTimeInterval(max(0, duration))
        if let existing = disruptionHoldUntil, existing >= until { return }
        disruptionHoldUntil = until
    }

    /// `missing` 为假时立即复位：看到一次就证明接口还在。
    mutating func observe(missing: Bool, at now: Date) -> Verdict {
        guard missing else {
            firstMissedAt = nil
            return .present
        }
        guard let first = firstMissedAt else {
            firstMissedAt = now
            return .pending(elapsed: 0)
        }
        // 时钟回拨时 `elapsed` 可能为负；负数绝不能拿来判结案（也绝不能让它
        // 看起来像「已经等了很久」）。
        let elapsed = max(0, now.timeIntervalSince(first))
        if let hold = disruptionHoldUntil {
            if now < hold { return .pending(elapsed: elapsed) }
            disruptionHoldUntil = nil
        }
        return elapsed >= threshold ? .confirmed(seconds: elapsed) : .pending(elapsed: elapsed)
    }

    /// 外部已经明确知道「接口其实还在」时复位（例如 pin 名变了但物理接口健康）。
    mutating func reset() {
        firstMissedAt = nil
        disruptionHoldUntil = nil
    }

}

extension TunLossWindow.Verdict {

    /// 这次采样要不要把接口当成「还在」。`pending` 也算在：重载窗口里的缺失若改变 `tunOn` 的推导
    /// 结果，会触发整条 OFF 级联（清路由、回滚 DNS、翻掉开关）。
    var interfaceUsable: Bool {
        switch self {
        case .present, .pending: return true
        case .confirmed: return false
        }
    }

    /// 结案时缺失了多久（未结案返回 nil），用于日志措辞。
    var confirmedSeconds: TimeInterval? {
        if case .confirmed(let seconds) = self { return seconds }
        return nil
    }
}
