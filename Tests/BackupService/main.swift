import Foundation
import Darwin

var failures = 0
var assertions = 0

func expect(_ condition: Bool, _ message: String) {
    assertions += 1
    if condition { print("✓ \(message)") }
    else { failures += 1; print("FAIL: \(message)") }
}

let now = Date(timeIntervalSince1970: 1_700_000_000)
let p = BackupProfile(id: "profile-1", name: "测试配置", source: "remote",
                      url: "https://example.invalid/sub", importedAt: now,
                      updatedAt: now, isApplied: true, appliedHash: "abc",
                      content: "mixed-port: 7890\n")
let bundle = BackupBundle(createdAt: now, appVersion: "1.6.2", profiles: [p],
                          activeProfileID: p.id, runningConfig: "mixed-port: 7890\n",
                          preferences: ["menuBarGroups": "true"], overrides: ["merge": "x"])

let data = try BackupService.encode(bundle)
let decoded = try BackupService.decode(data)
expect(decoded == bundle, "备份编码/解码往返一致")

let preview = BackupService.preview(of: bundle)
expect(preview.profileCount == 1, "预览配置数量")
expect(preview.activeProfileName == "测试配置", "预览当前配置名")
expect(preview.runningConfigBytes > 0, "预览运行配置字节数")
expect(preview.preferenceCount == 1 && preview.hasOverrides, "预览偏好与覆盖层")

let temp = NSTemporaryDirectory() + "clashhalo-backup-\(UUID().uuidString).json"
defer { try? FileManager.default.removeItem(atPath: temp) }
try BackupService.write(bundle, to: URL(fileURLWithPath: temp))
let readBack = try BackupService.read(from: URL(fileURLWithPath: temp))
expect(readBack == bundle, "备份文件写入/读取一致")

let attrs = try FileManager.default.attributesOfItem(atPath: temp)
let perms = (attrs[.posixPermissions] as? NSNumber)?.intValue ?? 0
expect(perms == 0o600, "备份文件权限为 0600")

var unsupported = bundle
unsupported = BackupBundle(schemaVersion: 999, createdAt: now, appVersion: "1.6.2",
                           profiles: [], activeProfileID: "", runningConfig: nil, preferences: [:], overrides: nil)
do {
    _ = try BackupService.decode(try BackupService.encode(unsupported))
    expect(false, "不支持的 schema 应被拒绝")
} catch let error as BackupError {
    expect(error == .unsupportedSchema(999), "不支持 schema 返回明确错误")
} catch {
    expect(false, "不支持 schema 应抛 BackupError")
}

do {
    _ = try BackupService.webDAVRequest(url: URL(string: "http://example.invalid/backup.json")!,
                                        method: "PUT", username: "u", password: "p", body: Data())
    expect(false, "WebDAV 应拒绝 HTTP")
} catch let error as BackupError {
    expect(error == .webDAVNotConfigured, "WebDAV HTTP 被拒绝")
} catch {
    expect(false, "WebDAV HTTP 应抛 BackupError")
}

let samplePass = "EXAMPLE_PASSWORD"
let req = try BackupService.webDAVRequest(url: URL(string: "https://example.invalid/backup.json")!,
                                          method: "PUT", username: "user", password: samplePass, body: Data("x".utf8))
expect(req.httpMethod == "PUT" && req.value(forHTTPHeaderField: "Authorization")?.hasPrefix("Basic ") == true,
       "WebDAV HTTPS 请求携带 Basic 认证")

// MARK: - 不可信备份

func bundleWith(ids: [String], preferences: [String: String] = [:]) -> BackupBundle {
    BackupBundle(createdAt: now, appVersion: "1", profiles: ids.map {
        BackupProfile(id: $0, name: "n", source: "local", url: nil, importedAt: now, updatedAt: now,
                      isApplied: nil, appliedHash: nil, content: "")
    }, activeProfileID: ids.first ?? "", runningConfig: nil, preferences: preferences)
}
for bad in ["../config", "a/b", "..", "", ".hidden", "a\0b", String(repeating: "x", count: 200)] {
    var rejected = false
    do { _ = try BackupService.decode(BackupService.encode(bundleWith(ids: [bad]))) }
    catch BackupError.invalidProfileID { rejected = true }
    expect(rejected, "拒绝不安全的配置标识：\(bad.prefix(12).debugDescription)")
}
expect(!BackupService.hasSafeProfileIDs(bundleWith(ids: ["a", "a"])), "拒绝重复的配置标识")
expect(BackupService.hasSafeProfileIDs(bundleWith(ids: [UUID().uuidString, "profile-1", "default_2"])), "正常标识可用")
let mixed = bundleWith(ids: ["a"], preferences: ["showDock": "true", "mcp.write.policy": "trusted", "mihomo.host": "192.0.2.1"])
expect(BackupService.restorablePreferences(of: mixed) == ["showDock": "true"], "只恢复允许的偏好，不改其他设置")
expect(BackupService.preview(of: mixed).preferenceCount == 1, "预览数量与实际恢复一致")

// MARK: - Diagnostic redaction

let rawDiag = """
secret: EXAMPLE_SECRET
url: https://sub.example.com/link?token=EXAMPLE_TOKEN
server: 192.0.2.20:7890
user: someone@example.com
path: /Users/example/Library/Logs/ClashHalo/app.log
"""
let redacted = DiagnosticPackage.redact(rawDiag)
expect(!redacted.contains("EXAMPLE_SECRET"), "诊断包脱敏 secret")
expect(!redacted.contains("sub.example.com"), "诊断包脱敏订阅 URL")
expect(redacted.contains("1.2.3.4"), "诊断包替换 IP 为占位符")
expect(redacted.contains("user@example.com"), "诊断包替换邮箱为占位符")
expect(redacted.contains("/Users/<user>"), "诊断包脱敏用户目录")

print(failures == 0 ? "PASS \(assertions) 断言" : "FAIL \(failures)/\(assertions)")
fflush(stdout)
exit(failures == 0 ? 0 : 1)
