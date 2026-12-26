import Foundation
import Darwin

var failures = 0
var assertions = 0

func expect(_ condition: Bool, _ message: String) {
    assertions += 1
    if condition { print("✓ \(message)") }
    else { failures += 1; print("FAIL: \(message)") }
}

let t0 = Date(timeIntervalSince1970: 1_000)
var m = DelayStateMachine()
expect(m.state == .untested && m.delay == 0, "初始为未测")

m.beginTest(now: t0)
expect(m.state == .testing && m.delay == 0, "开始测速清空当前值")

m.succeed(42, now: t0)
expect(m.state == .ok && m.delay == 42 && m.lastKnownDelay == 42, "成功写入延迟")
expect(m.lastTestedAt == t0, "成功记录测速时间")
expect(m.isAvailable, "成功节点可用")
expect(m.history == [42], "成功延迟进入历史 sparkline")

m.beginTest(now: t0.addingTimeInterval(10))
expect(m.delay == 0 && m.lastKnownDelay == 42, "重测开始时清空当前值但保留上次成功")

let shouldRetry = m.fail(.timeout, now: t0.addingTimeInterval(11))
expect(shouldRetry, "首次超时触发一次自动重测")
expect(m.state == .testing && m.retries == 1, "自动重测中状态仍为测速中")

let retryAgain = m.fail(.timeout, now: t0.addingTimeInterval(12), allowRetry: false)
expect(!retryAgain, "第二次失败不再重试")
expect(m.state == .timeout && m.delay == 0, "最终超时不再保留旧绿色延迟")
expect(m.lastKnownDelay == 42, "上次成功仍可单独展示")
expect(!m.isAvailable, "超时节点不可用")

m.beginTest(now: t0.addingTimeInterval(20))
_ = m.fail(.error("HTTP 500"), now: t0.addingTimeInterval(21), allowRetry: false)
expect(m.state == .error && m.lastError == "HTTP 500", "异常状态与原因保留")

m.beginTest(now: t0.addingTimeInterval(30))
m.succeed(80, now: t0.addingTimeInterval(31))
m.markStale(now: t0.addingTimeInterval(400), maxAge: 300)
expect(m.state == .stale && m.delay == 0, "超时未测变过期并清空当前值")
expect(m.lastKnownDelay == 80, "过期仍保留上次成功")

m.setPeerOnly()
expect(m.state == .ok && m.delay == -2 && m.statusText == "对等", "peer-only 哨兵状态正确")

var legacy = DelayStateMachine(delay: 55)
expect(legacy.state == .ok && legacy.delay == 55, "历史延迟映射为 ok")
legacy.applyCompatibilityDelay(0)
expect(legacy.state == .untested && legacy.delay == 0, "刷新归零映射为未测")
expect(legacy.lastKnownDelay == 55, "刷新归零保留上次成功")

print(failures == 0 ? "PASS \(assertions) 断言" : "FAIL \(failures)/\(assertions)")
fflush(stdout)
exit(failures == 0 ? 0 : 1)
