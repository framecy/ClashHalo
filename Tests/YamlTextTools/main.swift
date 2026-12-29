import Foundation

var failures = 0
var assertions = 0

func expect(_ condition: Bool, _ message: String) {
    assertions += 1
    if condition { print("✓ \(message)") }
    else { failures += 1; print("✗ FAIL: \(message)") }
}

// 1. 预览计数：块序列 + flow 数组 + 0 缩进序列
let yaml1 = """
port: 7890
"proxies":
  - name: "HK, 01"
    type: ss
    server: a.example
    port: 443
  - {name: JP-02, type: vmess, server: b.example, port: 443}
rules: ["DOMAIN-SUFFIX,google.com,PROXY", "IP-CIDR,1.2.3.0/24,DIRECT,no-resolve"]
"""
let c1 = YamlTextTools.counts(in: yaml1, groupNames: [], hasProxyProviders: false)
expect(c1.nodeCount == 2, "节点计数为 2（引号逗号名 + flow 节点，实得 \(c1.nodeCount)）")
expect(c1.ruleCount == 2, "flow 数组规则计数为 2（实得 \(c1.ruleCount)）")
expect(c1.nodeNames.first == "HK, 01", "节点名含逗号正确提取：\(c1.nodeNames.first ?? "nil")")

let yaml2 = "proxies:\n- name: A\n- name: B\nrules:\n  - MATCH,DIRECT\n"
let c2 = YamlTextTools.counts(in: yaml2, groupNames: ["G1"], hasProxyProviders: true)
expect(c2.nodeCount == 2, "0 缩进序列 proxies 计 2 个节点（实得 \(c2.nodeCount)）")
expect(c2.ruleCount == 1 && c2.groupCount == 1 && c2.hasProxyProviders, "组数/provider 标记透传正确")

let yaml3 = "proxies: [{name: N1}, {name: 'N:2'}]\n"
let c3 = YamlTextTools.counts(in: yaml3, groupNames: [], hasProxyProviders: false)
expect(c3.nodeCount == 2 && c3.nodeNames.count == 2, "纯 flow proxies 识别 2 个节点（实得 \(c3.nodeCount)）")

// 嵌套 proxies（ws-opts / headers 里没有，但 protocol 块里若有同缩进嵌套 key）不应误计：
let yamlNested = """
proxies:
  - name: P1
    type: ss
    plugin-opts:
      proxies: [not-a-top-proxy]
rules:
  - MATCH,DIRECT
"""
expect(YamlTextTools.counts(in: yamlNested, groupNames: [], hasProxyProviders: false).nodeCount == 1,
       "嵌套块内的 proxies 键不被当成顶层 proxies")

// 2. 格式化
let messy = "port:7890\r\n\r\n\r\n\tproxies:\r\n\t  - name: \"HK\"\r\n  \nrules: [MATCH,DIRECT]\n"
let fmt = YamlTextTools.format(messy)
expect(!fmt.text.contains("\r") && !fmt.text.contains("\t"), "格式化统一换行并把 Tab 缩进转空格")
expect(!fmt.text.contains("\n\n\n"), "格式化合并多余空行")
expect(fmt.text.contains("port: 7890"), "格式化给缺空格的 `port:7890` 补空格")
expect(fmt.text.hasSuffix("\n"), "格式化结果以单个换行结尾")

let keepURL = "url: https://a.example/path:8080\ncomment: # 保留 # 注释\n"
let fmtURL = YamlTextTools.format(keepURL)
expect(fmtURL.text.contains("url: https://a.example/path:8080"), "URL 值中的冒号不被插入空格")

let blockScalar = "script: |\n  let x = 1:2\n  if true {}\nmode: rule\n"
let fmtBS = YamlTextTools.format(blockScalar)
expect(fmtBS.text.contains("  let x = 1:2"), "块标量（|）内容不改动")

// 3. 自动导出文件名
let f1 = YamlTextTools.exportFileName(name: "我的机场/香港:专线?.yaml", content: yaml1)
expect(f1 == "我的机场_香港_专线_.yaml" || f1 == "我的机场_香港_专线_.yaml", "文件名剥 .yaml 后缀并替换非法字符：\(f1)")
let f2 = YamlTextTools.exportFileName(name: "  ", content: "profile:\n  title: \"Clash Verge 订阅\"\n" + yaml1)
expect(f2 == "Clash Verge 订阅.yaml", "空名称时回落 profile.title（实得 \(f2)）")
let f3 = YamlTextTools.exportFileName(name: "", content: yaml2)
expect(f3.hasPrefix("ClashHalo-2节点-") && f3.hasSuffix(".yaml"), "无名称无标题时按节点数+日期兜底命名：\(f3)")
expect(YamlTextTools.exportFileName(name: "测试.yml", content: yaml1) == "测试.yaml", ".yml 后缀归一成 .yaml")

print(failures == 0 ? "PASS \(assertions) 断言" : "FAIL \(failures)/\(assertions)")
fflush(stdout)
exit(failures == 0 ? 0 : 1)
