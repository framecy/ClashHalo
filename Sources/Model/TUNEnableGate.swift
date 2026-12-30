import Foundation

/// 「重复开启 TUN」的闸门判定。TUN 一建立就会引出一串路径变化事件，每条都
/// 重建隧道的话，每次都丢掉全部在途连接。
/// 必须保持的边界：
/// - `want == false` 或 `tunOn == false` 永远不拦。内核重启、自愈和用户重开都
///   走 `tunOn == false`，拦了 TUN 就起不来。
/// - 没有验收时间戳（`nil`）或窗口小于等于 0 时不拦。
enum TUNEnableGate {

    /// - Parameters:
    ///   - want: 本次请求的方向（true = 开启）。
    ///   - tunOn: 当前已推导出的真实状态（enable + root + 接口存在）。
    ///   - acceptedAt: 最近一次通过真实公网验收的时刻，nil 表示从未验证过。
    static func shouldSkipDuplicateEnable(
        want: Bool,
        tunOn: Bool,
        acceptedAt: Date?,
        now: Date,
        window: TimeInterval
    ) -> Bool {
        guard want, tunOn, window > 0, let acceptedAt else { return false }
        return now.timeIntervalSince(acceptedAt) < window
    }

    static func skipNote(acceptedAt: Date, now: Date) -> String {
        let elapsed = Int(now.timeIntervalSince(acceptedAt).rounded(.down))
        return "距上次验收通过 \(elapsed)s"
    }
}
