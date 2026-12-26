import Foundation
import Darwin

var failures = 0, assertions = 0
func expect(_ c: Bool, _ m: String) {
    assertions += 1
    if c { print("✓ \(m)") } else { failures += 1; print("FAIL: \(m)") }
}

let yaml = """
port: 7890
proxies:
  - name: A
    type: ss
    server: 192.0.2.1
    port: 443
  - name: B
    type: vmess
    server: 192.0.2.2
    port: 443
    dialer-proxy: A
  - name: "C D"
    type: trojan
    server: 192.0.2.3
    port: 443
proxy-groups:
  - name: G
    type: select
    proxies: [A, B]
"""

let entries = try ProxyChainConfig.parse(yaml)
expect(entries.map(\.name) == ["A", "B", "C D"], "解析三个块状代理")
expect(entries.first(where: { $0.name == "B" })?.dialerProxy == "A", "读取已有 dialer-proxy")
expect(entries.first(where: { $0.name == "A" })?.dialerProxy == nil, "无链式配置为 nil")

let setB = try ProxyChainConfig.setDialerProxy(target: "B", front: "C D", in: yaml)
expect(setB.contains("    dialer-proxy: C D"), "替换 dialer-proxy 并保留含空格名称")
expect(try ProxyChainConfig.parse(setB).first(where: { $0.name == "B" })?.dialerProxy == "C D",
       "写入后的链式名称可读回")
expect(setB.contains("proxy-groups:"), "保留后续顶层块")

let noDialerYAML = yaml.replacingOccurrences(of: "    dialer-proxy: A\n", with: "")
let setA = try ProxyChainConfig.setDialerProxy(target: "A", front: "B", in: noDialerYAML)
expect(setA.contains("  - name: A\n    dialer-proxy: B\n    type: ss"), "新增 dialer-proxy 到代理块")

let cleared = try ProxyChainConfig.setDialerProxy(target: "B", front: nil, in: yaml)
expect(!cleared.contains("dialer-proxy:"), "移除 dialer-proxy")
expect(cleared.contains("  - name: B\n    type: vmess"), "移除后保留其余字段")

do {
    _ = try ProxyChainConfig.setDialerProxy(target: "A", front: "B", in: yaml)
    // yaml already has B -> A, so A -> B is a cycle.
    expect(false, "A→B 与已有 B→A 应形成循环并拒绝")
} catch let error as ProxyChainError {
    if case .cycle = error { expect(true, "检测到代理链循环") }
    else { expect(false, "应抛 cycle，实际 \(error)") }
} catch {
    expect(false, "应抛 ProxyChainError")
}

do {
    _ = try ProxyChainConfig.setDialerProxy(target: "A", front: "A", in: yaml)
    expect(false, "自引用应拒绝")
} catch let error as ProxyChainError {
    if case .cycle = error { expect(true, "自引用被识别为循环") }
    else { expect(false, "自引用应抛 cycle") }
} catch { expect(false, "自引用应抛 ProxyChainError") }

do {
    _ = try ProxyChainConfig.setDialerProxy(target: "A", front: "missing", in: yaml)
    expect(false, "未知前置代理应拒绝")
} catch let error as ProxyChainError {
    if case .unknownProxy = error { expect(true, "未知前置代理被拒绝") }
    else { expect(false, "应抛 unknownProxy") }
} catch { expect(false, "应抛 ProxyChainError") }

let flow = "proxies:\n  - {name: F, type: ss, server: 192.0.2.4, port: 443}\n"
do {
    _ = try ProxyChainConfig.parse(flow)
    expect(false, "flow proxies 应提示不支持")
} catch let error as ProxyChainError {
    expect(error == .flowStyleUnsupported, "flow proxies 被明确拒绝")
} catch { expect(false, "flow proxies 应抛 ProxyChainError") }

print(failures == 0 ? "PASS \(assertions) 断言" : "FAIL \(failures)/\(assertions)")
fflush(stdout)
exit(failures == 0 ? 0 : 1)
