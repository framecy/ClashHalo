import Foundation

/// 内核（mihomo）在配置里没写这个键时实际采用的值。
///
/// 内核缺省来自 `DefaultRawConfig()` 预置结构体 + YAML 逐键覆盖，「没写」不等于 `false`，
/// 也不等于选择器的第一个选项。`GET /configs` 不返回 `sniffer` 与 `dns`，这两块原样读自 config.yaml。
/// 界面上凡是有内核缺省的开关与选择器都必须在这里登记，由 `Scripts/run-tests.sh` 的
/// `kernel-defaults` 预检检查；登记前先查上游源码，不许猜。
/// `AppModel.applyTUNState` 的 `tunPatchBody()` 对 `tun` 两个布尔键也按 `?? true` 回落，两处必须一致。
enum KernelDefaults {
    /// `parent` 为空串表示顶层键。
    static func bool(parent: String, key: String) -> Bool {
        bools[path(parent, key)] ?? false
    }

    /// 没登记时返回 nil，调用方必须显式决定「不认识这个键」怎么显示。
    static func string(parent: String, key: String) -> String? {
        strings[path(parent, key)]
    }

    static func isKnownBool(parent: String, key: String) -> Bool {
        bools[path(parent, key)] != nil
    }

    static func isKnownString(parent: String, key: String) -> Bool {
        strings[path(parent, key)] != nil
    }

    static func path(_ parent: String, _ key: String) -> String {
        parent.isEmpty ? key : "\(parent).\(key)"
    }

    /// 只有「缺省为 true」与「已核实为 false」的键都显式登记，预检才能挡住漏登记。
    static let bools: [String: Bool] = [
        "ipv6": true,
        "allow-lan": false,
        "geodata-mode": false,
        "geo-auto-update": false,
        "tcp-concurrent": false,
        "unified-delay": false,
        "disable-keep-alive": false,
        "inbound-mptcp": false,
        "tun.auto-route": true,
        "tun.auto-detect-interface": true,
        "dns.enable": false,
        "dns.ipv6": false,
        "sniffer.enable": false,
        "sniffer.override-destination": true,
        "sniffer.force-dns-mapping": true,
        "sniffer.parse-pure-ip": true
    ]

    /// 写成内核 `String()` 的形态（`GET /configs` 也是这个形态），调用方比较时统一
    /// `lowercased()`；写盘用的键名见 `NPicker` 的 options。
    static let strings: [String: String] = [
        // C.TunMips
        "tun.stack": "Mips",
        // C.DNSMapping。界面第一个选项是 fake-ip，不能拿它当缺省：fake-ip 会分配
        // 198.18.x 假地址，两者对「哪些应用能上网」的影响完全不同。
        "dns.enhanced-mode": "redir-host",
        // 缺省值与界面第一个选项一致的键也要登记，预检才能覆盖。
        "geodata-loader": "memconservative",
        "log-level": "info",
        // process.FindProcessStrict；界面第一个选项 always 不是缺省值。
        "find-process-mode": "strict"
    ]
}

/// 布尔型配置项的取值判定：显式写了就用写的，没写用内核缺省。
///
/// 缺省值必须来自 `KernelDefaults`，这里刻意不提供「一律 false」的默认参数。
enum NestedBoolSetting {
    static func effectiveValue(in block: [String: Any]?, key: String, defaultValue: Bool) -> Bool {
        if let explicit = block?[key] as? Bool { return explicit }
        return defaultValue
    }
}
