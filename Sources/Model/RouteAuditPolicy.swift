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
