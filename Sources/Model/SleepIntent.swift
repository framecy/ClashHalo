import Foundation

/// 睡眠前哪些功能是开着的，唤醒后据此恢复。
struct SleepIntent: Equatable {
    var tun = false
    var systemProxy = false
    var gateway = false
    private(set) var recovering = false

    /// 上一轮唤醒恢复还没做完就再次入睡时，当前状态只是恢复到一半的样子，
    /// 不能拿它覆盖用户原本的选择。
    mutating func captureBeforeSleep(tun: Bool, systemProxy: Bool, gateway: Bool) {
        self.tun = tun || (recovering && self.tun)
        self.systemProxy = systemProxy || (recovering && self.systemProxy)
        self.gateway = gateway || (recovering && self.gateway)
    }

    mutating func recoveryStarted() { recovering = true }
    mutating func recoveryFinished() { recovering = false }

    /// 用户手动关掉的功能，唤醒恢复不得再打开。
    mutating func userTurnedOff(_ feature: WritableKeyPath<SleepIntent, Bool>) { self[keyPath: feature] = false }
}
