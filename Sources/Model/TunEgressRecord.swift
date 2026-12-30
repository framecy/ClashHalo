import Foundation

/// TUN 期间 `interface-name` 会被临时改成实际出网口；这里记住用户自己的「绑定网卡」设置。
/// 落盘保存，App 异常退出后下次启动仍能还原。
enum TunEgressRecord {
    private static let key = "tun.egress.userInterface"

    /// 只在首次开启时记录；隧道重建时磁盘上已是临时值，不得覆盖。
    static func begin(current: String, store: UserDefaults = .standard) {
        if store.string(forKey: key) == nil { store.set(current, forKey: key) }
    }

    /// nil 表示当前没有临时改写。
    static func userValue(store: UserDefaults = .standard) -> String? { store.string(forKey: key) }

    /// TUN 开启期间用户改了设置或切换了配置。
    static func update(_ value: String, store: UserDefaults = .standard) {
        if store.string(forKey: key) != nil { store.set(value, forKey: key) }
    }

    /// 需要写回配置的用户设置；nil 表示不用写。磁盘上本来就是用户的值（例如临时改写
    /// 没有成功）时直接作废记录，否则之后用户改成「自动」会被残留记录拦下。
    static func valueToRestore(onDisk current: String, store: UserDefaults = .standard) -> String? {
        guard let value = userValue(store: store) else { return nil }
        guard value != current else { end(store: store); return nil }
        return value
    }

    static func end(store: UserDefaults = .standard) { store.removeObject(forKey: key) }
}
