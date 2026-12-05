import Foundation

// 直接编译生产源码（ImportDiagnostics + SubscriptionSniff + NodeSubscription +
// YamlScalar），不复刻翻译表。
//
// 钉住的现场：内核报错已经精确到行号
// （`yaml: line 2: did not find expected '-' indicator` / 503 正文里的
// `file must have a `proxies` field`），旧实现把它原样塞进 lineLimit(2) 的
// toast，用户只看到半句英文 + 「已回滚」。这里钉住：行号必须被拆出来、病因必须
// 是中文、建议必须可执行、原文必须保留、凭据必须脱敏。
//
// 断言只依赖合成字符串：不跑内核、不联网。

var failures = 0, checks = 0
func expect(_ cond: Bool, _ what: String) {
    checks += 1
    if !cond { failures += 1; print("  ✗ FAIL: \(what)") } else { print("  ✓ \(what)") }
}
func section(_ s: String) { print("\n── \(s) ──") }
func contains(_ h: String, _ n: String) -> Bool { h.contains(n) }

section("YAML 语法：行号 + 中文病因 + 可执行建议")
let listErr = "yaml: line 3: did not find expected '-' indicator"
let listDiag = ImportDiagnostics.translateKernel(listErr)
expect(listDiag.lineNumber == 3, "拆出第 3 行")
expect(contains(listDiag.title, "第 3 行"), "标题点名行号")
expect(contains(listDiag.summary, "列表") || contains(listDiag.summary, "-"), "病因是列表缩进，不是英文原文")
expect(contains(listDiag.suggestion, "第 3 行"), "建议带行号")
expect(listDiag.rawMessage == listErr, "保留内核原文")
expect(contains(listDiag.headline, listDiag.title), "headline 带标题")

let colonDiag = ImportDiagnostics.translateKernel("yaml: line 7: mapping values are not allowed in this context")
expect(colonDiag.lineNumber == 7, "冒号错误行号")
expect(contains(colonDiag.suggestion, "引号"), "建议要求给值加引号")

let tabDiag = ImportDiagnostics.translateKernel("yaml: found a tab character that violates indentation")
expect(tabDiag.lineNumber == nil, "无行号时 lineNumber 为 nil")
expect(contains(tabDiag.title, "Tab") || contains(tabDiag.summary, "Tab"), "识别 Tab 缩进")

section("内容根本不是 YAML")
let htmlErr = "yaml: unmarshal errors:\n  line 1: cannot unmarshal !!str `<!DOCTY...` into provider.ProxySchema, convert v2ray subscribe error: format invalid"
let htmlDiag = ImportDiagnostics.translateKernel(htmlErr)
expect(htmlDiag.lineNumber == 1, "从 unmarshal 报错里取行号")
expect(contains(htmlDiag.title, "不是 YAML"), "结论是「不是 YAML」")
expect(contains(htmlDiag.suggestion, "订阅"), "建议指向订阅地址")

section("订阅内容问题（provider 503 正文）")
let proxiesDiag = ImportDiagnostics.translateKernel("initial proxy provider sbx error: file must have a `proxies` field")
expect(contains(proxiesDiag.title, "proxies"), "缺 proxies 字段被单列")
expect(contains(proxiesDiag.summary, "sing-box") || contains(proxiesDiag.summary, "JSON"), "说清它像 sing-box")

let providerErr = ImportDiagnostics.translateKernel("initial proxy provider html error: format invalid")
expect(!providerErr.rawMessage!.isEmpty, "provider 原文保留")

section("网络与鉴权")
let netDiag = ImportDiagnostics.translateKernel("Get \"https://x/y\": dial tcp 1.2.3.4:443: i/o timeout")
expect(contains(netDiag.title, "网络"), "网络错误单独分类")
expect(contains(netDiag.suggestion, "网络") || contains(netDiag.suggestion, "token"), "建议可执行")
let authDiag = ImportDiagnostics.translateKernel("secret not match")
expect(contains(authDiag.title, "鉴权"), "鉴权失败单独分类")

section("兜底不假装知道病因")
let weird = ImportDiagnostics.translateKernel("something completely new")
expect(weird.title == "配置无法被内核接受", "未知错误用兜底标题")
expect(weird.rawMessage == "something completely new", "兜底也保留原文")

section("excerpt：按行号取原文并脱敏")
let yaml = "proxies:\n  - name: a\n    password: EXAMPLE_PASSWORD\nrules: []"
expect(ImportDiagnostics.excerpt(line: 1, in: yaml) == "proxies:", "第 1 行")
expect(ImportDiagnostics.excerpt(line: 3, in: yaml)?.contains("EXAMPLE_PASSWORD") == false, "第 3 行密码被脱敏")
expect(ImportDiagnostics.excerpt(line: 99, in: yaml) == nil, "越界为 nil")
expect(ImportDiagnostics.excerpt(line: 0, in: yaml) == nil, "0 行不存在")
let withAfterLine = ImportDiagnostics.translateKernel(listErr) { line in
    ImportDiagnostics.excerpt(line: line, in: yaml)
}
expect(withAfterLine.lineExcerpt != nil, "translateKernel 回填出错行")

section("行号提取")
expect(ImportDiagnostics.lineNumber(in: "line 12: x") == 12, "line 12")
expect(ImportDiagnostics.lineNumber(in: "没有行号") == nil, "无行号")
expect(ImportDiagnostics.lineNumber(in: "lines 3 and 9") == nil, "单数 line 才匹配")
expect(ImportDiagnostics.lineNumber(in: "at line 5 and line 9") == 5, "取第一个行号")

section("抓取失败 → 中文诊断")
let bad = ImportDiagnostics.fetchFailure(.badURL)
expect(!bad.headline.isEmpty, "badURL 有 headline")
let http401 = ImportDiagnostics.fetchFailure(.http(401))
expect(contains(http401.summary, "401"), "HTTP 401 带状态码")
expect(contains(http401.suggestion, "token"), "401 建议重新复制带 token 的链接")
let http404 = ImportDiagnostics.fetchFailure(.http(404))
expect(contains(http404.suggestion, "不存在"), "404 建议不同")
let offline = ImportDiagnostics.fetchFailure(.transport(.offline))
expect(!offline.summary.isEmpty, "离线有原因")
let tooLarge = ImportDiagnostics.fetchFailure(.tooLarge(5 * 1024 * 1024))
expect(contains(tooLarge.suggestion, "5120") || contains(tooLarge.summary, "MB"), "体积异常给出实际大小")

section("格式识别 → 中文诊断")
let sniffHTML = SubscriptionSniff.detect("<html><body>login</body></html>")
let htmlMsg = ImportDiagnostics.message(for: sniffHTML)
expect(contains(htmlMsg.title, "网页"), "HTML 结论")
expect(!htmlMsg.suggestion.isEmpty, "HTML 有建议")
let sniffSB = SubscriptionSniff.detect("{\"outbounds\":[{\"type\":\"direct\"}]}")
let sbMsg = ImportDiagnostics.message(for: sniffSB)
expect(contains(sbMsg.title, "sing-box"), "sing-box 结论")
expect(contains(sbMsg.suggestion, "Clash"), "建议切换格式")
let sniffLinks = SubscriptionSniff.detect("vless://a@b.example.com:443#x")
let linkAsProfile = ImportDiagnostics.message(for: sniffLinks, asProfile: true)
expect(contains(linkAsProfile.title, "节点链接列表"), "链接列表作为配置导入时的结论")
expect(contains(linkAsProfile.suggestion, "订阅"), "建议指向订阅入口")
let linkAsProvider = ImportDiagnostics.message(for: sniffLinks, asProfile: false)
expect(!contains(linkAsProvider.summary, "共 节点"), "不再出现「共 节点链接列表」的病句")
expect(contains(linkAsProvider.summary, "base64") == false, "明文不标注 base64")

print("\n\(failures == 0 ? "PASS" : "FAIL")：\(checks) 项断言，\(failures) 项失败")
exit(failures == 0 ? 0 : 1)
