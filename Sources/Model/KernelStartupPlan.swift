import Foundation

/// 内核启动与热重载时的端口 / 控制面规划（纯逻辑）。
///
/// - mihomo 的 `PUT /configs?force=true` 不会重绑 REST 监听器，也不会更换运行中的 `secret`。
///   热重载前必须用 `pinningLiveController` 把运行中的地址与密钥写回文件，否则 App 会连不上内核。
/// - 端口被占用时 mihomo 不退出，只打一行日志。所以启动前要用 `chooseAvailablePort` 避让，
///   否则系统代理可能指向其他客户端的端口。
public enum KernelStartupPlan {

    /// - `liveExternalController` 为 nil 表示当前没有可确认的活内核。
    /// - `liveSecret` 为空字符串表示内核当前无鉴权，此时必须写 `""`，不能沿用文件里的值。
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

    /// 没有端口时返回 defaultPort。
    public static func controllerPort(inExternalController value: String?, defaultPort: Int = 9092) -> Int {
        guard let value else { return defaultPort }
        let stripped = YamlScalar.stripInlineComment(value)
            .trimmingCharacters(in: CharacterSet(charactersIn: "\"' \t"))
        guard let colon = stripped.lastIndex(of: ":") else { return defaultPort }
        let portText = stripped[stripped.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        guard let p = Int(portText), p > 0, p < 65536 else { return defaultPort }
        return p
    }

    public static func mixedPort(inValue value: String?, defaultPort: Int = 7890) -> Int {
        guard let raw = value else { return defaultPort }
        let stripped = YamlScalar.stripInlineComment(raw).trimmingCharacters(in: .whitespaces)
        guard let p = Int(stripped), p > 0, p < 65536 else { return defaultPort }
        return p
    }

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

    /// 剥掉行尾注释与外层引号，值里的 # 保留。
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

    public static func loopbackController(port: Int) -> String {
        "127.0.0.1:\(port)"
    }

    /// 判定控制器端口是否属于本 App 的内核。
    ///
    /// 1. 正确的 secret 可用且错误的 secret 被拒绝：其他客户端不知道我们的随机密钥，证明属于我们。
    /// 2. 否则看 `lsof`：列出的监听 PID 必须全部是本 App 管理的内核。
    /// 3. 非 root 的 `lsof` 看不到 root 进程的 socket，会返回空，不能据此判为外来占用；
    ///    此时只要本 App 有内核进程在运行就信任，宁可漏判冲突，也不误拒自家内核。
    public static func isOwnedController(
        correctSecretWorks: Bool,
        wrongSecretRejected: Bool,
        lsofListedPIDs: [Int32],
        lsofHadEntries: Bool,
        managedKernelPIDs: [Int32],
        hasManagedKernelProcess: Bool
    ) -> Bool {
        if correctSecretWorks && wrongSecretRejected { return true }

        if lsofHadEntries, !lsofListedPIDs.isEmpty {
            return lsofListedPIDs.allSatisfy { managedKernelPIDs.contains($0) }
        }

        // Non-root lsof returns nothing for root sockets, so trust our own running kernel process.
        if !lsofHadEntries || lsofListedPIDs.isEmpty {
            return hasManagedKernelProcess
        }
        return false
    }
}
