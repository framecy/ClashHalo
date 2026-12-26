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

let req = try BackupService.webDAVRequest(url: URL(string: "https://example.invalid/backup.json")!,
                                          method: "PUT", username: "user", password: "pass", body: Data("x".utf8))
expect(req.httpMethod == "PUT" && req.value(forHTTPHeaderField: "Authorization")?.hasPrefix("Basic ") == true,
       "WebDAV HTTPS 请求携带 Basic 认证")

// MARK: - Diagnostic redaction

let rawDiag = """
secret: my-real-secret
url: https://sub.example.com/link?token=abc
server: 192.0.2.20:7890
user: someone@example.com
path: /Users/example/Library/Logs/ClashHalo/app.log
"""
let redacted = DiagnosticPackage.redact(rawDiag)
expect(!redacted.contains("my-real-secret"), "诊断包脱敏 secret")
expect(!redacted.contains("sub.example.com"), "诊断包脱敏订阅 URL")
expect(redacted.contains("1.2.3.4"), "诊断包替换 IP 为占位符")
expect(redacted.contains("user@example.com"), "诊断包替换邮箱为占位符")
expect(redacted.contains("/Users/<user>"), "诊断包脱敏用户目录")

print(failures == 0 ? "PASS \(assertions) 断言" : "FAIL \(failures)/\(assertions)")
fflush(stdout)
exit(failures == 0 ? 0 : 1)
