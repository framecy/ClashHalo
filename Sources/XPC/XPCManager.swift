import Foundation
import ServiceManagement
import Security

/// Ensures a CheckedContinuation is resumed exactly once across the
/// reply / error / timeout race.
private final class ResumeBox {
    private let lock = NSLock()
    private var done = false
    private let cont: CheckedContinuation<Bool, Never>
    init(_ c: CheckedContinuation<Bool, Never>) { cont = c }
    func finish(_ v: Bool) {
        lock.lock(); defer { lock.unlock() }
        if !done { done = true; cont.resume(returning: v) }
    }
}

public class XPCManager {
    public static let shared = XPCManager()

    /// `connection` 被多线程读写（helper() 调用方、XPC 回调、安装/卸载流程），
    /// 所有读写统一走 connectionLock。
    private let connectionLock = NSLock()
    private var connection: NSXPCConnection?
    public var onLog: (@Sendable (String) -> Void)?

    /// Timestamp of the last *successful* handshake. A short TTL lets multi-step
    /// privileged flows skip redundant handshakes without ever caching failure.
    private var lastVerifiedAt: Date = .distantPast
    private let verifyCacheTTL: TimeInterval = 2.0

    private init() {}

    public func helper() -> HelperProtocol? {
        connectionLock.lock()
        if connection == nil {
            let conn = NSXPCConnection(machServiceName: "com.clashhalo.helper", options: .privileged)
            conn.remoteObjectInterface = NSXPCInterface(with: HelperProtocol.self)
            conn.interruptionHandler = { [weak self] in
                self?.onLog?("XPC 通讯中断")
                self?.takeConnection()?.invalidate()
            }
            conn.invalidationHandler = { [weak self] in
                self?.onLog?("XPC 通讯失效")
                self?.clearConnection()
            }
            conn.resume()
            connection = conn
        }
        let conn = connection
        connectionLock.unlock()
        return conn?.remoteObjectProxyWithErrorHandler({ [weak self] error in
            self?.onLog?("XPC 错误: \(error.localizedDescription)")
            self?.clearConnection()
        }) as? HelperProtocol
    }

    /// 锁内取出并清空当前连接。invalidate() 必须由调用方在**锁外**执行：它可能
    /// 触发 invalidationHandler，而 NSLock 不可重入，持锁调用会死锁。
    private func takeConnection() -> NSXPCConnection? {
        connectionLock.lock()
        let conn = connection
        connection = nil
        connectionLock.unlock()
        return conn
    }

    /// 只丢弃缓存连接、不 invalidate，供错误/失效回调使用（连接已死或正在死）。
    private func clearConnection() {
        connectionLock.lock()
        connection = nil
        connectionLock.unlock()
    }

    /// Force-invalidate the cached connection. Called around sleep/wake so stale
    /// Mach ports are torn down cleanly.
    public func resetConnection() {
        takeConnection()?.invalidate()
        lastVerifiedAt = .distantPast
    }
    
    /// Whether the helper plist **and binary** are on disk. Checking both catches a
    /// leftover plist that points at a missing binary. This is NOT proof the helper
    /// is running; use `verifyConnectivity()` for that.
    public func checkStatus() -> SMAppService.Status {
        let fm = FileManager.default
        let plistOK = fm.fileExists(atPath: "/Library/LaunchDaemons/com.clashhalo.helper.plist")
        let binaryOK = fm.fileExists(atPath: "/Library/PrivilegedHelperTools/com.clashhalo.helper")
        if plistOK && binaryOK {
            return .enabled
        }
        return .notFound
    }

    /// Whether launchd currently has the helper service loaded. Lets the caller
    /// tell "not installed" apart from "installed but broken".
    ///
    /// `launchctl print system/<label>` is readable as a normal user; the 2 s
    /// timeout keeps a wedged launchd from stalling startup.
    public func isServiceLoaded() async -> Bool {
        await withCheckedContinuation { cont in
            DispatchQueue.global().async {
                let p = Process()
                p.executableURL = URL(fileURLWithPath: "/bin/launchctl")
                p.arguments = ["print", "system/com.clashhalo.helper"]
                p.standardOutput = Pipe()
                p.standardError = Pipe()
                let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.global())
                timer.schedule(deadline: .now() + 2.0)
                timer.setEventHandler { if p.isRunning { p.terminate() } }
                timer.resume()
                do {
                    try p.run()
                    p.waitUntilExit()
                } catch {
                    timer.cancel()
                    cont.resume(returning: false)
                    return
                }
                timer.cancel()
                cont.resume(returning: p.terminationStatus == 0)
            }
        }
    }

    /// Is the installed helper byte-for-byte the one bundled in this app?
    /// The version string needs a successful XPC handshake, so byte equality is the
    /// signal that still works when the helper is unreachable.
    public func installedHelperMatchesBundle() -> Bool {
        let src = Bundle.main.bundlePath + "/Contents/MacOS/com.clashhalo.helper"
        let dst = "/Library/PrivilegedHelperTools/com.clashhalo.helper"
        let fm = FileManager.default
        guard let bundled = fm.contents(atPath: src), let installed = fm.contents(atPath: dst) else {
            return false
        }
        return bundled == installed
    }

    /// Actively verify the helper is reachable, not merely installed, with a
    /// `getVersion` handshake over a throwaway connection.
    ///
    /// A success within the last `verifyCacheTTL` seconds short-circuits. Failures
    /// are never cached, and install / upgrade / uninstall / resetConnection all
    /// invalidate the cache.
    public func verifyConnectivity(timeout: TimeInterval = 1.5) async -> Bool {
        guard checkStatus() == .enabled else {
            lastVerifiedAt = .distantPast
            return false
        }
        if Date().timeIntervalSince(lastVerifiedAt) < verifyCacheTTL { return true }
        let conn = NSXPCConnection(machServiceName: "com.clashhalo.helper", options: .privileged)
        conn.remoteObjectInterface = NSXPCInterface(with: HelperProtocol.self)
        conn.resume()
        let ok = await withCheckedContinuation { (cont: CheckedContinuation<Bool, Never>) in
            let box = ResumeBox(cont)
            let finish: (Bool) -> Void = { ok in box.finish(ok); conn.invalidate() }
            guard let proxy = conn.remoteObjectProxyWithErrorHandler({ _ in finish(false) }) as? HelperProtocol else {
                finish(false); return
            }
            proxy.getVersion { v in finish(!v.isEmpty) }
            DispatchQueue.global().asyncAfter(deadline: .now() + timeout) { finish(false) }
        }
        lastVerifiedAt = ok ? Date() : .distantPast
        return ok
    }
    
    /// Set the macOS system proxy via the helper. Returns nil if the helper is
    /// unreachable / errored / timed out, so the caller can fall back.
    ///
    /// Uses a *fresh* connection: the cached `helper()` one silently drops calls.
    /// 超时 60s：Helper 要写 N 个服务 × 7 条命令，单条最长 5s 且会重试。15s 会误判
    /// 超时，随后本地回退与 Helper **并发写同一 SC 存储**，留下半提交状态。
    public func callSystemProxy(enabled: Bool, port: Int, timeout: TimeInterval = 60.0) async -> Bool? {
        guard checkStatus() == .enabled else { return nil }
        let conn = NSXPCConnection(machServiceName: "com.clashhalo.helper", options: .privileged)
        conn.remoteObjectInterface = NSXPCInterface(with: HelperProtocol.self)
        conn.resume()
        return await withCheckedContinuation { (cont: CheckedContinuation<Bool?, Never>) in
            let lock = NSLock(); var done = false
            let finish: (Bool?) -> Void = { v in
                lock.lock(); defer { lock.unlock() }
                if !done { done = true; cont.resume(returning: v); conn.invalidate() }
            }
            guard let proxy = conn.remoteObjectProxyWithErrorHandler({ [weak self] error in
                self?.onLog?("setSystemProxy XPC 错误: \(error.localizedDescription)")
                finish(nil)
            }) as? HelperProtocol else { finish(nil); return }
            proxy.setSystemProxy(enabled: enabled, port: port) { ok in finish(ok) }
            DispatchQueue.global().asyncAfter(deadline: .now() + timeout) { [weak self] in
                // The timer fires after *every* call, so without this guard a
                // completed call would still log a misleading "XPC 超时".
                lock.lock()
                let alreadyDone = done
                lock.unlock()
                if alreadyDone { return }
                self?.onLog?("setSystemProxy XPC 超时（\(Int(timeout))s 无响应），回退到本地 networksetup")
                finish(nil)
            }
        }
    }

    public func callGatewayMode(enabled: Bool, timeout: TimeInterval = 5.0) async -> Bool? {
        guard checkStatus() == .enabled else { return nil }
        let conn = NSXPCConnection(machServiceName: "com.clashhalo.helper", options: .privileged)
        conn.remoteObjectInterface = NSXPCInterface(with: HelperProtocol.self)
        conn.resume()
        return await withCheckedContinuation { (cont: CheckedContinuation<Bool?, Never>) in
            let lock = NSLock(); var done = false
            let finish: (Bool?) -> Void = { v in
                lock.lock(); defer { lock.unlock() }
                if !done { done = true; cont.resume(returning: v); conn.invalidate() }
            }
            guard let proxy = conn.remoteObjectProxyWithErrorHandler({ [weak self] error in
                self?.onLog?("setGatewayMode XPC 错误: \(error.localizedDescription)")
                finish(nil)
            }) as? HelperProtocol else { finish(nil); return }
            proxy.setGatewayMode(enabled: enabled) { ok in finish(ok) }
            DispatchQueue.global().asyncAfter(deadline: .now() + timeout) { finish(nil) }
        }
    }

    /// Physically neutralize a lingering mihomo utun via the helper. Returns nil if
    /// the helper is unreachable / errored / timed out. Uses a *fresh* connection
    /// because cached ones silently drop calls.
    public func callCleanupTUNResidual(timeout: TimeInterval = 5.0) async -> Bool? {
        guard checkStatus() == .enabled else { return nil }
        let conn = NSXPCConnection(machServiceName: "com.clashhalo.helper", options: .privileged)
        conn.remoteObjectInterface = NSXPCInterface(with: HelperProtocol.self)
        conn.resume()
        return await withCheckedContinuation { (cont: CheckedContinuation<Bool?, Never>) in
            let lock = NSLock(); var done = false
            let finish: (Bool?) -> Void = { v in
                lock.lock(); defer { lock.unlock() }
                if !done { done = true; cont.resume(returning: v); conn.invalidate() }
            }
            guard let proxy = conn.remoteObjectProxyWithErrorHandler({ [weak self] error in
                self?.onLog?("cleanupTUNResidual XPC 错误: \(error.localizedDescription)")
                finish(nil)
            }) as? HelperProtocol else { finish(nil); return }
            proxy.cleanupTUNResidual { ok in finish(ok) }
            DispatchQueue.global().asyncAfter(deadline: .now() + timeout) { finish(nil) }
        }
    }

    /// Start mihomo as root via the helper. Returns nil if unreachable / errored /
    /// timed out. Must not use the cached `helper()` proxy: it silently drops
    /// start/stop calls after long-lived use.
    public func callStartMihomo(binPath: String, homeDir: String, timeout: TimeInterval = 8.0) async -> Bool? {
        guard checkStatus() == .enabled else { return nil }
        let conn = NSXPCConnection(machServiceName: "com.clashhalo.helper", options: .privileged)
        conn.remoteObjectInterface = NSXPCInterface(with: HelperProtocol.self)
        conn.resume()
        return await withCheckedContinuation { (cont: CheckedContinuation<Bool?, Never>) in
            let lock = NSLock(); var done = false
            let finish: (Bool?) -> Void = { v in
                lock.lock(); defer { lock.unlock() }
                if !done { done = true; cont.resume(returning: v); conn.invalidate() }
            }
            guard let proxy = conn.remoteObjectProxyWithErrorHandler({ [weak self] error in
                self?.onLog?("startMihomo XPC 错误: \(error.localizedDescription)")
                finish(nil)
            }) as? HelperProtocol else { finish(nil); return }
            proxy.startMihomo(binPath: binPath, homeDir: homeDir) { ok in finish(ok) }
            DispatchQueue.global().asyncAfter(deadline: .now() + timeout) { finish(nil) }
        }
    }

    /// Register a verified kernel hash with the Helper's root-owned trust
    /// store. Returns nil when the Helper is unreachable or too old to support
    /// the call; callers must treat nil as "not registered" before root start.
    public func callRegisterKernelHash(sha256: String, version: String, source: String,
                                       custom: Bool, timeout: TimeInterval = 6.0) async -> Bool? {
        guard checkStatus() == .enabled else { return nil }
        let conn = NSXPCConnection(machServiceName: "com.clashhalo.helper", options: .privileged)
        conn.remoteObjectInterface = NSXPCInterface(with: HelperProtocol.self)
        conn.resume()
        return await withCheckedContinuation { (cont: CheckedContinuation<Bool?, Never>) in
            let lock = NSLock(); var done = false
            let finish: (Bool?) -> Void = { v in
                lock.lock(); defer { lock.unlock() }
                if !done { done = true; cont.resume(returning: v); conn.invalidate() }
            }
            guard let proxy = conn.remoteObjectProxyWithErrorHandler({ [weak self] error in
                self?.onLog?("registerKernelHash XPC 错误: \(error.localizedDescription)")
                finish(nil)
            }) as? HelperProtocol else { finish(nil); return }
            proxy.registerKernelHash(sha256, version: version, source: source, custom: custom) { ok in
                finish(ok)
            }
            DispatchQueue.global().asyncAfter(deadline: .now() + timeout) { finish(nil) }
        }
    }

    /// Stop root-owned mihomo via a *fresh* helper connection. The hard timeout
    /// matters: the helper can block in stopMihomo, and a hung kernel switch would
    /// leave the system proxy pointing at a dead 127.0.0.1.
    /// Returns nil on unreachable / error / timeout.
    public func callStopMihomo(timeout: TimeInterval = 4.0) async -> Bool? {
        guard checkStatus() == .enabled else { return nil }
        let conn = NSXPCConnection(machServiceName: "com.clashhalo.helper", options: .privileged)
        conn.remoteObjectInterface = NSXPCInterface(with: HelperProtocol.self)
        conn.resume()
        return await withCheckedContinuation { (cont: CheckedContinuation<Bool?, Never>) in
            let lock = NSLock(); var done = false
            let finish: (Bool?) -> Void = { v in
                lock.lock(); defer { lock.unlock() }
                if !done { done = true; cont.resume(returning: v); conn.invalidate() }
            }
            guard let proxy = conn.remoteObjectProxyWithErrorHandler({ [weak self] error in
                self?.onLog?("stopMihomo XPC 错误: \(error.localizedDescription)")
                finish(nil)
            }) as? HelperProtocol else { finish(nil); return }
            proxy.stopMihomo { ok in finish(ok) }
            DispatchQueue.global().asyncAfter(deadline: .now() + timeout) { finish(nil) }
        }
    }

    public func callSetupExcludeRoutes(_ routes: [String: String], timeout: TimeInterval = 10.0) async -> Bool? {
        guard checkStatus() == .enabled else { return nil }
        let conn = NSXPCConnection(machServiceName: "com.clashhalo.helper", options: .privileged)
        conn.remoteObjectInterface = NSXPCInterface(with: HelperProtocol.self)
        conn.resume()
        return await withCheckedContinuation { (cont: CheckedContinuation<Bool?, Never>) in
            let lock = NSLock(); var done = false
            let finish: (Bool?) -> Void = { v in
                lock.lock(); defer { lock.unlock() }
                if !done { done = true; cont.resume(returning: v); conn.invalidate() }
            }
            guard let proxy = conn.remoteObjectProxyWithErrorHandler({ [weak self] error in
                self?.onLog?("setupExcludeRoutes XPC 错误: \(error.localizedDescription)")
                finish(nil)
            }) as? HelperProtocol else { finish(nil); return }
            proxy.setupExcludeRoutes(routes) { ok in finish(ok) }
            DispatchQueue.global().asyncAfter(deadline: .now() + timeout) { finish(nil) }
        }
    }

    public func callCleanupAllExcludeRoutes(timeout: TimeInterval = 5.0) async -> Bool? {
        guard checkStatus() == .enabled else { return nil }
        let conn = NSXPCConnection(machServiceName: "com.clashhalo.helper", options: .privileged)
        conn.remoteObjectInterface = NSXPCInterface(with: HelperProtocol.self)
        conn.resume()
        return await withCheckedContinuation { (cont: CheckedContinuation<Bool?, Never>) in
            let lock = NSLock(); var done = false
            let finish: (Bool?) -> Void = { v in
                lock.lock(); defer { lock.unlock() }
                if !done { done = true; cont.resume(returning: v); conn.invalidate() }
            }
            guard let proxy = conn.remoteObjectProxyWithErrorHandler({ [weak self] error in
                self?.onLog?("cleanupAllExcludeRoutes XPC 错误: \(error.localizedDescription)")
                finish(nil)
            }) as? HelperProtocol else { finish(nil); return }
            proxy.cleanupAllExcludeRoutes { ok in finish(ok) }
            DispatchQueue.global().asyncAfter(deadline: .now() + timeout) { finish(nil) }
        }
    }

    /// POSIX shell 单引号转义。`'…'` 内一切字符都是字面量，唯一要处理的是单引号
    /// 本身，写成 `'\''`。runAdmin 只转义 AppleScript 层（\ 与 "）。
    private static func shellQuote(_ s: String) -> String {
        "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    /// Team ID of the running app's code signature, when it has one. Ad-hoc
    /// local builds return nil and keep the identifier-only dev requirement.
    private static func currentTeamID() -> String? {
        var code: SecCode?
        guard SecCodeCopySelf([], &code) == errSecSuccess, let code else { return nil }
        var staticCode: SecStaticCode?
        guard SecCodeCopyStaticCode(code, [], &staticCode) == errSecSuccess,
              let staticCode else { return nil }
        var info: CFDictionary?
        let flags = SecCSFlags(rawValue: kSecCSSigningInformation)
        guard SecCodeCopySigningInformation(staticCode, flags, &info) == errSecSuccess,
              let dict = info as? [String: Any],
              let team = dict[kSecCodeInfoTeamIdentifier as String] as? String,
              !team.isEmpty else { return nil }
        return team
    }

    /// JSON manifest for the bundled official kernel. When `kernel-manifest.json`
    /// is absent (plain Debug builds), derive the same entry from the bundled
    /// binary so Helper can still verify root starts.
    private static func officialKernelManifestJSON() -> String? {
        var entries: [KernelTrust.Entry] = []
        if let url = Bundle.main.url(forResource: "kernel-manifest", withExtension: "json"),
           let data = try? Data(contentsOf: url),
           let decoded = try? JSONDecoder().decode([KernelTrust.Entry].self, from: data),
           !decoded.isEmpty {
            entries = decoded
        } else {
            let bundled = Bundle.main.bundlePath + "/Contents/MacOS/mihomo"
            if let hash = KernelTrust.sha256(ofFileAt: bundled) {
                var version = ""
                let p = Process()
                p.executableURL = URL(fileURLWithPath: bundled)
                p.arguments = ["-v"]
                let pipe = Pipe()
                p.standardOutput = pipe; p.standardError = pipe
                if (try? p.run()) != nil {
                    p.waitUntilExit()
                    let out = String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
                    if let r = out.range(of: "v?[0-9]+\\.[0-9]+\\.[0-9]+", options: .regularExpression) {
                        version = String(out[r])
                    }
                }
                entries = [KernelTrust.Entry(sha256: hash, version: version, source: "bundled", trustedAt: nil)]
            }
        }
        // Merge with the existing root-owned manifest so re-installing or upgrading
        // the Helper never forgets previously trusted kernels.
        let merged = KernelTrust.mergedEntries(
            existing: KernelTrust.readEntries(at: KernelTrust.officialManifestPath),
            incoming: entries
        )
        guard !merged.isEmpty,
              let encoded = try? JSONEncoder().encode(merged),
              let text = String(data: encoded, encoding: .utf8) else { return nil }
        return text
    }

    /// - Parameter prompt: Optional explanation shown before the admin password sheet.
    public func installDaemon(prompt: PrivilegedPromptContent? = nil) async -> Bool {
        let bundlePath = Bundle.main.bundlePath
        let helperSrc = "\(bundlePath)/Contents/MacOS/com.clashhalo.helper"
        let helperDst = "/Library/PrivilegedHelperTools/com.clashhalo.helper"
        let plistDst = "/Library/LaunchDaemons/com.clashhalo.helper.plist"
        let legacyHelperDst = "/Library/PrivilegedHelperTools/com.clashpow.helper"
        let legacyPlistDst = "/Library/LaunchDaemons/com.clashpow.helper.plist"

        // Never tear down a working LaunchDaemon if the source helper binary is
        // missing from this app bundle. A plain `xcodebuild` Debug run does not
        // embed com.clashhalo.helper (only make.sh / Scripts/build-debug.sh do).
        guard FileManager.default.fileExists(atPath: helperSrc) else {
            onLog?("安装特权服务失败：App 内未找到 Helper 二进制（\(helperSrc)）。请用 Scripts/build-debug.sh 或 make.sh 构建后再安装。")
            return false
        }

        let teamID = Self.currentTeamID()
        let requirement = helperClientRequirement(teamID: teamID)
        let environmentBlock: String = teamID.map { team in
            "<key>EnvironmentVariables</key><dict><key>\(kClashHaloTeamIDEnvKey)</key><string>\(team)</string></dict>"
        } ?? ""
        let manifestJSON = Self.officialKernelManifestJSON()
        let manifestBlock: String = manifestJSON.map { json in
            """
            cat > /Library/PrivilegedHelperTools/com.clashhalo.kernel-manifest.json <<'MANIFEST'
            \(json)
            MANIFEST
            chown root:wheel /Library/PrivilegedHelperTools/com.clashhalo.kernel-manifest.json
            chmod 644 /Library/PrivilegedHelperTools/com.clashhalo.kernel-manifest.json
            """
        } ?? ""

        let plistContent = """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0">
        <dict>
            <key>Label</key><string>com.clashhalo.helper</string>
            <key>MachServices</key><dict><key>com.clashhalo.helper</key><true/></dict>
            <key>ProgramArguments</key><array><string>\(helperDst)</string></array>
            <key>SMAuthorizedClients</key><array><string>\(requirement)</string></array>
            \(environmentBlock)
            <key>KeepAlive</key><true/>
            <key>RunAtLoad</key><true/>
            <key>StandardOutPath</key><string>/Library/Logs/ClashHalo/helper.out.log</string>
            <key>StandardErrorPath</key><string>/Library/Logs/ClashHalo/helper.err.log</string>
        </dict>
        </plist>
        """

        // plist 不可经用户可写的临时文件：密码框挂起期间同用户进程可以替换它，
        // 让 root 装入攻击者的 LaunchDaemon。所以直接在 root script 内生成。

        // Stage the new binary/plist first; only bootout the old service after
        // the destination files are in place. `set -e` aborts on any hard error
        // so a failed cp never reaches bootout.
        //
        // 所有插值路径必须经 shellQuote 转义，否则 bundle 路径（DMG 卷名/文件夹名）
        // 里的 $(…)/反引号/引号能向 root shell 注入命令。
        let script = """
        set -e
        test -f \(Self.shellQuote(helperSrc))
        mkdir -p /Library/PrivilegedHelperTools
        mkdir -p /Library/Logs/ClashHalo
        chmod 755 /Library/Logs/ClashHalo
        cp \(Self.shellQuote(helperSrc)) \(Self.shellQuote(helperDst + ".new"))
        xattr -rd com.apple.quarantine \(Self.shellQuote(helperDst + ".new")) 2>/dev/null || true
        xattr -cr \(Self.shellQuote(helperDst + ".new")) 2>/dev/null || true
        chown root:wheel \(Self.shellQuote(helperDst + ".new"))
        chmod 755 \(Self.shellQuote(helperDst + ".new"))
        cat > \(Self.shellQuote(plistDst + ".new")) <<'EOF'
        \(plistContent)
        EOF
        xattr -rd com.apple.quarantine \(Self.shellQuote(plistDst + ".new")) 2>/dev/null || true
        xattr -cr \(Self.shellQuote(plistDst + ".new")) 2>/dev/null || true
        chown root:wheel \(Self.shellQuote(plistDst + ".new"))
        chmod 644 \(Self.shellQuote(plistDst + ".new"))
        \(manifestBlock)
        launchctl bootout system \(Self.shellQuote(legacyPlistDst)) 2>/dev/null || true
        rm -f \(Self.shellQuote(legacyPlistDst)) \(Self.shellQuote(legacyHelperDst))
        launchctl bootout system \(Self.shellQuote(plistDst)) 2>/dev/null || true
        mv -f \(Self.shellQuote(helperDst + ".new")) \(Self.shellQuote(helperDst))
        mv -f \(Self.shellQuote(plistDst + ".new")) \(Self.shellQuote(plistDst))
        launchctl enable system/com.clashhalo.helper
        launchctl bootstrap system \(Self.shellQuote(plistDst))
        launchctl kickstart -k system/com.clashhalo.helper
        """

        let ok = await EngineControl.runAdmin(script, prompt: prompt ?? Self.defaultInstallPrompt)
        if ok {
            clearConnection()
        }
        lastVerifiedAt = .distantPast
        return ok
    }

    public static let defaultInstallPrompt = PrivilegedPromptContent(
        kind: .install,
        title: "安装特权辅助服务",
        subtitle: "ClashHalo 需要一个独立的后台服务来执行系统级网络操作。仅安装一次，可随时在「设置 → 权限」卸载。",
        versionFrom: nil,
        versionTo: "v\(kSharedHelperVersion)",
        bullets: [
            "开关 macOS 系统代理",
            "以 Root 模式启用 TUN 虚拟网卡",
            "网关中枢的 IP 转发",
            "网络拓扑静态路由与僵尸 TUN 清理"
        ],
        confirmTitle: "安装"
    )

    public static func upgradePrompt(from current: String, to target: String) -> PrivilegedPromptContent {
        PrivilegedPromptContent(
            kind: .upgrade,
            title: "更新特权辅助服务",
            subtitle: "客户端已升级，需要将后台服务更新到匹配版本。一次授权即可完成，不会中断当前连接。",
            versionFrom: "v\(current)",
            versionTo: "v\(target)",
            bullets: [
                "保持 Helper 与客户端协议一致，避免 XPC 通信失败",
                "修复服务残留与连通性问题",
                "保障 TUN、系统代理、网关中枢等特权能力可用"
            ],
            confirmTitle: "更新"
        )
    }

    /// Replace the installed helper with the bundled one. installDaemon replaces in
    /// place, so no uninstall pass is needed; that would cost a second password prompt.
    public func upgradeDaemon(prompt: PrivilegedPromptContent? = nil) async -> Bool {
        let helperSrc = Bundle.main.bundlePath + "/Contents/MacOS/com.clashhalo.helper"
        guard FileManager.default.fileExists(atPath: helperSrc) else {
            onLog?("升级特权服务失败：App 内未找到 Helper 二进制。请用 Scripts/build-debug.sh 或 make.sh 构建后再升级。")
            return false
        }
        clearConnection()
        return await installDaemon(prompt: prompt)
    }

    public func uninstallDaemon(prompt: PrivilegedPromptContent? = nil) async -> Bool {
        let plistDst = "/Library/LaunchDaemons/com.clashhalo.helper.plist"
        let helperDst = "/Library/PrivilegedHelperTools/com.clashhalo.helper"
        let legacyPlistDst = "/Library/LaunchDaemons/com.clashpow.helper.plist"
        let legacyHelperDst = "/Library/PrivilegedHelperTools/com.clashpow.helper"

        // Use bootout, NOT `unload -w`: -w writes the service into launchd's
        // disabled database, and launchd then refuses to start later installs.
        // set -e 保证真实删除失败不会被误报为卸载成功；rm -f 对不存在的文件
        // 不报错。路径插值一律经 shellQuote。
        let script = """
        set -e; \
        launchctl bootout system \(Self.shellQuote(plistDst)) 2>/dev/null || true; \
        launchctl bootout system \(Self.shellQuote(legacyPlistDst)) 2>/dev/null || true; \
        rm -f \(Self.shellQuote(plistDst)); \
        rm -f \(Self.shellQuote(helperDst)); \
        rm -f \(Self.shellQuote(legacyPlistDst)); \
        rm -f \(Self.shellQuote(legacyHelperDst))
        """

        let uninstallPrompt = prompt ?? PrivilegedPromptContent(
            kind: .uninstall,
            title: "卸载特权辅助服务",
            subtitle: "将移除后台服务及其 LaunchDaemon。可随时在「设置 → 权限」重新安装。",
            bullets: [
                "TUN 虚拟网卡将不可用",
                "网关中枢 IP 转发将不可用",
                "系统代理开关能力受限"
            ],
            confirmTitle: "卸载"
        )

        let ok = await EngineControl.runAdmin(script, prompt: uninstallPrompt)
        if ok {
            clearConnection()
        }
        lastVerifiedAt = .distantPast
        return ok
    }
}
