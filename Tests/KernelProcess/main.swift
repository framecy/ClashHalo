import Foundation
import Darwin

var failures = 0
func expect(_ cond: Bool, _ what: String) {
    if !cond { failures += 1; print("  ✗ FAIL: \(what)") } else { print("  ✓ \(what)") }
}
typealias T = KernelProcessTable

print("── 解析 ──")
let home = "/Users/<user>/Library/Application Support/ClashHalo/bin/mihomo"
let rootKernel = T.Entry(pid: 300, uid: 0, path: KernelTrust.rootRepoDirectory + "/abc/mihomo")
let table = T.parse("""
    1     0 /sbin/launchd
  200   501 \(home)
  201   501 /System/Volumes/Data\(home)
  300     0 \(rootKernel.path)
  400   501 /Applications/Other.app/Contents/MacOS/mihomo
  401     0 /usr/local/bin/mihomo
  500   501 \(KernelTrust.rootRepoDirectory)/abc/mihomo
""") ?? []
expect(table.count == 7 && table[1].path == home, "路径含空格时完整保留")
expect(T.managed(in: table, kernelPath: home).map(\.pid) == [200, 201, 300, 500], "只认本应用的内核，不认其他客户端的 mihomo")
expect(T.helperOwned(in: table).map(\.pid) == [300], "Helper 只处理自己启动的 root 内核")
expect(T.parse("") == nil && T.parse("garbage\n") == nil, "输出为空或无法解析算查询失败")
expect(T.managed(in: T.parse("    1     0 /sbin/launchd\n") ?? table, kernelPath: home).isEmpty, "查询成功且没有内核才是空")

print("── 查询失败与没有进程要分开 ──")
expect(T.snapshot()?.contains { $0.pid == getpid() } == true, "正常查询能看到本进程")
expect(T.snapshot(ps: "/nonexistent/ps") == nil, "ps 启动失败返回 nil")
expect(T.snapshot(ps: "/usr/bin/false") == nil, "ps 异常退出返回 nil")
expect(T.snapshot(ps: "/usr/bin/true") == nil, "ps 没有输出返回 nil")

print("── 等待退出 ──")
func gone(_ results: [[T.Entry]?], within seconds: TimeInterval) async -> (gone: Bool, scans: Int) {
    var scans = 0
    let ok = await T.waitUntilGone(within: seconds) {
        defer { scans += 1 }
        return results[min(scans, results.count - 1)]
    }
    return (ok, scans)
}
let failed = await gone([nil], within: 0.25)
expect(!failed.gone && failed.scans > 1, "一直查询失败时不报告已退出")
let recovered = await gone([nil, [rootKernel], nil, []], within: 5)
expect(recovered.gone && recovered.scans == 4, "查询恢复并确认没有进程后才算退出")
expect(!(await gone([[rootKernel]], within: 0.15)).gone, "进程仍在时超时返回未退出")
let once = await gone([[]], within: 0)
expect(once.gone && once.scans == 1, "本来就没有进程时立即返回")

print("── 存亡探针 ──")
var tracker = KernelLivenessTracker()
expect(tracker.observe(.notRunning) == nil, "从未见过内核不算消失")
expect(tracker.observe(.running(42)) == nil, "内核在运行")
expect(tracker.observe(.unavailable) == nil, "查询失败不算内核退出")
expect(tracker.observe(.notRunning) == 42, "查询失败之后真正退出仍能发现")
expect(tracker.observe(.notRunning) == nil, "同一次退出只报告一次")
_ = tracker.observe(.running(43)); tracker.reset()
expect(tracker.observe(.notRunning) == nil, "主动停止监视后不再报告")
expect(KernelProcessProbe.lookup(pathSuffix: "/no/such/kernel") == .notRunning, "真实查询能得出没有运行")

print("── 文件句柄耗尽 ──")
var limit = rlimit()
getrlimit(RLIMIT_NOFILE, &limit)
let original = limit
var held: [Int32] = []
limit.rlim_cur = 32
setrlimit(RLIMIT_NOFILE, &limit)
while case let fd = open("/dev/null", O_RDONLY), fd >= 0 { held.append(fd) }
let starved = T.snapshot()
let probe = KernelProcessProbe.lookup(pathSuffix: "/no/such/kernel")
held.forEach { close($0) }
var restore = original
setrlimit(RLIMIT_NOFILE, &restore)
expect(starved == nil, "句柄耗尽时报告查询失败，而不是没有内核")
expect(probe == .notRunning, "备用查询不需要句柄，此时仍可用")
expect(T.snapshot() != nil, "句柄恢复后查询恢复")

print(failures == 0 ? "全部通过" : "\(failures) 项失败")
exit(failures == 0 ? 0 : 1)
