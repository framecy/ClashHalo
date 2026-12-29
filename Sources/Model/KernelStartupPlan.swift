import Foundation

/// 内核启动与热重载时的端口 / 控制面规划（纯逻辑，无进程、无 MainActor、无网络 I/O）。
///
/// 解决三个真实事故根因：
/// 1. mihomo 的 `PUT /configs?force=true` **不会重绑** REST 监听器，也**不会更换**运行中的
///    `secret`（v1.19.34 隔离实测：改文件后 reload 返回 204，旧端口/旧 secret 照常服务，
///    新端口连接被拒 -1004 / 新 secret 返回 401）。而 `reconnect()` 每次从磁盘读端口与
///    secret，一旦热重载把 profile 的端口/新随机 secret 写进 `config.yaml`，App 就永久
///    对着一个没人监听或密钥不符的地址探测，进程却还活着。
///    → `pinningLiveController` 在热重载落盘前把运行中的 endpoint/secret 钉回文件。
/// 2. 与 Clash Verge Rev 等客户端共存时，mihomo 遇到 `mixed-port` 或 `external-controller`
///    被占用**不退出进程**，只打一行 `bind: address already in use`。若端口落到别的客户端
///    手里，ClashHalo 会把系统代理指到对方端口、或把别人的内核当成自己的。
///    → `chooseAvailablePort` 在外部进程占用首选端口时挑出确定性的备用端口。
public enum KernelStartupPlan {

    /// 热重载前把「当前内核真正在监听的」控制地址与密钥写进 YAML 文本。
    /// - `liveExternalController` 形如 `127.0.0.1:9092`；nil 表示当前无可确认的活内核。
    /// - `liveSecret` 为空字符串表示内核当前无鉴权（必须写 `""` 而不是沿用文件里的随机值）。
    public static func pinningLiveController(
        _ yaml: String,
        liveExternalController: String?,
        liveSecret: String?
    ) -> String {
        guard let ec = liveExternalController, !ec.isEmpty, let liveSecret else { return yaml }
        var next = YamlScalar.applyingScalars(["external-controller": ec], to: yaml)
        next = YamlScalar.applyingScalars(["secret": liveSecret], to: next)
        return next
    }

    /// 从 `external-controller` 标量解析端口（支持引号、注释、无端口形态按 defaultPort 补齐）。
    public static func controllerPort(inExternalController value: String?, defaultPort: Int = 9092) -> Int {
        guard let value else { return defaultPort }
        let stripped = YamlScalar.stripInlineComment(value)
            .trimmingCharacters(in: CharacterSet(charactersIn: "\"' \t"))
        guard let colon = stripped.lastIndex(of: ":") else { return defaultPort }
        let portText = stripped[stripped.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        guard let p = Int(portText), p > 0, p < 65536 else { return defaultPort }
        return p
    }

    /// 从 `mixed-port` 标量解析端口（缺省 7890）。
    public static func mixedPort(inValue value: String?, defaultPort: Int = 7890) -> Int {
        guard let raw = value else { return defaultPort }
        let stripped = YamlScalar.stripInlineComment(raw).trimmingCharacters(in: .whitespaces)
        guard let p = Int(stripped), p > 0, p < 65536 else { return defaultPort }
        return p
    }

    /// 在候选序列中挑出第一个「可绑定且不被外部进程占用」的端口。
    /// `candidates` 由调用方提供（含首选端口，便于调用方决定回退顺序）。
    public static func chooseAvailablePort(
        preferred: Int,
        fallbackRange: ClosedRange<Int>,
        isAvailable: (Int) -> Bool
    ) -> Int? {
        if preferred > 0, preferred < 65536, isAvailable(preferred) { return preferred }
        for p in fallbackRange where p > 0 && p < 65536 {
            if isAvailable(p) { return p }
        }
        return nil
    }

    /// 读顶层标量的原始文本（剥行尾注释与外层引号，保留 # 数据）。
    public static func topLevelScalar(_ key: String, in text: String) -> String? {
        for line in text.components(separatedBy: "\n") {
            guard !line.hasPrefix(" "), !line.hasPrefix("\t"), !line.hasPrefix("#") else { continue }
            let bare = YamlScalar.stripInlineComment(line).trimmingCharacters(in: .whitespaces)
            guard let colon = bare.firstIndex(of: ":") else { continue }
            let k = bare[..<colon].trimmingCharacters(in: CharacterSet(charactersIn: "\"' "))
            guard k == key else { continue }
            let v = bare[bare.index(after: colon)...]
                .trimmingCharacters(in: .whitespaces)
                .trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))
            return v
        }
        return nil
    }

    /// 格式化 `external-controller` 回环地址。
    public static func loopbackController(port: Int) -> String {
        "127.0.0.1:\(port)"
    }

    /// 控制器端口归属判定（纯逻辑，可单测）。
    ///
    /// 2026-12-29 事故（用户 v1.8.1 虚拟机实测）：用 `lsof -iTCP:<port>` 判定端口监听者是不是
    /// 本 App 内核时，忽略了 **macOS 非 root 进程的 `lsof` 看不到 root 进程打开的 socket**
    /// （返回 exit 1、空列表）。结果 Helper 以 root 启动的自家内核被误判为「其他客户端的端口」，
    /// 界面每 3 秒打印「拒绝接入端口 9092 上的控制器」，左下角「内核」永远显示「未连接」。
    ///
    /// 正确的归属证明按优先级：
    ///  1. **密码学鉴权证明**：用配置里的 `secret` 请求 200，再故意用一个**错误的 secret** 请求，
    ///     若返回 401/403，说明该控制器确实开启了密钥认证 —— 外来无鉴权代理（Clash Verge 默认
    ///     空 secret）不可能知道我们的随机密钥，证明 100% 属于我们。
    ///  2. **进程表证据**（仅 secret 为空 / 无法做鉴权证明时使用）：
    ///     - `lsof` 成功列出了监听 PID：看它们是否全部落在本 App 管理的内核 PID 集合内；
    ///     - `lsof` 返回空（典型为 root 监听器被非 root `lsof` 隐藏）：若本 App 在进程表中
    ///       确有正在运行的内核进程，视为自有（保守信任，宁可漏判外来有 root 进程冲突，也不误杀自家内核）；
    ///     - 只有 `lsof` 明确列出了**非本 App** 的 PID 时才判为外来占用（拒绝接入）。
    public static func isOwnedController(
        correctSecretWorks: Bool,
        wrongSecretRejected: Bool,
        lsofListedPIDs: [Int32],
        lsofHadEntries: Bool,
        managedKernelPIDs: [Int32],
        hasManagedKernelProcess: Bool
    ) -> Bool {
        // Cryptographic proof: our secret works AND wrong secret is rejected.
        if correctSecretWorks && wrongSecretRejected { return true }

        // Explicit foreign listener PIDs from lsof -> refuse.
        if lsofHadEntries, !lsofListedPIDs.isEmpty {
            return lsofListedPIDs.allSatisfy { managedKernelPIDs.contains($0) }
        }

        // No lsof listener entries: on macOS non-root lsof returns nothing for root sockets.
        // If our own managed kernel process is alive in the process table, trust it.
        if !lsofHadEntries || lsofListedPIDs.isEmpty {
            return hasManagedKernelProcess
        }
        return false
    }
}
