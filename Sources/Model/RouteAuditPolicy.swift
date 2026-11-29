import Foundation

/// 路由巡检的快照与判定 —— 纯逻辑，不碰进程、不碰路由表。
///
/// 为什么单独成文件：真实拓扑问题（Tailscale 换节点 IP、mihomo 重载抢路由）
/// 在测试机上复现不出来，但"看到什么该做什么"必须能回归。这里只依赖
/// `RouteTable.Drift`，所以可以随着 `HelperProtocol.swift` 一起编进测试套件。
///
/// 背景（1.6.0 现场）：本机曾把对端网段装成静态路由（`route add -interface
/// utunN`）。那条路把**接口地址**钉死了：Tailscale 换节点后，`100.100.1.20/32`
/// 仍指向 utun3，而 utun3 上已没有那个地址，于是所有 100.x 连接
/// `EADDRNOTAVAIL`；又因为巡检只比"网段归谁"，它一路报"归属正常"。地址是拓扑
/// 里变化最频繁、后果最直接的那一层，必须单独留痕；而处置只能是"重推 mihomo
/// 的排除项"，绝不能再去动系统路由表。

/// 对端接口地址的时点快照。
struct PeerAddressSnapshot: Equatable {
    /// peer id → (interface → addresses)
    var byPeer: [String: [String: [String]]] = [:]

    var isEmpty: Bool { byPeer.isEmpty }

    /// 逐条列出与旧快照的差异，供日志直接打印。
    ///
    /// 描述里刻意区分「新增」与「消失」：只有新增才需要重推排除项（新的 /32
    /// 要新的一条 `route-exclude-address`），消失什么都不用做。这条区分后来
    /// 成了 `addressChangeRequiresRepush` 的判据，所以文案与判定是耦合的 ——
    /// 改文案必须同步改判定，测试套件钉住了这一点。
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

    /// 地址变化是否要求重推排除项（新增地址需要新的 `/32` 排除）。
    static func addressChangeRequiresRepush(_ changes: [String]) -> Bool {
        changes.contains { $0.contains("新增") }
    }

    /// 巡检发现异常后该做什么。
    static func auditAction(for drift: [RouteTable.Drift]) -> RouteAuditAction {
        guard !drift.isEmpty else { return .none }
        if drift.contains(where: { $0.kind == .hijackedByOurTun }) { return .repushExclusions }
        return .reportOnly
    }

    /// 无人承载连续多少轮巡检后，才认定「对端不会自己恢复」。
    ///
    /// 对端重连时重装路由通常是秒级，而巡检 30 秒一轮：第一轮看到 missing
    /// 很可能只是 tailscaled 正在 Reconfig。连续两轮（≈30–60 秒）仍然没有
    /// 承载，再等下去也不会变 —— 这时才值得给用户一个可点的修复入口。
    static let missingEscalationRounds = 2

    /// 维护「CIDR → 连续无人承载轮数」，返回本轮已达到升级轮数的前缀。
    ///
    /// `cidrs` 是本轮仍 missing 的集合；不在集合里的前缀立即清零，避免
    /// 一次恢复之后旧计数还在、下次轻微抖动就被误升级。
    static func escalateMissing(_ cidrs: [String], streak: inout [String: Int]) -> [String] {
        let current = Set(cidrs)
        streak = streak.filter { current.contains($0.key) }
        for cidr in current { streak[cidr, default: 0] += 1 }
        return cidrs.filter { (streak[$0] ?? 0) >= missingEscalationRounds }.sorted()
    }
}

/// 撤回旧静态路由的**后果**复核 —— 纯逻辑，不碰路由表。
///
/// 1.6.0 现场（报告附录）：升级撤回旧静态路由的那一刻，`100.64/10` 整条从
/// 路由表消失，Tailscale 的 100.x 随之全断；而 tailscaled 只在 Reconfig 时
/// 装路由，外部删掉后不会自己补（实测要 `tailscale down && tailscale up`）。
///
/// 原因不是「删错了条目」—— Helper 删前确实重验了接口归属。问题在于：记账只能
/// 证明这条路由是本应用 `route add` 的，**不能证明对端不需要它**。升级前的机器
/// 上，那条 `100.64/10` 往往就是当时唯一的承载（tailscaled 正在重注册，路由
/// 还没装回来，本应用顺手补了一条并记账）。删掉它，等于替对端把它仅有的路由
/// 也带走了。删完不回头看，一次清理就变成一次断网。
///
/// 所以撤回必须做前后快照对比，且判据只认「撤回前有人承载、撤回后无人承载」：
/// 撤回前本来就没有承载的（对端正在重连）不能算到这次撤回头上。
enum PeerRouteWithdrawal {

    struct Loss: Equatable {
        let cidr: String
        /// 撤回前承载该前缀的接口。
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

/// 巡检结论对应的动作。
enum RouteAuditAction: Equatable {
    /// 无需动作。
    case none
    /// 本机 TUN 抢了对端网段：重推 `tun.route-exclude-address`。
    /// **不装路由** —— `route add -interface` 会把接口地址钉死，换 IP 后那条
    /// 路由就是黑洞。
    case repushExclusions
    /// 没有任何接口承载：对端隧道自己会重建，这里只记录、不动手。
    case reportOnly
}
