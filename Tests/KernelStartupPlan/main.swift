import Foundation

var failures = 0
var assertions = 0

func expect(_ cond: Bool, _ msg: String) {
    assertions += 1
    if !cond {
        failures += 1
        print("FAIL: \(msg)")
    } else {
        print("✓ \(msg)")
    }
}

// 1. 热重载钉住活内核端口与 secret（含磁盘端口被 profile 改成 9090 的场景）
let profileYAML = """
mixed-port: 7890
external-controller: 127.0.0.1:9090
secret: <OLD_PLACEHOLDER>
dns:
  enable: true
"""
let pinned = KernelStartupPlan.pinningLiveController(
    profileYAML, liveExternalController: "127.0.0.1:9092", liveSecret: "abc#123"
)
expect(pinned.contains("external-controller: 127.0.0.1:9092"), "热重载覆盖 profile 的 external-controller 为活端口")
expect(!pinned.contains("external-controller: 127.0.0.1:9090"), "旧端口不再残留")
expect(KernelStartupPlan.topLevelScalar("secret", in: pinned) == "abc#123", "secret 钉回活密钥且保留 # 数据")
expect(pinned.contains("dns:\n  enable: true"), "嵌套块不受影响")

// 缺 controller / 无 secret 补写
let bareYAML = "mixed-port: 7890\n"
let pinnedBare = KernelStartupPlan.pinningLiveController(bareYAML, liveExternalController: "127.0.0.1:19092", liveSecret: "")
expect(KernelStartupPlan.topLevelScalar("external-controller", in: pinnedBare) == "127.0.0.1:19092", "缺 controller 时插入活端口")
expect(KernelStartupPlan.topLevelScalar("secret", in: pinnedBare) == "", "live secret 为空时写入空 secret（不沿用随机密钥）")

// live 参数为 nil 时不动原文
expect(KernelStartupPlan.pinningLiveController(profileYAML, liveExternalController: nil, liveSecret: "x") == profileYAML, "无活内核时不改端口")

// 2. 端口解析
expect(KernelStartupPlan.controllerPort(inExternalController: "'127.0.0.1:9090' # 注释") == 9090, "带引号与注释的 controller 端口解析")
expect(KernelStartupPlan.controllerPort(inExternalController: "127.0.0.1") == 9092, "无端口 controller 回落默认 9092")
expect(KernelStartupPlan.controllerPort(inExternalController: "0.0.0.0:99999") == 9092, "越界端口回落默认")
expect(KernelStartupPlan.mixedPort(inValue: "7897 # verge") == 7897, "mixed-port 剥注释解析")
expect(KernelStartupPlan.mixedPort(inValue: nil) == 7890, "缺省 mixed-port 为 7890")
expect(KernelStartupPlan.topLevelScalar("proxies", in: "  external-controller: 1.2.3.4:1\nexternal-controller: 127.0.0.1:9092") != "1.2.3.4:1", "忽略缩进嵌套同名键")

// 3. 外部端口冲突时的端口挑选
let taken: Set<Int> = [7890, 7893]
let chosen = KernelStartupPlan.chooseAvailablePort(preferred: 7890, fallbackRange: 7891...7900) { !taken.contains($0) }
expect(chosen == 7891, "首选被外部占用时选下一个空闲候选（7891）")
expect(KernelStartupPlan.chooseAvailablePort(preferred: 9092, fallbackRange: 19092...19100) { _ in false } == nil, "全部占用时返回 nil（调用方报错而非盲用被占端口）")
expect(KernelStartupPlan.chooseAvailablePort(preferred: 9092, fallbackRange: 19092...19100) { $0 == 9092 } == 9092, "首选空闲时原样保留")

// 4. Controller ownership (2026-12-29 root-kernel lsof regression)
// Non-root lsof sees no socket PIDs for a root mihomo -> lsofHadEntries=true, pids=[], hasManagedKernelProcess=true -> OWNED
expect(KernelStartupPlan.isOwnedController(
    correctSecretWorks: false, wrongSecretRejected: false,
    lsofListedPIDs: [], lsofHadEntries: true, managedKernelPIDs: [1234], hasManagedKernelProcess: true),
    "root 内核端口被非 root lsof 隐藏时，进程表有本 App 内核即判为自有（修误判）")
// Cryptographic proof: our secret 200 + wrong secret 401 -> owned even if process scan raced empty
expect(KernelStartupPlan.isOwnedController(
    correctSecretWorks: true, wrongSecretRejected: true,
    lsofListedPIDs: [], lsofHadEntries: true, managedKernelPIDs: [], hasManagedKernelProcess: false),
    "正确密钥 200 且错误密钥 401 时凭密码学证明判为自有")
// Foreign unauthenticated Verge controller: lsof lists foreign PID -> NOT owned
expect(!KernelStartupPlan.isOwnedController(
    correctSecretWorks: true, wrongSecretRejected: false,
    lsofListedPIDs: [999], lsofHadEntries: true, managedKernelPIDs: [123], hasManagedKernelProcess: true),
    "lsof 明确显示外部进程占用端口且无密钥鉴权证明时判为外来（拒绝接入）")
// Open controller (ignores wrong secret) and no managed process alive -> NOT owned
expect(!KernelStartupPlan.isOwnedController(
    correctSecretWorks: true, wrongSecretRejected: false,
    lsofListedPIDs: [], lsofHadEntries: true, managedKernelPIDs: [], hasManagedKernelProcess: false),
    "无密钥保护且进程表中无本 App 内核 -> 不盲信外来开放控制器")

print("KernelStartupPlan: \(assertions - failures)/\(assertions) passed")
if failures > 0 { exit(1) }
