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
