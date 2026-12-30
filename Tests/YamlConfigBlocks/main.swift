import Foundation

// 配置块读写回归：2 / 4 空格、`{…}` 单行与多行、同缩进列表、`---` 开头。
// 每种形态改写后都交给仓库内置内核 `-t` 校验，保证「改写前合法 → 改写后仍合法」。

var failures = 0
func expect(_ cond: Bool, _ what: String) {
    if !cond { failures += 1; print("  ✗ FAIL: \(what)") } else { print("  ✓ \(what)") }
}
typealias B = YamlConfigBlocks

let kernel = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
    .deletingLastPathComponent().appendingPathComponent("Resources/Kernel/mihomo").path
let work = NSTemporaryDirectory() + "chblocks-\(getpid())"
try FileManager.default.createDirectory(atPath: work, withIntermediateDirectories: true)
defer { try? FileManager.default.removeItem(atPath: work) }

func kernelAccepts(_ yaml: String) -> Bool {
    let f = work + "/c.yaml"
    try! yaml.write(toFile: f, atomically: true, encoding: .utf8)
    let p = Process()
    p.executableURL = URL(fileURLWithPath: kernel)
    p.arguments = ["-d", work, "-f", f, "-t"]
    p.standardOutput = FileHandle.nullDevice; p.standardError = FileHandle.nullDevice
    try! p.run(); p.waitUntilExit()
    return p.terminationStatus == 0
}

let head = "mode: direct\nlog-level: silent\nrules:\n  - MATCH,DIRECT\n"
let shapes: [(String, String)] = [
    ("2 空格", head + "dns:\n  enable: true\n  listen: 0.0.0.0:53\n  nameserver:\n    - 223.5.5.5\ntun:\n  enable: true\n  stack: system\n"),
    ("4 空格", head + "dns:\n    enable: true\n    listen: 0.0.0.0:53\n    nameserver:\n        - 223.5.5.5\ntun:\n    enable: true\n    stack: system\n"),
    ("同缩进列表", head + "dns:\n  enable: true\n  listen: 0.0.0.0:53\n  nameserver:\n  - 223.5.5.5\n  - https://1.1.1.1/dns-query\ntun:\n  enable: true\n  dns-hijack:\n  - any:53\n"),
    ("单行 {…}", head + "dns: {enable: true, listen: '0.0.0.0:53', nameserver: [223.5.5.5, 'https://1.1.1.1/dns-query#a,b']} # 备注\ntun: {enable: true, stack: system}\n"),
    ("多行 {…}", head + "dns: {\n  enable: true, # 开\n  listen: 0.0.0.0:53,\n  nameserver: [\n    223.5.5.5 ]\n}\ntun: { enable: true }\n"),
    ("JSON 风格", head + "dns: {\"enable\":true, \"listen\":\"0.0.0.0:53\", \"nameserver\":[\"223.5.5.5\"]}\ntun: {\"enable\":true}\n"),
    ("带引号的键", head + "\"dns\":\n  \"enable\": true\n  listen: 0.0.0.0:53\n  nameserver: [223.5.5.5]\n'tun':\n  enable: true\n"),
    ("--- 开头", "# 订阅\n---\n" + head + "dns:\n  enable: true\n  listen: 0.0.0.0:53\n  nameserver: [223.5.5.5]\ntun:\n  enable: true\n"),
]

print("── 改写后仍是合法配置 ──")
for (name, yaml) in shapes {
    expect(kernelAccepts(yaml), "\(name)：原始配置合法（样本自检）")
    let d = B.parse(yaml)["dns"] as? [String: Any]
    expect(d?["enable"] as? Bool == true && d?["listen"] as? String == "0.0.0.0:53", "\(name)：能读出 dns.enable / dns.listen")
    expect((d?["nameserver"] as? [String])?.first == "223.5.5.5", "\(name)：能读出 nameserver 列表")

    let mem = B.memoryOptimized(yaml)
    expect(kernelAccepts(mem), "\(name)：内存优化注入后内核接受")
    let after = B.parse(mem)
    expect(after["mode"] as? String == "direct" && after["geodata-mode"] as? Bool == true, "\(name)：注入后原有顶层键仍在同一文档")
    let md = after["dns"] as? [String: Any]
    expect(md?["cache-max-size"] as? Int == 1500 && md?["cache-algorithm"] as? String == "lru"
           && md?["listen"] as? String == "0.0.0.0:53", "\(name)：新键写入且旧键保留")
    expect(B.memoryOptimized(mem) == mem, "\(name)：重复执行不再改动")

    let off = B.settingTunEnabled(false, in: yaml)
    expect((B.parse(off)["tun"] as? [String: Any])?["enable"] as? Bool == false && kernelAccepts(off), "\(name)：关闭 tun")
    let dev = B.settingTunDevice("utun100", in: off)
    expect(YamlScalar.nestedScalar(in: dev, block: "tun", key: "device") == "utun100" && kernelAccepts(dev), "\(name)：写入 tun.device")
    let cleared = B.settingTunDevice(nil, in: dev)
    expect((B.parse(cleared)["tun"] as? [String: Any])?["device"] == nil && kernelAccepts(cleared), "\(name)：移除 tun.device")

    let gw = YamlScalar.applyingScalars(["allow-lan": true, "dns": ["listen": "127.0.0.1:1053", "nameserver": ["8.8.8.8"]]], to: yaml)
    let gd = B.parse(gw)["dns"] as? [String: Any]
    expect(kernelAccepts(gw) && gd?["listen"] as? String == "127.0.0.1:1053" && gd?["nameserver"] as? [String] == ["8.8.8.8"],
           "\(name)：设置页写入标量与列表")
}

print("── 边界 ──")
let alias = "x: &d {enable: true}\ndns: *d\n"
expect(B.settingTunEnabled(true, in: alias) == alias, "没有 tun 块时不新建")
expect(YamlScalar.applyingScalars(["dns": ["listen": "a"]], to: alias) == alias, "别名写法保持原文，不写出坏 YAML")
expect(B.settingTunEnabled(false, in: "tun:\n  stack: system\n") == "tun:\n  stack: system\n", "未写 enable 时关闭不改动")
expect(B.memoryOptimized("geodata-mode: false\ngeodata-loader: standard\ndns:\n  cache-max-size: 9\n  cache-algorithm: arc\n")
       == "geodata-mode: false\ngeodata-loader: standard\ndns:\n  cache-max-size: 9\n  cache-algorithm: arc\n", "不覆盖用户设置")
let legacy = B.memoryOptimized("dns:\n  enable: true\n  size: 1500\n")
expect(!B.hasChild("size", of: "dns", in: legacy) && B.hasChild("cache-max-size", of: "dns", in: legacy), "旧版无效键 dns.size 换成 cache-max-size")
let block = YamlScalar.applyingScalars(["authentication": ["u:p"]], to: "authentication:\n  - \"a:b\"\n  - \"c:d\"\nmode: rule\n")
expect(block == "authentication: [\"u:p\"]\nmode: rule\n" || block == "authentication: [u:p]\nmode: rule\n", "顶层列表整体替换，不留孤儿行")
let commented = YamlScalar.applyingScalars(["dns": ["enable": false]], to: "dns:\n  enable: true\n  # 说明\n  ipv6: false\n")
expect(commented == "dns:\n  enable: false\n  # 说明\n  ipv6: false\n", "替换键值时保留后面的注释")
expect(B.removingTopLevel("bind-address", from: "a: 1\nbind-address: \"*\"\nb: 2\n") == "a: 1\nb: 2\n", "移除顶层键")
expect((B.parse("dns:\n  nameserver-policy:\n    '+.cn': 1.1.1.1\n  enable: true\n")["dns"] as? [String: Any])?["enable"] as? Bool == true, "更深一层的映射不影响同级键")
expect(B.parse("secret: \"a#b\" # x\nport: 1 # y\n")["secret"] as? String == "a#b", "注释与引号口径与 YamlScalar 一致")

print(failures == 0 ? "全部通过" : "\(failures) 项失败")
if failures > 0 { exit(1) }
