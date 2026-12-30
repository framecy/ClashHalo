import Foundation
import Combine
import SwiftUI
import Network
import SystemConfiguration

@MainActor final class EngineControl: ObservableObject {
    /// reload 前通知。整份 reload 会拆掉再建 utun，App 用它启动「接口丢失免签窗口」；
    /// 由 App 注入，避免 EngineControl 反向依赖 AppModel。
    var onWillReload: (() -> Void)?

    static let shared = EngineControl()
    static let kExpectedHelperVersion = kSharedHelperVersion
    let api = MihomoClient.shared

    @Published var present = false
    @Published var uptimeSec: Int64 = 0
    @Published var engineVersion = "?"
    @Published var helperVersion = "?"
    @Published var isRoot = false
    @Published var runningAsRoot = false  // current process was started via helper
    /// A kernel-lifecycle operation is in progress. UI entry points guard on this so
    /// long multi-await flows (e.g. the TUN root switch) are not interleaved with
    /// another start/stop/swap.
    @Published var isBusy = false {
        didSet { if !isBusy { busyStep = nil } }
    }

    /// Current step of the in-flight busy operation, shown as a persistent banner.
    /// Its lifecycle is tied to `isBusy`.
    @Published var busyStep: String?

    /// 仅旧于预期版本才算待更新，与 `checkAndUpgradeHelperIfNeeded` 同口径；
    /// 装着更新版 Helper 时不能提示更新。
    var helperNeedsUpdate: Bool {
        isRoot && helperVersion != "?" && !helperVersion.isEmpty
            && helperVersion.localizedStandardCompare(Self.kExpectedHelperVersion) == .orderedAscending
    }
    private var userProcess: Process?

    /// 最近一次 `PATCH /configs` 的失败原因（成功即清空）。
    var lastPatchError: String?
    var userKernelProcess: Process? { userProcess }
    var onLog: ((String) -> Void)?
    /// 内核进程退出时回调（用户模式由 `terminationHandler` 驱动）。App 收到后记日志并
    /// 立即触发 `reconnect()`，以便尽快回滚系统 DNS。
    var onKernelExit: ((String) -> Void)?
    /// 根模式内核日志（Helper 写入），App 只读。
    static let rootKernelLogPath = "/Library/Logs/ClashHalo/mihomo-root.log"

    /// Optional redactor for secrets in on-disk YAML. Applied only to *display* copies;
    /// the live file keeps the real value for the kernel.
    var redactSecretsForDisplay: ((String) -> String)?

    private let appSupport = NSHomeDirectory() + "/Library/Application Support/ClashHalo"
    var configFilePath: String { appSupport + "/config.yaml" }
    private var binDir: String { appSupport + "/bin" }
    private var kernelPath: String { binDir + "/mihomo" }
    private let plistPath = NSHomeDirectory() + "/Library/LaunchAgents/com.clashhalo.mihomo.plist"
    private let rootPlistPath = "/Library/LaunchDaemons/com.clashhalo.mihomo.plist"
    private var legacyAppSupport: String { NSHomeDirectory() + "/Library/Application Support/ClashPow" }

    init() {
        // Each tick is a fresh privileged XPC connection, and the helper builds a
        // SecStaticCode over the whole app bundle to authenticate it, so keep this slow.
        // Privileged operations call `verifyConnectivity()` directly and do not depend on it.
        Timer.scheduledTimer(withTimeInterval: 60.0, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.pollStatus() }
        }
    }

    func pollStatus() {
        // isRoot means "helper installed AND reachable", verified by an XPC handshake,
        // not merely by the plist existing on disk.
        Task { @MainActor in
            // While an engine operation is in flight, isRoot is owned by that flow. A
            // transient handshake failure here must not flip it: that can cost an extra
            // admin prompt during TUN enable.
            guard !isBusy else { return }
            let active = await XPCManager.shared.verifyConnectivity()
            if isRoot != active { isRoot = active }

            if active && !runningAsRoot && api.reachable {
                await syncRunningAsRootIfNeeded()
            }

            if active && (helperVersion == "?" || helperVersion.isEmpty) {
                if let helper = XPCManager.shared.helper() {
                    helper.getVersion { v in
                        Task { @MainActor in
                            if !v.isEmpty { self.helperVersion = v }
                        }
                    }
                }
            }
        }
    }

    /// Check whether a root-owned kernel from our own managed paths is running.
    /// Matched by executable path, so another client's mihomo is not mistaken for ours.
    func syncRunningAsRootIfNeeded() async {
        guard !runningAsRoot else { return }
        let isRootOwned = await Self.managedKernels(at: kernelPath).contains(where: { $0.root })
        if isRootOwned { runningAsRoot = true }
    }

    /// Returns the secret `hardenControllerConfig()` just replaced, if any;
    /// see that function for why the caller needs it.
    @discardableResult
    func ensureInstalled() -> String? {
        let fm = FileManager.default
        migrateLegacyAppSupportIfNeeded()
        try? fm.createDirectory(atPath: appSupport, withIntermediateDirectories: true)
        try? fm.createDirectory(atPath: binDir, withIntermediateDirectories: true)
        
        // Prefer the bundled binary, else fall back to a kernel the user already
        // downloaded under kernels/.
        if !fm.fileExists(atPath: kernelPath) {
            let bundledExec = Bundle.main.bundleURL.appendingPathComponent("Contents/MacOS/mihomo")
            if fm.fileExists(atPath: bundledExec.path) {
                try? fm.copyItem(at: bundledExec, to: URL(fileURLWithPath: kernelPath))
                try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: kernelPath)
            } else if let bundled = Bundle.main.url(forResource: "mihomo", withExtension: nil) {
                try? fm.copyItem(at: bundled, to: URL(fileURLWithPath: kernelPath))
                try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: kernelPath)
            } else if let fallback = installedKernelFallback() {
                try? fm.copyItem(atPath: fallback, toPath: kernelPath)
                try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: kernelPath)
            }
        }
        
        let configPath = appSupport + "/config.yaml"
        if !fm.fileExists(atPath: configPath) {
            // 控制面默认端口 9092，与 MihomoClient 的 @AppStorage("mihomo.port") 默认值、
            // hardenControllerConfig 的缺键兜底保持一致。不用 9090：它是 Clash 生态的事实
            // 标准端口，容易撞端口。实际控制器地址以 applyController 从 config.yaml 发现为准。
            let initial = """
            mixed-port: 7890
            allow-lan: false
            mode: rule
            log-level: info
            external-controller: 127.0.0.1:9092
            secret: ""
            external-ui: ui
            external-ui-name: zashboard
            external-ui-url: https://github.com/Zephyruso/zashboard/releases/latest/download/dist.zip
            dns:
              enable: true
              enhanced-mode: fake-ip
              nameserver:
                - 119.29.29.29
                - 223.5.5.5
            """
            writeConfig(initial, to: configPath)
        }

        installGeoAssets()

        // Seed the kernel's external-ui dir with the bundled zashboard so the panel works
        // offline from the first launch. The kernel only downloads external-ui-url when
        // the dir is missing, so the two do not conflict.
        if let src = Bundle.main.url(forResource: "zashboard", withExtension: nil, subdirectory: "Panels"),
           fm.fileExists(atPath: src.path) {
            let dst = appSupport + "/ui/zashboard"
            if !fm.fileExists(atPath: dst) {
                try? fm.createDirectory(atPath: appSupport + "/ui", withIntermediateDirectories: true)
                try? fm.copyItem(atPath: src.path, toPath: dst)
            }
        }

        // These are idempotent and almost always no-ops, but each reads and rewrites the
        // whole config on the main thread. One read decides whether to run them at all.
        var replacedSecret: String?
        if configNeedsNormalizing() {
            replacedSecret = hardenControllerConfig()
            normalizeGeoxURL()
            forceTUNDisabled()   // TUN is runtime-only (root) — never auto-enable from disk
            injectMemoryOptimization()
        }
        return replacedSecret
    }

    /// 必然 404 的 MMDB 源（`Loyalsoldier/v2ray-rules-dat` 不发布 mmdb）。
    /// `normalizeGeoxURL` 修它，`configNeedsNormalizing` 必须检查同一个常量，否则修复不会执行。
    static let brokenGeoxMMDB = "Loyalsoldier/v2ray-rules-dat@release/country.mmdb"

    private func configNeedsNormalizing() -> Bool {
        guard let text = try? String(contentsOfFile: configFilePath, encoding: .utf8) else {
            return true   // unreadable: let the normalizers deal with it
        }
        if text.contains("geodata.kelee.one") { return true }
        if text.contains(Self.brokenGeoxMMDB) { return true }
        if YamlConfigBlocks.memoryOptimized(text) != text { return true }
        if YamlConfigBlocks.settingTunEnabled(false, in: text) != text { return true }

        guard let controller = KernelStartupPlan.topLevelScalar("external-controller", in: text),
              controller.hasPrefix("127.0.0.1:"),
              let secret = KernelStartupPlan.topLevelScalar("secret", in: text) else { return true }
        return Self.isReplaceableSecret(secret)
    }

    private func migrateLegacyAppSupportIfNeeded() {
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: legacyAppSupport, isDirectory: &isDir), isDir.boolValue else { return }
        guard !fm.fileExists(atPath: appSupport) else { return }
        do {
            try fm.moveItem(atPath: legacyAppSupport, toPath: appSupport)
            onLog?("已迁移旧数据目录到 ClashHalo")
        } catch {
            onLog?("旧数据目录迁移失败：\(error.localizedDescription)")
        }
    }

    func forceTUNDisabled(writer: String = #function) { setTunEnabled(false, writer: writer) }

    /// Set `tun.enable` on disk, editing only the `enable:` scalar inside the `tun:` block.
    /// The on-disk value must not start a user-mode kernel with TUN on: without privilege
    /// the utun device can't be created and traffic is black-holed.
    func setTunEnabled(_ on: Bool, writer: String = #function) {
        let path = configFilePath
        guard let text = try? String(contentsOfFile: path, encoding: .utf8) else { return }
        let next = Self.applyingTunEnabled(on, to: text)
        if next != text { writeConfig(next, to: path, writer: writer) }
    }

    /// 纯文本版 `setTunEnabled`：只返回改好的内容，不碰磁盘。持久化事务用它先校验候选
    /// 内容再落盘，保证校验的与写入的是同一份内容。
    static func applyingTunEnabled(_ on: Bool, to text: String) -> String {
        YamlConfigBlocks.settingTunEnabled(on, in: text)
    }

    /// Read the `tun.device` pin currently on disk, if any. Profiles don't carry the pin,
    /// so it has to be captured before `config.yaml` is overwritten and fed back through
    /// `persistTunState` when a reload has to keep TUN alive.
    func tunDevicePin() -> String? {
        guard let text = try? String(contentsOfFile: configFilePath, encoding: .utf8) else { return nil }
        // 与全项目共用同一套行扫描/标量口径（引号、行尾注释）。
        return YamlScalar.nestedScalar(in: text, block: "tun", key: "device")
    }

    /// Combined size of both kernel stdout/stderr sinks. The log-storm watchdog samples
    /// it and reacts to the growth rate.
    func kernelLogBytes() -> Int64 {
        var total: Int64 = 0
        for path in ["/Library/Logs/ClashHalo/mihomo-root.log", appSupport + "/mihomo-user.log"] {
            if let size = try? FileManager.default.attributesOfItem(atPath: path)[.size] as? Int64 {
                total += size
            }
        }
        return total
    }

    /// Persist the runtime TUN state before anything that makes the kernel re-read
    /// `config.yaml` (a reload or a restart). Every reload path must call this instead of
    /// `setTunEnabled` alone: restoring `enable` without the pinned device brings TUN back
    /// on a kernel-assigned utun, which the health check reads as a lost interface and
    /// tears down along with every live connection. A disable leaves the device key alone
    /// so the pin survives for the next enable.
    func persistTunState(enabled: Bool, device: String?, writer: String = #function) {
        setTunEnabled(enabled, writer: writer)
        if enabled { _ = setTunDevice(device, writer: writer) }
    }

    /// 同上，但把 `tun.device` 的写盘结果交给调用方。
    @discardableResult
    func persistTunStateReporting(_ enabled: Bool, device: String?, writer: String = #function) -> Bool {
        setTunEnabled(enabled, writer: writer)
        return enabled ? setTunDevice(device, writer: writer) : true
    }

    /// Write (or, with `nil`, delete) `tun.device` on disk. The root bring-up path restarts
    /// from the file rather than the PATCH, so without the name here the two paths would
    /// land on different interfaces. `nil` must delete the key so the kernel is free to
    /// assign a name again.
    /// 返回是否写成功。失败必须上浮到 UI：内核会自己挑一个 utun 名，而健康巡检按 pin
    /// 住的名字判“接口丢失”并拆掉整条隧道。
    @discardableResult
    func setTunDevice(_ name: String?, writer: String = #function) -> Bool {
        let path = configFilePath
        guard let text = try? String(contentsOfFile: path, encoding: .utf8) else {
            onLog?("写入 tun.device 失败：无法读取 \(path)（权限或文件不存在）")
            return false
        }
        let next = Self.applyingTunDevice(name, to: text)
        return next == text ? true : writeConfig(next, to: path, writer: writer)
    }

    /// 纯文本版 `setTunDevice`：`nil` 删掉 `device:` 键，非 nil 改写或补插。
    static func applyingTunDevice(_ name: String?, to text: String) -> String {
        YamlConfigBlocks.settingTunDevice(name, in: text)
    }

    // MARK: - DNS resolver interface pins (config.yaml editing)

    func dnsResolverBindings() -> [(resolver: String, iface: String)] {
        guard let text = try? String(contentsOfFile: configFilePath, encoding: .utf8) else { return [] }
        var out: [(String, String)] = []
        for match in Self.resolverPinPattern.matches(
            in: text, range: NSRange(text.startIndex..., in: text)
        ) {
            guard let r = Range(match.range(at: 1), in: text),
                  let i = Range(match.range(at: 2), in: text) else { continue }
            out.append((String(text[r]), String(text[i])))
        }
        return out
    }

    /// Repoint `<address>#<utunN>` pins at the interfaces in `map` (resolver → interface);
    /// the kernel may renumber utun interfaces after a reboot. Returns the number of pins
    /// rewritten. Callers own backup/validate/reload.
    @discardableResult
    func rebindDNSResolvers(_ map: [String: String]) -> Int {
        let path = configFilePath
        guard !map.isEmpty,
              let text = try? String(contentsOfFile: path, encoding: .utf8) else { return 0 }
        var changed = 0
        var out = text
        // Walk matches back-to-front so earlier ranges stay valid as we splice.
        let matches = Self.resolverPinPattern.matches(
            in: text, range: NSRange(text.startIndex..., in: text)
        )
        for match in matches.reversed() {
            guard let full = Range(match.range, in: out),
                  let r = Range(match.range(at: 1), in: text),
                  let i = Range(match.range(at: 2), in: text) else { continue }
            let resolver = String(text[r]), iface = String(text[i])
            guard let want = map[resolver], want != iface else { continue }
            out.replaceSubrange(full, with: "\(resolver)#\(want)")
            changed += 1
        }
        guard changed > 0 else { return 0 }
        writeConfig(out, to: path)
        return changed
    }

    /// Deliberately narrow: only utun pins rot with interface renumbering, and only
    /// addresses can be re-pinned without knowing the peer's naming scheme.
    private static let resolverPinPattern = try! NSRegularExpression(
        pattern: #"(\d{1,3}(?:\.\d{1,3}){3})#(utun\d+)"#
    )

    @discardableResult
    func setTopLevelScalars(_ kv: [String: Any], writer: String = #function) -> Bool {
        let path = configFilePath
        guard let text = try? String(contentsOfFile: path, encoding: .utf8) else { return false }
        return writeConfig(Self.applyingScalars(kv, to: text), to: path, writer: writer)
    }

    static func applyingScalars(_ kv: [String: Any], to text: String) -> String {
        YamlScalar.applyingScalars(kv, to: text)
    }

    /// 事务用的候选内容：把这笔写入和运行态 TUN 状态一次渲染到内存，**不落盘**。
    /// 校验和落盘必须用同一个返回值。读不到文件时返回 nil，调用方必须放弃这笔写入。
    func composedConfig(applying overrides: [String: Any],
                        tunEnabled: Bool,
                        tunDevice: String?) -> String? {
        guard let text = try? String(contentsOfFile: configFilePath, encoding: .utf8) else { return nil }
        var next = Self.applyingScalars(overrides, to: text)
        next = Self.applyingTunEnabled(tunEnabled, to: next)
        if tunEnabled, let tunDevice {
            next = Self.applyingTunDevice(tunDevice, to: next)
        }
        return next
    }

    /// Quote a string scalar that would not survive YAML as a plain scalar. Gateway's
    /// `bind-address: "*"` needs this: a bare `*` starts an alias node, which is a parse
    /// error that makes the whole config unloadable.
    static func quoteYAMLScalarIfNeeded(_ s: String) -> String {
        YamlScalar.quoteIfNeeded(s)
    }

    static func applyingNestedScalars(parent: String, kv: [String: Any], in lines: inout [String]) {
        YamlScalar.applyingNestedScalars(parent: parent, kv: kv, in: &lines)
    }

    // MARK: - proxy-providers (config.yaml editing)

    func proxyProviders() -> [(name: String, url: String)] {
        guard let text = try? String(contentsOfFile: configFilePath, encoding: .utf8) else { return [] }
        return ProviderConfiguration.entries(in: text).map { (name: $0.name, url: $0.url) }
    }

    /// 订阅结构的唯一纯逻辑写入器负责保真修改与 use: 归属；这里只执行 IO。
    @discardableResult
    func writeProxyProviders(_ providers: [(name: String, url: String)],
                             memberships: [String: Set<String>] = [:],
                             renamed: [String: String] = [:]) -> Bool {
        guard let text = try? String(contentsOfFile: configFilePath, encoding: .utf8),
              let next = try? ProviderDocument.rewrite(text, providers: providers,
                                                      memberships: memberships, renamed: renamed) else { return false }
        return persistProviderConfiguration(next)
    }

    /// 不切换 TUN，也不走 setConfig 的整配置重置。调用方负责事务和内核确认。
    @discardableResult
    func persistProviderConfiguration(_ text: String) -> Bool {
        writeConfig(text, to: configFilePath, writer: "providerTransaction")
    }

    /// The BSD name of the current default-route interface (e.g. `en0`), or nil.
    ///
    /// 默认路由落在 utun 上时，先取 System Configuration 的 `PrimaryInterface`，读不到或
    /// 不是可用物理接口时才扫描物理接口并偏好 en0。直接假定 en0 会在 USB 网卡/扩展坞上
    /// 反查出错误的网络服务，使 DNS 重定向不生效、恢复也找错服务。
    nonisolated static func defaultInterface() async -> String? {
        await Task.detached(priority: .userInitiated) {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/sbin/route")
            p.arguments = ["-n", "get", "default"]
            let pipe = Pipe(); p.standardOutput = pipe; p.standardError = Pipe()
            do { try p.run() } catch { return nil }
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            p.waitUntilExit()
            guard let out = String(data: data, encoding: .utf8) else { return nil }
            var routeIface: String? = nil
            for line in out.split(separator: "\n") {
                let t = line.trimmingCharacters(in: .whitespaces)
                if t.hasPrefix("interface:") {
                    let name = t.dropFirst("interface:".count).trimmingCharacters(in: .whitespaces)
                    if !name.isEmpty {
                        routeIface = name
                        break
                    }
                }
            }
            if let iface = routeIface, !iface.hasPrefix("utun") {
                return iface
            }

            // 默认路由被隧道接管（或读不到）：先取 System Configuration 的权威主接口。
            let physical = NetScanner.interfaces().filter {
                $0.kind == .physical && $0.isUp && !$0.ipv4.isEmpty
            }
            if let store = SCDynamicStoreCreate(nil, "ClashHalo.defaultInterface" as CFString, nil, nil),
               let global = SCDynamicStoreCopyValue(store, "State:/Network/Global/IPv4" as CFString) as? [String: Any],
               let primary = global["PrimaryInterface"] as? String,
               !primary.isEmpty,
               !primary.hasPrefix("utun"),
               physical.contains(where: { $0.id == primary }) {
                return primary
            }

            // Fallback: Scan physical interfaces if the default route points to a tunnel or is missing.
            if physical.contains(where: { $0.id == "en0" }) {
                NSLog("[ClashHalo] defaultInterface: 默认路由在 %@ 上且 SC 主接口不可用，回退 en0（可能与真实上行不符）",
                      routeIface ?? "未知")
                return "en0"
            }
            return physical.first?.id
        }.value
    }

    // MARK: - System DNS (TUN fake-ip routing)

    nonisolated static func defaultNetworkService() async -> String? {
        guard let dev = await defaultInterface() else { return nil }
        return await Task.detached(priority: .userInitiated) {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/sbin/networksetup")
            p.arguments = ["-listnetworkserviceorder"]
            let pipe = Pipe(); p.standardOutput = pipe; p.standardError = Pipe()
            do { try p.run() } catch { return nil }
            let data = pipe.fileHandleForReading.readDataToEndOfFile(); p.waitUntilExit()
            guard let out = String(data: data, encoding: .utf8) else { return nil }
            let lines = out.components(separatedBy: "\n")
            for i in lines.indices where lines[i].contains("Device: \(dev))") && i > 0 {
                let name = lines[i-1].replacingOccurrences(
                    of: #"^\(\d+\)\s*"#, with: "", options: .regularExpression)
                let trimmed = name.trimmingCharacters(in: .whitespaces)
                return trimmed.isEmpty ? nil : trimmed
            }
            return nil
        }.value
    }

    /// Whether IP forwarding is already on for both address families. `sysctlbyname` reads
    /// it without privilege or a fork, so the health check need not go through the helper.
    /// Both families are checked because `setGatewayMode` writes both.
    nonisolated static func ipForwardingEnabled() -> Bool {
        func flag(_ name: String) -> Bool {
            var value: Int32 = 0
            var size = MemoryLayout<Int32>.size
            guard sysctlbyname(name, &value, &size, nil, 0) == 0 else { return false }
            return value != 0
        }
        return flag("net.inet.ip.forwarding") && flag("net.inet6.ip6.forwarding")
    }

    // 网关 `*:53` 的健康判定不要用 netstat：从 App 里 fork 出来的 netstat 在 macOS 27.3
    // 上不输出任何内容，会把「在监听」永久判成「没监听」。应使用 `GatewayDNSProbe` 的
    // 真实 UDP DNS 查询，也不要把「探测不到」当成重载内核的理由。

    /// Every enabled network service name on this machine, in service order.
    ///
    /// The orphaned-DNS sweep needs all of them: a redirect written while Wi-Fi was primary
    /// survives a switch to Ethernet, so checking only the pinned and default services
    /// misses it.
    nonisolated static func allNetworkServices() async -> [String] {
        await Task.detached(priority: .userInitiated) {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/sbin/networksetup")
            p.arguments = ["-listnetworkserviceorder"]
            let pipe = Pipe(); p.standardOutput = pipe; p.standardError = Pipe()
            do { try p.run() } catch { return [] }
            let data = pipe.fileHandleForReading.readDataToEndOfFile(); p.waitUntilExit()
            guard let out = String(data: data, encoding: .utf8) else { return [] }
            var names: [String] = []
            for line in out.components(separatedBy: "\n") {
                // "(1) Wi-Fi" / "(*2) Disabled Service"
                guard let r = line.range(of: #"^\((\*?)(\d+)\)\s+(.+)$"#,
                                         options: .regularExpression) else { continue }
                let matched = String(line[r])
                guard !matched.hasPrefix("(*") else { continue }  // disabled
                let name = matched
                    .replacingOccurrences(of: #"^\(\*?\d+\)\s*"#,
                                          with: "", options: .regularExpression)
                    .trimmingCharacters(in: .whitespaces)
                guard !name.isEmpty, !names.contains(name) else { continue }
                names.append(name)
            }
            return names
        }.value
    }

    /// Read the system DNS servers for the default service (or an explicit one).
    /// - `nil`：读取失败。调用方不得当作 "Empty"，否则恢复时会用空列表覆盖用户的 DNS。
    /// - `[]`：读取成功且服务没有配置 DNS，是合法状态。
    nonisolated static func currentSystemDNS(service: String? = nil) async -> [String]? {
        let svc: String?
        if let service, !service.isEmpty {
            svc = service
        } else {
            svc = await defaultNetworkService()
        }
        guard let svc else { return nil }
        return await Task.detached(priority: .userInitiated) { () -> [String]? in
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/sbin/networksetup")
            p.arguments = ["-getdnsservers", svc]
            let pipe = Pipe(); p.standardOutput = pipe; p.standardError = Pipe()
            let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.global())
            timer.schedule(deadline: .now() + 5.0)
            timer.setEventHandler { if p.isRunning { p.terminate() } }
            do {
                try p.run()
                timer.resume()
                let data = pipe.fileHandleForReading.readDataToEndOfFile()
                p.waitUntilExit()
                timer.cancel()
                guard p.terminationStatus == 0 else { return nil }
                let out = String(data: data, encoding: .utf8) ?? ""
                return out.split(separator: "\n")
                    .map { $0.trimmingCharacters(in: .whitespaces) }
                    .filter { $0.range(of: #"^[0-9a-fA-F:.]+$"#, options: .regularExpression) != nil }
            } catch {
                timer.cancel()
                return nil
            }
        }.value
    }

    /// Set the system DNS servers for the default service, or for the explicit `service`
    /// recorded at redirect time. The default service can change between enable and restore;
    /// restoring into the new one strands the old redirect and pollutes the new service.
    @discardableResult
    nonisolated static func applySystemDNS(_ servers: [String], service: String? = nil) async -> Bool {
        let svc: String?
        if let service, !service.isEmpty {
            svc = service
        } else {
            svc = await defaultNetworkService()
        }
        guard let svc else { return false }
        return await Task.detached(priority: .userInitiated) {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/sbin/networksetup")
            p.arguments = ["-setdnsservers", svc] + (servers.isEmpty ? ["Empty"] : servers)
            p.standardOutput = Pipe(); p.standardError = Pipe()
            // networksetup 可能卡死，没有超时会永久挂住 Ledger/isBusy。
            // 被 terminate 时退出码非零 → false，与真失败同判。
            let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.global())
            timer.schedule(deadline: .now() + 5.0)
            timer.setEventHandler { if p.isRunning { p.terminate() } }
            do {
                try p.run()
                timer.resume()
                p.waitUntilExit()
                timer.cancel()
                return p.terminationStatus == 0
            } catch {
                timer.cancel()
                return false
            }
        }.value
    }

    /// Replace geox-url entries that are known not to work *before* the kernel starts.
    /// geodata.kelee.one returns empty files, which makes mihomo fatal on geosite:cn rules,
    /// so a runtime PATCH could never fix it. Other geox-url values are left intact.
    func normalizeGeoxURL() {
        let path = configFilePath
        let brokenMMDB = Self.brokenGeoxMMDB
        guard let text = try? String(contentsOfFile: path, encoding: .utf8),
              text.contains("geodata.kelee.one") || text.contains(brokenMMDB) else { return }
        let replacements = [
            "mmdb": "https://cdn.jsdelivr.net/gh/MetaCubeX/meta-rules-dat@release/geoip.metadb",
            "asn": "https://github.com/P3TERX/GeoLite.mmdb/raw/download/GeoLite2-ASN.mmdb",
            "geosite": "https://cdn.jsdelivr.net/gh/Loyalsoldier/v2ray-rules-dat@release/geosite.dat",
            "geoip": "https://cdn.jsdelivr.net/gh/Loyalsoldier/v2ray-rules-dat@release/geoip.dat"
        ]
        var lines = text.components(separatedBy: "\n")
        var inGeox = false, changed = false
        for i in lines.indices {
            let line = lines[i]
            if !line.hasPrefix(" ") && !line.hasPrefix("\t") {
                inGeox = line.hasPrefix("geox-url:")
                continue
            }
            guard inGeox, line.contains("geodata.kelee.one") || line.contains(brokenMMDB) else { continue }
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            for (k, v) in replacements where trimmed.hasPrefix("\(k):") {
                let indent = String(line.prefix(while: { $0 == " " || $0 == "\t" }))
                lines[i] = "\(indent)\(k): \(v)"
                changed = true
            }
        }
        if changed {
            writeConfig(lines.joined(separator: "\n"), to: path)
        }
    }

    /// Force the kernel's REST control plane to bind loopback only, and replace a missing or
    /// known-default secret with a strong random one, editing only those scalar lines.
    ///
    /// Returns the previous value when an existing *non-empty* secret was replaced. The file
    /// alone never reaches a kernel already running under the old secret, so callers use it
    /// to push the rewritten file to that process.
    @discardableResult
    func hardenControllerConfig() -> String? {
        let path = configFilePath
        guard let text = try? String(contentsOfFile: path, encoding: .utf8) else { return nil }
        var lines = text.components(separatedBy: "\n")
        var hasController = false, hasSecret = false, changed = false
        var replacedSecret: String?

        func scalar(_ line: String, _ key: String) -> String? {
            guard let entry = YamlConfigBlocks.topLevelEntry(line), entry.key == key else { return nil }
            let v = entry.rest
            // 与 YamlScalar 同口径：# 前须有空白才是注释，引号内的 # 是数据；
            // 整段值都是注释时按空值处理。
            let stripped = v.hasPrefix("#") ? "" : YamlScalar.stripInlineComment(v)
            return stripped.trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))
        }

        for i in lines.indices {
            if let ec = scalar(lines[i], "external-controller") {
                hasController = true
                // 无端口形态（如 `external-controller: 127.0.0.1`）按本应用默认 9092 补齐。
                let port = ec.lastIndex(of: ":").map { String(ec[ec.index(after: $0)...]) } ?? "9092"
                let want = "127.0.0.1:\(port.trimmingCharacters(in: .whitespaces))"
                if ec != want { lines[i] = "external-controller: \(want)"; changed = true }
            } else if let sec = scalar(lines[i], "secret") {
                hasSecret = true
                if Self.isReplaceableSecret(sec) {
                    lines[i] = "secret: \(Self.randomSecret())"; changed = true
                    if !sec.isEmpty { replacedSecret = sec }
                } else if Self.isWeakSecret(sec) {
                    onLog?("控制面密钥强度较低，建议在「网络 → 内核 → API 控制」中更换（不会自动替换）")
                }
            }
        }

        // 缺键兜底必须与初始模板一致（9092），否则配置丢键后修复会突然换端口。
        if !hasController { lines.insert("external-controller: 127.0.0.1:9092", at: YamlConfigBlocks.topInsertIndex(lines)); changed = true }
        if !hasSecret { lines.insert("secret: \(Self.randomSecret())", at: YamlConfigBlocks.topInsertIndex(lines)); changed = true }

        if changed {
            writeConfig(lines.joined(separator: "\n"), to: path)
        }
        return replacedSecret
    }

    func injectMemoryOptimization() {
        let path = configFilePath
        guard let text = try? String(contentsOfFile: path, encoding: .utf8) else { return }
        let next = YamlConfigBlocks.memoryOptimized(text)
        if next != text { writeConfig(next, to: path) }
    }

    /// Whether a control-plane secret is a known shipped default that may be replaced on the
    /// user's behalf. Any local process can reach the loopback controller, so a known
    /// constant lets it drive the kernel.
    ///
    /// A secret the user chose must never be rewritten, even if it is weak: external clients
    /// that stored it would stop working.
    static func isReplaceableSecret(_ s: String) -> Bool {
        let v = s.trimmingCharacters(in: .whitespaces)
        if v.isEmpty { return true }
        // Exact matches only: a substring rule would catch user secrets that
        // merely contain one of these words.
        let shipped = ["clashhalo", "clash", "meta", "mihomo", "123456", "password", "admin"]
        return shipped.contains(v.lowercased())
    }

    static func isWeakSecret(_ s: String) -> Bool {
        let v = s.trimmingCharacters(in: .whitespaces)
        if v.count < 16 { return true }

        let lower = v.lowercased()
        let known = ["clashhalo", "clash", "meta", "mihomo", "admin", "password",
                     "secret", "qwer", "asdf", "zxcv", "1234", "abcd", "test"]
        if known.contains(where: { lower.contains($0) }) { return true }

        var classes = 0
        if v.rangeOfCharacter(from: .decimalDigits) != nil { classes += 1 }
        if v.rangeOfCharacter(from: CharacterSet.lowercaseLetters) != nil { classes += 1 }
        if v.rangeOfCharacter(from: CharacterSet.uppercaseLetters) != nil { classes += 1 }
        if v.rangeOfCharacter(from: CharacterSet.alphanumerics.inverted) != nil { classes += 1 }
        return classes < 3
    }

    static func randomSecret() -> String {
        let bytes = (0..<24).map { _ in UInt8.random(in: 0...255) }
        return Data(bytes).base64EncodedString()
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "=", with: "")
    }

    private func installedKernelFallback() -> String? {
        let fm = FileManager.default
        let jsonPath = appSupport + "/kernel.json"
        if let data = fm.contents(atPath: jsonPath),
           let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let ext = obj["external"] as? String, fm.fileExists(atPath: ext) {
            return ext
        }
        let kernelsDir = appSupport + "/kernels"
        let tags = (try? fm.contentsOfDirectory(atPath: kernelsDir))?.sorted() ?? []
        for tag in tags.reversed() {
            let p = kernelsDir + "/\(tag)/mihomo"
            if fm.fileExists(atPath: p) { return p }
        }
        return nil
    }

    /// Fire-and-forget wrapper. Use `ensureRunningAsync()` when the caller needs to wait
    /// for the start attempt.
    func ensureRunning(preferRoot: Bool = true) {
        Task { await ensureRunningAsync(preferRoot: preferRoot) }
    }

    /// 单飞句柄：合并冷启动、唤醒恢复与用户开关的并发拉起请求，避免同时 spawn 两个 mihomo 撞端口。
    private var inFlightStartTask: Task<Void, Never>?

    func ensureRunningAsync(preferRoot: Bool = true, allowRootUpgradeRestart: Bool = true) async {
        if let inflight = inFlightStartTask {
            await inflight.value
            // 在途的可能是用户态启动，而本调用方要求 root 升级（TUN/网关）：
            // 等它落稳后再走一次正常检查，避免并发撞端口。
            guard preferRoot && allowRootUpgradeRestart && isRoot && !runningAsRoot else { return }
        }
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.ensureRunningAsyncBody(preferRoot: preferRoot,
                                              allowRootUpgradeRestart: allowRootUpgradeRestart)
            // 必须在这个 MainActor 同步尾部清空，否则会出现「已完成但仍登记」的窗口。
            self.inFlightStartTask = nil
        }
        inFlightStartTask = task
        await task.value
    }

    private func ensureRunningAsyncBody(preferRoot: Bool, allowRootUpgradeRestart: Bool) async {
        await api.probe()

        if api.reachable {
            if preferRoot && allowRootUpgradeRestart && isRoot && !runningAsRoot {
                // The kernel may already be root (e.g. app restarted after a root session);
                // check the real owner before killing a working kernel.
                await syncRunningAsRootIfNeeded()
                if !runningAsRoot {
                    print("ensureRunning: Upgrading to root process...")
                    // 直接 stopKernel 后落入下方 root 启动分支；递归调 restart() 会让单飞句柄死锁。
                    await stopKernel()
                } else {
                    return
                }
            } else {
                return
            }
        }

        let fm = FileManager.default
        guard fm.fileExists(atPath: kernelPath) else {
            onLog?("错误：未找到内核二进制 (\(kernelPath))。请在「内核管理」下载并启用内核。")
            return
        }

        // mihomo 遇到 external-controller / mixed-port 被占用**不会退出进程**，只打一行
        // bind: address already in use。放任它抢端口，App 会把系统代理指到其他代理客户端的
        // 端口，或把对方的内核当成自己的。所以启动前把被占用的端口换掉并写进 config.yaml。
        await avoidForeignPortConflicts()
        // 进程活着但 API 不可达的本 App 残留内核（例如磁盘端口被改走）必须先清掉，
        // 否则启动永远不会成功。
        await reapUnreachableOwnKernelsBeforeSpawn()

        // `isRoot` can be stale; confirm the helper is reachable before starting through it.
        if preferRoot && isRoot {
            let connected = await XPCManager.shared.verifyConnectivity()
            if !connected {
                onLog?("特权服务不可达，回退到用户模式启动")
                isRoot = false
            } else {
                await ensureKernelHashRegisteredWithHelper(binPath: kernelPath)
                let result = await XPCManager.shared.callStartMihomo(
                    binPath: kernelPath,
                    homeDir: appSupport
                )
                if result == true {
                    runningAsRoot = true
                    return
                }
                // Helper replied false (rejected / spawn failed) or timed out (nil). Clear
                // isRoot only on nil, then fall back to user mode.
                if result == nil {
                    // 超时 ≠ 没启动：Helper 可能只是慢（start 前的 chown -R 无上限）。
                    // 已有 root mihomo 就等它就绪；此时回退用户态会 spawn 出第二个内核，
                    // 与迟到的 root 启动竞态并撕裂数据目录属主。
                    if await Self.managedKernels(at: kernelPath).contains(where: { $0.root }) {
                        onLog?("Root 启动应答超时，但检测到 root 内核已在运行，等待其就绪…")
                        let deadline = Date().addingTimeInterval(10)
                        while Date() < deadline {
                            await api.probe(timeout: 0.5)
                            if api.reachable {
                                runningAsRoot = true
                                return
                            }
                            // 进程已退出就不必等满预算。
                            if await Self.managedKernels(at: kernelPath).isEmpty { break }
                            try? await Task.sleep(nanoseconds: 300_000_000)
                        }
                        onLog?("⚠️ Root 内核等待就绪超时，回退到用户模式")
                    } else {
                        onLog?("⚠️ Root 模式启动无响应，回退到用户模式")
                    }
                    isRoot = false
                } else {
                    onLog?("⚠️ Root 模式启动失败，回退到用户模式")
                }
                runningAsRoot = false
            }
        }

        if userProcess?.isRunning == true {
            await api.probe(timeout: 1.0)
            if api.reachable {
                runningAsRoot = false
                return
            }
            userProcess?.terminate()
            _ = await Self.waitForMihomoExit(deadline: 1.0, kernelPath: kernelPath)
            userProcess = nil
        }
        await api.probe(timeout: 0.3)
        if api.reachable { return }

        await reapOrphanKernels()
        // The reap re-probes with a full timeout before it kills anything, so a slow
        // kernel may be answering by now. Adopt it instead of spawning a second one.
        if api.reachable { return }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: kernelPath)
        process.arguments = ["-d", appSupport]
        var env = ProcessInfo.processInfo.environment
        env["GOGC"] = "50"
        env["GODEBUG"] = "madvdontneed=1"
        process.environment = env
        // Keep the kernel's own output: it holds the real reason a start failed.
        let kernelLog = appSupport + "/mihomo-user.log"
        var kernelLogHandle: FileHandle?
        FileManager.default.createFile(atPath: kernelLog, contents: nil)
        if let handle = try? FileHandle(forWritingTo: URL(fileURLWithPath: kernelLog)) {
            // Size cap: an error loop inside the kernel must not eat the disk.
            let logBytes = ((try? FileManager.default.attributesOfItem(atPath: kernelLog))?[.size] as? Int64) ?? 0
            if logBytes > 50 * 1024 * 1024 { try? handle.truncate(atOffset: 0) }
            // `FileHandle(forWritingTo:)` 打开时 offset=0，不移到末尾会覆盖上一轮内核的
            // 退出原因。
            handle.seekToEndOfFile()
            process.standardOutput = handle
            process.standardError = handle
            kernelLogHandle = handle
        }
        do {
            try process.run()
            api.resetConfirmedController()
            userProcess = process
            runningAsRoot = false
            Self.appendSpawnBanner(to: kernelLogHandle, pid: process.processIdentifier)
            // 不能等下一次 API 探测失败才察觉内核退出：这期间系统 DNS 仍指着 fake-ip 网关。
            process.terminationHandler = { [weak self] proc in
                let status = proc.terminationStatus
                let signalled = proc.terminationReason == .uncaughtSignal
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    if self.userProcess === proc { self.userProcess = nil }
                    let tail = Self.tail(of: kernelLog, lines: 20)
                    let text = "内核进程已退出：pid \(proc.processIdentifier)，"
                        + (signalled ? "被信号终止（signal \(status)）" : "退出码 \(status)")
                        + (tail.isEmpty ? "；日志无内容" : "；最后 20 行：\(tail)")
                    self.onLog?(text)
                    self.onKernelExit?(text)
                }
            }
        } catch {
            print("ensureRunning: failed to start: \(error)")
            onLog?("用户模式启动失败：\(error.localizedDescription)")
            return
        }
        // mihomo binds its ports during init, so a fatal start is over well inside
        // 300 ms. Report it with the kernel's own last words.
        try? await Task.sleep(nanoseconds: 300_000_000)
        if !process.isRunning {
            userProcess = nil
            let tail = Self.tail(of: kernelLog, lines: 4)
            onLog?("用户模式内核启动后立即退出 (status \(process.terminationStatus))"
                   + (tail.isEmpty ? "" : "：\(tail)"))
        }
    }

    /// Running `mihomo` processes whose executable is *this app's* managed kernel binary
    /// (including root kernels in the Helper's root repository), as `(pid, isRoot)`.
    ///
    /// Matched by executable path, not process name: a `mihomo` belonging to another client
    /// or started by the user is not ours to signal.
    nonisolated private static func managedKernels(at kernelPath: String) async -> [(pid: Int32, root: Bool)] {
        let suffix = "/Library/Application Support/ClashHalo/bin/mihomo"
        let rootPrefix = KernelTrust.rootRepoDirectory + "/"
        return await withCheckedContinuation { (cont: CheckedContinuation<[(pid: Int32, root: Bool)], Never>) in
            DispatchQueue.global().async {
                let p = Process()
                p.executableURL = URL(fileURLWithPath: "/bin/ps")
                p.arguments = ["-axww", "-o", "pid=,uid=,comm="]
                let out = Pipe()
                p.standardOutput = out
                p.standardError = Pipe()
                guard (try? p.run()) != nil else { cont.resume(returning: []); return }
                let data = out.fileHandleForReading.readDataToEndOfFile()
                p.waitUntilExit()
                let text = String(data: data, encoding: .utf8) ?? ""

                var found: [(pid: Int32, root: Bool)] = []
                for row in text.split(separator: "\n") {
                    // Hand-parsed rather than `split(separator: " ")`: the path lives under
                    // "Application Support" and contains spaces.
                    var rest = row.drop { $0 == " " }
                    guard let pidEnd = rest.firstIndex(of: " "),
                          let pid = Int32(rest[..<pidEnd]) else { continue }
                    rest = rest[pidEnd...].drop { $0 == " " }
                    guard let uidEnd = rest.firstIndex(of: " "),
                          let uid = UInt32(rest[..<uidEnd]) else { continue }
                    let comm = String(rest[uidEnd...].drop { $0 == " " })
                    // Suffix as well as equality: `ps` can report the firmlinked
                    // `/System/Volumes/Data/Users/...` form of a home path, and a near-miss
                    // here would silently disable the whole reap.
                    guard comm == kernelPath || comm.hasSuffix(suffix) || comm.hasPrefix(rootPrefix) else { continue }
                    found.append((pid, uid == 0))
                }
                cont.resume(returning: found)
            }
        }
    }

    nonisolated private static func managedKernelsGone(at path: String, within seconds: TimeInterval) async -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            if await managedKernels(at: path).isEmpty { return true }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        return await managedKernels(at: path).isEmpty
    }

    /// Register the hash of `bin/mihomo` in the Helper's official manifest, only when that
    /// binary is byte-identical to the signed bundled kernel. Never touches the `custom`
    /// trust store, which is reserved for user-confirmed custom kernels.
    private func ensureKernelHashRegisteredWithHelper(binPath: String) async {
        let official = KernelTrust.readEntries(at: KernelTrust.officialManifestPath)
        let bundledBin = Bundle.main.bundlePath + "/Contents/MacOS/mihomo"
        let targetHash = await Task.detached(priority: .userInitiated, operation: {
            KernelTrust.sha256(ofFileAt: binPath)
        }).value
        guard let targetHash, !KernelTrust.isTrusted(hash: targetHash, in: official) else { return }

        let bundledHash = await Task.detached(priority: .userInitiated, operation: {
            KernelTrust.sha256(ofFileAt: bundledBin)
        }).value
        guard targetHash == bundledHash else { return }

        let ok = await XPCManager.shared.callRegisterKernelHash(
            sha256: targetHash, version: Self.kernelVersionString(binPath),
            source: "bundled", custom: false)
        if ok == true {
            onLog?("已补登记内置内核哈希到官方信任清单（自愈旧版签名前算哈希遗留）")
        } else {
            onLog?("内核哈希未登记到官方清单，root 启动可能回退用户模式（可在「设置 → 权限」重新安装特权服务）")
        }
    }

    nonisolated private static func kernelVersionString(_ path: String) -> String {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: path)
        p.arguments = ["-v"]
        let pipe = Pipe()
        p.standardOutput = pipe; p.standardError = pipe
        guard (try? p.run()) != nil else { return "unknown" }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        let out = String(data: data, encoding: .utf8) ?? ""
        if let r = out.range(of: "v[0-9]+\\.[0-9]+\\.[0-9]+", options: .regularExpression) {
            return String(out[r])
        }
        return "unknown"
    }

    // MARK: - Port ownership & pre-spawn residue cleanup

    struct ListenerLookup {
        let pids: [Int32]
        let lsofRan: Bool
    }

    nonisolated static func isPortBindableOnLoopback(_ port: Int) -> Bool {
        guard port > 0, port < 65536 else { return false }
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        var yes: Int32 = 0
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = UInt16(port).bigEndian
        addr.sin_addr = in_addr(s_addr: INADDR_LOOPBACK.bigEndian)
        let rc = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                bind(fd, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        return rc == 0
    }

    nonisolated static func currentLoopbackSystemProxyPort() -> Int? {
        guard let dict = SCDynamicStoreCopyProxies(nil) as? [String: Any] else { return nil }
        return SystemProxyOwnership.loopbackPorts(in: dict).first
    }

    nonisolated static func clearableProxyServices(ourPort: Int) -> [String] {
        SystemProxyOwnership.clearableServices(SystemProxyOwnership.currentConfigurations(), ourPort: ourPort) {
            probeLoopbackTCP(port: $0, timeoutMs: 300)
        }
    }

    /// 系统代理正被另一个仍在运行的代理应用使用。
    nonisolated static func systemProxyOwnedByOther(ourPort: Int) -> Bool {
        guard let current = currentLoopbackSystemProxyPort(), current != ourPort else { return false }
        return probeLoopbackTCP(port: current, timeoutMs: 300)
    }

    nonisolated static func listenerLookup(onTCPPort port: Int) async -> ListenerLookup {
        guard port > 0, port < 65536 else { return ListenerLookup(pids: [], lsofRan: false) }
        return await withCheckedContinuation { (cont: CheckedContinuation<ListenerLookup, Never>) in
            DispatchQueue.global(qos: .utility).async {
                let p = Process()
                p.executableURL = URL(fileURLWithPath: "/usr/sbin/lsof")
                p.arguments = ["-nP", "-iTCP:\(port)", "-sTCP:LISTEN", "-F", "p"]
                let out = Pipe()
                p.standardOutput = out
                p.standardError = Pipe()
                guard (try? p.run()) != nil else {
                    cont.resume(returning: ListenerLookup(pids: [], lsofRan: false)); return
                }
                let data = out.fileHandleForReading.readDataToEndOfFile()
                p.waitUntilExit()
                let text = String(data: data, encoding: .utf8) ?? ""
                let pids = text.split(separator: "\n").compactMap { line -> Int32? in
                    guard line.hasPrefix("p") else { return nil }
                    return Int32(line.dropFirst())
                }
                cont.resume(returning: ListenerLookup(pids: Array(Set(pids)).sorted(), lsofRan: true))
            }
        }
    }

    nonisolated private static func httpStatusForSecret(host: String, port: Int, secret: String) async -> Int {
        guard let url = URL(string: "http://\(host):\(port)/version") else { return 0 }
        var req = URLRequest(url: url)
        req.timeoutInterval = 1.0
        if !secret.isEmpty {
            req.setValue("Bearer \(secret)", forHTTPHeaderField: "Authorization")
        }
        let cfg = URLSessionConfiguration.ephemeral
        cfg.connectionProxyDictionary = [:]
        let session = URLSession(configuration: cfg)
        defer { session.finishTasksAndInvalidate() }
        do {
            let (_, resp) = try await session.data(for: req)
            return (resp as? HTTPURLResponse)?.statusCode ?? 0
        } catch {
            return 0
        }
    }

    /// Whether the controller on `host:port` belongs to ClashHalo: either our secret is
    /// accepted AND a wrong one is rejected, or the listener/process ownership matches.
    func controllerBelongsToUs(host: String, port: Int, secret: String) async -> Bool {
        let correctStatus = await Self.httpStatusForSecret(host: host, port: port, secret: secret)
        let correctWorks = (correctStatus == 200)
        var wrongRejected = false
        if correctWorks {
            // A controller without a secret answers 200 even to garbage, so acceptance of our
            // secret alone proves nothing.
            let probeWrongSecret = "wrong-probe-" + UUID().uuidString
            let wrongStatus = await Self.httpStatusForSecret(host: host, port: port, secret: probeWrongSecret)
            wrongRejected = (wrongStatus == 401 || wrongStatus == 403)
        }

        let lookup = await Self.listenerLookup(onTCPPort: port)
        let managedPIDs = await Self.managedKernels(at: kernelPath).map { $0.pid }
        let hasManaged = !managedPIDs.isEmpty
        return KernelStartupPlan.isOwnedController(
            correctSecretWorks: correctWorks,
            wrongSecretRejected: wrongRejected,
            lsofListedPIDs: lookup.pids,
            lsofHadEntries: lookup.lsofRan,
            managedKernelPIDs: managedPIDs,
            hasManagedKernelProcess: hasManaged
        )
    }

    /// True when nothing listens on TCP `port`, or a managed kernel owns it. Uses a TCP
    /// connect probe because a non-root `lsof` cannot see sockets owned by root processes.
    nonisolated static func portIsFreeOrOwnedByManagedKernel(_ port: Int, kernelPath: String) async -> Bool {
        // Works regardless of the listener's uid.
        if !(await isLocalPortListening(port, timeout: 0.5)) { return true }
        let managed = await managedKernels(at: kernelPath)
        if !managed.isEmpty { return true }
        let lookup = await listenerLookup(onTCPPort: port)
        if lookup.pids.isEmpty {
            // Probably a hidden root socket that is not ours: treat as foreign.
            return false
        }
        let managedSet = Set(managed.map { $0.pid })
        return lookup.pids.allSatisfy { managedSet.contains($0) }
    }

    /// Move `external-controller` / `mixed-port` off ports held by foreign processes before
    /// spawning. Relies on bind/connect probes plus process ownership, because a non-root
    /// `lsof` cannot see root sockets.
    private func avoidForeignPortConflicts() async {
        guard let text = try? String(contentsOfFile: configFilePath, encoding: .utf8) else { return }
        let managed = await Self.managedKernels(at: kernelPath)

        func isForeignlyOccupied(_ port: Int) async -> Bool {
            if Self.isPortBindableOnLoopback(port) { return false }
            if await Self.isLocalPortListening(port, timeout: 0.5), !managed.isEmpty {
                // lsof hides root sockets, but the managed process table does not.
                let lookup = await Self.listenerLookup(onTCPPort: port)
                if lookup.pids.isEmpty || lookup.pids.allSatisfy({ pid in managed.contains(where: { $0.pid == pid }) }) {
                    return false
                }
            }
            let lookup = await Self.listenerLookup(onTCPPort: port)
            if !lookup.pids.isEmpty {
                let managedSet = Set(managed.map { $0.pid })
                return !lookup.pids.allSatisfy { managedSet.contains($0) }
            }
            // lsof can't see the socket: a foreign root daemon or our own root kernel.
            if !managed.isEmpty { return false }
            // Bound by an invisible foreign root socket and we have no kernel running -> foreign occupied.
            return true
        }

        let currentEC = KernelStartupPlan.topLevelScalar("external-controller", in: text)
        let controllerPort = KernelStartupPlan.controllerPort(inExternalController: currentEC, defaultPort: 9092)
        if await isForeignlyOccupied(controllerPort) {
            let picked = KernelStartupPlan.chooseAvailablePort(preferred: 9092, fallbackRange: 19092...19150) {
                Self.isPortBindableOnLoopback($0)
            }
            if let newPort = picked {
                setTopLevelScalars(["external-controller": "127.0.0.1:\(newPort)"], writer: "avoidForeignPortConflicts.ec")
                onLog?("控制端口 \(controllerPort) 已被其他程序占用，本次启动改用 127.0.0.1:\(newPort)")
            } else {
                onLog?("⚠️ 控制端口 \(controllerPort) 被其他程序占用，且未找到可用替代端口")
            }
        }

        if let refreshed = try? String(contentsOfFile: configFilePath, encoding: .utf8) {
            let currentMix = KernelStartupPlan.mixedPort(
                inValue: KernelStartupPlan.topLevelScalar("mixed-port", in: refreshed), defaultPort: 7890)
            if await isForeignlyOccupied(currentMix) {
                let upper = min(currentMix + 40, 65000)
                let range = min(currentMix + 1, 65000)...max(min(currentMix + 1, 65000), upper)
                let picked = KernelStartupPlan.chooseAvailablePort(preferred: currentMix, fallbackRange: range) {
                    Self.isPortBindableOnLoopback($0)
                }
                if let newPort = picked, newPort != currentMix {
                    setTopLevelScalars(["mixed-port": newPort], writer: "avoidForeignPortConflicts.mixed")
                    onLog?("mixed-port \(currentMix) 已被其他程序（如其他代理客户端）占用，本实例改用 \(newPort)")
                } else {
                    onLog?("⚠️ mixed-port \(currentMix) 被外部程序占用，自动更换端口失败")
                }
            }
        }

        api.applyController(fromConfigAt: configFilePath)
    }

    /// Kill ONLY ClashHalo-managed kernels that are running while the controller is
    /// unreachable. Must never touch another client's mihomo.
    private func reapUnreachableOwnKernelsBeforeSpawn() async {
        let managed = await Self.managedKernels(at: kernelPath)
        guard !managed.isEmpty else { return }

        // The disk endpoint may have drifted, so probe both it and the last endpoint
        // that actually answered before killing anything.
        await api.probe(timeout: 2.0)
        if api.reachable { return }
        if let confirmed = api.confirmedEndpoint, let colon = confirmed.lastIndex(of: ":"),
           let confirmedPort = Int(confirmed[confirmed.index(after: colon)...]) {
            let oldHost = api.host, oldPort = api.port, oldSecret = api.secret
            api.host = String(confirmed[..<colon])
            api.port = confirmedPort
            api.secret = api.confirmedSecret ?? oldSecret
            await api.probe(timeout: 1.0)
            if api.reachable {
                onLog?("磁盘控制面配置与实际监听不一致，已找回运行中内核（\(confirmed)）")
                setTopLevelScalars(["external-controller": confirmed, "secret": api.secret],
                                   writer: "reapUnreachable.adoptConfirmed")
                return
            }
            api.host = oldHost; api.port = oldPort; api.secret = oldSecret
        }

        let rootOwned = managed.contains(where: { $0.root })
        onLog?("检测到本 App 残留内核进程（\(managed.map { String($0.pid) }.joined(separator: ", "))）在运行但控制面不可达，回收后重启…")
        if rootOwned, await XPCManager.shared.verifyConnectivity() {
            _ = await XPCManager.shared.callStopMihomo(timeout: 3.0)
        }
        for m in managed where !m.root { kill(m.pid, SIGTERM) }
        if !(await Self.managedKernelsGone(at: kernelPath, within: 1.2)) {
            if rootOwned, await XPCManager.shared.verifyConnectivity() {
                _ = await XPCManager.shared.callStopMihomo(timeout: 3.0)
            }
            for m in await Self.managedKernels(at: kernelPath) where !m.root { kill(m.pid, SIGKILL) }
            _ = await Self.managedKernelsGone(at: kernelPath, within: 0.8)
        }
        if userProcess?.isRunning != true { userProcess = nil }
    }

    /// Kill leftover kernels from a previous session before spawning a new one.
    ///
    /// Only call this once the controller is confirmed unreachable. After a force quit or
    /// crash, macOS reparents the kernel to launchd instead of killing it, and the helper's
    /// watchdog only reaches processes it started. The orphan still holds mixed-port and
    /// external-controller, so a new spawn would fail to bind.
    private func reapOrphanKernels() async {
        let path = kernelPath
        var orphans = await Self.managedKernels(at: path)
        guard !orphans.isEmpty else { return }

        // The earlier probes were short (0.25 s / 0.3 s), so a kernel still initializing
        // (~600 ms with a large profile) looks dead. Killing it would turn a slow start
        // into a restart loop, so give it one full-length probe first.
        await api.probe(timeout: 2.0)
        if api.reachable {
            onLog?("内核仍在初始化中（已应答），取消回收")
            return
        }
        orphans = await Self.managedKernels(at: path)
        guard !orphans.isEmpty else { return }

        onLog?("检测到上次会话遗留的内核进程 (\(orphans.map { String($0.pid) }.joined(separator: ", ")))，回收后再启动")

        // Root-owned residue cannot be signalled from a user-level process; only the
        // helper can stop it.
        if orphans.contains(where: { $0.root }) {
            if await XPCManager.shared.verifyConnectivity() {
                _ = await XPCManager.shared.callStopMihomo()
            } else {
                onLog?("⚠️ 遗留内核以 root 运行且特权服务不可达，无法回收；请在「网络 → 内核」重装特权服务")
            }
        }
        for o in orphans where !o.root { kill(o.pid, SIGTERM) }

        // Ports are released on exit, so wait for the process table to clear.
        if await Self.managedKernelsGone(at: path, within: 0.6) { return }
        for o in await Self.managedKernels(at: path) where !o.root { kill(o.pid, SIGKILL) }
        if await Self.managedKernelsGone(at: path, within: 0.9) { return }
        onLog?("⚠️ 遗留内核未退出，新内核可能因端口占用启动失败")
    }

    /// 往内核日志里写一行启动边界，用来区分某条错误属于哪一次启动。
    nonisolated private static func appendSpawnBanner(to handle: FileHandle?, pid: Int32) {
        guard let handle else { return }
        let formatter = ISO8601DateFormatter()
        let line = "=== ClashHalo spawn pid=\(pid) at \(formatter.string(from: Date())) ===\n"
        try? handle.write(contentsOf: Data(line.utf8))
    }

    nonisolated func rootKernelLogTail(lines: Int) async -> String {
        Self.tail(of: Self.rootKernelLogPath, lines: lines)
    }

    nonisolated private static func tail(of path: String, lines: Int) -> String {
        LogTail.lines(of: path, count: lines)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .joined(separator: " | ")
    }

    /// Upgrade the installed helper if it is outdated. Returns true if it is at the expected
    /// version. The upgrade must stay a single in-place replace (one password prompt), not
    /// uninstall + install.
    @discardableResult
    func checkAndUpgradeHelperIfNeeded() async -> Bool {
        if !isRoot {
            isRoot = await XPCManager.shared.verifyConnectivity()
        }
        if !isRoot {
            // A missing binary in the app bundle is a packaging issue, not a permission
            // denial; surface it before prompting for admin.
            let helperSrc = Bundle.main.bundlePath + "/Contents/MacOS/com.clashhalo.helper"
            if !FileManager.default.fileExists(atPath: helperSrc) {
                onLog?("App 内未嵌入 Helper 二进制，无法安装特权服务。请用 Scripts/build-debug.sh 或 make.sh 构建后再试。")
                return false
            }
            // 「装不上」有三种坏法，安装脚本只能修前两种；第三种反复重装只会反复弹授权：
            //   ① 已安装二进制与本版本不一致 → 更新
            //   ② 文件齐全但 launchd 没加载   → 重装
            //   ③ 已加载 + 字节一致却连不上   → 重装无效，只能看 helper.log
            if XPCManager.shared.checkStatus() == .enabled {
                let sameBinary = XPCManager.shared.installedHelperMatchesBundle()
                let loaded = await XPCManager.shared.isServiceLoaded()
                if sameBinary && loaded {
                    onLog?("特权服务已安装且已加载，但 XPC 握手失败（服务拒绝本客户端或反复崩溃）。重装通常修不了，请查看 /Library/Logs/ClashHalo/helper.log，或到「设置 → 权限」手动重装。")
                    return false
                }
                onLog?(sameBinary
                    ? "特权服务已安装但未加载，正在重新载入…"
                    : "已安装的特权服务与本版本不一致，正在更新…")
            } else {
                onLog?("未检测到特权服务，开始自动安装…")
            }
            let ok = await installPrivileged(prompt: XPCManager.defaultInstallPrompt)
            if ok {
                isRoot = await waitForHelperConnectivity()
                if isRoot {
                    onLog?("特权服务安装成功 ✓")
                    refreshHelperVersion()
                } else {
                    onLog?("特权服务已安装但尚未连通，稍后重试")
                }
            } else {
                onLog?("特权服务安装失败（授权取消、bootstrap 失败，或 Helper 二进制不可用）")
            }
            return isRoot
        }
        // The version may not be fetched yet at startup. Fetch it now, otherwise the "?"
        // guard silently defers a needed upgrade.
        if helperVersion == "?" || helperVersion.isEmpty {
            if let v = await fetchHelperVersion() { helperVersion = v }
        }
        guard helperVersion != "?", !helperVersion.isEmpty else { return true }
        // 仅 installed < expected 才升级，否则会把更新版 Helper 降级。
        // localizedStandardCompare 按数值比较数字段：1.0.9 < 1.0.30。
        guard helperVersion.localizedStandardCompare(Self.kExpectedHelperVersion) == .orderedAscending else { return true }

        let from = helperVersion
        let to = Self.kExpectedHelperVersion
        onLog?("特权服务 v\(from) 低于预期 v\(to)，开始自动更新…")
        let prompt = XPCManager.upgradePrompt(from: from, to: to)
        let ok = await XPCManager.shared.upgradeDaemon(prompt: prompt)
        if ok {
            isRoot = await waitForHelperConnectivity()
            if isRoot {
                refreshHelperVersion()
                onLog?("特权服务已更新至 v\(to)")
            } else {
                onLog?("特权服务已替换但尚未连通，稍后重试")
            }
        } else {
            onLog?("特权服务自动更新失败或已取消，请前往「设置→权限」手动更新")
        }
        return ok && isRoot
    }

    private func waitForHelperConnectivity(attempts: Int = 8) async -> Bool {
        for _ in 0..<attempts {
            if await XPCManager.shared.verifyConnectivity() { return true }
            try? await Task.sleep(nanoseconds: 500_000_000)
        }
        return false
    }

    @discardableResult
    func refresh() async -> (addr: String, secret: String)? {
        await api.probe()
        if api.reachable {
            present = true
            engineVersion = api.version
            return ("\(api.host):\(api.port)", api.secret)
        }
        present = false
        return nil
    }

    @discardableResult
    func installPrivileged(prompt: PrivilegedPromptContent? = nil) async -> Bool {
        let ok = await XPCManager.shared.installDaemon(prompt: prompt)
        if ok { isRoot = true }
        return ok
    }

    @discardableResult
    func uninstallPrivileged(prompt: PrivilegedPromptContent? = nil) async -> Bool {
        let ok = await XPCManager.shared.uninstallDaemon(prompt: prompt)
        if ok { isRoot = false }
        return ok
    }

    /// 失败原因留在 `lastPatchError` 里：调用方需要区分「内核拒绝了这个字段」与
    /// 「内核已经不在了」。
    @discardableResult
    func patchConfig(_ overrides: [String: Any]) async -> Bool {
        do {
            try await api.patchConfig(overrides)
            lastPatchError = nil
            return true
        } catch {
            lastPatchError = error.localizedDescription
            print("patchConfig error: \(error)")
            return false
        }
    }

    static let geoAssets: [(name: String, minBytes: Int)] = [
        ("GeoSite.dat", 1_000_000),
        ("geoip.metadb", 1_000_000),
        ("ASN.mmdb", 50_000),
    ]

    private func geoAssetSize(_ path: String) -> Int {
        let attrs = try? FileManager.default.attributesOfItem(atPath: path)
        return (attrs?[.size] as? NSNumber)?.intValue ?? 0
    }

    private func isGeoAssetFormatValid(name: String, path: String, minBytes: Int) -> Bool {
        guard geoAssetSize(path) >= minBytes else { return false }
        return GeoAssetValidator.isValidAsset(name: name, atPath: path)
    }

    /// 安装 geo 资产并自愈坏文件（按 MaxMind / GeoSite 格式校验，而不是只看字节大小）。
    /// 返回 true 表示本次替换或隔离了无效文件。
    @discardableResult
    func installGeoAssets() -> Bool {
        let fm = FileManager.default
        var repaired = false
        let stamp = Int(Date().timeIntervalSince1970)

        for (name, minBytes) in Self.geoAssets {
            let dst = appSupport + "/" + name
            if isGeoAssetFormatValid(name: name, path: dst, minBytes: minBytes) { continue }

            let size = geoAssetSize(dst)
            // 数据目录里的别名文件可能已经是有效 MMDB（mihomo 下载默认叫 Country.mmdb）。
            // 有就复用，不覆盖用户的库。
            if name == "geoip.metadb" {
                for localAlias in ["Country.mmdb", "country.mmdb"] {
                    let candidate = appSupport + "/" + localAlias
                    if isGeoAssetFormatValid(name: "geoip.metadb", path: candidate, minBytes: 50_000) {
                        try? fm.removeItem(atPath: dst)
                        if (try? fm.copyItem(atPath: candidate, toPath: dst)) != nil {
                            onLog?("已复用本地已有有效库 \(localAlias) 补齐 \(name)")
                            repaired = true
                            break
                        }
                    }
                }
                if isGeoAssetFormatValid(name: name, path: dst, minBytes: minBytes) { continue }
            }

            if let bundled = Bundle.main.resourceURL?.appendingPathComponent(name).path,
               isGeoAssetFormatValid(name: name, path: bundled, minBytes: minBytes) {
                if fm.fileExists(atPath: dst) {
                    let quarantine = dst + ".broken-\(stamp)"
                    try? fm.removeItem(atPath: quarantine)
                    try? fm.moveItem(atPath: dst, toPath: quarantine)
                }
                do {
                    try fm.copyItem(atPath: bundled, toPath: dst)
                    repaired = true
                    onLog?("已用内置校验通过的 \(name) 替换无效副本（原 \(size) 字节非有效格式）")
                    if name == "geoip.metadb" {
                        for alias in ["Country.mmdb", "country.mmdb"] {
                            let aliasPath = appSupport + "/" + alias
                            if !isGeoAssetFormatValid(name: alias, path: aliasPath, minBytes: 50_000) {
                                try? fm.removeItem(atPath: aliasPath)
                                try? fm.copyItem(atPath: bundled, toPath: aliasPath)
                            }
                        }
                    }
                } catch {
                    onLog?("内置 \(name) 复制失败（\(error.localizedDescription)），保留内核下载路径")
                }
                continue
            }

            // 没有可用的替代库：隔离坏文件，让内核重新下载。
            guard fm.fileExists(atPath: dst) else { continue }
            let quarantine = dst + ".broken-\(stamp)"
            do {
                try fm.moveItem(atPath: dst, toPath: quarantine)
                repaired = true
                onLog?("geo 资产无效（\(name)，\(size) 字节，格式非 MaxMind/GeoSite 或下载损坏），已隔离为 \((quarantine as NSString).lastPathComponent)")
            } catch {
                onLog?("geo 资产不可信（\(name)）且无法隔离：\(error.localizedDescription)")
            }
        }
        return repaired
    }

    /// Validate a config with `mihomo -t`. Pass `candidate` to validate content that has not
    /// been written yet; it is staged in `appSupport`, so a rejected candidate never touches
    /// the live file. "Invalid" and "could not be checked" (offline / geo download) are
    /// different answers; see `ConfigValidation`.
    func validateConfig(candidate: String? = nil) async -> ConfigValidation {
        let bin = kernelPath, dir = appSupport
        guard FileManager.default.fileExists(atPath: bin) else { return .valid }

        // geo 库损坏（例如内容是一段 404 响应体）会让 `-t` 把整份配置判为无效，
        // 所以校验前先替换/隔离坏资产。
        let geoRepaired = installGeoAssets()

        // Staged in appSupport so relative geox/geosite paths in the file resolve the
        // same way they would for the real config.
        var staged: String?
        if let candidate {
            let path = dir + "/.config-candidate-\(UUID().uuidString).yaml"
            do {
                try candidate.write(toFile: path, atomically: true, encoding: .utf8)
                try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: path)
                staged = path
            } catch {
                onLog?("配置校验候选写入失败（\(error.localizedDescription)），本次跳过校验")
                return .unavailable("候选文件写入失败：\(error.localizedDescription)")
            }
        }
        defer { if let staged { try? FileManager.default.removeItem(atPath: staged) } }

        var (verdict, tail) = await runValidationProcess(bin: bin, dir: dir, staged: staged)

        // 第一次 `-t` 可能已经把正确的 MMDB 下载回来，只是发生在它读库之后，所以再校验一次。
        if geoRepaired, case .unavailable(let first) = verdict,
           first.lowercased().contains("mmdb") {
            let retry = await runValidationProcess(bin: bin, dir: dir, staged: staged)
            if case .valid = retry.verdict {
                onLog?("geo 资产已修复，配置校验重试通过")
            } else {
                onLog?("geo 资产修复后配置校验仍未通过：\(retry.verdict.message ?? "无输出")")
                if !retry.tail.isEmpty { onLog?("配置校验输出（最后 5 行）：\n\(retry.tail)") }
            }
            verdict = retry.verdict
            tail = retry.tail
        }

        if let msg = verdict.message {
            let kind = verdict.isEnvironmentFailure ? "环境原因，配置未必有问题" : "配置内容不合法"
            onLog?("配置校验未通过（\(kind)）：\(msg)")
            if !tail.isEmpty { onLog?("配置校验输出（最后 5 行）：\n\(tail)") }
        }
        return verdict
    }

    /// 跑一次 `mihomo -t`，返回判定与输出尾部。
    private func runValidationProcess(bin: String, dir: String, staged: String?) async -> (verdict: ConfigValidation, tail: String) {
        var args = ["-d", dir]
        if let staged { args += ["-f", staged] }
        args.append("-t")
        return await withCheckedContinuation { (cont: CheckedContinuation<(ConfigValidation, String), Never>) in
            DispatchQueue.global().async {
                let p = Process()
                p.executableURL = URL(fileURLWithPath: bin)
                p.arguments = args
                let pipe = Pipe()
                p.standardOutput = pipe
                p.standardError = pipe

                // Drain the pipe on a dedicated thread: more than 64 KB of output would fill the
                // pipe buffer and deadlock `waitUntilExit()`.
                final class Box { var data = Data() }
                let box = Box()
                let ioGroup = DispatchGroup()
                ioGroup.enter()
                DispatchQueue.global(qos: .utility).async {
                    let d = pipe.fileHandleForReading.readDataToEndOfFile()
                    box.data = d
                    ioGroup.leave()
                }

                do { try p.run() } catch {
                    try? pipe.fileHandleForReading.close()
                    cont.resume(returning: (.unavailable("无法启动 \(bin)：\(error.localizedDescription)"), ""))
                    return
                }

                let procGroup = DispatchGroup()
                procGroup.enter()
                DispatchQueue.global(qos: .utility).async {
                    p.waitUntilExit()
                    procGroup.leave()
                }

                let timeout: TimeInterval = 12
                if procGroup.wait(timeout: .now() + timeout) == .timedOut {
                    // A timeout on `-t` is an environment/geo-download issue, NOT a syntax
                    // verdict; never block a user's import on it.
                    if p.isRunning { p.terminate() }
                    if procGroup.wait(timeout: .now() + 0.5) == .timedOut, p.isRunning {
                        kill(p.processIdentifier, SIGKILL)
                        _ = procGroup.wait(timeout: .now() + 1.0)
                    }
                    _ = ioGroup.wait(timeout: .now() + 0.5)
                    cont.resume(returning: (
                        .unavailable("配置预检超过 \(Int(timeout)) 秒未完成（可能是离线拉取 geo 数据），已跳过预检，重载时由内核判定"),
                        "validation timeout after \(Int(timeout))s"
                    ))
                    return
                }

                _ = ioGroup.wait(timeout: .now() + 2.0)
                let status = p.terminationStatus
                let data = box.data
                let out = String(data: data, encoding: .utf8) ?? ""
                let verdict = ConfigValidationReport.classify(exitStatus: status, output: out)
                let tail = out.split(separator: "\n", omittingEmptySubsequences: false)
                    .map { $0.trimmingCharacters(in: .whitespaces) }
                    .filter { !$0.isEmpty }
                    .suffix(5)
                    .joined(separator: "\n")
                cont.resume(returning: (verdict, tail))
            }
        }
    }

    /// - Parameters tunDevice / tunEgress: 运行中隧道的设备名与出网口。调用方须在覆盖
    ///   config.yaml 之前取出；丢失会让隧道换到别的接口名或从错误的网卡出去。
    func setConfig(_ yaml: String, tunDevice: String?, tunEgress: String) async -> (ok: Bool, error: String?) {
        let path = configFilePath
        // 写盘失败必须传播，否则会 reload 旧文件却报告「已切换」。
        guard writeConfig(yaml, to: path) else {
            return (false, "写入 config.yaml 失败（权限或磁盘空间），配置未应用")
        }
        do {
            hardenControllerConfig()
            // Must run AFTER hardenControllerConfig. `PUT /configs?force=true` neither
            // rebinds external-controller nor rotates the secret on the running kernel, so
            // the file must keep the live endpoint and secret or the app loses the kernel.
            let liveEndpoint = await confirmedLiveEndpoint()
            let liveSecret = api.confirmedSecret
            if let liveEndpoint, let liveSecret,
               let current = try? String(contentsOfFile: path, encoding: .utf8) {
                let pinned = KernelStartupPlan.pinningLiveController(
                    current, liveExternalController: liveEndpoint, liveSecret: liveSecret)
                if pinned != current {
                    _ = writeConfig(pinned, to: path, writer: "setConfig.pinLiveController")
                }
            }
            injectMemoryOptimization()
            // Reload 会让内核重读 config.yaml。TUN 在跑时必须把 enable + pin 写回，否则每次
            // reload 都会拆掉运行中的 TUN；内核不可达或 TUN 没开时保持 false，不让 profile
            // 自动带起 TUN。
            if await runtimeTunEnabled() {
                persistTunState(enabled: true, device: tunDevice, writer: "setConfig.reload")
                if !tunEgress.isEmpty {
                    setTopLevelScalars(["interface-name": tunEgress],
                                       writer: "setConfig.preserveEgress")
                }
            } else {
                forceTUNDisabled()  // don't let a profile auto-enable TUN
            }
            onWillReload?()
            try await api.reloadConfig(path: path)
            return (true, nil)
        } catch {
            return (false, error.localizedDescription)
        }
    }

    /// Endpoint that the running kernel actually accepts on right now.
    private func confirmedLiveEndpoint() async -> String? {
        await api.probe(timeout: 1.0)
        if api.reachable, let ep = api.confirmedEndpoint { return ep }
        return nil
    }

    /// Live `tun.enable` from the kernel. False when the kernel is unreachable, which also
    /// means there is no TUN to preserve.
    private func runtimeTunEnabled() async -> Bool {
        guard let cfg = try? await api.fetchConfigs() else { return false }
        guard let tun = cfg["tun"] as? [String: Any] else { return false }
        return (tun["enable"] as? Bool) ?? false
    }


    /// 真实公网出口验收：经 mihomo 自己的混合端口做一次 HTTPS 往返。
    ///
    /// 不能用 `URLSession` 直连域名：那条路依赖系统解析器，而它可能被 TUN 的 fake-ip
    /// 重定向、Tailscale MagicDNS 或卡住的 mDNSResponder 拖死，从而误判健康的隧道。
    /// 经混合端口时域名由内核解析、连接由内核经节点拨出，不依赖本机 DNS。
    nonisolated func probeTUNPublicHTTPS(port: Int, timeout: TimeInterval = 4) async -> Bool {
        guard port > 0, port <= 65535,
              let url = URL(string: "https://www.gstatic.com/generate_204") else { return false }
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = timeout
        config.timeoutIntervalForResource = timeout
        config.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        config.connectionProxyDictionary = [
            kCFNetworkProxiesHTTPEnable as String: 1,
            kCFNetworkProxiesHTTPProxy as String: "127.0.0.1",
            kCFNetworkProxiesHTTPPort as String: port,
            kCFNetworkProxiesHTTPSEnable as String: 1,
            kCFNetworkProxiesHTTPSProxy as String: "127.0.0.1",
            kCFNetworkProxiesHTTPSPort as String: port
        ]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.timeoutInterval = timeout
        do {
            let (_, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse else { return false }
            return (200..<300).contains(http.statusCode)
        } catch {
            return false
        }
    }

    /// 系统解析器健康检查。解析器可能单独失效，与隧道是否健康无关，因此它只用于
    /// 提示与自愈动作，不作为关停隧道的判据。
    nonisolated static func systemResolverHealthy(host: String = "example.com") async -> Bool {
        await Task.detached(priority: .utility) {
            var hints = addrinfo(ai_flags: AI_ADDRCONFIG,
                                 ai_family: AF_INET,
                                 ai_socktype: SOCK_STREAM,
                                 ai_protocol: 0,
                                 ai_addrlen: 0,
                                 ai_canonname: nil,
                                 ai_addr: nil,
                                 ai_next: nil)
            var result: UnsafeMutablePointer<addrinfo>?
            let rc = getaddrinfo(host, nil, &hints, &result)
            if let result { freeaddrinfo(result) }
            return rc == 0
        }.value
    }

    /// Stop the running kernel: SIGTERM our own child, then helper/kill fallback.
    /// The kernel has no REST shutdown endpoint (`POST /shutdown` answers 404).
    ///
    /// Never block MainActor on an unbounded XPC reply here: a hang leaves the system proxy
    /// pointing at a dead 127.0.0.1 and black-holes the whole Mac.
    func stopKernel() async {
        var gracefulAttempted = false
        if let proc = userProcess, proc.isRunning {
            proc.terminate()
            gracefulAttempted = true
        }
        userProcess = nil

        // After SIGTERM to our own child the exit lands within a few hundred ms. Without
        // one, either nothing is running or the helper is needed, so don't wait.
        let path = kernelPath
        let gone = await Self.waitForMihomoExit(deadline: gracefulAttempted ? 1.2 : 0.15, kernelPath: path)
        if !gone {
            // Helper stop with a hard timeout (root kernels), then signal only our own
            // user-mode kernels; never a global `killall mihomo`.
            await Task.detached(priority: .userInitiated) {
                _ = await XPCManager.shared.callStopMihomo(timeout: 4.0)
            }.value
            for o in await Self.managedKernels(at: path) where !o.root { kill(o.pid, SIGTERM) }
            if !(await Self.managedKernelsGone(at: path, within: 0.5)) {
                for o in await Self.managedKernels(at: path) where !o.root { kill(o.pid, SIGKILL) }
            }
        }

        // Leaving this true after a stop makes refreshConfigs re-arm tunOn from a stale
        // in-flight /configs response.
        runningAsRoot = false
        api.reachable = false
        api.resetConfirmedController()

        // Give it a moment to release ports / the binary.
        if !gone {
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
    }

    /// Poll (100ms steps) until none of this app's managed kernels remain. Returns false
    /// when the deadline passes with one still alive.
    nonisolated static func waitForMihomoExit(deadline: TimeInterval,
                                              kernelPath: String = NSHomeDirectory() + "/Library/Application Support/ClashHalo/bin/mihomo") async -> Bool {
        await Task.detached(priority: .userInitiated) {
            let end = Date().addingTimeInterval(deadline)
            while true {
                if await Self.managedKernels(at: kernelPath).isEmpty { return true }
                if Date() >= end { return false }
                try? await Task.sleep(nanoseconds: 100_000_000)
            }
        }.value
    }

    /// Stop and restart the kernel. Awaits the start attempt so callers can immediately
    /// `waitForKernelReady`.
    ///
    /// `isBusy` 归调用方所有：这里刻意没有 `defer { isBusy = false }`。加上会提前释放外层锁，
    /// 让用户开关在调用方仍等待内核就绪时并发闯入。`preferRoot` 在 TUN/网关关闭时应传
    /// false，否则重启会把用户态内核悄悄提升为 root。
    func restart(preferRoot: Bool = true) async {
        await stopKernel()
        await ensureRunningAsync(preferRoot: preferRoot)
    }

    func launch() async { await ensureRunningAsync() }

    // MARK: - TUN data-plane probe & recovery
    //
    // When macOS re-mounts `utun100` underneath mihomo, the interface and route tables
    // look healthy but every packet mihomo writes hits a stale fd and is dropped, so an
    // "interface exists?" check cannot see it. Recovery must be a full process restart:
    // a PATCH cannot re-open a TUN fd.

    /// Send a one-packet UDP DNS probe **out of the tunnel device** and return whether a valid
    /// reply came back on that same device within `timeout`.
    ///
    /// Egress is pinned with `IP_BOUND_IF` and the reply is attributed with `IP_RECVDSTADDR`:
    /// mihomo's `any:53` hijack answers a default-route probe whether or not the tunnel works.
    /// Do not use `IP_RECVIF`: on macOS it reports a bogus index for UDP.
    nonisolated func probeTUNDataPlane(gateway: String,
                                       interface: String,
                                       timeout: TimeInterval = 0.8) async -> Bool {
        await withCheckedContinuation { (cont: CheckedContinuation<Bool, Never>) in
            DispatchQueue.global(qos: .userInitiated).async {
                cont.resume(returning: Self.blockingTUNProbe(gateway: gateway,
                                                             interface: interface,
                                                             timeout: timeout))
            }
        }
    }

    /// Blocking body of `probeTUNDataPlane`; runs off the main actor. Raw BSD socket because only
    /// the socket layer exposes both `IP_BOUND_IF` and `IP_RECVDSTADDR`.
    nonisolated private static func blockingTUNProbe(gateway: String,
                                                     interface: String,
                                                     timeout: TimeInterval) -> Bool {
        let probe = DNSProbe(txID: UInt16.random(in: 1...UInt16.max))
        let payload = probe.query()

        // The index pins egress and the address is the identity the reply must match.
        // If either is missing, fail closed: an unattributable reply must never count
        // as health.
        let index = if_nametoindex(interface)
        guard index != 0 else { return false }
        guard let boundAddress = ipv4Address(ofInterface: interface) else { return false }

        let fd = socket(AF_INET, SOCK_DGRAM, 0)
        guard fd >= 0 else { return false }
        defer { close(fd) }

        // Without this the packet follows the default route and mihomo's hijack answers
        // it regardless of fd health.
        var boundIf = index
        guard setsockopt(fd, IPPROTO_IP, IP_BOUND_IF,
                         &boundIf, socklen_t(MemoryLayout<UInt32>.size)) == 0 else {
            return false
        }
        // Report the local address each datagram landed on, so the reply can be attributed.
        var on: Int32 = 1
        guard setsockopt(fd, IPPROTO_IP, IP_RECVDSTADDR,
                         &on, socklen_t(MemoryLayout<Int32>.size)) == 0 else {
            return false
        }

        // A stale fd never replies.
        var tv = timeval(tv_sec: Int(timeout),
                         tv_usec: Int32((timeout - Double(Int(timeout))) * 1_000_000))
        _ = setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = CFSwapInt16HostToBig(53)
        guard inet_pton(AF_INET, gateway, &addr.sin_addr) == 1 else { return false }

        let sent = withUnsafePointer(to: &addr) { raw -> Int in
            raw.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                payload.withUnsafeBytes { buf in
                    sendto(fd, buf.baseAddress, buf.count, 0, sa,
                           socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
        }
        guard sent == payload.count else { return false }

        // `recvmsg` rather than `recv`: the reply is only admissible with the control
        // message carrying IP_RECVDSTADDR.
        var buffer = [UInt8](repeating: 0, count: 1500)
        var control = [UInt8](repeating: 0, count: 256)
        var from = sockaddr_storage()
        var msg = msghdr()
        msg.msg_name = withUnsafeMutablePointer(to: &from) { UnsafeMutableRawPointer($0) }
        msg.msg_namelen = socklen_t(MemoryLayout<sockaddr_storage>.size)

        // `msg.msg_control` must be assigned inside the scope that owns the buffer, and
        // both buffers must stay pinned for the whole `recvmsg` call; otherwise the
        // pointer dangles and every reply is rejected.
        var replyDestination: String? = nil
        let n: Int = buffer.withUnsafeMutableBytes { bufRaw -> Int in
            control.withUnsafeMutableBytes { ctrlRaw -> Int in
                msg.msg_control = ctrlRaw.baseAddress
                msg.msg_controllen = socklen_t(ctrlRaw.count)
                var iov = iovec(iov_base: bufRaw.baseAddress, iov_len: bufRaw.count)
                msg.msg_iov = withUnsafeMutablePointer(to: &iov) { $0 }
                msg.msg_iovlen = 1
                let received = recvmsg(fd, &msg, 0)
                guard received > 0 else { return received }

                // Swift does not import `CMSG_FIRSTHDR`/`CMSG_NXTHDR`/`CMSG_DATA`, so walk the
                // chain by hand using the Darwin layout (`sizeof(cmsghdr) == 12`,
                // `CMSG_DATA` at offset 12, `CMSG_SPACE(n)` aligned to 4).
                let align = MemoryLayout<UInt32>.size
                var offset = 0
                let total = Int(msg.msg_controllen)
                while offset + MemoryLayout<cmsghdr>.size <= total {
                    let base = UnsafeRawPointer(ctrlRaw.baseAddress!) + offset
                    let header = base.assumingMemoryBound(to: cmsghdr.self)
                    let len = Int(header.pointee.cmsg_len)
                    // A zero/short length would spin forever on a malformed chain.
                    guard len >= MemoryLayout<cmsghdr>.size, offset + len <= total else { break }
                    if header.pointee.cmsg_level == IPPROTO_IP,
                       header.pointee.cmsg_type == IP_RECVDSTADDR {
                        var landed = in_addr()
                        memcpy(&landed,
                               base + MemoryLayout<cmsghdr>.size,
                               MemoryLayout<in_addr>.size)
                        var nameBuf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
                        if inet_ntop(AF_INET, &landed, &nameBuf,
                                     socklen_t(INET_ADDRSTRLEN)) != nil {
                            replyDestination = String(cString: nameBuf)
                        }
                    }
                    offset += (len + align - 1) & ~(align - 1)
                }
                return received
            }
        }
        guard n > 0 else { return false }

        let data = Data(buffer[0..<n])
        guard probe.validate(response: data) == .valid else { return false }

        return TUNProbeReplyGate.admits(boundAddress: boundAddress,
                                        replyDestination: replyDestination)
    }

    /// The IPv4 address configured on `interface`, or nil when it has none. Uses `getifaddrs`
    /// so no process is forked on a path that can run every few seconds.
    nonisolated static func ipv4Address(ofInterface name: String) -> String? {
        var head: UnsafeMutablePointer<ifaddrs>? = nil
        guard getifaddrs(&head) == 0, let first = head else { return nil }
        defer { freeifaddrs(head) }

        var cursor: UnsafeMutablePointer<ifaddrs>? = first
        while let cur = cursor {
            defer { cursor = cur.pointee.ifa_next }
            guard let sa = cur.pointee.ifa_addr,
                  sa.pointee.sa_family == UInt8(AF_INET) else { continue }
            guard String(cString: cur.pointee.ifa_name) == name else { continue }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            let rc = getnameinfo(sa, socklen_t(sa.pointee.sa_len),
                                 &host, socklen_t(host.count),
                                 nil, 0, NI_NUMERICHOST)
            if rc == 0 { return String(cString: host) }
        }
        return nil
    }

    /// Run a single probe cycle and return the outcome of each attempt in order. The caller
    /// owns the sliding-window health state.
    ///
    /// Only a first-attempt success ends the cycle early. After a failure every remaining
    /// attempt runs, even past a later success, because a half-dead fd answers intermittently
    /// and the window needs that evidence.
    func runTUNDataPlaneProbeCycle(gateway: String,
                                   interface: String,
                                   delays: [TimeInterval] = [1, 1, 2, 2]) async -> [Bool] {
        var outcomes: [Bool] = []
        let firstOK = await probeTUNDataPlane(gateway: gateway, interface: interface)
        outcomes.append(firstOK)
        // An instant first-attempt reply is healthy — return in ~1 s without
        // paying the remaining 4 retries. Anything else (failure OR later success)
        // runs the rest of the cycle so a half-dead fd can be characterized.
        if firstOK { return outcomes }
        for delay in delays {
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            let ok = await probeTUNDataPlane(gateway: gateway, interface: interface)
            outcomes.append(ok)
            _ = ok
        }
        return outcomes
    }

    func refreshHelperVersion() {
        Task { @MainActor in if let v = await fetchHelperVersion() { self.helperVersion = v } }
    }

    /// Fetch the helper version over a fresh connection; the cached helper() proxy is
    /// unreliable. Returns nil if unreachable / timed out.
    func fetchHelperVersion(timeout: TimeInterval = 2.0) async -> String? {
        await withCheckedContinuation { (cont: CheckedContinuation<String?, Never>) in
            Task {
                let conn = NSXPCConnection(machServiceName: "com.clashhalo.helper", options: .privileged)
                conn.remoteObjectInterface = NSXPCInterface(with: HelperProtocol.self)
                conn.resume()
                let lock = NSLock(); var done = false
                let finish: (String?) -> Void = { v in
                    lock.lock(); defer { lock.unlock() }
                    if !done { done = true; cont.resume(returning: v); conn.invalidate() }
                }
                guard let proxy = conn.remoteObjectProxyWithErrorHandler({ _ in finish(nil) }) as? HelperProtocol else {
                    finish(nil); return
                }
                proxy.getVersion { v in finish(v.isEmpty ? nil : v) }
                DispatchQueue.global().asyncAfter(deadline: .now() + timeout) { finish(nil) }
            }
        }
    }

    /// Run a shell snippet with administrator privileges. When `prompt` is given, a native
    /// dialog explains the reason *before* the system password sheet, which cannot carry a
    /// custom body. Declining it must abort without elevating.
    static func runAdmin(_ shell: String, prompt: PrivilegedPromptContent? = nil) async -> Bool {
        if let prompt {
            let confirmed = await PrivilegedPrompt.confirm(prompt)
            guard confirmed else { return false }
        }

        let escapedShell = shell
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        let script = "do shell script \"\(escapedShell)\" with administrator privileges"

        return await withCheckedContinuation { cont in
            DispatchQueue.global().async {
                let p = Process()
                p.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
                p.arguments = ["-e", script]
                do { try p.run(); p.waitUntilExit(); cont.resume(returning: p.terminationStatus == 0) }
                catch { cont.resume(returning: false) }
            }
        }
    }

    @discardableResult
    func setGatewayMode(enabled: Bool) async -> Bool {
        if let ok = await XPCManager.shared.callGatewayMode(enabled: enabled) {
            return ok
        }
        return false
    }

    @discardableResult
    func setSystemProxy(enabled: Bool, port: Int) async -> Bool {
        if !enabled { return await disableSystemProxy(port: port) }
        // Use a fresh helper connection: the cached helper() proxy can silently drop these
        // calls. Both nil (unreachable / timed out) and an explicit false (partial write)
        // fall back to the local path. Do not shorten the timeout: that makes the local
        // fallback write the same SC store concurrently with a Helper that is still alive.
        if let ok = await XPCManager.shared.callSystemProxy(enabled: enabled, port: port), ok {
            return true
        }
        return await Self.setSystemProxyFallback(enabled: enabled, port: port)
    }

    /// 关闭本实例的系统代理。Helper 只覆盖当前在线的网卡，离线网卡上的残留
    /// 必须在这里补清，否则网卡重新接入时会指向无人监听的端口。
    private func disableSystemProxy(port: Int) async -> Bool {
        func remaining() async -> [String] {
            await Task.detached(priority: .userInitiated) { Self.clearableProxyServices(ourPort: port) }.value
        }
        guard !(await remaining()).isEmpty else { return true }
        let foreign = await Task.detached(priority: .userInitiated) { Self.systemProxyOwnedByOther(ourPort: port) }.value
        var helperOK = false
        if foreign {
            onLog?("系统代理正由其他代理应用使用，只清理本实例遗留的设置")
        } else {
            helperOK = await XPCManager.shared.callSystemProxy(enabled: false, port: port) == true
        }
        var left = await remaining()
        if left.isEmpty { return true }
        _ = await Self.applySystemProxyLocally(services: left, enabled: false, port: port)
        left = await remaining()
        if !left.isEmpty { onLog?("以下网络服务的代理设置未能关闭：\(left.joined(separator: "、"))") }
        return left.isEmpty || helperOK
    }

    // MARK: - System proxy: GUI-side application (Helper-free fallback + acceptance)

    private static func runNetworkSetup(_ args: [String], timeout: TimeInterval = 1.2) async -> Bool {
        await withCheckedContinuation { cont in
            DispatchQueue.global(qos: .userInitiated).async {
                let p = Process()
                p.executableURL = URL(fileURLWithPath: "/usr/sbin/networksetup")
                p.arguments = args
                p.standardOutput = Pipe(); p.standardError = Pipe()
                let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.global())
                timer.schedule(deadline: .now() + timeout)
                timer.setEventHandler { if p.isRunning { p.terminate() } }
                do {
                    try p.run()
                    timer.resume()
                    p.waitUntilExit()
                    timer.cancel()
                    cont.resume(returning: p.terminationStatus == 0)
                } catch {
                    timer.cancel()
                    cont.resume(returning: false)
                }
            }
        }
    }

    private static func runNetworkSetupOutput(_ args: [String], timeout: TimeInterval = 2.0) async -> String? {
        await withCheckedContinuation { cont in
            DispatchQueue.global(qos: .userInitiated).async {
                let p = Process()
                p.executableURL = URL(fileURLWithPath: "/usr/sbin/networksetup")
                p.arguments = args
                let pipe = Pipe(); p.standardOutput = pipe; p.standardError = Pipe()
                let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.global())
                timer.schedule(deadline: .now() + timeout)
                timer.setEventHandler { if p.isRunning { p.terminate() } }
                do {
                    try p.run()
                    timer.resume()
                    let data = pipe.fileHandleForReading.readDataToEndOfFile()
                    p.waitUntilExit()
                    timer.cancel()
                    cont.resume(returning: String(data: data, encoding: .utf8))
                } catch {
                    timer.cancel()
                    cont.resume(returning: nil)
                }
            }
        }
    }

    /// The exact service list the Helper would configure (shared `ProxyServicePlan`).
    /// `forceFresh` bypasses the plan's short cache.
    static func targetProxyServices(forceFresh: Bool = false) async -> [String] {
        await withCheckedContinuation { cont in
            DispatchQueue.global(qos: .userInitiated).async {
                cont.resume(returning: ProxyServicePlan.liveTargetServices(forceFresh: forceFresh))
            }
        }
    }

    /// Apply per-service with the same argv sequence and classification as the Helper's
    /// ProxyManager. Only `.full` counts as success.
    @discardableResult
    static func applySystemProxyLocally(services: [String], enabled: Bool, port: Int) async -> SystemProxyApplyOutcome {
        guard !services.isEmpty else { return .failed }
        // Stop the sequence at the first failure for the service.
        func applyAll(_ commands: [[String]]) async -> Bool {
            for cmd in commands {
                if !(await runNetworkSetup(cmd)) { return false }
            }
            return true
        }
        var okList: [String] = []
        var failedList: [String] = []
        for svc in services {
            let ok: Bool
            if enabled {
                // `-*proxy` writes host/port but does not reliably flip the enable bit on every
                // macOS build, so always follow with `-*proxystate on` (as the Helper does).
                ok = await applyAll([
                    ["-setwebproxy", svc, "127.0.0.1", "\(port)"],
                    ["-setsecurewebproxy", svc, "127.0.0.1", "\(port)"],
                    ["-setsocksfirewallproxy", svc, "127.0.0.1", "\(port)"],
                    ["-setproxybypassdomains", svc] + kProxyBypassDomains,
                    ["-setwebproxystate", svc, "on"],
                    ["-setsecurewebproxystate", svc, "on"],
                    ["-setsocksfirewallproxystate", svc, "on"],
                ])
            } else {
                ok = await applyAll([
                    ["-setwebproxystate", svc, "off"],
                    ["-setsecurewebproxystate", svc, "off"],
                    ["-setsocksfirewallproxystate", svc, "off"],
                ])
            }
            if ok { okList.append(svc) } else { failedList.append(svc) }
        }
        return ProxyServicePlan.classify(succeeded: okList, failed: failedList)
    }

    /// 非阻塞 TCP 回环监听探针的唯一实现。
    nonisolated private static func probeLoopbackTCP(port: Int, timeoutMs: Int32) -> Bool {
        guard port > 0, port <= 65535 else { return false }
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        let flags = fcntl(fd, F_GETFL, 0)
        guard flags >= 0 else { return false }
        _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = UInt16(port).bigEndian
        addr.sin_addr = in_addr(s_addr: INADDR_LOOPBACK.bigEndian)
        let rc = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                connect(fd, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        if rc == 0 { return true }
        guard errno == EINPROGRESS else { return false }
        var pfd = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
        guard poll(&pfd, 1, max(1, timeoutMs)) > 0 else { return false }
        var soErr: Int32 = 0
        var len = socklen_t(MemoryLayout<Int32>.size)
        getsockopt(fd, SOL_SOCKET, SO_ERROR, &soErr, &len)
        return soErr == 0
    }

    private static func loopbackListenerAlive(port: Int) -> Bool {
        probeLoopbackTCP(port: port, timeoutMs: 500)
    }

    /// Set/clear the macOS system HTTP/HTTPS/SOCKS proxy without the Helper. Must target the
    /// same services as the Helper (shared `ProxyServicePlan`). Writes run as the app user,
    /// with a single admin-escalation retry when they fail (non-admin account).
    static func setSystemProxyFallback(enabled: Bool, port: Int) async -> Bool {
        let services = await targetProxyServices()
        guard !services.isEmpty else {
            NSLog("[ClashHalo] setSystemProxyFallback: no target network services")
            return false
        }
        // 这里是 Helper 之后的最后写点：开启前必须确认 mixed-port 在监听，否则会把
        // 系统流量指进黑洞。
        if enabled {
            guard loopbackListenerAlive(port: port) else {
                NSLog("[ClashHalo] setSystemProxyFallback: 拒绝写系统代理 — 127.0.0.1:\(port) 无监听（内核未起或端口不符）")
                return false
            }
        }
        let outcome = await applySystemProxyLocally(services: services, enabled: enabled, port: port)
        if outcome.isSuccess { return true }

        let shell = adminShell(services: services, enabled: enabled, port: port)
        let escaped = shell.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
        let shellLine = "do shell script \"\(escaped)\" with administrator privileges"
        // 提权前先弹中文说明框。点「取消」或按 Esc 会让 osascript 以 error -128 退出，
        // 第二条 -e 的 do shell script 不会执行，因此不提权、不写任何东西。
        let action = enabled ? "开启" : "关闭"
        let dialogLine = "display dialog \"即将以管理员权限执行 networksetup，为所有目标网络服务\(action)系统代理（127.0.0.1:\(port)）。\\n此操作会修改系统网络配置；点「取消」则不提权，本次设置保持失败。\" buttons {\"取消\", \"继续\"} default button \"继续\" cancel button \"取消\" with icon caution"
        return await withCheckedContinuation { cont in
            DispatchQueue.global().async {
                let p = Process()
                p.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
                p.arguments = ["-e", dialogLine, "-e", shellLine]
                do { try p.run(); p.waitUntilExit(); cont.resume(returning: p.terminationStatus == 0) }
                catch { cont.resume(returning: false) }
            }
        }
    }

    /// Helper 缺席时，退出清理用的**同步**本地关系统代理。整体限时 ~3s，退出不能挂住；
    /// **不弹管理员授权**，因为退出时无人可点。超时返回 false，但后台的 off 命令会继续
    /// 尽力完成。不依赖 MainActor，可从任意线程（含信号处理路径）调用。
    nonisolated static func clearSystemProxyLocalSync(port: Int) -> Bool {
        final class Outcome { var ok = false }
        let outcome = Outcome()
        let sema = DispatchSemaphore(value: 0)
        DispatchQueue.global(qos: .userInitiated).async {
            defer { sema.signal() }
            let targetServices = clearableProxyServices(ourPort: port)
            guard !targetServices.isEmpty else { outcome.ok = true; return }
            let deadline = Date().addingTimeInterval(2.5)
            var allOK = true
            for svc in targetServices {
                for cmd in [["-setwebproxystate", svc, "off"],
                            ["-setsecurewebproxystate", svc, "off"],
                            ["-setsocksfirewallproxystate", svc, "off"]] {
                    let remaining = deadline.timeIntervalSinceNow
                    guard remaining > 0 else { outcome.ok = false; return }
                    if !Self.runNetworkSetupSync(cmd, timeout: min(1.0, remaining)) {
                        allOK = false
                    }
                }
            }
            outcome.ok = allOK
        }
        guard sema.wait(timeout: .now() + 3.0) == .success else { return false }
        return outcome.ok
    }

    private static func runNetworkSetupSync(_ args: [String], timeout: TimeInterval) -> Bool {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/sbin/networksetup")
        p.arguments = args
        p.standardOutput = Pipe(); p.standardError = Pipe()
        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.global())
        timer.schedule(deadline: .now() + timeout)
        timer.setEventHandler { if p.isRunning { p.terminate() } }
        do {
            try p.run()
            timer.resume()
            p.waitUntilExit()
            timer.cancel()
            return p.terminationStatus == 0
        } catch {
            timer.cancel()
            return false
        }
    }

    /// The admin-escalation script. Services and bypass entries must be single-quoted: bare
    /// `*.local` is a shell glob that would expand against the CWD. A partial pass must
    /// still exit as a failure.
    private static func adminShell(services: [String], enabled: Bool, port: Int) -> String {
        func sh(_ s: String) -> String { "'\(s.replacingOccurrences(of: "'", with: "'\\''"))'" }
        let svcList = services.map(sh).joined(separator: " ")
        if enabled {
            let bypass = kProxyBypassDomains.map(sh).joined(separator: " ")
            return """
            applied=0; total=0
            for svc in \(svcList); do
                total=$((total+1))
                svc_ok=1
                networksetup -setwebproxy "$svc" 127.0.0.1 \(port) 2>/dev/null || svc_ok=0
                networksetup -setsecurewebproxy "$svc" 127.0.0.1 \(port) 2>/dev/null || svc_ok=0
                networksetup -setsocksfirewallproxy "$svc" 127.0.0.1 \(port) 2>/dev/null || svc_ok=0
                networksetup -setproxybypassdomains "$svc" \(bypass) 2>/dev/null || svc_ok=0
                networksetup -setwebproxystate "$svc" on 2>/dev/null || svc_ok=0
                networksetup -setsecurewebproxystate "$svc" on 2>/dev/null || svc_ok=0
                networksetup -setsocksfirewallproxystate "$svc" on 2>/dev/null || svc_ok=0
                if [ "$svc_ok" = 1 ]; then applied=$((applied+1)); fi
            done
            [ "$applied" -eq "$total" ]
            """
        }
        return """
        applied=0; total=0
        for svc in \(svcList); do
            total=$((total+1))
            svc_ok=1
            networksetup -setwebproxystate "$svc" off 2>/dev/null || svc_ok=0
            networksetup -setsecurewebproxystate "$svc" off 2>/dev/null || svc_ok=0
            networksetup -setsocksfirewallproxystate "$svc" off 2>/dev/null || svc_ok=0
            if [ "$svc_ok" = 1 ]; then applied=$((applied+1)); fi
        done
        [ "$applied" -eq "$total" ]
        """
    }

    /// Post-apply readback: confirm for every target service that HTTP/HTTPS/SOCKS are enabled
    /// and point at 127.0.0.1 and this mixed-port. The merged SCDynamicStore view only
    /// reflects the primary service.
    static func verifySystemProxyCoverage(port: Int) async -> (targets: [String], configured: [String], missing: [String]) {
        // Diagnostic path: must not inherit the write path's cache.
        let services = await targetProxyServices(forceFresh: true)
        var configured: [String] = []
        var missing: [String] = []
        for svc in services {
            var svcOK = true
            for cmd in ["-getwebproxy", "-getsecurewebproxy", "-getsocksfirewallproxy"] {
                guard let out = await runNetworkSetupOutput([cmd, svc]) else { svcOK = false; break }
                let parsed = ProxyServicePlan.parseGetProxyOutput(out)
                if !parsed.enabled || parsed.host != "127.0.0.1" || parsed.port != port {
                    svcOK = false
                    break
                }
            }
            if svcOK { configured.append(svc) } else { missing.append(svc) }
        }
        return (services, configured, missing)
    }

    /// TCP-connect probe to 127.0.0.1:<port>, required before the system proxy may point at
    /// the mixed-port: macOS does not fall back to direct when a configured proxy port is dead.
    ///
    /// Non-blocking connect + `poll`, because a blocking `connect()` is not bounded by
    /// `SO_SNDTIMEO` on macOS and this sits on the MainActor toggle path.
    static func isLocalPortListening(_ port: Int, timeout: TimeInterval = 1.5) async -> Bool {
        guard port > 0 else { return false }
        let timeoutMs = Int32(max(1, timeout * 1000))
        return await withCheckedContinuation { cont in
            DispatchQueue.global(qos: .userInitiated).async {
                cont.resume(returning: Self.probeLoopbackTCP(port: port, timeoutMs: timeoutMs))
            }
        }
    }

    private var rcfCacheMtime: Date?
    private var rcfCache: [String: Any]?

    /// 外部事务写者（端口转发、配置回滚等）的统一 config.yaml 写盘入口，不得绕过它直接写盘。
    @discardableResult
    func writeConfigFile(_ text: String, writer: String = #function) -> Bool {
        writeConfig(text, to: configFilePath, writer: writer)
    }

    /// Single choke point for every config.yaml write: atomic replace, 0600 and an audit entry.
    /// The file carries subscription secrets in plain text, so 0600 must hold for every writer.
    @discardableResult
    private func writeConfig(_ text: String, to path: String, writer: String = #function) -> Bool {
        // Audit at *flattened* granularity: at top level a block renders as "(block)" on
        // both sides, so a real change inside it would be logged as "(no changes)".
        let before = (try? String(contentsOfFile: path, encoding: .utf8))
            .map(ConfigWriteAudit.flattenedScalars(in:))
        // 写盘失败必须能上报，否则界面显示成功，重载后行为却回退。
        var writeFailed = false
        do {
            try text.write(toFile: path, atomically: true, encoding: .utf8)
        } catch {
            writeFailed = true
            onLog?("写入配置文件失败（\(path)）：\(error.localizedDescription)")
        }
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: path)
        let after = ConfigWriteAudit.flattenedScalars(in: text)
        if writeFailed {
            // 写盘失败时绝不能把这笔改动记成“已发生”。
            ConfigWriteAudit.record(writer: writer, path: path, changes: ["(write failed — disk unchanged)"])
        } else if let before {
            ConfigWriteAudit.record(
                writer: writer,
                path: path,
                changes: ConfigWriteAudit.changes(from: before, to: after)
            )
        } else {
            ConfigWriteAudit.record(
                writer: writer,
                path: path,
                changes: ["(created with \(after.count) top-level keys)"]
            )
        }
        return !writeFailed
    }

    func readConfigFile() -> [String: Any]? {
        // Several paths call this repeatedly; the mtime cache avoids a full line scan
        // when the file has not changed.
        let fm = FileManager.default
        if let attrs = try? fm.attributesOfItem(atPath: configFilePath),
           let mtime = attrs[.modificationDate] as? Date {
            if rcfCacheMtime == mtime, let cached = rcfCache {
                return cached
            }
            rcfCacheMtime = mtime
        }

        guard let text = try? String(contentsOfFile: configFilePath, encoding: .utf8) else { return nil }
        let result = YamlConfigBlocks.parse(text)
        rcfCache = result
        return result
    }
}

// MARK: - TunnelDNSLedger 生产适配器

/// `SystemDNSDriving` 的生产实现，DNS 记账链路里**唯一**碰真实系统状态的地方。
/// 放在这里是为了让 TunnelDNSLedger 保持无系统依赖，测试可以单独编译它。
struct EngineControlDNSDriver: SystemDNSDriving {
    func currentDNS(service: String?) async -> [String]? {
        await EngineControl.currentSystemDNS(service: service)
    }
    @discardableResult
    func applyDNS(_ servers: [String], service: String?) async -> Bool {
        await EngineControl.applySystemDNS(servers, service: service)
    }
    func defaultService() async -> String? {
        await EngineControl.defaultNetworkService()
    }
}
