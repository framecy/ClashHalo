import Foundation
import Darwin

var failures = 0
var assertions = 0

func expect(_ condition: Bool, _ message: String) {
    assertions += 1
    if !condition {
        failures += 1
        print("FAIL: \(message)")
    } else {
        print("✓ \(message)")
    }
}

// MARK: - Client requirement

let adHoc = helperClientRequirement(teamID: nil)
expect(adHoc == "identifier \"com.clashhalo.app\"", "无 Team ID 时保留 identifier 要求")
expect(!helperRequirementIsHardened(adHoc), "identifier-only 不算 hardened")

let signed = helperClientRequirement(teamID: "ABCDE12345")
expect(signed.contains("anchor apple generic"), "正式要求必须锚定 Apple 签名")
expect(signed.contains("identifier \"com.clashhalo.app\""), "正式要求必须包含 bundle identifier")
expect(signed.contains("certificate leaf[subject.OU] = \"ABCDE12345\""), "正式要求必须绑定 Team ID")
expect(helperRequirementIsHardened(signed), "带 Team ID 的要求应识别为 hardened")

let badTeam = helperClientRequirement(teamID: "ABCDE 12345\" or true")
expect(badTeam == "identifier \"com.clashhalo.app\"", "非法 Team ID 不得拼进 requirement")

// MARK: - Route input validation

expect(RouteInputValidator.isValidIPv4CIDR("10.0.0.0/8"), "合法 IPv4 CIDR")
expect(RouteInputValidator.isValidIPv4CIDR("192.168.30.0/24"), "合法 /24 CIDR")
expect(!RouteInputValidator.isValidIPv4CIDR("10.0.0.0/33"), "/33 非法")
expect(!RouteInputValidator.isValidIPv4CIDR("10.0.0.0"), "缺前缀长度非法")
expect(!RouteInputValidator.isValidIPv4CIDR("10.0.0.01/24"), "前导零非法")
expect(!RouteInputValidator.isValidIPv4CIDR("10.0.0.0/8; rm -rf /"), "命令注入形态非法")
expect(!RouteInputValidator.isValidIPv4CIDR("default"), "default 不是显式 CIDR")

expect(RouteInputValidator.isValidInterfaceName("utun7"), "utun 接口合法")
expect(RouteInputValidator.isValidInterfaceName("en0"), "物理接口合法")
expect(!RouteInputValidator.isValidInterfaceName("utun7; echo x"), "带命令的接口名非法")
expect(!RouteInputValidator.isValidInterfaceName("lo0"), "lo0 不在允许接口形态内")
expect(!RouteInputValidator.isValidInterfaceName(""), "空接口名非法")

// MARK: - Kernel trust store

expect(KernelTrust.normalizeSHA256("sha256:" + String(repeating: "A", count: 64))
       == String(repeating: "a", count: 64), "接受 sha256: 前缀并转小写")
expect(KernelTrust.normalizeSHA256(String(repeating: "g", count: 64)) == nil, "非 hex 哈希非法")
expect(KernelTrust.normalizeSHA256("abc") == nil, "短哈希非法")

let tempDir = NSTemporaryDirectory() + "clashhalo-helper-security-\(UUID().uuidString)"
try? FileManager.default.createDirectory(atPath: tempDir, withIntermediateDirectories: true)
defer { try? FileManager.default.removeItem(atPath: tempDir) }

let sample = tempDir + "/sample.bin"
FileManager.default.createFile(atPath: sample, contents: Data("abc".utf8))
expect(KernelTrust.sha256(ofFileAt: sample) == "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad",
       "SHA-256 与已知向量一致")

let manifest = tempDir + "/manifest.json"
let entries = [
    KernelTrust.Entry(sha256: String(repeating: "a", count: 64), version: "1.0.0", source: "bundled"),
    KernelTrust.Entry(sha256: String(repeating: "b", count: 64), version: "1.0.1", source: "github:v1.0.1")
]
expect(KernelTrust.writeEntries(entries, to: manifest), "写入 manifest 成功")
let readBack = KernelTrust.readEntries(at: manifest)
expect(readBack.count == 2, "回读两条 manifest")
expect(KernelTrust.isTrusted(hash: String(repeating: "A", count: 64), in: readBack), "大小写不敏感匹配")
expect(!KernelTrust.isTrusted(hash: String(repeating: "c", count: 64), in: readBack), "未登记哈希不受信任")

let nonRootCheck = KernelTrust.verifyRootOwnedExecutable(path: sample, expectedSHA256: "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
expect(!nonRootCheck.ok, "非 root 属主文件不得作为 root 内核执行")
expect(!KernelTrust.isPathInsideRootRepo("/tmp/mihomo"), "任意路径不在 root 仓库内")
expect(KernelTrust.isPathInsideRootRepo(KernelTrust.rootRepoDirectory + "/abc/mihomo"), "root 仓库内路径被识别")

// MARK: - Official kernel manifest merge (never wipe user-downloaded trusted kernels)

let e1 = KernelTrust.Entry(sha256: String(repeating: "a", count: 64), version: "v1.19.30", source: "downloaded")
let e2 = KernelTrust.Entry(sha256: String(repeating: "b", count: 64), version: "v1.19.34", source: "bundled")
let e2dup = KernelTrust.Entry(sha256: "sha256:" + String(repeating: "B", count: 64).lowercased(), version: "v1.19.34", source: "bundled")
let mergedM = KernelTrust.mergedEntries(existing: [e1], incoming: [e2, e2dup])
expect(mergedM.count == 2, "合并官方清单保留已下载内核的哈希且不重复")
expect(KernelTrust.isTrusted(hash: e1.sha256, in: mergedM), "合并后旧的内核哈希仍在官方清单中")
expect(KernelTrust.isTrusted(hash: e2.sha256, in: mergedM), "合并后内置内核哈希在官方清单中")

// MARK: - Data directory ownership

let fm = FileManager.default
let base = "/private/tmp/clashhalo-owner-" + UUID().uuidString
let data = base + "/data"
try fm.createDirectory(atPath: data + "/providers/deep", withIntermediateDirectories: true)
try fm.createDirectory(atPath: base + "/outside/dir", withIntermediateDirectories: true)
func put(_ path: String, _ mode: Int = 0o644) {
    fm.createFile(atPath: path, contents: Data("x".utf8), attributes: [.posixPermissions: mode])
}
for name in ["data/cache.db", "data/providers/p.yaml", "data/providers/deep/r.mrs", "outside/system", "outside/dir/file"] {
    put(base + "/" + name)
}
put(data + "/private", 0o600)
put(data + "/setid", 0o4755)
chmod(data + "/setid", 0o4755)
link(base + "/outside/system", data + "/hardlink")
symlink(base + "/outside/system", data + "/symlink")
symlink(base + "/outside/dir", data + "/linkdir")
mkfifo(data + "/fifo", 0o644)

/// 测试没有 root 权限：把当前用户的文件都当成「属主不对」，记录修复会改到哪些路径。
func changed(_ path: String, owner: uid_t = getuid() + 1, within: TimeInterval = 5,
             result: Int32 = 0) -> (report: DataDirectoryOwnership.Report?, paths: Set<String>) {
    var paths: Set<String> = []
    let report = DataDirectoryOwnership.repair(path: path, owner: owner, within: within) { fd, _ in
        var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        if fcntl(fd, F_GETPATH, &buffer) == 0 {
            paths.insert(String(cString: buffer).replacingOccurrences(of: base + "/", with: ""))
        }
        return result
    }
    return (report, paths)
}
let repair = changed(data)
expect(repair.paths == ["data", "data/cache.db", "data/providers", "data/providers/p.yaml",
                        "data/providers/deep", "data/providers/deep/r.mrs"], "目录内各层文件都会修复，不只看最外层：\(repair.paths.sorted())")
expect(!repair.paths.contains { $0.hasPrefix("outside") }, "软链指向的目录外文件不会被改")
expect(!repair.paths.contains("data/hardlink"), "硬链接到别处的文件不会被改")
expect(!repair.paths.contains("data/private") && !repair.paths.contains("data/setid"), "他人不可读或带 set-id 的文件不会被改")
expect(repair.report?.skipped == 3 && repair.report?.complete == true, "跳过的文件如实计数")
let healthy = changed(data, owner: getuid())
expect(healthy.paths.isEmpty && healthy.report?.skipped == 0, "属主正确时不改动")
expect(changed(data, result: -1).report?.failed == 6, "修改失败如实计数")
expect(changed(data, within: -1).report?.complete == false, "超过时限就停止并标记未完成")
symlink(data, base + "/alias")
expect(changed(base + "/alias").report == nil, "数据目录本身是软链时拒绝处理")
expect(changed(base + "/alias/providers").report == nil, "路径中间有软链时也拒绝处理")
expect(changed(base + "/missing").report == nil, "目录不存在时返回空")

for d in 0..<40 {
    try fm.createDirectory(atPath: data + "/bulk/\(d)", withIntermediateDirectories: true)
    for f in 0..<50 { put(data + "/bulk/\(d)/\(f)") }
}
let started = Date()
let bulk = changed(data, owner: getuid()).report
let elapsed = Date().timeIntervalSince(started)
expect(bulk?.complete == true && elapsed < 0.5, "2000 个文件在停止内核的 0.5 秒时限内检查完（\(Int(elapsed * 1000)) ms）")
try? fm.removeItem(atPath: base)

print(failures == 0 ? "PASS \(assertions) 断言" : "FAIL \(failures)/\(assertions)")
fflush(stdout)
exit(failures == 0 ? 0 : 1)
