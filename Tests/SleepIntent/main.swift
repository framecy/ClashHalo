import Foundation

var failures = 0
func expect(_ cond: Bool, _ what: String) {
    if !cond { failures += 1; print("  ✗ FAIL: \(what)") } else { print("  ✓ \(what)") }
}

var normal = SleepIntent()
normal.captureBeforeSleep(tun: true, systemProxy: false, gateway: true)
expect(normal.tun && !normal.systemProxy && normal.gateway, "入睡时记录当前状态")
normal.recoveryStarted()
normal.recoveryFinished()
normal.captureBeforeSleep(tun: false, systemProxy: false, gateway: false)
expect(!normal.tun && !normal.gateway, "恢复完成后关掉的功能，下次唤醒不再打开")

var quick = SleepIntent()
quick.captureBeforeSleep(tun: true, systemProxy: true, gateway: true)
quick.recoveryStarted()
quick.captureBeforeSleep(tun: false, systemProxy: false, gateway: false)
expect(quick.tun && quick.systemProxy && quick.gateway, "没恢复完又入睡时保留原来的选择")
quick.recoveryStarted()
quick.recoveryFinished()
expect(quick.tun, "第二次唤醒后仍会恢复")

var user = SleepIntent()
user.captureBeforeSleep(tun: true, systemProxy: true, gateway: false)
user.recoveryStarted()
user.userTurnedOff(\.tun)
expect(!user.tun && user.systemProxy, "恢复期间用户关掉的功能不再自动打开")
user.captureBeforeSleep(tun: false, systemProxy: false, gateway: false)
expect(!user.tun && user.systemProxy, "再次入睡也不会找回用户关掉的功能")

print(failures == 0 ? "全部通过" : "\(failures) 项失败")
exit(failures == 0 ? 0 : 1)
