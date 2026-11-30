import Foundation

/// 「utun 不见了」这件事到底该等多久、等几次，才能算故障。
///
/// 现场事故（1.6.0，build 155）：用户点应用 → 内核 `PUT /configs?force=true`
/// 重载 → mihomo 拆掉旧 utun、再按新配置重建，中间有 1–3 秒没有 utun。30 秒
/// 巡检恰好在窗口里采样，一次快照就宣布「TUN 接口丢失」，**永久关掉 TUN**，
/// 还顺手按网段盲删了静态路由。用户看到的是"点一下就把代理关了"。
///
/// 所以判据从「一次采样」改成「持续缺失一段时间」（默认 10 秒，跨多个采样点），
/// 并且窗口内任何一次探到接口回来就立刻撤销怀疑。逻辑单独成类型，是为了能用
/// 注入的时钟做回归 —— 定时器行为线上无法复现，纯逻辑可以。
struct TunLossWindow: Equatable {

    enum Verdict: Equatable {
        /// 接口在：无异常，顺手清掉怀疑状态。
        case present
        /// 还没到判定时间：继续保持观察，不要动 TUN。
        case pending(elapsed: TimeInterval)
        /// 持续缺失已超过阈值：可以按故障处理了。
        case confirmed(seconds: TimeInterval)
    }

    /// 连续缺失多久才认账。重载窗口实测 1–3 秒，取 10 秒留足余量。
    let threshold: TimeInterval
    /// 第一次观察到缺失的时刻。
    private(set) var firstMissedAt: Date?

    init(threshold: TimeInterval = 10) {
        self.threshold = threshold
    }

    /// 喂一次观测。
    ///
    /// `missing` 为假时立即复位：中间任何一次"看到了"都证明接口还在，之前那次
    /// 缺失只是重载窗口里的抖动。
    mutating func observe(missing: Bool, at now: Date) -> Verdict {
        guard missing else {
            firstMissedAt = nil
            return .present
        }
        guard let first = firstMissedAt else {
            firstMissedAt = now
            return .pending(elapsed: 0)
        }
        let elapsed = now.timeIntervalSince(first)
        return elapsed >= threshold ? .confirmed(seconds: elapsed) : .pending(elapsed: elapsed)
    }

    /// 外部已经明确知道「接口其实还在」时复位（例如 pin 名变了但物理接口健康）。
    mutating func reset() { firstMissedAt = nil }

}

extension TunLossWindow.Verdict {

    /// 这次采样要不要把接口当成「还在」。
    ///
    /// `pending` 算在：这正是修复的核心 —— 重载窗口里的缺失不能立刻改变
    /// `tunOn` 的推导结果，否则会触发整条 OFF 级联（清路由、回滚 DNS、把开关
    /// 翻掉）。只有 `confirmed` 才允许松手。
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
