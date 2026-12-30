import Foundation

var failures = 0
func expect(_ cond: Bool, _ what: String) {
    if !cond { failures += 1; print("  ✗ FAIL: \(what)") } else { print("  ✓ \(what)") }
}
func finishes(within seconds: Double, _ op: @escaping @MainActor () async -> Void) async -> Bool {
    await withCheckedContinuation { cont in
        let once = NSLock(); var done = false
        func end(_ ok: Bool) {
            once.lock(); defer { once.unlock() }
            if !done { done = true; cont.resume(returning: ok) }
        }
        Task { @MainActor in await op(); end(true) }
        DispatchQueue.global().asyncAfter(deadline: .now() + seconds) { end(false) }
    }
}

print("── 刷新合并 ──")
@MainActor final class Probe { var runs = 0; let r = RefreshCoalescer() }
do {
    let p = await Probe()
    _ = await finishes(within: 3) {
        await withTaskGroup(of: Void.self) { g in
            for _ in 0..<5 { g.addTask { @MainActor in await p.r.run { p.runs += 1; try? await Task.sleep(nanoseconds: 100_000_000) } } }
        }
    }
    expect(await p.runs == 1, "并发请求合并成一轮")

    let q = await Probe()
    let ok = await finishes(within: 2) {
        await q.r.run { q.runs += 1; await q.r.run { q.runs += 1 } }
    }
    expect(ok, "刷新过程中再次请求刷新不会卡死")
    expect(await q.runs == 2, "内层请求就地执行一次")

    let loop = await Probe()
    @MainActor func recurse() async { loop.runs += 1; await loop.r.run { await recurse() } }
    let bounded = await finishes(within: 2) { await loop.r.run { await recurse() } }
    let runs = await loop.runs
    expect(bounded && runs <= 3, "互相触发时不会无限递归")

    let after = await finishes(within: 2) { await q.r.run { q.runs += 1 } }
    let total = await q.runs
    expect(after && total == 3, "结束后可以正常发起下一轮")

    let d = await Probe()
    _ = await finishes(within: 3) {
        await d.r.run {
            d.runs += 1
            RefreshCoalescer.detachedFromRefresh { await d.r.run { d.runs += 10 } }
            try? await Task.sleep(nanoseconds: 200_000_000)
        }
    }
    try? await Task.sleep(nanoseconds: 200_000_000)
    expect(await d.runs == 1, "派生的后台工作并入当前轮，不与之并行")
}

do {
    let p = await Probe()
    var child: Task<Void, Never>?
    await p.r.run {
        child = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 200_000_000)
            await withTaskGroup(of: Void.self) { g in
                for _ in 0..<4 { g.addTask { @MainActor in await p.r.run { p.runs += 1; try? await Task.sleep(nanoseconds: 50_000_000) } } }
            }
        }
    }
    await child?.value
    expect(await p.runs == 1, "刷新中启动的长期任务，之后仍按普通请求合并")
}

print("── 探测排程 ──")
expect(TUNProbeSchedule.delay(requested: 2, settleRemaining: 30, busy: true) == 30.5, "开启验收：持锁且在稳定窗内，顺延而不是丢弃")
expect(TUNProbeSchedule.delay(requested: 0, settleRemaining: 0, busy: false) == 0, "平时立即执行")
expect(TUNProbeSchedule.delay(requested: 0, settleRemaining: 0, busy: true) == nil, "持锁时不接受立即执行")
expect(TUNProbeSchedule.delay(requested: 40, settleRemaining: 10, busy: false) == 40, "请求本就更晚则不变")

print("── 绑定网卡还原 ──")
let suite = "tun-egress-tests-\(getpid())"
let store = UserDefaults(suiteName: suite)!
expect(TunEgressRecord.userValue(store: store) == nil, "未开启时无记录")
TunEgressRecord.update("en9", store: store)
expect(TunEgressRecord.userValue(store: store) == nil, "未开启时的设置改动不产生记录")
TunEgressRecord.begin(current: "en7", store: store)
TunEgressRecord.begin(current: "en0", store: store)
expect(TunEgressRecord.userValue(store: store) == "en7", "隧道重建不会把临时出网口当成用户设置")
TunEgressRecord.update("", store: store)
expect(TunEgressRecord.userValue(store: store) == "", "期间改成「自动」会被记住")
TunEgressRecord.end(store: store)
expect(TunEgressRecord.userValue(store: store) == nil, "关闭后清除记录")
TunEgressRecord.begin(current: "en7", store: store)
expect(TunEgressRecord.valueToRestore(onDisk: "en0", store: store) == "en7" && TunEgressRecord.userValue(store: store) == "en7",
       "磁盘是临时值时要写回，写成功前保留记录")
expect(TunEgressRecord.valueToRestore(onDisk: "en7", store: store) == nil && TunEgressRecord.userValue(store: store) == nil,
       "临时出网口没写进去时直接作废记录，不拦后续改动")
TunEgressRecord.begin(current: "", store: store)
expect(TunEgressRecord.valueToRestore(onDisk: "", store: store) == nil && TunEgressRecord.userValue(store: store) == nil,
       "原本是「自动」时同样作废")
expect(TunEgressRecord.valueToRestore(onDisk: "en0", store: store) == nil, "没有记录时不改配置")
store.removePersistentDomain(forName: suite)

print(failures == 0 ? "全部通过" : "\(failures) 项失败")
exit(failures > 0 ? 1 : 0)
