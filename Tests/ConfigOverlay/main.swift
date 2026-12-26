import Foundation
import Darwin

var failures = 0, assertions = 0
func expect(_ c: Bool, _ m: String) {
    assertions += 1
    if c { print("✓ \(m)") } else { failures += 1; print("FAIL: \(m)") }
}

let overlay = """
mode: rule
mixed-port: 7891
dns:
  enable: true
  ipv6: false
  fake-ip-filter: ["*.lan", "+.local", "a,b"]
  nameserver: [1.1.1.1, 8.8.8.8]
"""
let parsed = ConfigOverlay.parse(overlay)
expect(parsed["mode"] as? String == "rule", "顶层字符串解析")
expect(parsed["mixed-port"] as? Int == 7891, "顶层数字解析")
let dns = parsed["dns"] as? [String: Any]
expect(dns?["enable"] as? Bool == true, "嵌套布尔解析")
expect((dns?["fake-ip-filter"] as? [String]) == ["*.lan", "+.local", "a,b"], "流式数组解析保留逗号元素")

let base = "mode: global\nmixed-port: 7890\ndns:\n  enable: false\n  fake-ip-filter:\n    - '*.old'\n"
let applied = YamlScalar.applyingScalars(parsed, to: base)
expect(applied.contains("mode: rule") && applied.contains("mixed-port: 7891"), "覆盖层写入顶层")
expect(applied.contains("  enable: true"), "覆盖层写入嵌套布尔")
expect(applied.contains("  fake-ip-filter: [\"*.lan\", +.local, \"a,b\"]"), "覆盖层重写嵌套数组")
expect(!applied.contains("- '*.old'"), "覆盖层替换旧 block 数组")

let empty = ConfigOverlay.parse("# comment\n\n")
expect(ConfigOverlay.isEmpty(empty), "空/注释覆盖层不产生键")

print(failures == 0 ? "PASS \(assertions) 断言" : "FAIL \(failures)/\(assertions)")
fflush(stdout)
exit(failures == 0 ? 0 : 1)
