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

print("── 读取当前代理端口 ──")
expect(O.loopbackPorts(in: proxies(7897)) == [7897, 7897, 7897], "三种协议都能读到端口")
expect(O.loopbackPorts(in: proxies(7897, on: 0)).isEmpty, "已关闭的代理不算")
expect(O.loopbackPorts(in: proxies(8080, host: "proxy.example.com")).isEmpty, "远程代理不算本机")
expect(O.loopbackPorts(in: ["SOCKSEnable": 1, "SOCKSProxy": "localhost", "SOCKSPort": 1080]) == [1080], "只开 SOCKS 也能识别")
expect(O.loopbackPorts(in: [:]).isEmpty, "空设置")

print("── 关闭时清理哪些服务 ──")
let configs: [(service: String, proxies: [String: Any])] = [
    ("Wi-Fi", proxies(7890)), ("Ethernet（已拔线）", proxies(7890)), ("别家代理", proxies(7897)),
    ("旧端口残留", proxies(7001)), ("公司代理", proxies(8080, host: "proxy.example.com")), ("未设置", [:])
]
let picked = O.clearableServices(configs, ourPort: 7890) { $0 == 7890 || $0 == 7897 }
expect(picked.contains("Wi-Fi") && picked.contains("Ethernet（已拔线）"), "本实例端口：在线与离线网卡都清")
expect(!picked.contains("别家代理"), "别家正在监听的代理不碰")
expect(picked.contains("旧端口残留"), "无人监听的回环端口按残留清掉")
expect(!picked.contains("公司代理") && !picked.contains("未设置"), "远程代理与未设置的服务不碰")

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
