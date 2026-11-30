import Foundation

// Compiles the shipping writer (Sources/Core/YamlEditor/YamlDNSBlock.swift) plus
// the scalar helper it leans on (YamlScalar.swift) in.
//
// 现场事故（1.6.0，问题 6）：共存预设永远停在日志里 ——
// "TUN 共存（需手动配置）：dns.fake-ip-filter 建议包含：+.ts.net"。
// 原因是没有任何代码能写 `nameserver-policy`（`setNestedScalars` 只支持
// Bool/Int/Double/String/[Any]，渲染不出 map），于是 `.ts.net` 一直被分配
// 198.18 假地址。这套钉住写入器的三件事：**只在需要时动、动完 YAML 仍合法、
// 重复应用不产生第二份**。第二条是实测踩出来的：第一版把新条目插在
// `"+.cdn-apple.com":` 与它自己的缩进列表之间，mihomo 直接报
// `yaml: line 145: did not find expected key`。

var failures = 0, checks = 0
func expect(_ cond: Bool, _ what: String) {
    checks += 1
    if !cond { failures += 1; print("  ✗ FAIL: \(what)") } else { print("  ✓ \(what)") }
}
func section(_ s: String) { print("\n── \(s) ──") }

/// The shape the live config.yaml actually has: block-style sequence and block
/// mapping, heavily commented, with entries whose value is a nested list.
let sample = """
mixed-port: 7890
dns:
  enable: true
  enhanced-mode: fake-ip
  # 不分配 Fake-IP 的域名。
  fake-ip-filter:
    - "localhost.weixin.qq.com"
    - "+.apple.com"
    # Tailscale MagicDNS
    - "+.ts.net"

  nameserver:
    - https://dns.google/dns-query

  nameserver-policy:
    "geosite:cn":
      - https://doh.pub/dns-query
    "+.arpa": rcode://name_error

    "+.diswant.space":
      - 119.29.29.29

# ========== Sniffer ==========
sniffer:
  enable: true
"""

func lines(_ t: String) -> [String] { t.components(separatedBy: "\n") }

// MARK: - 序列

section("序列：已有的项不再追加")
let s1 = YamlDNSBlock.ensureSequenceItem(in: sample, block: "dns", key: "fake-ip-filter", item: "+.ts.net")
expect(!s1.changed, "已存在 → 不改")
expect(s1.text == sample, "文本逐字不变")

section("序列：新项插在该序列末尾，不破坏注释与前后缀")
let s2 = YamlDNSBlock.ensureSequenceItem(in: sample, block: "dns", key: "fake-ip-filter", item: "+.tailnet")
expect(s2.changed, "缺项 → 改")
let l2 = lines(s2.text)
let i2 = l2.firstIndex { $0.contains("+.tailnet") } ?? -1
expect(i2 > 0, "新项已写入")
expect(l2[i2] == "    - \"+.tailnet\"", "缩进 4、双引号（实际：\(i2 > 0 ? l2[i2] : "?"))")
expect(i2 > 0 && l2[i2 - 1] == "    - \"+.ts.net\"", "紧跟原序列最后一项")
expect(s2.text.contains("# Tailscale MagicDNS"), "行内注释仍在")
expect(s2.text.contains("sniffer:") && s2.text.contains("mixed-port: 7890"), "块外内容未动")

section("序列：幂等")
let s3 = YamlDNSBlock.ensureSequenceItem(in: s2.text, block: "dns", key: "fake-ip-filter", item: "+.tailnet")
expect(!s3.changed && s3.text == s2.text, "再应用一次无变化")

section("序列：键不存在时新建")
let noKey = """
dns:
  enable: true
rules: []
"""
let s4 = YamlDNSBlock.ensureSequenceItem(in: noKey, block: "dns", key: "fake-ip-filter", item: "+.ts.net")
expect(s4.changed, "新建生效")
let l4 = lines(s4.text)
expect(l4.contains("  fake-ip-filter:"), "键名缩进 2")
expect(l4.contains("    - \"+.ts.net\""), "项缩进 4")
expect(l4.last == "rules: []", "插在 dns 块内，不越过下一个顶层键")

section("序列：flow 风格也能追加")
let flow = """
dns:
  fake-ip-filter: ["+.local", "+.lan"]
"""
let s5 = YamlDNSBlock.ensureSequenceItem(in: flow, block: "dns", key: "fake-ip-filter", item: "+.ts.net")
expect(s5.changed, "flow 追加生效")
expect(s5.text.contains("[\"+.local\", \"+.lan\", \"+.ts.net\"]"), "保持 flow 风格（实际：\(s5.text.split(separator: "\n").last ?? "?")）")
let s6 = YamlDNSBlock.ensureSequenceItem(in: s5.text, block: "dns", key: "fake-ip-filter", item: "+.ts.net")
expect(!s6.changed, "flow 幂等")

// MARK: - 映射

section("映射：新条目落在映射末尾（跳过嵌套列表）")
let pol = YamlDNSBlock.ensureMappingEntry(in: sample, block: "dns", key: "nameserver-policy",
                                          name: "+.tailnet.ts.net", value: "100.100.100.100#utun3")
expect(pol.outcome == .inserted, "缺条目 → inserted")
let lp = lines(pol.text)
let ip = lp.firstIndex { $0.contains("+.tailnet.ts.net") } ?? -1
expect(ip > 0, "条目已写入")
expect(lp[ip] == "    \"+.tailnet.ts.net\": \"100.100.100.100#utun3\"", "缩进 4、键值都加引号")
expect(ip > 0 && lp[ip - 1] == "      - 119.29.29.29", "落在最后一个条目自己的列表之后")
expect(lp[ip + 1].hasPrefix("#") || lp[ip + 1].isEmpty, "不与下一个顶层键粘连")

section("映射：值相同 → unchanged，文本不动")
let pol2 = YamlDNSBlock.ensureMappingEntry(in: pol.text, block: "dns", key: "nameserver-policy",
                                           name: "+.tailnet.ts.net", value: "100.100.100.100#utun3")
expect(pol2.outcome == .unchanged, "同值 → unchanged")
expect(pol2.text == pol.text, "文本逐字不变")

section("映射：值变化 → 原地替换，保留行尾注释")
let withComment = """
dns:
  nameserver-policy:
    "+.ts.net": "100.100.100.100#utun3"   # MagicDNS
"""
let rep = YamlDNSBlock.ensureMappingEntry(in: withComment, block: "dns", key: "nameserver-policy",
                                          name: "+.ts.net", value: "100.100.100.100#utun9")
expect(rep.outcome == .replaced, "改指 → replaced")
expect(rep.text.contains("\"100.100.100.100#utun9\""), "值已更新")
expect(rep.text.contains("# MagicDNS"), "行尾注释保留")

section("映射：键不存在时新建")
let pol3 = YamlDNSBlock.ensureMappingEntry(in: noKey, block: "dns", key: "nameserver-policy",
                                           name: "+.ts.net", value: "100.100.100.100#utun3")
expect(pol3.outcome == .inserted, "新建生效")
expect(lines(pol3.text).contains("  nameserver-policy:"), "键名缩进 2")
expect(lines(pol3.text).contains("    \"+.ts.net\": \"100.100.100.100#utun3\""), "条目缩进 4")

section("映射：拒绝改写 flow 映射（宁可报失败，也不猜）")
let flowMap = """
dns:
  nameserver-policy: {"+.ts.net": "100.100.100.100#utun3"}
"""
let pol4 = YamlDNSBlock.ensureMappingEntry(in: flowMap, block: "dns", key: "nameserver-policy",
                                           name: "+.x", value: "1.1.1.1")
expect(pol4.outcome == .failed, "flow 映射 → failed")
expect(pol4.text == flowMap, "文本未动")

section("块不存在 → 报失败且不写")
let noBlock = "mixed-port: 7890\n"
let pol5 = YamlDNSBlock.ensureMappingEntry(in: noBlock, block: "dns", key: "nameserver-policy",
                                           name: "+.ts.net", value: "x")
expect(pol5.outcome == .failed, "无 dns 块 → failed")
expect(pol5.text == noBlock, "文本未动")
let s7 = YamlDNSBlock.ensureSequenceItem(in: noBlock, block: "dns", key: "fake-ip-filter", item: "x")
expect(!s7.changed && s7.text == noBlock, "序列同样不越界写入")

section("相似键名不误伤")
let similar = """
dns:
  fake-ip-filter-mode: off
  fake-ip-filter:
    - "+.local"
"""
let s8 = YamlDNSBlock.ensureSequenceItem(in: similar, block: "dns", key: "fake-ip-filter", item: "+.ts.net")
expect(lines(s8.text).contains("  fake-ip-filter-mode: off"), "`fake-ip-filter-mode` 原样保留")
expect(lines(s8.text).contains("    - \"+.ts.net\""), "写进真正的 fake-ip-filter")

section("映射：目标名已拥有嵌套列表 → 拒绝（不制造重复键）")
let nested = """
dns:
  nameserver-policy:
    "+.cn":
      - https://doh.pub/dns-query
"""
let pol6 = YamlDNSBlock.ensureMappingEntry(in: nested, block: "dns", key: "nameserver-policy",
                                           name: "+.cn", value: "1.1.1.1")
expect(pol6.outcome == .failed, "已有嵌套列表 → failed")
expect(pol6.text == nested, "文本未动")
let pol7 = YamlDNSBlock.ensureMappingEntry(in: nested, block: "dns", key: "nameserver-policy",
                                           name: "+.ts.net", value: "100.100.100.100#utun3")
expect(pol7.outcome == .inserted, "其它名仍可追加")
expect(lines(pol7.text).filter { $0.contains("+.cn") }.count == 1, "未产生第二个 +.cn")

// MARK: - 聚合入口

section("applying：一次写入两侧，并如实汇报")
let (out, change) = YamlDNSBlock.applying(
    fakeIPFilters: ["+.ts.net", "+.tailnet"],
    nameserverPolicy: ["+.ts.net": ["100.100.100.100#utun3"],
                       "+.tailnet.ts.net": ["100.100.100.100#utun3"]],
    to: sample
)
expect(change.fakeIPFiltersAdded == ["+.tailnet"], "只加缺的那个 filter")
expect(change.nameserverPoliciesSet == ["+.tailnet.ts.net", "+.ts.net"], "两条 policy 都计入（排序后）")
expect(change.nameserverPoliciesReplaced.isEmpty, "没有替换")
expect(!change.isNoOp, "不是空操作")
expect(out.contains("+.tailnet.ts.net"), "输出含新 policy")
expect(out.hasPrefix("mixed-port: 7890\ndns:\n  enable: true"), "文件开头未动")

section("applying：第二次应用是空操作")
let (out2, change2) = YamlDNSBlock.applying(
    fakeIPFilters: ["+.ts.net", "+.tailnet"],
    nameserverPolicy: ["+.ts.net": ["100.100.100.100#utun3"],
                       "+.tailnet.ts.net": ["100.100.100.100#utun3"]],
    to: out
)
expect(change2.isNoOp, "空操作")
expect(out2 == out, "文本逐字返回（调用方据此跳过 reload）")

section("applying：多解析器域跳过并如实上报")
let (out3, change3) = YamlDNSBlock.applying(
    fakeIPFilters: [],
    nameserverPolicy: ["+.multi": ["1.1.1.1", "8.8.8.8"]],
    to: sample
)
expect(change3.skippedMultiResolver == ["+.multi"], "多解析器计入 skipped")
expect(change3.isNoOp, "不算改动（没有可写的单值）")
expect(!out3.contains("+.multi"), "未写入猜测形状")

print("\n\(checks - failures)/\(checks) 通过")
if failures > 0 {
    print("\(failures) 项失败")
    exit(1)
}
