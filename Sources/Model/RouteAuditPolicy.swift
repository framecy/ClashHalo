import Foundation

/// 路由巡检的快照与判定：纯逻辑，不碰进程、不碰路由表。
///
/// 对端接口地址必须单独留痕：对端换节点 IP 后网段归属可能仍然正常，连接却已失败。
/// 处置只能是重推 mihomo 的排除项，绝不能改系统路由表：`route add -interface utunN`
/// 会钉死接口地址，对端换 IP 后那条路由就是黑洞。

struct PeerAddressSnapshot: Equatable {
    /// peer id → (interface → addresses)
    var byPeer: [String: [String: [String]]] = [:]

    var isEmpty: Bool { byPeer.isEmpty }

    /// 逐条列出与旧快照的差异，供日志直接打印。
    ///
    /// 文案与判定是耦合的：`addressChangeRequiresRepush` 依赖「新增」字样，改文案必须同步
    /// 改判定。只有新增地址需要重推排除项，消失不需要处理。
    func changes(from old: PeerAddressSnapshot) -> [String] {
        var out: [String] = []
        for (peerID, current) in byPeer.sorted(by: { $0.key < $1.key }) {
            let previous = old.byPeer[peerID] ?? [:]
            for (iface, addresses) in current.sorted(by: { $0.key < $1.key }) {
                let before = previous[iface] ?? []
                guard before != addresses else { continue }
                let added = addresses.filter { !before.contains($0) }
                let removed = before.filter { !addresses.contains($0) }
                var parts: [String] = []
                if !added.isEmpty { parts.append("新增 \(added.joined(separator: "、"))") }
                if !removed.isEmpty { parts.append("消失 \(removed.joined(separator: "、"))") }
                out.append("\(peerID) / \(iface)：\(parts.joined(separator: "，"))")
            }
            for (iface, addresses) in previous.sorted(by: { $0.key < $1.key }) where current[iface] == nil {
                out.append("\(peerID) / \(iface)：接口消失（原 \(addresses.joined(separator: "、"))）")
            }
        }
        for (peerID, previous) in old.byPeer.sorted(by: { $0.key < $1.key }) where byPeer[peerID] == nil {
            let all = previous.values.flatMap { $0 }.sorted()
            out.append("\(peerID)：对端消失（原 \(all.joined(separator: "、"))）")
        }
        return out
    }
}

enum RouteAuditPolicy {

    static func addressChangeRequiresRepush(_ changes: [String]) -> Bool {
        changes.contains { $0.contains("新增") }
    }

    static func auditAction(for drift: [RouteTable.Drift]) -> RouteAuditAction {
        guard !drift.isEmpty else { return .none }
        if drift.contains(where: { $0.kind == .hijackedByOurTun }) { return .repushExclusions }
        return .reportOnly
    }

    /// 无人承载连续多少轮巡检后，才认定「对端不会自己恢复」。
    ///
    /// 对端重连时重装路由通常是秒级，而巡检 30 秒一轮，第一轮看到 missing 很可能只是
    /// tailscaled 正在 Reconfig。
    static let missingEscalationRounds = 2

    /// 维护「CIDR → 连续无人承载轮数」，返回本轮已达到升级轮数的前缀。不在 `cidrs` 里的
    /// 前缀立即清零，避免恢复之后旧计数让下次轻微抖动被误升级。
    static func escalateMissing(_ cidrs: [String], streak: inout [String: Int]) -> [String] {
        let current = Set(cidrs)
        streak = streak.filter { current.contains($0.key) }
        for cidr in current { streak[cidr, default: 0] += 1 }
        return cidrs.filter { (streak[$0] ?? 0) >= missingEscalationRounds }.sorted()
    }
}

/// 撤回旧静态路由的后果复核：纯逻辑，不碰路由表。
///
/// 记账只能证明这条路由是本应用 `route add` 的，**不能证明对端不需要它**：它可能是对端
/// 当时唯一的承载，而 tailscaled 只在 Reconfig 时装路由，被外部删掉后不会自己补。
/// 所以撤回必须做前后快照对比，且判据只认「撤回前有人承载、撤回后无人承载」。
enum PeerRouteWithdrawal {

    struct Loss: Equatable {
        let cidr: String
        let carrier: String

        var describe: String { "\(cidr) 撤回后无承载（原来由 \(carrier) 承载）" }
    }

    /// 只比对 `expected`（对端期望承载的前缀）；与对端无关的条目丢了不在此列。
    static func losses(expected: [String: String],
                       before: [RouteTable.Entry],
                       after: [RouteTable.Entry]) -> [Loss] {
        guard !expected.isEmpty else { return [] }
        func carrier(_ cidr: String, _ table: [RouteTable.Entry]) -> String? {
            // scoped 路由只服务已绑定该接口的流量，不是「这个前缀有承载」。
            table.first { $0.cidr == cidr && !$0.isScoped }?.interface
        }
        return expected.keys.sorted().compactMap { cidr in
            guard let had = carrier(cidr, before), carrier(cidr, after) == nil else { return nil }
            return Loss(cidr: cidr, carrier: had)
        }
    }
}

enum RouteAuditAction: Equatable {
    case none
    /// 本机 TUN 抢了对端网段：重推 `tun.route-exclude-address`，不装路由。
    case repushExclusions
    /// 没有任何接口承载：对端隧道自己会重建，这里只记录、不动手。
    case reportOnly
}
