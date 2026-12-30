import Foundation

/// Tailscale 子网路由的判定逻辑。
///
/// 修复必须让 tailscaled 自己安装路由（`tailscale set --accept-routes`），不能
/// 由本应用 `route add`：这些路由归 tailscaled 所有，代装会与它的路由管理互相
/// 覆盖。
enum TailscaleSubnetRouting {
    enum Action: Equatable {
        case acceptRoutes
        /// 已接受但路由仍未下发 → 改设置修不了，只能等重连/重启隧道。
        case waitForRebroadcast
        /// 拿不到 Tailscale 状态（CLI 缺失 / 未运行 / 输出不可解析）→ 不提供修复。
        case unavailable
    }

    /// 从 `tailscale debug prefs` 的 JSON 读 `RouteAll`（即 `--accept-routes`）。
    ///
    /// nil 表示「问不到」，与 false 严格区分：nil 时不得显示修复按钮，否则会引导
    /// 用户去开一个可能已经开着的开关。
    static func acceptsRoutes(inPrefsJSON data: Data) -> Bool? {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return nil }
        return root["RouteAll"] as? Bool
    }

    /// `acceptsRoutes == true` 仍可能有缺口：tailscaled 已接受路由，但还没从协调
    /// 服务器收到更新（离线/重连中）。此时改设置毫无作用，只能重启 Tailscale 或
    /// 等待重连。
    static func action(acceptsRoutes: Bool?, gaps: Int) -> Action {
        guard gaps > 0 else { return .unavailable }
        guard let acceptsRoutes else { return .unavailable }
        return acceptsRoutes ? .waitForRebroadcast : .acceptRoutes
    }
}
