import Foundation

// Compiles the shipping classifier (Sources/Model/ConfigValidationReport.swift) in.
//
// 现场事故（1.6.0）：离线/半离线时 `mihomo -t` 会为了 GEOIP 规则去下载 MMDB，
// 下载失败 → 校验失败 → 整份写入被回滚，用户在设置页改的每一项都被静默撤销，
// 提示却是「配置无效」。同时错误消息被截断成 `… Get \`（正则停在转义引号里）。
// 这套钉住三件事：环境失败不能被当成配置错误、消息解析不能截断、三态语义稳定。

var failures = 0, checks = 0
func expect(_ cond: Bool, _ what: String) {
    checks += 1
    if !cond { failures += 1; print("  ✗ FAIL: \(what)") } else { print("  ✓ \(what)") }
}
func section(_ s: String) { print("\n── \(s) ──") }

// 线上真实输出（脱敏后）：注意 msg="…" 里的引号被 mihomo 写成 \"，旧正则
// `msg="[^"]+"` 会停在第一个转义引号处，用户看到的是半句话。
let offlineOutput = """
time="2026-11-27T10:00:00Z" level=warning msg="MMDB invalid, remove and download"
time="2026-11-27T10:00:00Z" level=error msg="[rules[98] [GEOIP,telegram,电报消息,no-resolve] error: can't download MMDB: Get \\"https://cdn.jsdelivr.net/x.mmdb\\": dial tcp: i/o timeout"
"""

let brokenRule = """
time="2026-11-27T10:00:00Z" level=error msg="line 848: mapping key \\"rules\\" already defined"
"""

section("环境失败 ≠ 配置错误")
if case .unavailable(let why) = ConfigValidationReport.classify(exitStatus: 1, output: offlineOutput) {
    expect(why.contains("can't download MMDB"), "判为 unavailable，附原因（\(why)）")
    expect(why.contains("telegram"), "规则内容保留")
} else {
    expect(false, "离线下载失败必须是 unavailable")
}
if case .invalid(let why) = ConfigValidationReport.classify(exitStatus: 1, output: brokenRule) {
    expect(why.contains("already defined"), "真坏了才是 invalid（\(why)）")
} else {
    expect(false, "重复键必须判 invalid")
}
expect(ConfigValidationReport.classify(exitStatus: 0, output: offlineOutput).blocksWrite == false, "退出码 0 = valid，且不阻断写入")
if case .unavailable = ConfigValidationReport.classify(exitStatus: 1, output: offlineOutput) {
    expect(!ConfigValidationReport.classify(exitStatus: 1, output: offlineOutput).blocksWrite, "unavailable 不阻断写入")
} else {
    expect(false, "unavailable 判定失效")
}
if case .invalid = ConfigValidationReport.classify(exitStatus: 1, output: brokenRule) {
    expect(ConfigValidationReport.classify(exitStatus: 1, output: brokenRule).blocksWrite, "invalid 必须阻断写入")
} else {
    expect(false, "invalid 判定失效")
}

section("消息解析：不再截断在转义引号")
let line = #"level=error msg="[rules[98] error: Get \"https://x/y.mmdb\": dial tcp i/o timeout""#
if let msg = ConfigValidationReport.logfmtMessage(in: line) {
    expect(msg.contains("\"https://x/y.mmdb\""), "内层引号反转义后完整保留（\(msg)）")
    expect(msg.hasSuffix("timeout"), "整句保留到结尾")
    expect(!msg.hasPrefix("msg="), "不含 logfmt 前缀")
} else {
    expect(false, "logfmtMessage 应能解析该行")
}
expect(ConfigValidationReport.logfmtMessage(in: "level=error msg=\"unterminated") == nil, "未闭合的 msg 返回 nil（不猜）")
expect(ConfigValidationReport.logfmtMessage(in: "level=info msg=\"ok\"") == "ok", "普通消息")
expect(ConfigValidationReport.logfmtMessage(in: "no message here") == nil, "无 msg 字段返回 nil")

section("环境关键词")
let envSamples = [
    "error: can't download MMDB: Get \"https://x\"",
    "MMDB invalid, remove and download",
    "dial tcp 1.2.3.4:443: i/o timeout",
    "lookup cdn.jsdelivr.net: no such host",
    "dial tcp 127.0.0.1:9090: connect: connection refused",
    "connection reset by peer",
    "network is unreachable",
    "context deadline exceeded",
    "TLS handshake timeout",
    "x509: certificate signed by unknown authority"
]
for s in envSamples {
    expect(ConfigValidationReport.isEnvironmentFailure(s), "环境类：\(s.prefix(48))")
}
for s in ["line 848: mapping key \"rules\" already defined",
          "yaml: line 12: did not find expected key",
          "proxy 0: ss: unsupported cipher"] {
    expect(!ConfigValidationReport.isEnvironmentFailure(s), "内容类：\(s.prefix(48))")
}

section("无输出兜底")
if case .invalid(let why) = ConfigValidationReport.classify(exitStatus: 3, output: "") {
    expect(why.contains("3"), "带退出码（\(why)）")
} else {
    expect(false, "无输出应兜底为 invalid")
}
if case .invalid(let why) = ConfigValidationReport.classify(exitStatus: 1, output: "看上去像程序的普通 stdout\n然后什么都没有") {
    expect(!why.isEmpty, "没有 level=error 行时也要给出可读结论（\(why)）")
} else {
    expect(false, "无 error 行应兜底为 invalid")
}

print("\n\(checks - failures)/\(checks) 通过")
if failures > 0 {
    print("\(failures) 项失败")
    exit(1)
}
