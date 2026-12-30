import Foundation

/// TUN IPv6 接管闸门（纯逻辑：无 UI、无进程管理、无 MainActor）。
///
/// 物理 IPv6 断供时，TUN 的 v6 auto-route 仍会把公网 v6 吸进隧道，DIRECT 连接随后报
/// `no route to host`。因此**未证实健康即按断供处理**：断供时 `tunPatchBody` 在
/// `route-exclude-address` 追加 `2000::/3`，让 v6 在内核层立即失败、应用回退 IPv4；
/// 恢复健康后移除排除项。
enum TUNIPv6Health {

    /// 断供期追加到 `tun.route-exclude-address` 的排除项：覆盖全部全球单播 IPv6，
    /// 不含 ULA（fd00::/8，Tailscale ULA 另有专条）、链路本地与多播。
    static let ipv6GlobalUnicastExclude = "2000::/3"

    struct Snapshot: Equatable {
        /// 经物理口（非 utun/lo0）的 IPv6 默认路由存在
        var hasV6DefaultRouteOnPhysical: Bool
        /// 该口存在未 deprecated 的 2000::/3 全球单播地址
        var hasFreshGlobalV6Address: Bool
        /// 主动探测：对公共 v6 DNS 的 UDP 可达性。nil = 探测本身不可用
        /// （如 socket 创建失败），此时降级为只信被动判定。
        var probeReachable: Bool?
    }

    static func isHealthy(_ s: Snapshot) -> Bool {
        guard s.hasV6DefaultRouteOnPhysical, s.hasFreshGlobalV6Address else { return false }
        return s.probeReachable != false
    }

    /// 滞回状态机，初始为「死」，避免启动早期把未证实的 v6 吸进 TUN。**首次**健康观测即
    /// 复活；此后死亡需连续 `deadStreakToKill` 次不健康，复活需连续 `aliveStreakToRevive`
    /// 次健康。
    struct Gate: Equatable {
        let aliveStreakToRevive: Int
        let deadStreakToKill: Int

        private(set) var dead: Bool = true
        private(set) var everAlive: Bool = false
        private(set) var aliveStreak: Int = 0
        private(set) var deadStreak: Int = 0

        init(aliveStreakToRevive: Int = 2, deadStreakToKill: Int = 3) {
            self.aliveStreakToRevive = aliveStreakToRevive
            self.deadStreakToKill = deadStreakToKill
        }

        enum Transition: Equatable {
            case none
            case wentAlive
            case wentDead
        }

        @discardableResult
        mutating func observe(healthy: Bool) -> Transition {
            if healthy {
                deadStreak = 0
                aliveStreak += 1
                guard dead else { return .none }
                let enough = !everAlive || aliveStreak >= aliveStreakToRevive
                guard enough else { return .none }
                everAlive = true
                dead = false
                return .wentAlive
            } else {
                aliveStreak = 0
                deadStreak += 1
                guard !dead, deadStreak >= deadStreakToKill else { return .none }
                dead = true
                return .wentDead
            }
        }
    }
}
