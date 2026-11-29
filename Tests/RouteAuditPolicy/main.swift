import Foundation

// Compiles the shipping policy (Sources/Model/RouteAuditPolicy.swift) and the real
// drift comparison (Sources/XPC/HelperProtocol.swift) in.
//
// 现场事故（1.6.0）：Tailscale 节点 IP 换了，本机那批静态 `100.x/32` 还指着老地址，
// 所有 100.x 连接 `EADDRNOTAVAIL`；而巡检只比"网段归谁"，一路报"归属正常"。
// 这套钉住两件事：地址变化必须能被看见（且只有"新增"才值得重推），异常必须
// 分得出"我们抢了对端"（重推排除项）与"没人承载"（只报告，等对端自己重建）。

var failures = 0, checks = 0
func expect(_ cond: Bool, _ what: String) {
    checks += 1
    if !cond { failures += 1; print("  ✗ FAIL: \(what)") } else { print("  ✓ \(what)") }
}
func section(_ s: String) { print("\n── \(s) ──") }

func snap(_ byPeer: [String: [String: [String]]]) -> PeerAddressSnapshot {
    PeerAddressSnapshot(byPeer: byPeer)
}

func drift(_ cidr: String, expected: String, actual: String?, _ kind: RouteTable.Drift.Kind) -> RouteTable.Drift {
    RouteTable.Drift(cidr: cidr, expected: expected, actual: actual, kind: kind)
}

// MARK: - 地址快照

section("地址变化必须可见")
let before = snap(["peer-a": ["utun3": ["100.100.1.20"]]])
expect(before.changes(from: before).isEmpty, "同一份快照 → 无差异")
let afterRenumber = snap(["peer-a": ["utun3": ["100.100.1.21"]]])
let renumber = afterRenumber.changes(from: before)
expect(renumber.count == 1, "换 IP 产生且仅产生一条差异（\(renumber.count)）")
expect(renumber.first?.contains("100.100.1.21") == true, "差异里带新地址")
expect(renumber.first?.contains("新增") == true, "新地址标为新增")
expect(renumber.first?.contains("100.100.1.20") == true, "差异里保留旧地址")

section("地址集合的三种变化")
let grow = snap(["peer-a": ["utun3": ["100.100.1.20", "100.100.1.21"]]]).changes(from: before)
expect(grow.count == 1 && grow[0].contains("新增 100.100.1.21"), "只多一个地址")
let shrink = before.changes(from: snap(["peer-a": ["utun3": ["100.100.1.20", "100.100.1.22"]]]))
expect(shrink.count == 1 && shrink[0].contains("消失 100.100.1.22"), "只少一个地址")
let same = snap(["peer-a": ["utun3": ["100.100.1.20"]]]).changes(from: before)
expect(same.isEmpty, "集合相同（顺序无关）不算变化")

section("接口与对端消失")
let ifaceGone = snap(["peer-a": [:]]).changes(from: before)
expect(ifaceGone.count == 1 && ifaceGone[0].contains("接口消失"), "接口消失单独成条")
let peerGone = snap([:]).changes(from: before)
expect(peerGone.count == 1 && peerGone[0].contains("对端消失"), "对端消失单独成条")
let peerAdded = before.changes(from: snap([:]))
expect(peerAdded.count == 1 && peerAdded[0].contains("新增"), "新对端视为新增")

section("多对端排序稳定")
let oldMulti = snap(["peer-b": ["utun4": ["100.64.0.2"]], "peer-a": ["utun3": ["100.100.1.20"]]])
let newMulti = snap(["peer-b": ["utun4": ["100.64.0.3"]], "peer-a": ["utun3": ["100.100.1.21"]]])
let multi = newMulti.changes(from: oldMulti)
expect(multi.count == 2, "两条对端各一条差异")
expect(multi[0].hasPrefix("peer-a"), "按 peer id 排序，peer-a 在前")
expect(multi[1].hasPrefix("peer-b"), "peer-b 在后")

// MARK: - 该不该重推排除项

section("只有新增需要重推")
expect(RouteAuditPolicy.addressChangeRequiresRepush(["peer-a / utun3：新增 100.100.1.21"]), "新增 → 重推")
expect(!RouteAuditPolicy.addressChangeRequiresRepush(["peer-a / utun3：消失 100.100.1.22"]), "消失 → 不动")
expect(!RouteAuditPolicy.addressChangeRequiresRepush(["peer-a / utun3：接口消失（原 100.100.1.20）"]), "接口消失 → 不动")
expect(!RouteAuditPolicy.addressChangeRequiresRepush(["peer-a：对端消失（原 100.100.1.20）"]), "对端消失 → 不动")
expect(!RouteAuditPolicy.addressChangeRequiresRepush([]), "无变化 → 不动")
expect(RouteAuditPolicy.addressChangeRequiresRepush(["peer-a / utun3：新增 100.100.1.21，消失 100.100.1.20"]), "新增+消失 → 重推")

// MARK: - 巡检动作

section("巡检动作分类")
expect(RouteAuditPolicy.auditAction(for: []) == .none, "无异常 → none")
expect(RouteAuditPolicy.auditAction(
    for: [drift("100.64.0.0/10", expected: "utun3", actual: "utun100", .hijackedByOurTun)]
) == .repushExclusions, "被本机 TUN 抢占 → 重推排除项")
expect(RouteAuditPolicy.auditAction(
    for: [drift("100.64.0.0/10", expected: "utun3", actual: nil, .missing)]
) == .reportOnly, "无人承载 → 只报告（对端隧道会自己重建）")
expect(RouteAuditPolicy.auditAction(for: [
    drift("100.64.0.0/10", expected: "utun3", actual: nil, .missing),
    drift("100.100.1.0/24", expected: "utun4", actual: "utun100", .hijackedByOurTun)
]) == .repushExclusions, "混合时抢占优先")
expect(RouteAuditPolicy.auditAction(
    for: [drift("100.64.0.0/10", expected: "utun3", actual: "utun3", .missing)]
) == .reportOnly, "任意非空异常都有结论，不会返回 none")

// MARK: - 撤回旧静态路由的后果复核

section("撤回后仍然有人承载 → 不算损失")
func entry(_ cidr: String, _ iface: String, gateway: String? = nil, flags: String = "USc") -> RouteTable.Entry {
    RouteTable.Entry(cidr: cidr, interface: iface, flags: flags, gateway: gateway ?? iface)
}
let expected: [String: String] = ["100.64.0.0/10": "utun3", "100.100.100.100/32": "utun3"]
let beforeWithdraw = [
    entry("100.64.0.0/10", "utun3"),
    entry("100.100.100.100/32", "utun3"),
]
expect(PeerRouteWithdrawal.losses(expected: expected,
                                  before: beforeWithdraw,
                                  after: beforeWithdraw).isEmpty,
       "撤回前后完全一致 → 无损失")
let oneLost = PeerRouteWithdrawal.losses(expected: expected,
                                         before: beforeWithdraw,
                                         after: [entry("100.64.0.0/10", "utun3")])
expect(oneLost == [PeerRouteWithdrawal.Loss(cidr: "100.100.100.100/32", carrier: "utun3")],
       "丢了对端唯一承载 → 报损失（且带原承载接口）")

section("真正的事故形态：整条 100.64/10 消失")
let wipe = PeerRouteWithdrawal.losses(expected: expected, before: beforeWithdraw, after: [])
expect(wipe.count == 2, "两条对端前缀都没了（\(wipe.count)）")
expect(wipe.first?.cidr == "100.100.100.100/32", "按 CIDR 字符串排序，100.100 在 100.64 前")
expect(wipe.first?.describe.contains("无承载") == true, "描述直接说清后果")

section("撤回前本来就没承载 → 不算这次撤回的账")
expect(PeerRouteWithdrawal.losses(expected: expected, before: [], after: []).isEmpty,
       "对端正在重连、撤回前就空 → 不报损失")
expect(PeerRouteWithdrawal.losses(expected: expected,
                                  before: [entry("100.64.0.0/10", "utun3")],
                                  after: []).count == 1,
       "只有撤回前存在的那条算损失")

section("换接口承载不算损失")
expect(PeerRouteWithdrawal.losses(expected: expected,
                                  before: beforeWithdraw,
                                  after: [entry("100.64.0.0/10", "utun9"),
                                          entry("100.100.100.100/32", "utun9")]).isEmpty,
       "前缀仍有人承载（即使换了接口）→ 不报损失")

section("scoped / 非 expected 前缀都不参与")
expect(PeerRouteWithdrawal.losses(expected: expected,
                                  before: [entry("100.64.0.0/10", "utun3", flags: "UScI")],
                                  after: []).isEmpty,
       "scoped 路由本来就不算承载")
expect(PeerRouteWithdrawal.losses(expected: expected,
                                  before: [entry("203.0.113.0/24", "utun3")],
                                  after: []).isEmpty,
       "与对端无关的前缀丢了不归撤回复核管")
expect(PeerRouteWithdrawal.losses(expected: [:],
                                  before: beforeWithdraw,
                                  after: []).isEmpty,
       "没有对端期望集合 → 不做任何判定")

// MARK: - 无人承载的升级节奏

section("连续两轮 missing 才升级")
var streak: [String: Int] = [:]
expect(RouteAuditPolicy.escalateMissing(["100.64.0.0/10"], streak: &streak).isEmpty,
       "第 1 轮 missing：先等对端自己恢复")
expect(streak["100.64.0.0/10"] == 1, "轮数记 1")
expect(RouteAuditPolicy.escalateMissing(["100.64.0.0/10"], streak: &streak) == ["100.64.0.0/10"],
       "第 2 轮仍 missing：升级为可操作提示")
expect(streak["100.64.0.0/10"] == 2, "轮数记 2")

section("恢复后计数清零")
expect(RouteAuditPolicy.escalateMissing([], streak: &streak).isEmpty, "本轮恢复 → 不升级")
expect(streak["100.64.0.0/10"] == nil, "恢复即清零，下次从 1 重新计")
_ = RouteAuditPolicy.escalateMissing(["100.64.0.0/10"], streak: &streak)
expect(streak["100.64.0.0/10"] == 1, "重新计数")

section("多条前缀各自计时")
var multiStreak: [String: Int] = [:]
_ = RouteAuditPolicy.escalateMissing(["100.64.0.0/10"], streak: &multiStreak)
let escalated = RouteAuditPolicy.escalateMissing(["100.64.0.0/10", "100.100.100.100/32"], streak: &multiStreak)
expect(escalated == ["100.64.0.0/10"], "只有连续两轮的那条升级，新出现的不升级")
expect(multiStreak["100.100.100.100/32"] == 1, "新前缀记 1 轮")
expect(RouteAuditPolicy.escalateMissing(["100.64.0.0/10", "100.100.100.100/32"], streak: &multiStreak)
        == ["100.100.100.100/32", "100.64.0.0/10"], "两条都满两轮后都升级（输出按 CIDR 排序）")

print("\n\(checks - failures)/\(checks) 通过")
if failures > 0 {
    print("\(failures) 项失败")
    exit(1)
}
