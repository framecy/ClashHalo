import Foundation
import Darwin

var failures = 0
var assertions = 0

func expect(_ condition: Bool, _ message: String) {
    assertions += 1
    if condition { print("✓ \(message)") }
    else { failures += 1; print("FAIL: \(message)") }
}

// MARK: - Scalar quoting

expect(YamlScalar.quoteIfNeeded("*.lan") == "\"*.lan\"", "*.lan 被引号保护")
expect(YamlScalar.quoteIfNeeded("a,b") == "\"a,b\"", "含逗号的值加引号")
expect(YamlScalar.quoteIfNeeded("a[b") == "\"a[b\"", "含左方括号的值加引号")
expect(YamlScalar.quoteIfNeeded("a]b") == "\"a]b\"", "含右方括号的值加引号")
expect(YamlScalar.quoteIfNeeded("a{b}") == "\"a{b}\"", "含花括号的值加引号")
expect(YamlScalar.quoteIfNeeded("a\nb") == "\"a\\nb\"", "换行被转义")
expect(YamlScalar.quoteIfNeeded("plain") == "plain", "普通标量不加引号")
expect(YamlScalar.quoteIfNeeded("10.0.0.0/8") == "10.0.0.0/8", "CIDR 不加引号")
expect(YamlScalar.quoteIfNeeded("trailing ") == "\"trailing \"", "尾随空格被引号保护")

// MARK: - Value rendering

expect(YamlScalar.renderValue(1.5) == "1.5", "Double 保留小数")
expect(YamlScalar.renderValue(1.0) == "1.0", "整数值 Double 不被截成 Int")
expect(YamlScalar.renderValue(["*.lan", "+.local", "a,b"] as [Any])
       == "[\"*.lan\", +.local, \"a,b\"]", "数组元素逐个套用引号规则")

// MARK: - Nested block rewriting

let source = """
port: 7890
dns:
  enable: true
  fake-ip-filter:
    - '*.old'
    - '+.deep'
  fallback:
    fake-ip-filter:
      - should-not-change
  nameserver:
    - 1.1.1.1
# trailing comment
anchors: &base
  value: 1
flow: {a: [1, 2]}
block: |
  line one
  line two
"""

let rewritten = YamlScalar.applyingScalars([
    "dns": ["fake-ip-filter": ["*.lan", "+.local", "a,b", "10.0.0.0/8"]]
], to: source)

expect(rewritten.contains("  fake-ip-filter: [\"*.lan\", +.local, \"a,b\", 10.0.0.0/8]"),
       "目标数组被渲染为合法 flow 序列")
expect(!rewritten.contains("- '*.old'") && !rewritten.contains("- '+.deep'"),
       "旧 block 序列子项被移除，不留孤儿缩进")
expect(rewritten.contains("  fallback:\n    fake-ip-filter:\n      - should-not-change"),
       "同名深层键不被误改")
expect(rewritten.contains("anchors: &base\n  value: 1"), "锚点原样保留")
expect(rewritten.contains("flow: {a: [1, 2]}"), "flow 映射原样保留")
expect(rewritten.contains("block: |\n  line one\n  line two"), "block scalar 原样保留")
expect(rewritten.contains("port: 7890") && rewritten.contains("  enable: true"), "无关键原样保留")

// Replacing a scalar under a parent must also replace block-list children.
let scalarReplace = YamlScalar.applyingScalars([
    "dns": ["nameserver": "223.5.5.5"]
], to: source)
expect(scalarReplace.contains("  nameserver: 223.5.5.5"), "标量替换目标键")
expect(!scalarReplace.contains("- 1.1.1.1"), "标量替换移除旧 block 序列子项")

// New key is inserted at the direct-child indentation, not at column 0.
let inserted = YamlScalar.applyingScalars([
    "dns": ["ipv6": true]
], to: source)
expect(inserted.contains("  ipv6: true"), "新键按父块直接子级缩进插入")

print(failures == 0 ? "PASS \(assertions) 断言" : "FAIL \(failures)/\(assertions)")
fflush(stdout)
exit(failures == 0 ? 0 : 1)
