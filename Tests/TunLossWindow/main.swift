import Foundation

// Compiles the shipping window (Sources/Model/TunLossWindow.swift) in.
//
// 现场事故（1.6.0，build 155）：用户点应用 → 内核整份重载 → utun 消失 1–3 秒
// → 30 秒巡检恰好采样 → 判定「接口丢失」→ 永久关闭 TUN，还顺手删了静态路由。
// 定时器行为线上无法复现，所以判据被抽成纯逻辑：这里用注入的时钟把那个窗口
// 走一遍，包含「抖动期间回来一次就撤销怀疑」和「持续缺失才算故障」。

var failures = 0, checks = 0
func expect(_ cond: Bool, _ what: String) {
    checks += 1
    if !cond { failures += 1; print("  ✗ FAIL: \(what)") } else { print("  ✓ \(what)") }
}
func section(_ s: String) { print("\n── \(s) ──") }

let t0 = Date(timeIntervalSince1970: 1_700_000_000)
func at(_ seconds: TimeInterval) -> Date { t0.addingTimeInterval(seconds) }

func verdict(of window: inout TunLossWindow, missing: Bool, _ seconds: TimeInterval) -> TunLossWindow.Verdict {
    window.observe(missing: missing, at: at(seconds))
}

// MARK: - 单次快照不再足够

section("一次缺失不算故障")
var w = TunLossWindow(threshold: 10)
expect(verdict(of: &w, missing: true, 0) == .pending(elapsed: 0), "首次缺失 → pending，而不是立刻 confirmed")
expect(verdict(of: &w, missing: true, 3) == .pending(elapsed: 3), "3 秒仍在窗口内")
if case .pending(let e) = verdict(of: &w, missing: true, 9.9) {
    expect(abs(e - 9.9) < 0.001, "9.9 秒仍在窗口内")
} else {
    expect(false, "9.9 秒不应结案")
}
expect(verdict(of: &w, missing: true, 10) == .confirmed(seconds: 10), "满 10 秒才结案")
if case .confirmed(let s) = verdict(of: &w, missing: true, 12) {
    expect(s == 12, "结案时长按首次缺失起算（\(s)s）")
} else {
    expect(false, "持续缺失应保持 confirmed")
}

// MARK: - 抖动复位

section("重载窗口：回来一次就撤销怀疑")
var flap = TunLossWindow(threshold: 10)
_ = verdict(of: &flap, missing: true, 0)
_ = verdict(of: &flap, missing: false, 2)          // utun 重建完成
expect(verdict(of: &flap, missing: true, 3) == .pending(elapsed: 0), "复位后重新从 0 计时")
expect(verdict(of: &flap, missing: true, 12) == .pending(elapsed: 9), "跨过一次抖动不会累计旧时长")

section("接口一直在：永不结案")
var steady = TunLossWindow(threshold: 10)
for s in stride(from: 0.0, through: 120.0, by: 3.0) {
    expect(verdict(of: &steady, missing: false, s) == .present, "present @\(Int(s))s")
}

section("阈值可注入")
var short = TunLossWindow(threshold: 2)
expect(verdict(of: &short, missing: true, 0) == .pending(elapsed: 0), "2 秒窗：首次 pending")
expect(verdict(of: &short, missing: true, 2) == .confirmed(seconds: 2), "2 秒窗：结案")

// MARK: - 应用自报的重载免签期

section("免签期：重载超过固定阈值也不结案")
var held = TunLossWindow(threshold: 10)
held.expectDisruption(for: 30, at: at(0))
expect(verdict(of: &held, missing: true, 0) == .pending(elapsed: 0), "免签开始时缺失 → pending")
if case .pending(let e) = verdict(of: &held, missing: true, 25) {
    expect(abs(e - 25) < 0.001, "25 秒（超过 10 秒阈值）仍在免签期内 → pending，而不是 confirmed")
} else {
    expect(false, "免签期内不应结案")
}
expect(verdict(of: &held, missing: true, 30) == .confirmed(seconds: 30), "免签到期仍缺失 → 按真实缺失时长结案")
expect(verdict(of: &held, missing: true, 45) == .confirmed(seconds: 45), "结案后时长继续累计")

section("免签期只延长，不缩短")
var extend = TunLossWindow(threshold: 10)
_ = extend.observe(missing: true, at: at(0))      // 计时从 0s 起
extend.expectDisruption(for: 30, at: at(0))
extend.expectDisruption(for: 5, at: at(0))       // 后到的短免签不能砍掉前一条
if case .pending(let e) = extend.observe(missing: true, at: at(20)) {
    expect(e == 20, "短免签没有覆盖长免签（\(e)s 仍 pending）")
} else {
    expect(false, "长免签应继续生效")
}
extend.expectDisruption(for: 60, at: at(20))      // 后到的长免签可以延长
expect(extend.observe(missing: true, at: at(40)) == .pending(elapsed: 40), "延长后的免签期内仍 pending")
expect(extend.observe(missing: true, at: at(60)) == .pending(elapsed: 60), "延长到 80s 的免签在 60s 仍 pending")
expect(extend.observe(missing: true, at: at(81)) == .confirmed(seconds: 81), "延长后的免签到期才结案")

section("免签不清空缺失计时")
var keepTimer = TunLossWindow(threshold: 10)
_ = keepTimer.observe(missing: true, at: at(0))   // 先记录一次真实缺失
keepTimer.expectDisruption(for: 5, at: at(1))
expect(keepTimer.observe(missing: true, at: at(3)) == .pending(elapsed: 3), "免签期内 pending，但计时从 0s 起")
if case .confirmed(let s) = keepTimer.observe(missing: true, at: at(12)) {
    expect(s == 12, "免签到期后按首次缺失起算（\(s)s，而不是从免签结束重新计时）")
} else {
    expect(false, "免签到期后应结案")
}

section("接口回来不会撤销已声明的免签")
var cleared = TunLossWindow(threshold: 10)
cleared.expectDisruption(for: 60, at: at(0))
_ = cleared.observe(missing: false, at: at(1))
expect(cleared.observe(missing: true, at: at(2)) == .pending(elapsed: 0), "present 之后重新缺失 → 从 0 计时，但免签仍在")
if case .pending(let e) = cleared.observe(missing: true, at: at(12)) {
    expect(e == 10, "免签未到期：即使已连续缺失 10s 也不结案")
} else {
    expect(false, "免签期内不应结案")
}
if case .confirmed(let s) = cleared.observe(missing: true, at: at(61)) {
    expect(s == 59, "免签到期后按本轮首次缺失（2s）起算（\(s)s）")
} else {
    expect(false, "免签到期后应结案")
}
var hardReset = TunLossWindow(threshold: 10)
hardReset.expectDisruption(for: 60, at: at(0))
hardReset.reset()
expect(verdict(of: &hardReset, missing: true, 5) == .pending(elapsed: 0), "reset 清空计时")
if case .confirmed(let s) = hardReset.observe(missing: true, at: at(15)) {
    expect(s == 10, "reset 同时清掉免签，按常规阈值结案（\(s)s，而不是等 60s）")
} else {
    expect(false, "reset 后不应继续免签")
}

// MARK: - 采样结论到开关语义

section("pending 必须仍算「在」")
expect(TunLossWindow.Verdict.present.interfaceUsable, "present → 可用")
expect(TunLossWindow.Verdict.pending(elapsed: 5).interfaceUsable, "pending → 仍算可用（否则整条 OFF 级联被触发）")
expect(!TunLossWindow.Verdict.confirmed(seconds: 11).interfaceUsable, "confirmed → 才允许关 TUN")
expect(TunLossWindow.Verdict.confirmed(seconds: 11).confirmedSeconds == 11, "结案时长可读")
expect(TunLossWindow.Verdict.pending(elapsed: 5).confirmedSeconds == nil, "未结案没有时长")

section("时钟回拨不误判")
var backwards = TunLossWindow(threshold: 10)
_ = verdict(of: &backwards, missing: true, 100)
if case .pending(let e) = verdict(of: &backwards, missing: true, 50) {
    expect(e <= 0, "时钟回拨时给出非正耗时，不结案（\(e)s）")
} else {
    expect(false, "时钟回拨不应结案")
}

section("reset 清空怀疑")
var reset = TunLossWindow(threshold: 10)
_ = verdict(of: &reset, missing: true, 0)
reset.reset()
expect(verdict(of: &reset, missing: true, 30) == .pending(elapsed: 0), "reset 后重新计时")

print("\n\(checks - failures)/\(checks) 通过")
if failures > 0 {
    print("\(failures) 项失败")
    exit(1)
}
