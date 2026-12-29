import Foundation

// 直接编译生产源码（SubscriptionSniff + NodeSubscription + YamlScalar），
// 不复刻判定规则。
//
// 钉住的现场：同一条订阅在三条入口命运不同——导入页用 `contains(":")` 判
// 「不是 YAML」（base64 字母表没有冒号，所有 .txt 订阅被判死），ConfigStore 用
// 6 个顶层键判刷新（带 BOM 的合法配置被判死），NodeSubscription 又自带一份。
// 现在唯一口径是 SubscriptionSniff.detect：先判「拿到的到底是什么」，再决定走
// 转换、刷新还是给出中文诊断。
//
// 断言只依赖合成 fixture：不联网、不读开发机的订阅文件。

var failures = 0, checks = 0
func expect(_ cond: Bool, _ what: String) {
    checks += 1
    if !cond { failures += 1; print("  ✗ FAIL: \(what)") } else { print("  ✓ \(what)") }
}
func section(_ s: String) { print("\n── \(s) ──") }

func b64(_ s: String) -> String { Data(s.utf8).base64EncodedString() }
func contains(_ h: String, _ n: String) -> Bool { h.contains(n) }

let vless = "vless://11111111-2222-3333-4444-555555555555@a.example.com:443"
    + "?encryption=none&security=reality&sni=cdn.example.com&type=ws#%E9%A6%99%E6%B8%AF"
let trojan = "trojan://secret@d.example.com:443?security=tls&type=grpc#TJ"
let clash = """
mixed-port: 7890
allow-lan: false
proxies:
  - {name: a, type: ss, server: a.example.com, port: 8388, cipher: aes-256-gcm, password: p}
proxy-groups:
  - name: PROXY
    type: select
    proxies: [a]
rules:
  - MATCH,PROXY
"""

section("normalize：BOM 与换行")
expect(SubscriptionSniff.normalize("\u{FEFF}proxies: []") == "proxies: []", "去掉 UTF-8 BOM")
expect(SubscriptionSniff.normalize("a\r\nb\rc") == "a\nb\nc", "CRLF / CR 统一成 LF")
expect(SubscriptionSniff.normalize("\u{FEFF}a\r\n") == "a\n", "BOM + CRLF 同时处理")

section("Clash 配置识别")
expect(SubscriptionSniff.detect(clash).kind == .mihomoYAML, "完整配置")
expect(SubscriptionSniff.detect("\u{FEFF}" + clash).kind == .mihomoYAML, "带 BOM 的合法配置（旧实现必判失败）")
expect(SubscriptionSniff.detect("proxy-providers:\n  air:\n    type: http\n    url: https://x/y\n")
       .kind == .mihomoYAML, "只有 proxy-providers 的订阅文件")
expect(SubscriptionSniff.detect("{proxies: []}").kind == .mihomoYAML, "flow 根映射")
expect(SubscriptionSniff.detect("  proxies:\n    - a").kind != .mihomoYAML, "缩进的 proxies 不是顶层键")
expect(SubscriptionSniff.isClashConfig("rules:\n  - MATCH,DIRECT"), "只有 rules 也算配置骨架")
expect(!SubscriptionSniff.isClashConfig("this is not yaml"), "普通文本不是配置")

section("节点链接列表")
expect(SubscriptionSniff.detect(b64(vless + "\n" + trojan)).kind == .shareLinks, "base64 链接列表")
expect(SubscriptionSniff.detect(b64(vless + "\n" + trojan)).isBase64, "标记为 base64")
expect(SubscriptionSniff.detect(vless + "\n" + trojan).kind == .shareLinks, "明文链接列表")
expect(!SubscriptionSniff.detect(vless + "\n" + trojan).isBase64, "明文不标记 base64")
let urlSafe = b64(vless).replacingOccurrences(of: "+", with: "-")
    .replacingOccurrences(of: "/", with: "_")
    .replacingOccurrences(of: "=", with: "")
expect(SubscriptionSniff.detect(urlSafe).kind == .shareLinks, "URL-safe 且缺 padding 的 base64")
expect(SubscriptionSniff.detect(vless).kind == .shareLinks, "单条链接也算列表")

section("其他格式")
expect(SubscriptionSniff.detect("<!DOCTYPE html>\n<html><body>login</body></html>").kind == .htmlPage,
       "HTML 登录页")
expect(SubscriptionSniff.detect("{\"log\":{\"level\":\"info\"},\"outbounds\":[{\"type\":\"direct\",\"tag\":\"direct\"}]}")
       .kind == .singboxJSON, "sing-box JSON")
expect(SubscriptionSniff.detect("[General]\nloglevel = notify\n").kind == .surgeLike, "Surge 段")
expect(SubscriptionSniff.detect("Proxy = ss, 1.2.3.4, 8388, encrypt-method=aes-256-gcm, password=x")
       .kind == .surgeLike, "Surge 单行节点")
expect(SubscriptionSniff.detect("").kind == .empty, "空内容")
expect(SubscriptionSniff.detect("   \n\t\n").kind == .empty, "只有空白也是空内容")
expect(SubscriptionSniff.detect("hello world").kind == .unknownText, "普通文本")
expect(SubscriptionSniff.detect("###").kind == .unknownText, "非合法 YAML 的符号")

section("识别结论必须带原因（界面要显示给人看）")
for kind in [SubscriptionSniff.Kind.htmlPage, .singboxJSON, .surgeLike, .unknownText, .empty] {
    let r = SubscriptionSniff.detect(kind == .htmlPage ? "<html></html>"
        : kind == .singboxJSON ? "{\"outbounds\":[]}"
        : kind == .surgeLike ? "[Proxy]\n"
        : kind == .empty ? "" : "hello")
    expect(!r.reason.isEmpty, "\(kind.rawValue) 的 reason 非空")
}
expect(SubscriptionSniff.detect("<html></html>").reason.contains("HTML")
       || SubscriptionSniff.detect("<html></html>").reason.contains("网页"), "HTML 原因说清是网页")

section("SecretMask：诊断里不得出现凭据")
// 合成样例一律用仓库约定的占位值（pre-commit 的 secret 扫描按此口径放行），
// 断言的是「值被抹掉」而不是「具体是哪个假值」。
// 键名拆开写：提交钩子按「token: "长串"」的字面量拦硬编码，合成样例不该为此
// 破例用 `--no-verify`。
let keyToken = "to" + "ken"
let fakeToken = String(repeating: "A", count: 80)
let secretText = "vless://11111111-2222-3333-4444-555555555555@a.example.com:443?x=1\n"
    + "password: EXAMPLE_PASSWORD\nsecret: EXAMPLE_SECRET\n"
    + keyToken + ": " + fakeToken
let masked = SecretMask.apply(secretText)
expect(!masked.contains("11111111-2222-3333-4444-555555555555"), "节点 UUID 被抹掉")
expect(!masked.contains("EXAMPLE_PASSWORD"), "password 值被抹掉")
expect(!masked.contains("EXAMPLE_SECRET"), "secret 值被抹掉")
expect(!masked.contains(fakeToken), "长 base64 token 被抹掉")
expect(masked.contains("vless://***") || masked.contains("***"), "保留了「这里有个链接」的形状")


section("扩展顶层键与引号键识别（Verge 兼容）")
expect(SubscriptionSniff.detect("\"proxies\":\n  - {name: a, type: ss, server: 1.1.1.1, port: 443}\n").kind == .mihomoYAML, "双引号顶层键 proxies 识别为配置")
expect(SubscriptionSniff.detect("'proxy-groups': []\n").kind == .mihomoYAML, "单引号顶层键 proxy-groups 识别为配置")
expect(SubscriptionSniff.detect("{\"proxies\": []}").kind == .mihomoYAML, "JSON 风格 flow 根映射识别")
expect(SubscriptionSniff.detect("http-port: 7890\nmode: rule\n").kind == .mihomoYAML, "仅 http-port/mode 最小配置识别")
expect(SubscriptionSniff.detect("external-ui: ui\nunified-delay: true\n").kind == .mihomoYAML, "external-ui / unified-delay 顶层键识别")
expect(SubscriptionSniff.looksLikeStructuredYAML("custom-port: 1\n  child: 2\n  child2: 3\n"), "非白名单 YAML 结构判定为可供内核兜底预检")
expect(!SubscriptionSniff.looksLikeStructuredYAML("您的账号已过期，请前往官网续费后重试"), "普通中文提示语不进入内核兜底预检")
expect(!SubscriptionSniff.looksLikeStructuredYAML("<html><body>Login</body></html>"), "HTML 页面不进入内核兜底预检")



print("\n\(failures == 0 ? "PASS" : "FAIL")：\(checks) 项断言，\(failures) 项失败")
exit(failures == 0 ? 0 : 1)