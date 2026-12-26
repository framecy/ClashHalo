import Foundation
import Darwin

var failures = 0
var assertions = 0

func expect(_ condition: Bool, _ message: String) {
    assertions += 1
    if condition { print("✓ \(message)") }
    else { failures += 1; print("FAIL: \(message)") }
}

// MARK: - Classifier

expect(TrafficClassifier.category(chains: ["DIRECT"]) == .direct, "DIRECT 归为直连")
expect(TrafficClassifier.category(chains: ["REJECT"]) == .reject, "REJECT 归为拦截")
expect(TrafficClassifier.category(chains: ["REJECT-DROP"]) == .reject, "REJECT-DROP 归为拦截")
expect(TrafficClassifier.category(chains: ["PASS"]) == .proxy, "PASS 不丢字节，归入代理桶")
expect(TrafficClassifier.category(chains: ["DIRECT-HK"]) == .proxy, "子串 DIRECT 不误判直连")
expect(TrafficClassifier.category(chains: ["direct.example.com"]) == .proxy, "域名含 direct 不误判")
expect(TrafficClassifier.category(chains: []) == .proxy, "空 chain 不崩溃")
expect(TrafficClassifier.action(chains: ["REJECT-DROP"]) == .rejectDrop, "动作层保留 REJECT-DROP")
expect(TrafficClassifier.action(chains: ["PASS"]) == .pass, "动作层保留 PASS")

// MARK: - Ledger reconciliation

let reconciled = TrafficLedger.reconcile(
    totalDelta: 1000, direct: 200, proxy: 300, reject: 100, down: 450, rejectCount: 2)
expect(reconciled.direct == 200 && reconciled.proxy == 300 && reconciled.reject == 100, "已分类字节保留")
expect(reconciled.unattributed == 400, "短连接差值进入未归属")
expect(reconciled.total == 1000, "总账等于权威总量")
expect(reconciled.down == 450, "下行单独记录")
expect(reconciled.rejectCount == 2, "拦截次数保留")

let over = TrafficLedger.reconcile(totalDelta: 100, direct: 80, proxy: 80, reject: 0, down: 0, rejectCount: 0)
expect(over.unattributed == 0, "分类字节超过总账时不产生负未归属")

let reset = TrafficLedger.reconcile(totalDelta: -50, direct: 10, proxy: 0, reject: 0, down: 0, rejectCount: 0)
expect(reset.total == 10, "负总差被钳到 0，已分类仍保留")

// MARK: - Old history compatibility

let oldJSON = Data("""
{"direct":1.5,"proxy":2.5,"reject":3,"hourlyDown":[5,6]}
""".utf8)
let oldDay = try JSONDecoder().decode(TrafficHistory.Day.self, from: oldJSON)
expect(oldDay.direct == 1.5 && oldDay.proxy == 2.5 && oldDay.reject == 3, "旧字段正常读取")
expect(oldDay.unattributed == 0, "旧文件缺少 unattributed 时补 0")
expect(oldDay.rejectCount == nil, "旧文件缺少 rejectCount 时为 nil")
expect(oldDay.version == nil, "旧文件缺少 version 时为 nil")
expect(oldDay.hourlyDown.count == 24 && oldDay.hourlyDown[0] == 5 && oldDay.hourlyDown[1] == 6, "旧小时数组补齐 24 格")
expect(oldDay.total == 7, "旧文件 total 口径兼容")

let newJSON = Data("""
{"direct":1,"proxy":2,"reject":3,"unattributed":4,"rejectCount":7,"version":2,"hourlyDown":[8]}
""".utf8)
let newDay = try JSONDecoder().decode(TrafficHistory.Day.self, from: newJSON)
expect(newDay.unattributed == 4 && newDay.rejectCount == 7 && newDay.version == 2, "新字段正常读取")
expect(newDay.total == 10, "新 total 包含未归属")

let roundTrip = try JSONDecoder().decode(TrafficHistory.Day.self, from: JSONEncoder().encode(newDay))
expect(roundTrip.total == newDay.total && roundTrip.rejectCount == 7, "编解码往返一致")

print(failures == 0 ? "PASS \(assertions) 断言" : "FAIL \(failures)/\(assertions)")
fflush(stdout)
exit(failures == 0 ? 0 : 1)
