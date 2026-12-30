import Foundation

var failures = 0
func expect(_ cond: Bool, _ what: String) {
    if !cond { failures += 1; print("  ✗ FAIL: \(what)") } else { print("  ✓ \(what)") }
}
typealias O = SystemProxyOwnership

func proxies(_ port: Int, host: String = "127.0.0.1", on: Int = 1) -> [String: Any] {
    ["HTTPEnable": on, "HTTPProxy": host, "HTTPPort": port,
     "HTTPSEnable": on, "HTTPSProxy": host, "HTTPSPort": port,
     "SOCKSEnable": on, "SOCKSProxy": host, "SOCKSPort": port]
}

func names(_ targets: [O.Target]) -> [String] { targets.map { "\($0.service)/\($0.kind.rawValue)" } }
let live: Set<Int> = [7890, 7897, 6153]
func dead(_ port: Int) -> Bool { !live.contains(port) }

print("── 读取代理设置 ──")
expect(names(O.clearableTargets([("Wi-Fi", proxies(7890))], ourPort: 7890, isDead: dead)).count == 3, "三种协议都能识别")
expect(O.clearableTargets([("Wi-Fi", proxies(7890, on: 0))], ourPort: 7890, isDead: dead).isEmpty, "已关闭的代理不算")
expect(names(O.clearableTargets([("Wi-Fi", ["SOCKSEnable": 1, "SOCKSProxy": "localhost", "SOCKSPort": 7890])],
                                ourPort: 7890, isDead: dead)) == ["Wi-Fi/socksfirewallproxy"], "只开 SOCKS 也能识别")
expect(O.clearableTargets([("Wi-Fi", [:])], ourPort: 7890, isDead: dead).isEmpty, "空设置")

print("── 关闭时清理哪些代理 ──")
let configs: [O.Configuration] = [
    ("Wi-Fi", proxies(7890)), ("Ethernet（已拔线）", proxies(7890)), ("别家代理", proxies(7897)),
    ("旧端口残留", proxies(7001)), ("公司代理", proxies(8080, host: "proxy.example.com")), ("未设置", [:])
]
let picked = Set(O.clearableTargets(configs, ourPort: 7890, isDead: dead).map(\.service))
expect(picked.contains("Wi-Fi") && picked.contains("Ethernet（已拔线）"), "本实例端口：在线与离线网卡都清")
expect(!picked.contains("别家代理"), "别家正在监听的代理不碰")
expect(picked.contains("旧端口残留"), "无人监听的回环端口按残留清掉")
expect(!picked.contains("公司代理") && !picked.contains("未设置"), "远程代理与未设置的服务不碰")
expect(O.clearableTargets([("别家代理", proxies(7897))], ourPort: 7890, isDead: { _ in false }).isEmpty,
       "探测没有结论时不当成残留")
expect(O.clearableTargets([("只监听 IPv6", proxies(9999, host: "::1"))], ourPort: 7890, isDead: dead).isEmpty,
       "IPv4 探测不能证明 ::1 上无人监听")
var shared = proxies(7890); shared["SOCKSPort"] = 6153
expect(names(O.clearableTargets([("Wi-Fi", shared)], ourPort: 7890, isDead: dead))
        == ["Wi-Fi/webproxy", "Wi-Fi/securewebproxy"], "同一网卡上别人的 SOCKS 代理保留")

print("── 能不能交给 Helper 整张网卡关闭 ──")
func foreign(_ c: [O.Configuration], _ services: [String], _ isDead: (Int) -> Bool = dead) -> Bool {
    O.hasForeignProxy(c, services: services, ourPort: 7890, isDead: isDead)
}
expect(!foreign(configs, ["Wi-Fi", "旧端口残留", "未设置"]), "只有自己的代理和残留时可以")
expect(foreign(configs, ["Wi-Fi", "别家代理"]), "其他网卡上有别家代理时不可以")
expect(foreign(configs, ["Wi-Fi", "公司代理"]), "有远程代理时不可以")
expect(foreign([("Wi-Fi", shared)], ["Wi-Fi"]), "同一网卡混有别人的代理时不可以")
expect(foreign([("Wi-Fi", proxies(7001))], ["Wi-Fi"], { _ in false }), "探测没有结论时按别人的处理")
expect(!foreign(configs, ["Wi-Fi"]), "Helper 不会改动的网卡不影响判断")

print("── 自动恢复意图 ──")
var a = ProxyAutoRestore()
func ready(_ r: ProxyAutoRestore, on: Bool = false, reach: Bool = true, busy: Bool = false, online: Bool = true, sleep: Bool = false) -> Bool {
    r.shouldRestore(proxyOn: on, reachable: reach, busy: busy, online: online, sleeping: sleep)
}
expect(!ready(a), "从未自动关闭过则不恢复")
a.autoDisabled()
expect(ready(a), "自动关闭后条件满足即恢复")
expect(!ready(a, busy: true) && !ready(a, online: false) && !ready(a, reach: false) && !ready(a, sleep: true) && a.pending,
       "条件不满足时不恢复，但保留意图供下次重试")
a.userDecided()
expect(!ready(a), "用户手动操作后不再自动打开")
a.autoDisabled(); a.restored()
expect(!ready(a), "恢复一次后意图即清除")

print("── 退出时的 Helper 应答 ──")
let failed = SyncReply(); failed.finish(false)
expect(!failed.wait(timeout: 0.1), "通信出错不算成功")
let ok = SyncReply(); DispatchQueue.global().async { ok.finish(true); ok.finish(false) }
expect(ok.wait(timeout: 1), "成功应答；之后的失效回调不覆盖")
expect(!SyncReply().wait(timeout: 0.05), "超时算失败")

print(failures == 0 ? "全部通过" : "\(failures) 项失败")
if failures > 0 { exit(1) }
