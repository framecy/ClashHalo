import Foundation
import Darwin

var failures = 0
func expect(_ cond: Bool, _ what: String) {
    if !cond { failures += 1; print("  ✗ FAIL: \(what)") } else { print("  ✓ \(what)") }
}
typealias T = KernelProcessTable

// 测试把自己复制成名为 mihomo 的程序来充当真实内核进程，见「真实进程」一节。
if CommandLine.arguments.contains("--idle") { sleep(60); exit(0) }

print("── 解析 ──")
let home = "/Users/<user>/Library/Application Support/ClashHalo/bin/mihomo"
let rootKernel = T.Entry(pid: 300, uid: 0, path: KernelTrust.rootRepoDirectory + "/abc/mihomo")
let table = T.parse("""
    1     0   9000 /sbin/launchd
  200   501 150000 \(home)
  201   501  10000 /System/Volumes/Data\(home)
  300     0 330000 \(rootKernel.path)
  400   501 900000 /Applications/Other.app/Contents/MacOS/mihomo
  401     0 800000 /usr/local/bin/mihomo
  500   501  20000 \(KernelTrust.rootRepoDirectory)/abc/mihomo
""") ?? []
expect(table.count == 7 && table[1].path == home, "路径含空格时完整保留")
expect(T.managed(in: table, kernelPath: home).map(\.pid) == [200, 201, 300, 500], "只认本应用的内核，不认其他客户端的 mihomo")
expect(T.helperOwned(in: table).map(\.pid) == [300], "Helper 只处理自己启动的 root 内核")
expect(T.parse("") == nil && T.parse("garbage\n") == nil, "输出为空或无法解析算查询失败")
expect(T.managed(in: T.parse("    1     0  9000 /sbin/launchd\n") ?? table, kernelPath: home).isEmpty, "查询成功且没有内核才是空")

print("── root 内核 ──")
let staged = KernelTrust.rootRepoPath(for: String(repeating: "a", count: 64)) ?? ""
expect(T.isManagedKernel(staged), "认得 Helper 实际执行的 root 内核路径")
expect(T.isManagedKernel(home) && T.isManagedKernel("/System/Volumes/Data" + home), "认得用户态内核的两种路径写法")
expect(!T.isManagedKernel("/Applications/Other.app/Contents/MacOS/mihomo") && !T.isManagedKernel("/usr/local/bin/mihomo"),
       "不认其他客户端的内核")
let rootOnly = [T.Entry(pid: 1, uid: 0, path: "/sbin/launchd", residentBytes: 9_000),
                T.Entry(pid: 300, uid: 0, path: staged, residentBytes: 330_000_000),
                T.Entry(pid: 401, uid: 0, path: "/usr/local/bin/mihomo", residentBytes: 900_000_000)]
expect(KernelRSS.largest(in: rootOnly) == 330_000_000, "能读到 root 内核的内存，不读别人的")
expect(KernelRSS.largest(in: table) == 330_000 * 1024, "多个内核同时存在时取最大值，KB 换算成字节")
expect(KernelRSS.largest(in: [rootOnly[0]]) == nil, "没有内核时不返回 0，避免被当成内存已回落")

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
expect(KernelProcessProbe.lookup { $0 == "/no/such/kernel" } == .notRunning, "真实查询能得出没有运行")

print("── 主动停止不算意外退出 ──")
var stopping = KernelLivenessTracker()
_ = stopping.observe(.running(50))
stopping.deliberateStopBegan()
_ = stopping.observe(.running(50))
expect(stopping.observe(.notRunning) == nil, "停止开始时内核还在、随后消失，不报告")
stopping.deliberateStopEnded()
expect(stopping.observe(.notRunning) == nil, "停止完成后也不报告")
_ = stopping.observe(.running(51))
expect(stopping.observe(.notRunning) == 51, "重新启动后的意外退出照常报告")
stopping.deliberateStopBegan(); stopping.deliberateStopBegan()
_ = stopping.observe(.running(52))
stopping.deliberateStopEnded()
_ = stopping.observe(.running(52))
expect(stopping.observe(.notRunning) == nil, "嵌套停止要全部结束才恢复检测")
stopping.deliberateStopEnded()
_ = stopping.observe(.running(53))
stopping.deliberateStopBegan(); _ = stopping.observe(.running(53)); stopping.deliberateStopEnded()
_ = stopping.observe(.running(53))
expect(stopping.observe(.notRunning) == 53, "停止失败、内核仍在运行时继续监视")

print("── 真实进程 ──")
let sandbox = NSTemporaryDirectory() + "clashhalo-kernel-\(UUID().uuidString)"
let fakeKernel = sandbox + T.userKernelSuffix
try FileManager.default.createDirectory(atPath: (fakeKernel as NSString).deletingLastPathComponent,
                                        withIntermediateDirectories: true)
try FileManager.default.copyItem(atPath: Bundle.main.executablePath!, toPath: fakeKernel)
let tag = (sandbox as NSString).lastPathComponent
let isFake: (String) -> Bool = { $0.contains(tag) && T.isManagedKernel($0) }
func spawn() throws -> Process {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: fakeKernel)
    p.arguments = ["--idle"]
    try p.run()
    usleep(300_000)
    return p
}
let running = try spawn()
expect(KernelProcessProbe.lookup(matching: isFake) == .running(running.processIdentifier), "存亡探针能找到真实进程")
let row = T.snapshot()?.first { isFake($0.path) }
expect(row?.pid == running.processIdentifier && (row?.residentBytes ?? 0) > 100_000, "能读到真实进程的内存")
var live = KernelLivenessTracker()
_ = live.observe(KernelProcessProbe.lookup(matching: isFake))
kill(running.processIdentifier, SIGKILL); running.waitUntilExit()
expect(live.observe(KernelProcessProbe.lookup(matching: isFake)) == running.processIdentifier, "进程被杀后立即发现")

let replaced = try spawn()
_ = live.observe(KernelProcessProbe.lookup(matching: isFake))
try FileManager.default.removeItem(atPath: fakeKernel)
let afterRemoval = KernelProcessProbe.lookup(matching: isFake)
expect(afterRemoval != .notRunning && live.observe(afterRemoval) == nil, "运行中的内核文件被替换时不误报退出（\(afterRemoval)）")
kill(replaced.processIdentifier, SIGKILL); replaced.waitUntilExit()
try? FileManager.default.removeItem(atPath: sandbox)

var launchdPath = [CChar](repeating: 0, count: Int(MAXPATHLEN))
expect(proc_pidpath(1, &launchdPath, UInt32(launchdPath.count)) > 0
       && (T.snapshot()?.first { $0.pid == 1 }?.residentBytes ?? 0) > 0, "普通权限能读到 root 进程的路径和内存")

print("── 文件句柄耗尽 ──")
var limit = rlimit()
getrlimit(RLIMIT_NOFILE, &limit)
let original = limit
var held: [Int32] = []
limit.rlim_cur = 32
setrlimit(RLIMIT_NOFILE, &limit)
while case let fd = open("/dev/null", O_RDONLY), fd >= 0 { held.append(fd) }
let starved = T.snapshot()
let probe = KernelProcessProbe.lookup { $0 == "/no/such/kernel" }
held.forEach { close($0) }
var restore = original
setrlimit(RLIMIT_NOFILE, &restore)
expect(starved == nil, "句柄耗尽时报告查询失败，而不是没有内核")
expect(probe == .notRunning, "备用查询不需要句柄，此时仍可用")
expect(T.snapshot() != nil, "句柄恢复后查询恢复")

print(failures == 0 ? "全部通过" : "\(failures) 项失败")
exit(failures == 0 ? 0 : 1)
