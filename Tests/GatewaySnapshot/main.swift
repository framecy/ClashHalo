import Foundation

var failures = 0
func expect(_ cond: Bool, _ what: String) {
    if !cond { failures += 1; print("  ✗ FAIL: \(what)") } else { print("  ✓ \(what)") }
}

// 与 AppModel.gatewayOverrides 同形；末项对应开启时补充的免认证网段。
let overrides: [String: Any] = [
    "allow-lan": true, "bind-address": "*",
    "dns": ["enable": true, "listen": GatewaySnapshot.dnsListen, "enhanced-mode": "fake-ip"],
    "skip-auth-prefixes": ["127.0.0.1/8", "192.168.0.0/16"]
]
func open(_ yaml: String) -> (applied: String, snapshot: GatewaySnapshot) {
    let applied = YamlScalar.applyingScalars(overrides, to: yaml)
    return (applied, GatewaySnapshot(original: yaml, applied: applied))
}

let shapes: [(String, String)] = [
    ("redir-host + 自定义监听", "allow-lan: false # 不开放\nmode: rule\ndns:\n  enable: true\n  listen: 127.0.0.1:1053 # 本机\n  enhanced-mode: redir-host\n  nameserver:\n    - 223.5.5.5\nproxies: []\n"),
    ("4 空格", "allow-lan: false\nbind-address: 127.0.0.1\ndns:\n    enable: false\n    listen: 127.0.0.1:5353\n    enhanced-mode: redir-host\nrules:\n    - MATCH,DIRECT\n"),
    ("什么都没写", "mode: rule\ndns:\n  nameserver: [223.5.5.5]\nrules:\n  - MATCH,DIRECT\n"),
    ("列表形式的免认证网段", "allow-lan: false\nskip-auth-prefixes:\n  - 127.0.0.1/8\n  - 10.9.0.0/16\ndns:\n  enable: true\n"),
]
print("── 开启再关闭 ──")
for (name, yaml) in shapes {
    let (applied, snapshot) = open(yaml)
    expect(GatewaySnapshot.declaresGateway(applied), "\(name)：开启后确实对局域网开放")
    let closed = snapshot.restoring(applied)
    expect(closed == yaml, "\(name)：关闭后与原文逐字一致")
    let roundTrip = try! JSONDecoder().decode(GatewaySnapshot.self, from: JSONEncoder().encode(snapshot))
    expect(roundTrip.restoring(applied) == yaml, "\(name)：重启 App（快照落盘再读）后仍能还原")
}

print("── 开启期间配置有改动 ──")
do {
    let (applied, snapshot) = open(shapes[0].1)
    let edited = YamlScalar.applyingScalars(["mode": "global", "skip-auth-prefixes": ["172.16.0.0/12"],
                                             "dns": ["enhanced-mode": "normal"]], to: applied)
    let closed = YamlConfigBlocks.parse(snapshot.restoring(edited))
    let dns = closed["dns"] as? [String: Any]
    expect(closed["mode"] as? String == "global" && closed["skip-auth-prefixes"] as? [String] == ["172.16.0.0/12"]
           && dns?["enhanced-mode"] as? String == "normal", "用户在此期间改过的键保留用户的值")
    expect(closed["allow-lan"] as? Bool == false && dns?["listen"] as? String == "127.0.0.1:1053", "局域网访问与监听仍然收回")
}

print("── 没有快照（旧版本开启） ──")
do {
    let closed = GatewaySnapshot.closingWithoutSnapshot(open(shapes[0].1).applied, defaultListen: "127.0.0.1:1053")
    let p = YamlConfigBlocks.parse(closed)
    expect(p["allow-lan"] as? Bool == false && !GatewaySnapshot.declaresLANDNS(closed), "关闭局域网访问与 LAN DNS")
    let other = GatewaySnapshot.closingWithoutSnapshot("dns:\n  listen: 127.0.0.1:5353\n", defaultListen: "x")
    expect(YamlScalar.nestedScalar(in: other, block: "dns", key: "listen") == "127.0.0.1:5353", "非网关监听地址不动")
}

print("── 收回是否得到确认 ──")
do {
    let closedYAML = "allow-lan: false\ndns:\n  listen: 127.0.0.1:1053\n"
    let lanYAML = "allow-lan: true\nbind-address: 192.0.2.10\ndns:\n  listen: 127.0.0.1:1053\n"
    func ok(_ yaml: String, _ reloaded: Bool, _ live: [String: Any]?) -> Bool {
        GatewaySnapshot.closeConfirmed(restored: yaml, reloaded: reloaded, live: live)
    }
    expect(ok(closedYAML, true, ["allow-lan": false, "bind-address": "*"]), "重载成功且已关闭局域网：确认")
    expect(!ok(closedYAML, true, ["allow-lan": true]), "内核仍允许局域网：未确认")
    expect(!ok(closedYAML, true, nil) && !ok(closedYAML, true, [:]), "读不到运行状态：未确认")
    expect(!ok(closedYAML, false, ["allow-lan": false]), "重载失败：DNS 监听可能还在，未确认")
    expect(!ok(lanYAML, false, ["allow-lan": true, "bind-address": "192.0.2.10"]), "原本就允许局域网时，重载失败也不能报成功")
    expect(!ok(lanYAML, true, ["allow-lan": true, "bind-address": "*"]), "绑定地址没有还原：未确认")
    expect(ok(lanYAML, true, ["allow-lan": true, "bind-address": "192.0.2.10"]), "原本就允许局域网且已完整还原：确认")
    expect(ok("allow-lan: true\n", true, ["allow-lan": true, "bind-address": "*"]), "没写绑定地址等同于 *")
}

print("── 持久化 ──")
let suite = "gateway-snapshot-tests-\(getpid())"
let store = UserDefaults(suiteName: suite)!
defer { store.removePersistentDomain(forName: suite) }
expect(GatewaySnapshot.load(from: store) == nil, "初始为空")
let snap = open(shapes[1].1).snapshot
snap.save(to: store)
expect(GatewaySnapshot.load(from: store) == snap, "写入后可读回")
GatewaySnapshot.clear(in: store)
expect(GatewaySnapshot.load(from: store) == nil, "清除后为空")
expect(!GatewaySnapshot.isClosePending(in: store), "默认没有待确认的收回")
GatewaySnapshot.setClosePending(true, in: store)
expect(GatewaySnapshot.isClosePending(in: store), "未确认的收回会保留到下次重试")
GatewaySnapshot.setClosePending(false, in: store)
expect(!GatewaySnapshot.isClosePending(in: store), "确认后清除")

print(failures == 0 ? "全部通过" : "\(failures) 项失败")
if failures > 0 { store.removePersistentDomain(forName: suite); exit(1) }
