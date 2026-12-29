import Foundation
import Combine
import SwiftUI
import Network
import SystemConfiguration

@MainActor final class EngineControl: ObservableObject {
    /// reload 前通知。整份 reload 会拆掉再建 utun，而引擎层不知道 App 那边的
    /// 「接口丢失免签窗口」；由 App 注入，避免 EngineControl 反向依赖 AppModel。
    var onWillReload: (() -> Void)?

    static let shared = EngineControl()
    /// Expected version of the installed helper. When the running helper reports a
    /// different version the app auto-reinstalls it (new binary = new permissions fix).
    static let kExpectedHelperVersion = kSharedHelperVersion
    let api = MihomoClient.shared

    @Published var present = false
    @Published var uptimeSec: Int64 = 0
    @Published var engineVersion = "?"
    @Published var helperVersion = "?"
    @Published var isRoot = false          // helper is installed
    @Published var runningAsRoot = false   // current process was started via helper
    /// A kernel-lifecycle operation (toggle TUN/engine, restart, activate) is in
    /// progress. UI entry points guard on this to prevent interleaving the long
    /// multi-await flows (e.g. TUN root-switch) with another start/stop/swap.
    /// Clearing it also clears `busyStep` so a stale progress line can never
    /// survive into the next (possibly background self-heal) busy episode.
    @Published var isBusy = false {
        didSet { if !isBusy { busyStep = nil } }
    }

    /// Human-readable current step of the in-flight busy operation, surfaced as
    /// a persistent banner in the main content. Seeded by `withEngineBusy` and
    /// refined by progress (`.info`) toasts; auto-cleared when `isBusy` falls
    /// (see the didSet above), so its lifecycle is inseparable from `isBusy`.
    @Published var busyStep: String?

    /// True when the helper is installed and reachable but reports a version
    /// below the one this app expects — i.e. a forced upgrade is pending. Single
    /// source for the settings action and the sidebar attention badge.
    /// F13：与 checkAndUpgradeHelperIfNeeded 同口径——仅旧于预期才算待更新，
    /// 装着更新版 Helper 时不再亮「需更新」徽标（旧 `!=` 会误报）。
    var helperNeedsUpdate: Bool {
        isRoot && helperVersion != "?" && !helperVersion.isEmpty
            && helperVersion.localizedStandardCompare(Self.kExpectedHelperVersion) == .orderedAscending
    }
    private var userProcess: Process?

    /// Injected log sink (set by AppModel) — avoids referencing AppModel here.
    /// 最近一次 `PATCH /configs` 的失败原因（成功即清空）。
    var lastPatchError: String?
    /// 用户模式内核进程（只读镜像，供诊断日志取 pid / 存活状态）。
    var userKernelProcess: Process? { userProcess }
    var onLog: ((String) -> Void)?
    /// 内核进程退出时回调（用户模式由 `terminationHandler` 驱动）。
    ///
    /// 现场报告（1.6.0）：内核自己退出，App 侧**一行日志都没有**，用户只看到
    /// 「网页打不开」，53 秒后 DNS 才被回滚。全仓此前没有任何一处监听内核退出
    /// （`terminationHandler`/`waitpid`/`SIGCHLD` 零命中），所以「内核什么时候
    /// 死的、退出码是什么、最后说了什么」这些现场根本不存在。这个回调就是补上
    /// 这条证据链：App 收到后立刻记日志并触发一次 `reconnect()`（1s 级回滚 DNS）。
    var onKernelExit: ((String) -> Void)?
    /// 根模式内核日志（Helper 写入），App 只读。
    static let rootKernelLogPath = "/Library/Logs/ClashHalo/mihomo-root.log"

    /// Optional redactor for secrets that land in on-disk YAML (auth keys, …).
    /// Applied only when the caller asks for a *display* copy; the live file
    /// keeps the real value for the kernel. Default is identity.
    var redactSecretsForDisplay: ((String) -> String)?

    private let appSupport = NSHomeDirectory() + "/Library/Application Support/ClashHalo"
    /// Config file the running mihomo reads (`mihomo -d <appSupport>` → config.yaml).
    /// Used as the source of truth for controller endpoint discovery (B1).
    var configFilePath: String { appSupport + "/config.yaml" }
    private var binDir: String { appSupport + "/bin" }
    private var kernelPath: String { binDir + "/mihomo" }
    private let plistPath = NSHomeDirectory() + "/Library/LaunchAgents/com.clashhalo.mihomo.plist"
    private let rootPlistPath = "/Library/LaunchDaemons/com.clashhalo.mihomo.plist"
    private var legacyAppSupport: String { NSHomeDirectory() + "/Library/Application Support/ClashPow" }

    init() {
        // Helper state changes only on install / uninstall / upgrade, yet this
        // poll ran every 5 s forever. Each tick is a fresh privileged XPC
        // connection, and the helper authenticates every one by building a
        // SecStaticCode over the whole app bundle — measured on a 4-day session:
        // 60,320 handshakes, 60,446 signature validations, and a 24 MB helper log
        // whose top five lines were all this poll. None of it observed anything.
        //
        // 60 s keeps the UI's helper indicator honest at 1/12th the cost. The
        // paths that actually need a fresh answer — every privileged operation —
        // call `verifyConnectivity()` directly and are unaffected.
        Timer.scheduledTimer(withTimeInterval: 60.0, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.pollStatus() }
        }
    }

    func pollStatus() {
        // B3/B4: isRoot now means "helper installed AND reachable", verified by an
        // actual XPC handshake — not merely the plist existing on disk.
        Task { @MainActor in
            // While an engine operation is in flight, isRoot is owned by that
            // flow (it installs/upgrades the helper and re-verifies); a tick
            // landing mid-flow must not flip it from underneath — a transient
            // handshake failure here used to cost an extra admin prompt during
            // TUN enable. The flow's own completion paths re-sync the flags.
            guard !isBusy else { return }
            let active = await XPCManager.shared.verifyConnectivity()
            if isRoot != active { isRoot = active }

            // Sync runningAsRoot on app restart: if helper is active and mihomo is
            // reachable but the flag is false, check the actual process owner so the
            // UI reflects reality without requiring a TUN toggle to fix the state.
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
    /// Matching the executable path avoids mistaking another client's mihomo for
    /// ours (the old `pgrep -u root -x mihomo` did exactly that).
    func syncRunningAsRootIfNeeded() async {
        guard !runningAsRoot else { return }
        let isRootOwned = await Self.managedKernels(at: kernelPath).contains(where: { $0.root })
        if isRootOwned { runningAsRoot = true }
    }

    /// Ensure the mihomo binary and configuration directory are set up.
    ///
    /// Returns the secret `hardenControllerConfig()` just replaced, if any —
    /// see that function's doc for why the caller needs it.
    @discardableResult
    func ensureInstalled() -> String? {
        let fm = FileManager.default
        migrateLegacyAppSupportIfNeeded()
        try? fm.createDirectory(atPath: appSupport, withIntermediateDirectories: true)
        try? fm.createDirectory(atPath: binDir, withIntermediateDirectories: true)
        
        // Setup initial bin if missing: prefer the bundled binary, else fall back
        // to a kernel the user already downloaded under kernels/ (B2 — avoids the
        // split where kernels/<tag>/mihomo exists but bin/mihomo stays empty).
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
        
        // Initial config if missing
        let configPath = appSupport + "/config.yaml"
        if !fm.fileExists(atPath: configPath) {
            // 控制面默认端口统一 9092（P1-9）：与 MihomoClient 的
            // @AppStorage("mihomo.port") 默认值、hardenControllerConfig 的缺键
            // 兜底三处对齐。不用 9090 的原因：9090 是 Clash 生态事实标准端口
            // （ClashX/Verge 等），fresh install 撞端口会让控制面起不来；9092
            // 是本应用私有默认。实际控制器地址仍以 applyController 从 config.yaml
            // 发现为准（AGENTS.md：不要硬编码 127.0.0.1:9092）。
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

        // Bundled geodata setup（含坏文件自愈，见 `installGeoAssets`）
        installGeoAssets()

        // Panel: seed the kernel's external-ui dir with the bundled zashboard
        // dist so http://127.0.0.1:<port>/ui/zashboard/ works from the very
        // first launch — offline, without waiting for the kernel to download
        // external-ui-url. Kernel-side downloads only fill the dir when it is
        // missing, so this stays compatible with that mechanism. (The app-side
        // probe in openZashboard covers Debug builds where no dist is bundled.)
        if let src = Bundle.main.url(forResource: "zashboard", withExtension: nil, subdirectory: "Panels"),
           fm.fileExists(atPath: src.path) {
            let dst = appSupport + "/ui/zashboard"
            if !fm.fileExists(atPath: dst) {
                try? fm.createDirectory(atPath: appSupport + "/ui", withIntermediateDirectories: true)
                try? fm.copyItem(atPath: src.path, toPath: dst)
            }
        }

        // These four each read, line-scan and rewrite the whole config — four full
        // read/parse/write cycles of a multi-KB file on the main thread during
        // launch. They are all idempotent and almost always no-ops after the
        // first run, so skip the work entirely when the file is already
        // normalized: one read decides it, instead of four read+write passes.
        var replacedSecret: String?
        if configNeedsNormalizing() {
            replacedSecret = hardenControllerConfig()
            normalizeGeoxURL()
            forceTUNDisabled()   // TUN is runtime-only (root) — never auto-enable from disk
            injectMemoryOptimization()
        }
        return replacedSecret
    }

    /// Cheap single-read precondition for the launch-time config normalizers.
    /// Returns false only when every invariant they enforce already holds, which
    /// is the steady state after the first launch.
    /// 已知必然 404 的 MMDB 源（`Loyalsoldier/v2ray-rules-dat` 不发布 mmdb）。
    /// `normalizeGeoxURL` 修它，`configNeedsNormalizing` 检查它，两处共用一份常量。
    static let brokenGeoxMMDB = "Loyalsoldier/v2ray-rules-dat@release/country.mmdb"

    private func configNeedsNormalizing() -> Bool {
        guard let text = try? String(contentsOfFile: configFilePath, encoding: .utf8) else {
            return true   // unreadable: let the normalizers deal with it
        }
        // Any of these means at least one normalizer has work to do.
        if text.contains("geodata.kelee.one") { return true }
        // 2026-11-27：`normalizeGeoxURL` 一直在修这条必然 404 的 MMDB 源，但
        // 这个前置门从不检查它 —— 于是线上 config.yaml 至今指着一个 404 的
        // country.mmdb，每次 `-t` 都要下载、每次失败都让整份写入被回滚。
        // 修的病与检查的病必须是同一个，否则"已经修好了"永远不成立。
        if text.contains(Self.brokenGeoxMMDB) { return true }
        if !text.contains("geodata-mode") { return true }
        if !text.contains("geodata-loader") { return true }

        var hasController = false, hasOwnSecret = false, tunDisabled = false
        var inTun = false, dnsHasSize = false, dnsHasCacheAlg = false, inDns = false
        for raw in text.split(separator: "\n", omittingEmptySubsequences: false) {
            let line = String(raw)
            if !line.hasPrefix(" ") && !line.hasPrefix("\t") {
                inTun = line.hasPrefix("tun:")
                inDns = line.hasPrefix("dns:")
                if line.hasPrefix("external-controller:") {
                    hasController = line.contains("127.0.0.1:")
                }
                if line.hasPrefix("secret:") {
                    let v = line.dropFirst("secret:".count)
                        .trimmingCharacters(in: .whitespaces)
                        .trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))
                    // Must mirror hardenControllerConfig's replace condition, or a
                    // secret it would leave alone still reports "needs normalizing"
                    // and re-runs the whole read/rewrite pass on every launch.
                    hasOwnSecret = !Self.isReplaceableSecret(v)
                }
                continue
            }
            let t = line.trimmingCharacters(in: .whitespaces)
            if inTun, t.hasPrefix("enable:") { tunDisabled = t.contains("false") }
            if inDns, t.hasPrefix("size:") { dnsHasSize = true }
            if inDns, t.hasPrefix("cache-algorithm:") { dnsHasCacheAlg = true }
        }
        return !(hasController && hasOwnSecret && tunDisabled && dnsHasSize && dnsHasCacheAlg)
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

    /// Force `tun.enable: false` in the on-disk config. TUN requires root and must
    /// only ever be turned on through `toggleTUN` (which performs the user→root
    /// kernel switch). If the persisted config carries `tun.enable: true`, a plain
    /// `ensureRunning` start — which is usually user-mode — brings TUN up without
    /// privilege: the utun device can't be created, traffic is black-holed, and the
    /// kernel is left half-dead. Editing only the `enable:` scalar inside the `tun:`
    /// block keeps the rest of the user's TUN settings (stack/dns-hijack/...) intact.
    func forceTUNDisabled(writer: String = #function) { setTunEnabled(false, writer: writer) }

    /// Set `tun.enable` on disk to a specific value (editing only the `enable:`
    /// scalar inside the `tun:` block). Used by `forceTUNDisabled()` at launch, and
    /// to *preserve* the current runtime TUN state across a config reload (a reload
    /// re-reads the file, so without this a reload would drop a running root TUN).
    func setTunEnabled(_ on: Bool, writer: String = #function) {
        let path = configFilePath
        guard let text = try? String(contentsOfFile: path, encoding: .utf8) else { return }
        let next = Self.applyingTunEnabled(on, to: text)
        if next != text { writeConfig(next, to: path, writer: writer) }
    }

    /// 纯文本版 `setTunEnabled`：只返回改好的内容，不碰磁盘。
    ///
    /// 抽出来的唯一理由，是让持久化事务能**先校验候选内容、再落盘**。事务若另
    /// 写一套编辑器，校验的是一份内容、写下去的是另一份 —— 那等于没校验。
    static func applyingTunEnabled(_ on: Bool, to text: String) -> String {
        var lines = text.components(separatedBy: "\n")
        var inTun = false
        for i in lines.indices {
            let line = lines[i]
            // Top-level key (no leading whitespace) ends the previous block.
            if !line.hasPrefix(" ") && !line.hasPrefix("\t") {
                inTun = line.hasPrefix("tun:")
                continue
            }
            guard inTun else { continue }
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("enable:") {
                let indent = String(line.prefix(while: { $0 == " " || $0 == "\t" }))
                lines[i] = "\(indent)enable: \(on)"
                inTun = false   // only the first enable: under tun:
            }
        }
        return lines.joined(separator: "\n")
    }

    /// Read the `tun.device` pin currently on disk, if any (line scan, same
    /// conventions as `setTunEnabled`). Profiles don't carry the pin, so
    /// `setConfig` captures it before overwriting the file and feeds it back
    /// through `persistTunState` when a reload has to keep TUN alive.
    func tunDevicePin() -> String? {
        guard let text = try? String(contentsOfFile: configFilePath, encoding: .utf8) else { return nil }
        // 与全项目共用同一套行扫描/标量口径（引号、行尾注释）：
        // YamlScalar.nestedScalar 有独立回归套件 tundevicepin-tests。
        return YamlScalar.nestedScalar(in: text, block: "tun", key: "device")
    }

    /// Combined size of both kernel stdout/stderr sinks. The log-storm
    /// watchdog samples this on a fixed cadence and reacts to the growth
    /// rate — an error loop inside the kernel is the one symptom that cannot
    /// be faked by a healthy-looking control API or route table.
    func kernelLogBytes() -> Int64 {
        var total: Int64 = 0
        for path in ["/Library/Logs/ClashHalo/mihomo-root.log", appSupport + "/mihomo-user.log"] {
            if let size = try? FileManager.default.attributesOfItem(atPath: path)[.size] as? Int64 {
                total += size
            }
        }
        return total
    }

    /// Persist the runtime TUN state ahead of anything that makes the kernel
    /// re-read `config.yaml` — a reload (`PUT /configs?force=true`) or a restart.
    ///
    /// `enable` and `device` have to move together, and forgetting the second
    /// half is not a cosmetic slip. A reload that restores `tun.enable` without
    /// the pinned name brings the tunnel back on a *kernel-assigned* utun; with
    /// the pin active `NetScanner.mihomoTunInterface()` accepts only
    /// `kPinnedTunDevice`, so the restored TUN reads as absent, the health check
    /// calls it "TUN 接口丢失" and tears the whole tunnel down — dropping every
    /// live connection. Observed in the wild as a 10–30 s teardown/re-enable
    /// loop whenever a Gateway apply reloaded the kernel behind a running TUN.
    ///
    /// Every reload path must call this instead of `setTunEnabled` on its own.
    /// The device is only written when enabling: a disable leaves the key alone
    /// so the pin survives for the next enable (only `disableTunDevicePin`, the
    /// deliberate give-up, clears it).
    func persistTunState(enabled: Bool, device: String?, writer: String = #function) {
        setTunEnabled(enabled, writer: writer)
        if enabled { _ = setTunDevice(device, writer: writer) }
    }

    /// 同上，但把 `tun.device` 的写盘结果交给调用方（P1-6）。
    /// 只有 `AppModel.persistTunStateForReload` 需要这个反馈。
    @discardableResult
    func persistTunStateReporting(_ enabled: Bool, device: String?, writer: String = #function) -> Bool {
        setTunEnabled(enabled, writer: writer)
        return enabled ? setTunDevice(device, writer: writer) : true
    }

    /// Write (or clear) `tun.device` on disk so a kernel that starts from the file
    /// takes the same utun name the runtime PATCH asks for.
    ///
    /// TUN is normally a runtime-only PATCH, but the root bring-up path
    /// deliberately persists `tun.enable` and restarts (see `applyTUNState`), and
    /// that start reads the file — not the PATCH. Without the name here, a
    /// PATCH-started TUN and a restart-started TUN would land on different
    /// interfaces, which is exactly the ambiguity the pin exists to remove.
    /// `nil` deletes the key: the fallback path must leave the kernel free to
    /// assign a name again, not merely stop mentioning one.
    ///
    /// P1-6：返回是否真的写成功。旧实现读失败用 `try?` 静默返回，用户以为设备名
    /// 改了、实际内核重载后会自己挑一个 utun 名，而健康巡检按 pin 住的旧名字判
    /// “接口丢失”并把整条隧道拆掉。失败必须能上浮到 UI。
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
    /// 与 `applyingTunEnabled` 同一口径，供事务在内存里合成候选内容。
    static func applyingTunDevice(_ name: String?, to text: String) -> String {
        var lines = text.components(separatedBy: "\n")
        var inTun = false, changed = false, tunIdx = -1
        var i = 0
        while i < lines.count {
            let line = lines[i]
            if !line.hasPrefix(" ") && !line.hasPrefix("\t") {
                inTun = line.hasPrefix("tun:")
                if inTun { tunIdx = i }
                i += 1
                continue
            }
            guard inTun, line.trimmingCharacters(in: .whitespaces).hasPrefix("device:") else {
                i += 1
                continue
            }
            if let name {
                let indent = String(line.prefix(while: { $0 == " " || $0 == "\t" }))
                let want = "\(indent)device: \(name)"
                if line != want { lines[i] = want; changed = true }
                i += 1
            } else {
                lines.remove(at: i); changed = true
            }
            inTun = false   // only the first device: under tun:
        }
        // No `device:` under `tun:` yet — insert one when a name is wanted.
        if let name, !changed, tunIdx >= 0,
           !lines.contains(where: { $0.trimmingCharacters(in: .whitespaces) == "device: \(name)" }) {
            lines.insert("  device: \(name)", at: tunIdx + 1)
            changed = true
        }
        return lines.joined(separator: "\n")
    }

    // MARK: - DNS resolver interface pins (config.yaml editing)

    /// Every `<address>#<utunN>` resolver binding in the on-disk config.
    ///
    /// mihomo's `server#interface` form is the only way to dial a peer's resolver
    /// over the peer's own tunnel once TUN has pinned egress to the physical NIC,
    /// so these pins are load-bearing — and they name an interface whose index the
    /// kernel may hand out differently after any reboot. Read-only; see
    /// `rebindDNSResolvers` for the repair.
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

    /// Repoint `<address>#<utunN>` pins at the interfaces in `map` (resolver →
    /// interface). Returns the number of pins rewritten; 0 means nothing to do.
    /// Callers own backup/validate/reload — this only edits the text.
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

    /// `<IPv4 address>#<utunN>`. Deliberately narrow: only utun pins rot with
    /// interface renumbering, and only addresses can be re-pinned without knowing
    /// the peer's naming scheme.
    private static let resolverPinPattern = try! NSRegularExpression(
        pattern: #"(\d{1,3}(?:\.\d{1,3}){3})#(utun\d+)"#
    )

    /// Set/insert top-level scalar keys in the on-disk config (bool/int/string).
    /// For load-time-only settings (geodata-*, unified-delay, keep-alive…) that
    /// mihomo silently ignores on a runtime `/configs` PATCH — write + reload instead.
    /// CFG-3：返回写盘是否成功（读失败/写失败都返回 false）。调用方必须把失败
    /// 上浮，否则磁盘满/权限坏时设置页会弹「配置已更新」而磁盘纹丝不动。
    @discardableResult
    func setTopLevelScalars(_ kv: [String: Any], writer: String = #function) -> Bool {
        let path = configFilePath
        guard let text = try? String(contentsOfFile: path, encoding: .utf8) else { return false }
        return writeConfig(Self.applyingScalars(kv, to: text), to: path, writer: writer)
    }

    /// 纯文本版 `setTopLevelScalars`：把标量/一层嵌套块渲染进 YAML 文本。
    /// 抽出来给持久化事务做「候选内容预校验」用（见 `composedConfig`）。
    static func applyingScalars(_ kv: [String: Any], to text: String) -> String {
        YamlScalar.applyingScalars(kv, to: text)
    }

    /// 事务用的候选内容：把这笔写入和运行态 TUN 状态一次渲染到内存，**不落盘**。
    ///
    /// 顺序与 `patchPersistentTransactionalBody` 的旧流程一致（先是调用方的
    /// overrides，再是 `persistTunStateForReload` 的 tun 状态），差别是结果既
    /// 用于校验也用于落盘 —— 同一个字符串，就不存在"校验 A、写 B"。
    /// 读不到文件时返回 nil：没有原文就没有候选，调用方必须放弃这笔写入。
    func composedConfig(applying overrides: [String: Any],
                        tunEnabled: Bool,
                        tunDevice: String?) -> String? {
        guard let text = try? String(contentsOfFile: configFilePath, encoding: .utf8) else { return nil }
        var next = Self.applyingScalars(overrides, to: text)
        next = Self.applyingTunEnabled(tunEnabled, to: next)
        // 与 persistTunState 同样的口径：只有开启时才写 device pin，
        // 关闭时保留 pin 供下一次开启复用。
        if tunEnabled, let tunDevice {
            next = Self.applyingTunDevice(tunDevice, to: next)
        }
        return next
    }

    /// Quote a string scalar when the raw text would not survive a round-trip
    /// through YAML as a plain scalar. The motivating case is Gateway’s
    /// `bind-address: "*"` — a bare `*` starts an alias
    /// node, which is a **parse error**, so every Gateway apply wrote an
    /// unparseable config.yaml and the reload (then every kernel restart)
    /// failed.
    ///
    /// Implementation lives in `YamlScalar.quoteIfNeeded` so the base64
    /// subscription renderer can share it without dragging this file's
    /// SystemConfiguration/XPC dependencies into a pure-logic test target.
    static func quoteYAMLScalarIfNeeded(_ s: String) -> String {
        YamlScalar.quoteIfNeeded(s)
    }

    static func applyingNestedScalars(parent: String, kv: [String: Any], in lines: inout [String]) {
        YamlScalar.applyingNestedScalars(parent: parent, kv: kv, in: &lines)
    }

    // MARK: - proxy-providers (config.yaml editing)

    /// 导入配置的块/flow/模板引用走统一解析，不再假设 2/4 空格缩进。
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

    /// 不注入/切换 TUN，不调用 setConfig 的整配置重置。调用方负责事务和内核确认。
    @discardableResult
    func persistProviderConfiguration(_ text: String) -> Bool {
        writeConfig(text, to: configFilePath, writer: "providerTransaction")
    }

    /// The BSD name of the current default-route interface (e.g. `en0`), or nil.
    ///
    /// 2026-10-14（审查低级项）：默认路由落在 utun 上时，旧实现**硬编码偏好 en0**。
    /// 那是猜测，不是取证：本机实测 8 个 `en*` 接口全部 UP（en0…en8），用 USB 网卡
    /// 或雷电扩展坞时真正的上行是 en1/en5/en7。猜错的代价落在 DNS 链路上 ——
    /// `defaultNetworkService()` 用它反查服务名，pin 到一个并不承载流量的服务
    /// （如已断开的 Wi-Fi）上，重定向不生效、恢复也找错服务，正是「残留清不掉」
    /// 的一类成因。
    ///
    /// 改成先问 System Configuration 的权威答案：`State:/Network/Global/IPv4` 的
    /// `PrimaryInterface`（进程内 C API，**零 fork**，实测与 `route -n get default`
    /// 一致：en0 / Router 10.10.0.1）。只有它也指向 utun、或读不到、或那个接口
    /// 并非「UP 且有 IPv4 的物理接口」时，才回退到原有的物理接口扫描
    /// （保留 en0 偏好作为最后手段，健康机器上的行为与旧版完全一致）。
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

    /// The macOS network service name (e.g. "Wi-Fi"/"Ethernet") bound to the
    /// current default-route interface, or nil.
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

    /// Whether IP forwarding — the kernel side of Gateway mode — is already on
    /// for both address families.
    ///
    /// `sysctlbyname` reads these without privilege and without a fork, which is
    /// the whole point: the 30 s Gateway health check used to answer this
    /// question by *writing* the value through the privileged helper, spending a
    /// fresh XPC connection, a full app-bundle signature validation on the helper
    /// side and two `sysctl -w` forks to set flags that were already set.
    /// Measured over 10 minutes: 20 of 47 helper connections were this call, none
    /// of them changing anything.
    ///
    /// Both families are checked because `setGatewayMode` writes both; treating
    /// IPv4 alone as proof would skip the repair when only IPv6 had been reset.
    nonisolated static func ipForwardingEnabled() -> Bool {
        func flag(_ name: String) -> Bool {
            var value: Int32 = 0
            var size = MemoryLayout<Int32>.size
            guard sysctlbyname(name, &value, &size, nil, 0) == 0 else { return false }
            return value != 0
        }
        return flag("net.inet.ip.forwarding") && flag("net.inet6.ip6.forwarding")
    }

    // 网关 `*:53` 监听探测曾经在这里：fork `netstat -an -f inet -p udp` 再匹配
    // `*.53`。2026-11-08 在本机 macOS 27.3 上实测，**从 App 里 fork 出来的 netstat
    // 对这套参数一个字节都不输出**（同参数从 shell 跑有 74 行），于是「53 在监听」
    // 被永久判成「没监听」，12 次启动对应 12 次全量重载、每次丢掉全部在途连接。
    // 探测已改为真实 UDP DNS 查询，见 `Sources/Model/GatewayDNSHealth.swift`
    // （`GatewayDNSProbe.probe` / `GatewayDNSCheck.evaluate`）。不要再用 netstat
    // 的 socket 表做健康判定，也不要把「探测不到」当成重载内核的理由。

    /// Every enabled network service name on this machine, in service order.
    ///
    /// This exists because the orphaned-DNS sweep originally checked only the
    /// service we pinned plus the current default. That pair is not the set of
    /// services a redirect can strand on: a redirect written while Wi-Fi was
    /// primary survives a switch to Ethernet, and whichever service is *not*
    /// the default at sweep time is invisible to it. The 2026-10-09 residue
    /// stayed harmless only by luck (the default happened to be the other
    /// interface); the moment roles swapped, every lookup would have died.
    ///
    /// Disabled services are skipped — macOS marks them with a leading `*`, and
    /// they carry no live resolver path to strand. A single `networksetup` fork
    /// returns the whole list, so widening the sweep costs one process, not one
    /// per service.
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
    ///
    /// 2026-10-14（审查中-3 修复）：返回值语义改为三态 `[String]?`——
    /// - `nil`：读取失败（networksetup 超时/启动失败/无默认服务），调用方
    ///   不得把它当 "Empty" 处理。旧版错误路径直接返回 `[]`，而 GUI 的
    ///   enableTunnelDNS 会把 `[]` 当"用户没配 DNS"存进快照，恢复时就把
    ///   空列表写回系统——真用户配置被一次读取故障洗掉；
    /// - `[]`：读取成功且服务确实没有 DNS（"Empty"），这是合法状态；
    /// - 非空：读取成功的 DNS 列表。
    /// 同时补了 5s 超时：旧版无超时，networksetup 卡住会把调用链挂死。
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
            // 5s 超时：readDataToEndOfFile 会一直阻塞到进程退出，没有兜底
            // 的话一次 networksetup 卡顿就挂住整条恢复链路。
            let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.global())
            timer.schedule(deadline: .now() + 5.0)
            timer.setEventHandler { if p.isRunning { p.terminate() } }
            do {
                try p.run()
                timer.resume()
                let data = pipe.fileHandleForReading.readDataToEndOfFile()
                p.waitUntilExit()
                timer.cancel()
                // 超时被 terminate 时退出码非零，与真失败同判——沿用本文件
                // runNetworkSetupOutput 的既有口径，不再另设跨队列 timedOut 标志。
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

    /// Set the system DNS servers for the default service, or for an explicit
    /// `service` recorded at redirect time (N9: the default service can change
    /// between enable and restore — Wi-Fi ↔ Ethernet — and restoring into the
    /// new default leaves the old service's redirect stranded and pollutes the
    /// new one with the old server list).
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
            // XPC-6：对齐读侧 currentSystemDNS 的 5s 超时。旧实现裸
            // waitUntilExit，networksetup 卡死 → Ledger/isBusy 永久挂死。
            // 超时被 terminate 时退出码非零 → false，与真失败同判。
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

    /// Replace the known-unreliable geodata.kelee.one geox-url entries with the
    /// jsdelivr/Loyalsoldier mirrors *before* the kernel starts (B12). The old
    /// source returns empty files, which makes mihomo fatal on geosite:cn rules;
    /// and the existing runtime PATCH fix can never run because the kernel never
    /// comes up — a deadlock. Rewriting the config file up front breaks it. Only
    /// kelee.one lines are touched, so a user's working geox-url is left intact.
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

    /// Force the kernel's REST control plane to bind loopback only, and replace a
    /// missing/known-weak secret with a strong random one — editing only the
    /// `external-controller`/`secret` scalar lines, never proxy/rule data (B6).
    ///
    /// Returns the previous value when an existing *non-empty* secret was
    /// replaced (as opposed to one being newly added where none existed).
    /// Callers use this to push the rewritten file to a kernel that may
    /// already be running under the old secret (crash / force-quit / a root
    /// TUN kernel outliving a plain user-mode quit) — rewriting the file
    /// alone never reaches that live process, so the app and kernel would
    /// otherwise permanently disagree on which secret is correct.
    @discardableResult
    func hardenControllerConfig() -> String? {
        let path = configFilePath
        guard let text = try? String(contentsOfFile: path, encoding: .utf8) else { return nil }
        var lines = text.components(separatedBy: "\n")
        var hasController = false, hasSecret = false, changed = false
        var replacedSecret: String?

        func scalar(_ line: String, _ key: String) -> String? {
            guard !line.hasPrefix(" "), !line.hasPrefix("\t"), line.hasPrefix(key) else { return nil }
            let after = line.dropFirst(key.count)
            guard after.first == ":" else { return nil }
            let v = after.dropFirst().trimmingCharacters(in: .whitespaces)
            // CFG-15：与 YamlScalar 同口径——# 前须空白才是注释（含 # 的自定义
            // secret 不再被读短），引号内的 # 是数据。整段值都是注释时按空值
            // 处理（YAML 语义，与 readConfigFile 的整行注释判定一致）。
            let stripped = v.hasPrefix("#") ? "" : YamlScalar.stripInlineComment(v)
            return stripped.trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))
        }

        for i in lines.indices {
            if let ec = scalar(lines[i], "external-controller") {
                hasController = true
                // 无端口形态（如 `external-controller: 127.0.0.1`）按本应用统一
                // 默认 9092 补齐（P1-9：与初始模板、MihomoClient 默认对齐，
                // 不用生态通用 9090 避免撞端口）。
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

        // 缺键兜底统一 9092（P1-9）：此前与初始模板的 9092 不一致——配置丢键
        // 后修复会突然换端口；9090 是 Clash 生态通用端口，插入时撞端口风险高。
        // 旧配置若真写着 9090 会走 hasController 分支原样保留，无迁移问题。
        if !hasController { lines.insert("external-controller: 127.0.0.1:9092", at: 0); changed = true }
        if !hasSecret { lines.insert("secret: \(Self.randomSecret())", at: 0); changed = true }

        if changed {
            writeConfig(lines.joined(separator: "\n"), to: path)
        }
        return replacedSecret
    }

    /// Inject Kernel Memory Optimization: mmap for geodata & LRU Cache for DNS
    func injectMemoryOptimization() {
        let path = configFilePath
        guard let text = try? String(contentsOfFile: path, encoding: .utf8) else { return }
        var lines = text.components(separatedBy: "\n")
        var hasGeodataMode = false
        var hasGeodataLoader = false
        var inDns = false
        var hasDnsCacheAlg = false
        var hasDnsSize = false
        var dnsIndex = -1
        var changed = false
        
        func scalar(_ line: String, _ key: String) -> String? {
            guard !line.hasPrefix(" "), !line.hasPrefix("\t"), line.hasPrefix(key) else { return nil }
            let after = line.dropFirst(key.count)
            guard after.first == ":" else { return nil }
            return after.dropFirst().trimmingCharacters(in: .whitespaces)
        }
        
        for i in lines.indices {
            let line = lines[i]
            if scalar(line, "geodata-mode") != nil {
                hasGeodataMode = true
            }
            if scalar(line, "geodata-loader") != nil {
                hasGeodataLoader = true
            }
            if !line.hasPrefix(" ") && !line.hasPrefix("\t") {
                inDns = line.hasPrefix("dns:")
                if inDns { dnsIndex = i }
                continue
            }
            if inDns {
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                if trimmed.hasPrefix("cache-algorithm:") {
                    hasDnsCacheAlg = true
                }
                if trimmed.hasPrefix("size:") {
                    hasDnsSize = true
                }
            }
        }
        
        if !hasGeodataMode {
            lines.insert("geodata-mode: true", at: 0)
            changed = true
            if dnsIndex != -1 { dnsIndex += 1 }
        }
        // `geodata-mode: true` selects the V2Ray `.dat` databases, and mihomo's
        // default loader ("standard") unmarshals the whole GeoSite/GeoIP file
        // into the heap and keeps it there — tens of MB of resident memory for
        // data that is only consulted on a rule miss. `memconservative` is
        // mihomo's own low-memory loader for exactly this file format: same
        // matching results, a fraction of the retained heap. Purely a loader
        // choice, so it cannot change which rules match.
        if !hasGeodataLoader {
            lines.insert("geodata-loader: memconservative", at: 0)
            changed = true
            if dnsIndex != -1 { dnsIndex += 1 }
        }
        if dnsIndex != -1 {
            var insertPos = dnsIndex + 1
            if !hasDnsSize {
                lines.insert("  size: 1500", at: insertPos)
                insertPos += 1
                changed = true
            }
            if !hasDnsCacheAlg {
                lines.insert("  cache-algorithm: lru", at: insertPos)
                changed = true
            }
        }
        if changed {
            writeConfig(lines.joined(separator: "\n"), to: path)
        }
    }

    /// Whether a control-plane secret is one *we* put there and may therefore
    /// replace on the user's behalf.
    ///
    /// The controller binds loopback, so the threat model is any local process:
    /// a secret that ships as a known constant lets anything on the machine
    /// drive the kernel (switch nodes, rewrite config, read every connection).
    /// That is worth fixing automatically — nobody chose a shipped placeholder
    /// (the initial template now writes an empty secret; legacy installs may
    /// still carry `clashhalo`), and harden replaces it with a random strong
    /// secret before the kernel ever starts.
    ///
    /// What is NOT worth fixing automatically is a secret the user deliberately
    /// configured. A shape-based "too short / too few character classes" rule
    /// ran on every launch and silently rewrote such secrets, so any external
    /// client that had stored one (Zashboard, a bookmark, another dashboard)
    /// broke after every single app restart with no indication why. Judging the
    /// user's own choice is not this function's job; only the placeholder is.
    static func isReplaceableSecret(_ s: String) -> Bool {
        let v = s.trimmingCharacters(in: .whitespaces)
        if v.isEmpty { return true }
        // Exact matches only — a substring rule would catch user secrets that
        // merely happen to contain one of these words.
        let shipped = ["clashhalo", "clash", "meta", "mihomo", "123456", "password", "admin"]
        return shipped.contains(v.lowercased())
    }

    /// Advisory-only shape check: reported in the log so a user who picked a
    /// guessable secret finds out, without the app overriding their choice.
    static func isWeakSecret(_ s: String) -> Bool {
        let v = s.trimmingCharacters(in: .whitespaces)
        if v.count < 16 { return true }

        let lower = v.lowercased()
        let known = ["clashhalo", "clash", "meta", "mihomo", "admin", "password",
                     "secret", "qwer", "asdf", "zxcv", "1234", "abcd", "test"]
        if known.contains(where: { lower.contains($0) }) { return true }

        // Require a mix: an all-digit or all-letter string of any length is a
        // poor secret even when it is long.
        var classes = 0
        if v.rangeOfCharacter(from: .decimalDigits) != nil { classes += 1 }
        if v.rangeOfCharacter(from: CharacterSet.lowercaseLetters) != nil { classes += 1 }
        if v.rangeOfCharacter(from: CharacterSet.uppercaseLetters) != nil { classes += 1 }
        if v.rangeOfCharacter(from: CharacterSet.alphanumerics.inverted) != nil { classes += 1 }
        return classes < 3
    }

    /// Cryptographically-random, URL-safe secret for the control plane.
    static func randomSecret() -> String {
        let bytes = (0..<24).map { _ in UInt8.random(in: 0...255) }
        return Data(bytes).base64EncodedString()
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "=", with: "")
    }

    /// Locate an already-downloaded kernel to seed bin/mihomo when no bundled
    /// binary exists. Prefers kernel.json's recorded `external` path, otherwise
    /// the newest binary under kernels/<tag>/mihomo.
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

    /// Fire-and-forget wrapper. Prefer `ensureRunningAsync()` when the caller
    /// needs to wait for the start attempt (TUN re-enable, toggle engine, etc.).
    /// Pass `preferRoot: false` for system-proxy-only starts that must not pay
    /// the root-upgrade restart cost.
    func ensureRunning(preferRoot: Bool = true) {
        Task { await ensureRunningAsync(preferRoot: preferRoot) }
    }

    /// Start the kernel if it's not responding.
    /// - Parameter preferRoot: When false, skip "reachable user-mode → restart as
    ///   root" and root-first spawn. System proxy only needs mixed-port/API;
    ///   forcing a root restart made the toggle feel multi-second dead and raced
    ///   helper XPC under load.
    ///
    /// Root start goes through a fresh XPC connection (`callStartMihomo`); the
    /// cached `helper()` proxy is known to silently drop start calls after
    /// long-lived use. Awaitable so TUN / restart paths can wait for the helper
    /// reply instead of racing a detached Task and timing out with a false
    /// "权限不足".
    /// - Parameter allowRootUpgradeRestart: whether an *already running* user-mode
    ///   kernel may be restarted to gain root. Starting fresh as root is cheap and
    ///   is what keeps the data directory under a single owner; tearing down a
    ///   working kernel just to change identity is not — it costs a full reload
    ///   and made the system-proxy toggle feel dead (v1.1.4). TUN/gateway pass
    ///   true because root is a hard requirement for them; the system proxy,
    ///   which only needs a listening mixed-port, passes false.
    /// 单飞句柄：合并冷启动、唤醒恢复与用户开关的并发拉起请求，避免同时 spawn 两个 mihomo 撞端口。
    private var inFlightStartTask: Task<Void, Never>?

    func ensureRunningAsync(preferRoot: Bool = true, allowRootUpgradeRestart: Bool = true) async {
        if let inflight = inFlightStartTask {
            await inflight.value
            // 若刚才在跑的是用户态启动，而本调用方要求 root 升级（TUN/网关），
            // 等前一次单飞落稳后再走一次正常检查，避免并发撞端口。
            guard preferRoot && allowRootUpgradeRestart && isRoot && !runningAsRoot else { return }
        }
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.ensureRunningAsyncBody(preferRoot: preferRoot,
                                              allowRootUpgradeRestart: allowRootUpgradeRestart)
            // 在 MainActor 同步尾部自清，消除「已完成但仍登记」窗口（同 refreshConfigsTask）。
            self.inFlightStartTask = nil
        }
        inFlightStartTask = task
        await task.value
    }

    private func ensureRunningAsyncBody(preferRoot: Bool, allowRootUpgradeRestart: Bool) async {
        await api.probe()

        // If reachable, optionally upgrade to root (TUN/gateway paths only).
        if api.reachable {
            if preferRoot && allowRootUpgradeRestart && isRoot && !runningAsRoot {
                // Before killing a working kernel, check the real process owner.
                // If it's already root (e.g. app restarted after a root session),
                // just set the flag instead of doing a needless restart.
                await syncRunningAsRootIfNeeded()
                if !runningAsRoot {
                    print("ensureRunning: Upgrading to root process...")
                    // 直接 stopKernel 后落入下方 root 启动分支，不递归调 restart()，
                    // 保持单飞句柄绝对无重入死锁。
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

        // 与 Clash Verge Rev 等客户端共存：mihomo 遇到 external-controller / mixed-port
        // 被占用**不会退出进程**，只打一行 bind: address already in use。若放任它抢端口，
        // App 会把系统代理指到对方端口、或把对方的内核当成自己的。启动前把被外部进程
        // 占用的端口换成空闲端口并写进 config.yaml，让本次 spawn（root / 用户态都读这份文件）
        // 落在自己的端口上。
        await avoidForeignPortConflicts()
        // 若刚才存在「进程活着但 API 不可达」的用户态残留（例如磁盘端口被改走导致 App
        // 连错端口），旧代码 `if userProcess?.isRunning == true { return }` 会直接放弃启动，
        // 用户怎么点开关都救不回来。这里在正式 spawn 前清掉不可达的本 App 残留内核。
        await reapUnreachableOwnKernelsBeforeSpawn()

        // Prefer root only when the caller wants it AND the helper is reachable.
        // A stale isRoot=true after stop/cascade used to make the start path a
        // silent no-op when the cached XPC proxy dropped the call.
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
                // Helper replied false (binPath reject / spawn fail) or timed out.
                // Do not permanently clear isRoot on a spawn failure — only when
                // the helper itself is unreachable (nil). Fall back to user-mode
                // so the app isn't stuck with a dead core.
                if result == nil {
                    // XPC-8：超时 ≠ 没启动。Helper 可能只是慢（start 前的
                    // chown -R 无上限），root 内核其实已在跑。先按 canonical
                    // 路径取证（managedKernels 只认本 App 管理的内核二进制）：
                    // 有 root mihomo 就等它就绪，而不是回退用户态 spawn 出第二
                    // 个内核——那会与迟到的 root 启动竞态并撕裂数据目录属主。
                    if await Self.managedKernels(at: kernelPath).contains(where: { $0.root }) {
                        onLog?("Root 启动应答超时，但检测到 root 内核已在运行，等待其就绪…")
                        let deadline = Date().addingTimeInterval(10)
                        while Date() < deadline {
                            await api.probe(timeout: 0.5)
                            if api.reachable {
                                runningAsRoot = true
                                return
                            }
                            // 进程已退出（spawn 最终失败）就不必等满预算。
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

        // User-mode start (primary for system proxy, or fallback).
        // 不再盲信 `userProcess.isRunning`：走到这里说明 API 探测已失败且上方已清理
        // 不可达残留；若它仍在跑（例如刚刚探活慢了一拍），重探一次，仍不通才允许重拉。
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
        // Another session may already own mihomo; re-probe before spawning so we
        // don't fail on a busy mixed-port.
        await api.probe(timeout: 0.3)
        if api.reachable { return }

        // Unreachable *and* still in the process table means residue, not a peer
        // to defer to. Clear it before spawning — see `reapOrphanKernels`.
        await reapOrphanKernels()
        // The reap re-probes with a full timeout before it kills anything, so a
        // kernel that was merely slow to initialize is alive and answering by
        // now. Adopt it instead of spawning a second one on top.
        if api.reachable { return }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: kernelPath)
        process.arguments = ["-d", appSupport]
        var env = ProcessInfo.processInfo.environment
        env["GOGC"] = "50"
        env["GODEBUG"] = "madvdontneed=1"
        process.environment = env
        // Capture the kernel's own output. A user-mode start that dies on
        // "address already in use" or an unreadable config used to leave nothing
        // behind but the caller's generic "内核启动超时": the reason went to the
        // app's stdout, which nobody reads in a released build.
        let kernelLog = appSupport + "/mihomo-user.log"
        var kernelLogHandle: FileHandle?
        FileManager.default.createFile(atPath: kernelLog, contents: nil)
        if let handle = try? FileHandle(forWritingTo: URL(fileURLWithPath: kernelLog)) {
            // Same size cap the helper applies to the root sink: an error loop
            // inside the kernel must never eat the disk between launches.
            let logBytes = ((try? FileManager.default.attributesOfItem(atPath: kernelLog))?[.size] as? Int64) ?? 0
            if logBytes > 50 * 1024 * 1024 { try? handle.truncate(atOffset: 0) }
            // 追加而不是从文件头覆盖。`FileHandle(forWritingTo:)` 打开时 offset=0，
            // 旧代码每次启动都把上一轮内核的最后几行（往往正是它退出的原因）
            // 原地抹掉 —— 于是「内核为什么死」永远查不到，日志看起来像"停止写入"。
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
            // 反过来盯住内核：进程退出是**事件**，不该靠"下一次 API 探测失败"去
            // 猜。旧实现里内核安静地死掉，App 要到 3 秒后的 `/configs` 失败才
            // 察觉，而 DNS 还指着 198.18 —— 现场量到的黑洞是 53 秒。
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
        // mihomo binds its ports during init, so a fatal start is over well
        // inside 300 ms. Report it with the kernel's own last words instead of
        // letting `waitForKernelReady` time out and blame something else.
        try? await Task.sleep(nanoseconds: 300_000_000)
        if !process.isRunning {
            userProcess = nil
            let tail = Self.tail(of: kernelLog, lines: 4)
            onLog?("用户模式内核启动后立即退出 (status \(process.terminationStatus))"
                   + (tail.isEmpty ? "" : "：\(tail)"))
        }
    }

    /// Running `mihomo` processes whose executable is *this app's* managed kernel
    /// binary, as `(pid, isRoot)`.
    ///
    /// Matching on the executable path — macOS `ps -o comm` prints it in full —
    /// rather than on the process name is the whole point: a `mihomo` belonging
    /// to another client, or one the user runs by hand from a terminal, is not
    /// ours to signal. Root-started kernels live in the Helper's root repository
    /// and are also matched here so stop/reap never falls back to a global
    /// `killall`.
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
                    // Hand-parsed rather than `split(separator: " ")`: the path
                    // lives under "Application Support", so the last column
                    // contains spaces and must be taken as the whole remainder.
                    var rest = row.drop { $0 == " " }
                    guard let pidEnd = rest.firstIndex(of: " "),
                          let pid = Int32(rest[..<pidEnd]) else { continue }
                    rest = rest[pidEnd...].drop { $0 == " " }
                    guard let uidEnd = rest.firstIndex(of: " "),
                          let uid = UInt32(rest[..<uidEnd]) else { continue }
                    let comm = String(rest[uidEnd...].drop { $0 == " " })
                    // Suffix as well as equality: `ps` can report the firmlinked
                    // `/System/Volumes/Data/Users/...` form of a home path, and a
                    // near-miss here would silently disable the whole reap.
                    // Still specific enough that no foreign `mihomo` matches.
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

    /// Make sure the Helper's root-owned official manifest contains the exact
    /// SHA-256 of `bin/mihomo` when that binary is byte-identical to the signed
    /// bundled kernel (`Contents/MacOS/mihomo`, sealed by the app signature that
    /// the Helper already verified in `isAuthorizedClient`). Uses `custom: false`
    /// (official store) just like `KernelManager.ensureKernelTrustedForActivation`
    /// — never touches `custom` trust store, which is reserved for user-confirmed
    /// custom kernels. Heals machines installed from a pre-fix DMG without prompts.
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

    /// Result of an `lsof` listener lookup, distinguishing "lsof failed to see any" from
    /// "lsof saw explicit PIDs". On macOS a non-root process's `lsof` cannot see sockets
    /// owned by root processes (returns exit 1 with empty output).
    struct ListenerLookup {
        let pids: [Int32]
        let lsofRan: Bool
    }

    /// PIDs currently listening on TCP `port` via `lsof` (~40ms, best-effort).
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

    /// Return the loopback port macOS system proxy currently targets (if enabled on
    /// 127.0.0.1 / localhost), or nil when system proxy is off or non-loopback.
    nonisolated static func currentLoopbackSystemProxyPort() -> Int? {
        guard let dict = SCDynamicStoreCopyProxies(nil) as? [String: Any] else { return nil }
        func check(_ hostKey: String, _ portKey: String, _ enKey: String) -> Int? {
            guard (dict[enKey] as? Int) == 1,
                  let h = dict[hostKey] as? String,
                  h == "127.0.0.1" || h == "localhost" || h == "::1",
                  let p = dict[portKey] as? Int else { return nil }
            return p
        }
        if let p = check(kCFNetworkProxiesHTTPEnable as String, kCFNetworkProxiesHTTPProxy as String, kCFNetworkProxiesHTTPEnable as String) { return p }
        if let p = check(kCFNetworkProxiesHTTPSEnable as String, kCFNetworkProxiesHTTPSProxy as String, kCFNetworkProxiesHTTPSEnable as String) { return p }
        if let p = check(kCFNetworkProxiesSOCKSEnable as String, kCFNetworkProxiesSOCKSPort as String, kCFNetworkProxiesSOCKSEnable as String) { return p }
        return nil
    }

    nonisolated static func effectiveSystemProxyMatches(port: Int) -> Bool {
        guard let current = currentLoopbackSystemProxyPort() else { return true }
        return current == port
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

    /// Probe an endpoint with an explicit secret override, returning its HTTP status code (0 on transport error).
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

    /// True when we can prove the controller on `host:port` belongs to ClashHalo:
    /// (a) cryptographic proof (our secret accepted AND wrong secret rejected with 401/403),
    /// or (b) port listener PIDs (or our live managed kernel process) match.
    func controllerBelongsToUs(host: String, port: Int, secret: String) async -> Bool {
        let correctStatus = await Self.httpStatusForSecret(host: host, port: port, secret: secret)
        let correctWorks = (correctStatus == 200)
        var wrongRejected = false
        if correctWorks {
            // Try a deliberately wrong secret: a controller that ignores Authorization (open/no-secret
            // foreign proxy like Verge) would answer 200 even to garbage. Only a protected controller
            // rejects wrong secrets with 401/403.
            let probeWrongSecret = "wrong-probe-" + UUID().uuidString
            let wrongStatus = await Self.httpStatusForSecret(host: host, port: port, secret: probeWrongSecret)
            wrongRejected = (wrongStatus == 401 || wrongStatus == 403)
        }

        let lookup = await Self.listenerLookup(onTCPPort: port)
        let managedPIDs = await Self.managedKernels(at: kernelPath).map { $0.pid }
        // Ground-truth managed process existence via sysctl/proc_pidpath-independent `ps` scan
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

    /// True when TCP `port` has no active listener at all (loopback connect refused),
    /// or any visible lsof listener PID belongs to our managed kernel. Uses a TCP connect
    /// probe for ground truth (works regardless of uid) instead of trusting lsof alone.
    nonisolated static func portIsFreeOrOwnedByManagedKernel(_ port: Int, kernelPath: String) async -> Bool {
        // TCP probe: if nothing accepts connections on loopback:port, nothing holds the port.
        if !(await isLocalPortListening(port, timeout: 0.5)) { return true }
        // Something is listening. Check if any process in `ps` is one of our managed kernels
        // currently up (including root kernels) — if yes, it is ours.
        let managed = await managedKernels(at: kernelPath)
        if !managed.isEmpty { return true }
        // No managed kernel in process table: use lsof only to see whether a foreign PID is listed.
        let lookup = await listenerLookup(onTCPPort: port)
        if lookup.pids.isEmpty {
            // Hidden root socket not owned by our managed kernel -> treat as foreign (safe: don't clear proxy).
            return false
        }
        let managedSet = Set(managed.map { $0.pid })
        return lookup.pids.allSatisfy { managedSet.contains($0) }
    }

    /// Pre-spawn port check: move ClashHalo's `external-controller` / `mixed-port` off
    /// ports currently held by foreign processes (Clash Verge Rev, etc.), using
    /// connect-probe ground truth + process ownership rather than non-root lsof.
    private func avoidForeignPortConflicts() async {
        guard let text = try? String(contentsOfFile: configFilePath, encoding: .utf8) else { return }
        let managed = await Self.managedKernels(at: kernelPath)

        func isForeignlyOccupied(_ port: Int) async -> Bool {
            // 1. Probe bind on 127.0.0.1 — if bind succeeds, the port is not bound by anyone.
            if Self.isPortBindableOnLoopback(port) { return false }
            // 2. Port IS bound. If our managed kernel is already listening on it, it's ours.
            if await Self.isLocalPortListening(port, timeout: 0.5), !managed.isEmpty {
                // Verify via lsof if visible; lsof hides root sockets but `managed` process table doesn't.
                let lookup = await Self.listenerLookup(onTCPPort: port)
                if lookup.pids.isEmpty || lookup.pids.allSatisfy({ pid in managed.contains(where: { $0.pid == pid }) }) {
                    return false
                }
                // Mixed listeners (e.g. 127.0.0.1 vs [::1]) — check all listed are ours
            }
            // 3. Confirm via lsof listed PIDs when visible; if lsof shows non-managed PID -> foreign.
            let lookup = await Self.listenerLookup(onTCPPort: port)
            if !lookup.pids.isEmpty {
                let managedSet = Set(managed.map { $0.pid })
                return !lookup.pids.allSatisfy { managedSet.contains($0) }
            }
            // lsof couldn't see the socket (likely a foreign root daemon or our own root kernel).
            // Check if we have ANY managed kernel running that could own it.
            if !managed.isEmpty { return false }
            // Bound by an invisible foreign root socket and we have no kernel running -> foreign occupied.
            return true
        }

        // 1. Controller port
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

        // 2. Mixed-port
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

        // 3. Keep `api` pointed at whatever endpoint is now on disk.
        api.applyController(fromConfigAt: configFilePath)
    }

    /// Kill ONLY ClashHalo-managed kernels that are running in the process table while
    /// the controller is unreachable. Fixes the v1.8.0 "process alive, API -1004, every
    /// toggle no-ops forever" loop without ever touching another client's mihomo.
    private func reapUnreachableOwnKernelsBeforeSpawn() async {
        let managed = await Self.managedKernels(at: kernelPath)
        guard !managed.isEmpty else { return }

        // Before killing, give one full-length chance on BOTH the disk endpoint and
        // the last endpoint that actually answered us (disk may have drifted).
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
    /// Only reached once the controller is confirmed unreachable, so a managed
    /// `mihomo` still in the process table is residue by definition. It gets
    /// there whenever the app dies without running `AppDelegate.performCleanup`
    /// — force quit, crash, SIGKILL — because macOS reparents the child to
    /// launchd instead of killing it with us, and the helper's client-death
    /// watchdog only reaches processes *it* started (or none at all, when the
    /// helper was not running at the time).
    ///
    /// The orphan still holds mixed-port and external-controller, so the fresh
    /// spawn dies on bind within milliseconds and every symptom the user sees —
    /// "内核未响应", a readiness timeout, a dead toggle — describes something
    /// other than the cause. Reaping first is what makes the relaunch work.
    private func reapOrphanKernels() async {
        let path = kernelPath
        var orphans = await Self.managedKernels(at: path)
        guard !orphans.isEmpty else { return }

        // The probes that got us here were deliberately short (0.25 s / 0.3 s) so
        // a cold start does not idle in front of a kernel that is not there. But
        // a kernel that *is* there and merely mid-initialization — parsing a big
        // profile, loading geodata, ~600 ms on this config — looks identical to a
        // dead one at that timeout. Killing it would turn a slow start into a
        // restart loop. Give a process that exists one honest, full-length probe
        // before deciding it is residue.
        await api.probe(timeout: 2.0)
        if api.reachable {
            onLog?("内核仍在初始化中（已应答），取消回收")
            return
        }
        orphans = await Self.managedKernels(at: path)
        guard !orphans.isEmpty else { return }

        onLog?("检测到上次会话遗留的内核进程 (\(orphans.map { String($0.pid) }.joined(separator: ", ")))，回收后再启动")

        // Root-owned residue cannot be signalled from a user-level process; only
        // the helper can. Ask it first, then handle our own with SIGTERM.
        if orphans.contains(where: { $0.root }) {
            if await XPCManager.shared.verifyConnectivity() {
                _ = await XPCManager.shared.callStopMihomo()
            } else {
                onLog?("⚠️ 遗留内核以 root 运行且特权服务不可达，无法回收；请在「网络 → 内核」重装特权服务")
            }
        }
        for o in orphans where !o.root { kill(o.pid, SIGTERM) }

        // Ports are released on exit, so wait for the table to clear rather than
        // for a fixed delay — a clean SIGTERM usually costs one 100 ms poll.
        if await Self.managedKernelsGone(at: path, within: 0.6) { return }
        for o in await Self.managedKernels(at: path) where !o.root { kill(o.pid, SIGKILL) }
        if await Self.managedKernelsGone(at: path, within: 0.9) { return }
        onLog?("⚠️ 遗留内核未退出，新内核可能因端口占用启动失败")
    }

    /// Last `lines` lines of a log file, flattened for a one-line log entry.
    /// 往内核日志里写一行启动边界。没有它，两轮启动的输出首尾相接，读者无法
    /// 判断某条错误属于哪一次启动 —— 现场排查时这一行比十行日志都值钱。
    nonisolated private static func appendSpawnBanner(to handle: FileHandle?, pid: Int32) {
        guard let handle else { return }
        let formatter = ISO8601DateFormatter()
        let line = "=== ClashHalo spawn pid=\(pid) at \(formatter.string(from: Date())) ===\n"
        try? handle.write(contentsOf: Data(line.utf8))
    }

    /// 根模式内核日志的最后若干行（App 对 `/Library/Logs/ClashHalo/` 只读）。
    nonisolated func rootKernelLogTail(lines: Int) async -> String {
        Self.tail(of: Self.rootKernelLogPath, lines: lines)
    }

    nonisolated private static func tail(of path: String, lines: Int) -> String {
        guard let text = try? String(contentsOfFile: path, encoding: .utf8) else { return "" }
        return text.split(separator: "\n")
            .suffix(lines)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .joined(separator: " | ")
    }

    /// Check whether the installed helper is outdated and upgrade it automatically.
    /// Returns true if helper is at the expected version (already up to date or just upgraded).
    ///
    /// Shows a Chinese pre-auth explanation dialog before the system password
    /// sheet so the user understands *why* elevation is needed. Upgrade is a
    /// single in-place replace (one password prompt), not uninstall+install.
    @discardableResult
    func checkAndUpgradeHelperIfNeeded() async -> Bool {
        if !isRoot {
            isRoot = await XPCManager.shared.verifyConnectivity()
        }
        if !isRoot {
            // Missing binary in the app bundle is a build packaging issue, not a
            // permission denial — surface that before prompting for admin.
            let helperSrc = Bundle.main.bundlePath + "/Contents/MacOS/com.clashhalo.helper"
            if !FileManager.default.fileExists(atPath: helperSrc) {
                onLog?("App 内未嵌入 Helper 二进制，无法安装特权服务。请用 Scripts/build-debug.sh 或 make.sh 构建后再试。")
                return false
            }
            // 「装不上」有三种完全不同的坏法，只有前两种安装脚本能修。旧实现把
            // 它们一律读成「未检测到特权服务」，于是每次启动都重走一遍管理员授权
            // ——2026-11-16 本机事故（Helper 1.0.31 鉴权恒拒）就这么弹了整整一天，
            // 而重装 10 次也修不了第三条：
            //   ① 已安装二进制与本版本不一致 → 更新（安装脚本正好干这个）
            //   ② 文件齐全但 launchd 没加载   → 重装（bootstrap 修这个）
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
                // installDaemon returns false for auth cancel, missing source
                // (already guarded above), or launchctl bootstrap failure.
                onLog?("特权服务安装失败（授权取消、bootstrap 失败，或 Helper 二进制不可用）")
            }
            return isRoot
        }
        // The version may not be fetched yet (pollStatus runs every 5s; this check
        // fires at startup). Actively fetch it first so a needed upgrade isn't
        // skipped by the "?" guard and silently deferred forever.
        if helperVersion == "?" || helperVersion.isEmpty {
            if let v = await fetchHelperVersion() { helperVersion = v }
        }
        guard helperVersion != "?", !helperVersion.isEmpty else { return true }
        // F13：语义化比较——仅 installed < expected 才升级。旧 `!=` 会把装着
        // 更新版 Helper 的机器也拖进「升级」（实为降级）。localizedStandardCompare
        // 对数字段按数值比较：1.0.9 < 1.0.30，1.0.31 > 1.0.30。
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

    /// Wait up to ~4s for the freshly installed helper to accept XPC.
    private func waitForHelperConnectivity(attempts: Int = 8) async -> Bool {
        for _ in 0..<attempts {
            if await XPCManager.shared.verifyConnectivity() { return true }
            try? await Task.sleep(nanoseconds: 500_000_000)
        }
        return false
    }

    /// Refresh status via REST API
    @discardableResult
    func refresh() async -> (addr: String, secret: String)? {
        await api.probe()
        if api.reachable {
            present = true
            engineVersion = api.version
            // We assume it's root if TUN is enabled and working, or check via other means.
            // For now, we'll use a property to track if we started it as root.
            return ("\(api.host):\(api.port)", api.secret)
        }
        present = false
        return nil
    }

    /// Install the privileged helper LaunchDaemon.
    /// - Parameter prompt: Optional pre-auth explanation. Defaults to the
    ///   shared install prompt when nil.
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

    /// Patch config via REST API
    ///
    /// 失败原因留在 `lastPatchError` 里：调用方需要在"内核拒绝了这个字段"与
    /// "内核已经不在了"之间分辨处置方式，而 `Bool` 把两者抹平了。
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

    /// Set config via REST API (reload from path or direct patch)
    /// Validate a config with `mihomo -t`.
    ///
    /// Default target is the on-disk `config.yaml`. Pass `candidate` to validate
    /// **content that has not been written yet** — it is staged in
    /// `appSupport` and checked with `-f`, so a rejected candidate never touches
    /// the live file (and `-d` still supplies the geo databases beside it).
    ///
    /// Returns three states instead of `String?`; see `ConfigValidation` for why
    /// "invalid" and "could not be checked (offline / geo download)" must not be
    /// the same answer.
    ///
    /// geo 数据库的最小可信体积。不是「正确大小」，而是「绝不可能是下载失败的
    /// 错误页」：2026-11-27 现场 `geoip.metadb` 只有 79 字节，内容正是 jsDelivr
    /// 的 `Couldn't find the requested file /country.mmdb …`。
    ///
    /// 体积阈值刻意宽松：这里只负责拦住「明显不是数据库」的文件，判断库的内容
    /// 是否最新不归它管。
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

    /// 装箱 + 坏文件自愈（按 MaxMind / GeoSite 格式魔数校验，而不是只看字节大小）。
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
            // 1. 数据目录里其它别名文件可能已经是有效 MMDB（mihomo 下载默认叫 Country.mmdb，
            //    或用户从 Verge 拷过来叫 country.mmdb）。本地已有真库就复用，不联网、不覆盖用户库。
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

            // 2. 用 App Bundle 内置的「格式验证通过」的内置库替换（有效才用）。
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

            // 3. 既没有本地其它真库，也没有合格内置库：隔离坏文件让内核重新下载，不把它留在目录里冒充好库。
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

    /// 为什么校验结果要连**原始输出尾部**一起带出来：旧实现只把正则抠到的
    /// 片段交给调用方，而那段正好在被测引号处截断（`… Get \`），用户与支持
    /// 日志都拿不到完整原因。现在每次失败都写一行含最后 5 行的日志。
    func validateConfig(candidate: String? = nil) async -> ConfigValidation {
        let bin = kernelPath, dir = appSupport
        guard FileManager.default.fileExists(atPath: bin) else { return .valid }

        // 2026-11-27 现场：`geoip.metadb` 只有 79 字节，内容是一段
        // `Couldn't find the requested file /country.mmdb` 的 404 响应体。
        // `-t` 因此报 `can't download MMDB`，整份配置被判无效。校验前先让
        // 坏资产有机会被替换/隔离，并在确实动过文件时给一次重试。
        let geoRepaired = installGeoAssets()

        // Staged candidate. Lives in appSupport so relative geox/geosite paths
        // in the file resolve the same way they would for the real config.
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

        // 刚隔离/替换过 geo 资产，且失败仍指向 MMDB：再校验一次。第一次的 `-t`
        // 可能已经把（归一化 URL 上的）正确库下载回来，只是发生在它读库之后。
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
    ///
    /// 抽成独立方法是为了让「修复 geo 资产后重试一次」复用它，而不是把整段
    /// Process 调用复制一份 —— 复制出来的第二份迟早会和第一份的口径漂开。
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

                // Drain pipe on a dedicated thread so a >64KB output never fills the
                // pipe buffer and deadlocks `waitUntilExit()`. EOF closes on exit.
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
                    // Timeout on `-t` is an environment/geo-download issue, NOT a
                    // syntax verdict — never block a user's import on it.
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

    func setConfig(_ yaml: String) async -> (ok: Bool, error: String?) {
        let path = configFilePath
        // The pinned utun name lives in the file, but profiles don't carry it.
        // Capture it before the write below overwrites the file: a reload that
        // restores `tun.enable` without the pin brings the tunnel back on a
        // kernel-assigned utun while the health check still accepts only the
        // pinned name — see `persistTunState` for the teardown loop that causes.
        let previousTunDevice = tunDevicePin()
        // 同一个理由也适用于出网口：profile 里没有 `interface-name`，丢掉的后果是
        // TUN 退回 auto-detect-interface 自己挑网卡——多网卡机器上就是「代理从错误
        // 的网卡出去」。2026-11-27 实测磁盘上的 interface-name 在一次开启成功后被
        // 清成 ""，而审计日志只记到 `setTopLevelScalars(_:)` 这一级，定位不到调用点；
        // 所以这里写盘前抓取、reload 前补回，让 profile 重载不再可能抹掉它。
        let previousInterfaceName = (readConfigFile()?["interface-name"] as? String) ?? ""
        // CFG-3：写盘失败必须传播。旧实现忽略 writeConfig 的 Bool，磁盘满/权限
        // 坏时照样 reload 旧文件并报「已切换」——假成功。
        guard writeConfig(yaml, to: path) else {
            return (false, "写入 config.yaml 失败（权限或磁盘空间），配置未应用")
        }
        do {
            hardenControllerConfig()   // ensure controller binds loopback + strong secret
            // Pin the live controller endpoint & secret AFTER hardenControllerConfig:
            // `PUT /configs?force=true` neither rebinds external-controller nor
            // rotates secret on the running kernel. Without this pin, writing a
            // profile that lacks secret (or has its own port 9090) caused the file
            // to get a new random secret / new port while the running kernel kept
            // the old ones — next `applyController` then lost the kernel forever.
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
            injectMemoryOptimization() // Apply kernel memory optimization settings
            // Reload 会让内核重读 config.yaml，而盘上 tun.enable 恒 false（TUN 是
            // 运行时 PATCH 能力）。旧实现在这里无条件 forceTUNDisabled()，等于
            // 每次 reload 都把运行中的 TUN 拆掉：30 s 健康巡检撞上接口消失窗口
            // 判「接口丢失」→ 自动关 → 网络变化又自动开，形成闪烁循环——即
            // `persistTunState` 注释记载的 Gateway 同款事故，Tailnet 的 reload
            // 路径当时漏掉了同一模式。现在先问内核：TUN 在跑就按 enable + pin
            // 原样写回，让 reload 在同一接口上带回隧道；内核不可达或 TUN 本来
            // 没开才保持 false——“不让 profile 自动带起 TUN”的原语义不变。
            if await runtimeTunEnabled() {
                persistTunState(enabled: true, device: previousTunDevice, writer: "setConfig.reload")
                if !previousInterfaceName.isEmpty {
                    setTopLevelScalars(["interface-name": previousInterfaceName],
                                       writer: "setConfig.preserveEgress")
                }
            } else {
                forceTUNDisabled()     // TUN is runtime-only — don't let a profile auto-enable it
            }
            onWillReload?()
            try await api.reloadConfig(path: path)
            return (true, nil)
        } catch {
            return (false, error.localizedDescription)
        }
    }

    /// Endpoint that the running kernel actually accepts on right now.
    /// Prefers the endpoint verified by the most recent HTTP 200 probe; if the
    /// probe came from a file-driven port that doesn't answer, tries the endpoint
    /// in `config.yaml` and remembers whichever one responds.
    private func confirmedLiveEndpoint() async -> String? {
        await api.probe(timeout: 1.0)
        if api.reachable, let ep = api.confirmedEndpoint { return ep }
        return nil
    }

    /// Live runtime `tun.enable` straight from the kernel (`GET /configs`).
    /// Used by `setConfig` to decide whether a reload must preserve a running
    /// TUN. False when the kernel is unreachable — that also means "no TUN
    /// to preserve".
    private func runtimeTunEnabled() async -> Bool {
        guard let cfg = try? await api.fetchConfigs() else { return false }
        guard let tun = cfg["tun"] as? [String: Any] else { return false }
        return (tun["enable"] as? Bool) ?? false
    }


    /// 直连强制（P1-6）：stopKernel 的 shutdown 请求与 MihomoClient /
    /// KernelManager 同口径，走 `connectionProxyDictionary = [:]` 的 ephemeral
    /// session，不用 URLSession.shared——内核切换时序里此刻系统代理可能仍指向
    /// mihomo 自己（本函数先于「临时关系统代理」运行）：经 mixed-port 代理访问
    /// 控制器会把管理请求当代理流量转发，内核死后还会黑洞到代理超时。
    private static let noProxySession: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.connectionProxyDictionary = [:]
        return URLSession(configuration: config)
    }()

    /// 真实公网出口验收：经 mihomo 自己的混合端口做一次 HTTPS 往返。
    ///
    /// 为什么不用 `URLSession` 直连域名：那条路依赖**系统解析器**，而系统解析器
    /// 可能被 TUN 的 fake-ip 重定向、Tailscale MagicDNS 或卡住的 mDNSResponder
    /// 拖死（2026-11-20 实机：TUN 关闭状态下 `dig` 默认解析器就超时，直连
    /// 用户网关却正常）。用系统解析器当验收判据，会在隧道完全健康时误判失败。
    ///
    /// 经混合端口则：目标域名由**内核自己**解析，连接由内核经节点拨出——正好覆盖
    /// 「节点出网被自己的 TUN 回注 → DoH 全灭」这次事故的整条链路，且不依赖本机 DNS。
    /// 代理地址是字面量 127.0.0.1，本身不需要解析。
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

    /// 系统解析器健康检查（只看本机能不能解析一个真实域名）。
    ///
    /// 与出网验收分开：系统解析器可能被 TUN 重定向、Tailscale MagicDNS 或卡住的
    /// mDNSResponder 单独拖死（2026-11-20 实机：TUN 关闭时默认解析器就超时）。
    /// 因此它只用于**提示与自愈动作**，不作为关停隧道的判据。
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

    /// Stop the running kernel: graceful REST shutdown, then helper/killall fallback.
    /// Exposed so callers (e.g. KernelManager.activate) can release bin/mihomo
    /// before overwriting it, avoiding "file busy" when a kernel is running.
    ///
    /// All privilege/process work is bounded: REST shutdown uses a short
    /// URLSession timeout, Helper stop uses `callStopMihomo` (hard XPC timeout),
    /// and killall runs detached. Never block MainActor on an unbounded XPC reply
    /// — that was the kernel-switch hang that left system proxy pointing at a
    /// dead 127.0.0.1 and black-holed the whole Mac.
    ///
    /// Fast path: REST shutdown / SIGTERM usually kills the process within a few
    /// hundred ms. Confirm the exit via pgrep and skip the helper XPC round-trip
    /// + killall entirely — this also covers "kernel already dead" callers
    /// (restart after crash, kernel switch) that used to pay the full stop cost.
    func stopKernel() async {
        var gracefulAttempted = false
        if let proc = userProcess, proc.isRunning {
            proc.terminate()
            gracefulAttempted = true
        }
        userProcess = nil

        // Attempt graceful shutdown via REST API if reachable (hard 1.5s budget).
        // CRITICAL: only POST /shutdown when the listener on api.port is one of OUR
        // managed kernels — never shut down Clash Verge Rev's kernel just because
        // its controller happens to be reachable on a port we also probed.
        let controllerPort = api.port
        let endpointOwned = await controllerBelongsToUs(host: api.host, port: controllerPort, secret: api.secret)
        if api.reachable, endpointOwned, let url = URL(string: "http://\(api.host):\(controllerPort)/shutdown") {
            var req = URLRequest(url: url)
            req.httpMethod = "POST"
            req.timeoutInterval = 1.5
            if !api.secret.isEmpty { req.setValue("Bearer \(api.secret)", forHTTPHeaderField: "Authorization") }
            _ = try? await Self.noProxySession.data(for: req)   // P1-6：无代理直连
            gracefulAttempted = true
        } else if api.reachable, !endpointOwned {
            onLog?("跳过 REST /shutdown：端口 \(controllerPort) 不属于本应用管理的内核进程，避免误停其他客户端")
        }

        // With a graceful channel (SIGTERM / REST shutdown) the exit lands within
        // a few hundred ms — worth polling for. Without one, either nothing is
        // running (single quick pgrep confirms) or the process needs the helper
        // force-stop anyway — don't stall in front of it.
        let path = kernelPath
        let gone = await Self.waitForMihomoExit(deadline: gracefulAttempted ? 1.2 : 0.15, kernelPath: path)
        if !gone {
            // Helper stop with hard timeout (root kernels), then signal only
            // our own user-mode kernels — never a global `killall mihomo`.
            await Task.detached(priority: .userInitiated) {
                _ = await XPCManager.shared.callStopMihomo(timeout: 4.0)
            }.value
            for o in await Self.managedKernels(at: path) where !o.root { kill(o.pid, SIGTERM) }
            if !(await Self.managedKernelsGone(at: path, within: 0.5)) {
                for o in await Self.managedKernels(at: path) where !o.root { kill(o.pid, SIGKILL) }
            }
        }

        // Kernel is gone — clear the root-mode ownership flag. Leaving it true
        // after stop makes refreshConfigs re-arm tunOn from a stale in-flight
        // /configs response (enable && runningAsRoot && hasInterface).
        runningAsRoot = false
        api.reachable = false
        api.resetConfirmedController()

        // Give it a moment to release ports / the binary. On the fast path the
        // confirmed process exit already released them — no extra wait needed.
        if !gone {
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
    }

    /// Poll (100ms steps) until no `mihomo` process remains, any owner.
    /// Returns true once pgrep confirms the process table is clear; false when
    /// the deadline passes with the kernel still alive (caller falls back to
    /// the helper-stop + killall path). Only pgrep status 1 ("no match") counts
    /// as gone — exec/usage errors keep polling so we never skip the safety net
    /// on a false negative.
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

    /// Stop and restart the kernel. Awaits the start attempt so callers that
    /// immediately `waitForKernelReady` do not race a fire-and-forget Task.
    ///
    /// 锁的所有权（P1-7）：`isBusy` **不归本函数**，所以这里刻意没有
    /// `defer { isBusy = false }`。审计结果（2026-02 逐处核对）：所有持有
    /// `engine.isBusy = true` 后 await 的调用点（`withEngineBusy` 的 Task、
    /// `healDetachedTUN`、`rebuildTUNDeviceInPlace`、`performTUNDataPlaneRecovery`、
    /// verifyTUN/PATH 巡检、`selectForApply`）各自都带 `defer`；`restart` 自己的
    /// 调用方里没有任何一处是“置了锁却指望本函数释放”。
    /// 若在此加 `defer { isBusy = false }`，反而会把外层锁提前释放 —— 例如
    /// `healDetachedTUN` 在 restart 之后还要 `waitForKernelReady(12)`，锁一放，
    /// 用户 toggle 就能并发闯进来重开一次 TUN，正是这套护栏要防的竞态。
    /// 结论：`isBusy` 的生命周期永远由 `EngineControl.isBusy` 的**持有者**用
    /// `defer` 收尾，本函数保持无锁。
    ///
    /// - Parameter preferRoot: defaults to true because the internal callers
    ///   (TUN enable, the root-upgrade path in `ensureRunningAsync`) restart
    ///   precisely *in order to* obtain a root kernel. A plain user-facing
    ///   "restart kernel" with TUN/gateway off should pass false — otherwise the
    ///   restart silently escalates a perfectly good user-mode kernel to root,
    ///   paying the helper round-trip and running the proxy with privileges the
    ///   current mode does not need.
    func restart(preferRoot: Bool = true) async {
        await stopKernel()
        await ensureRunningAsync(preferRoot: preferRoot)
    }

    /// Start the kernel without stopping first (caller already stopped + swapped
    /// the binary, e.g. KernelManager.activate).
    func launch() async { await ensureRunningAsync() }

    // MARK: - TUN data-plane probe & recovery
    //
    // When macOS re-mounts `utun100` underneath mihomo the interface table and
    // route table look healthy, but every packet mihomo writes hits a stale fd
    // and is dropped (`bad file descriptor / file already closed`). A plain
    // "interface exists?" check cannot see this. The probe round-trips a
    // one-packet UDP DNS query to the fake-ip gateway through the kernel's own
    // dns-hijack and decisions are made by `TUNDataPlaneProbe` — see that file
    // for the state-machine + retry policy.
    //
    // Recovery is one full process restart (not a PATCH toggle): a PATCH cannot
    // re-open a TUN fd, mihomo answers 200 before deciding whether it can apply.
    // The steps mirror `applyTUNState`-root-restart but keep `isBusy`/ownership
    // flags coherent. Third-party routes are untouched — only the kernel's own
    // `route-exclude-address` provenance and `cleanupTUNResidual` are used, both
    // of which already refuse to touch a peer tunnel's owned routes.

    /// Send a one-packet UDP DNS probe **out of the tunnel device** and return
    /// whether the kernel's dns-hijack round-tripped a valid reply within
    /// `timeout` — attributably on that same device.
    ///
    /// Runs with a hard deadline so a missing fd (no reply ever) is reported as
    /// false rather than hanging the recovery orchestrator. The `gateway` MUST be
    /// the same `tunnelDNSAddress` the caller uses for the system DNS redirect.
    ///
    /// `interface` is not advisory — it is the identity predicate:
    ///   * egress is pinned with `IP_BOUND_IF` (the documented way to force a UDP
    ///     socket onto a device; `NWParameters.requiredInterface` cannot be used
    ///     because `NWInterface` has no public initializer, so an interface can
    ///     never be constructed from a name);
    ///   * ingress is attributed with `IP_RECVDSTADDR` — the local address the
    ///     reply landed on — and admitted only when it is the bound device's own
    ///     address (`TUNProbeReplyGate`).
    ///
    /// `IP_RECVIF` would be the natural "which device did this arrive on" signal,
    /// but it is broken on macOS for UDP: it reports index 463380 for a reply
    /// that provably arrived on `en0` (index 7), via the documented C macros.
    /// Comparing it would reject every genuine reply. See `TUNProbeReplyGate`.
    ///
    /// Probing over the default route and accepting any well-formed reply is what
    /// made this check report "应答" for 1400 consecutive rounds against
    /// `198.18.0.0` — the network address of `198.18.0.0/30`, which no host owns.
    /// mihomo's `any:53` hijack answered it whether or not the tunnel worked, so
    /// the probe could never fail on the very condition it exists to detect.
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

    /// Blocking body of `probeTUNDataPlane` — runs off the main actor.
    ///
    /// Raw BSD socket rather than `NWConnection` because only the socket layer
    /// exposes both halves of what identity requires: `IP_BOUND_IF` to pin egress
    /// and `IP_RECVDSTADDR` to learn which local address a datagram landed on. A
    /// socket with neither would be unable to tell "our tunnel answered" from
    /// "something else answered", which is precisely the bug this fixes.
    nonisolated private static func blockingTUNProbe(gateway: String,
                                                     interface: String,
                                                     timeout: TimeInterval) -> Bool {
        let probe = DNSProbe(txID: UInt16.random(in: 1...UInt16.max))
        let payload = probe.query()

        // Resolve the device to a BSD index AND to its own IPv4 address. Both are
        // required: the index pins egress, the address is the identity the reply
        // must match. Either missing → fail closed rather than probe the default
        // route, because an unattributable reply is exactly what must never be
        // counted as health.
        let index = if_nametoindex(interface)
        guard index != 0 else { return false }
        guard let boundAddress = ipv4Address(ofInterface: interface) else { return false }

        let fd = socket(AF_INET, SOCK_DGRAM, 0)
        guard fd >= 0 else { return false }
        defer { close(fd) }

        // Pin egress to the tunnel device. Without this the packet follows the
        // default route and mihomo's hijack answers it regardless of fd health.
        var boundIf = index
        guard setsockopt(fd, IPPROTO_IP, IP_BOUND_IF,
                         &boundIf, socklen_t(MemoryLayout<UInt32>.size)) == 0 else {
            return false
        }
        // Ask the kernel to report the local address each datagram landed on, so
        // the reply can be attributed rather than merely received.
        var on: Int32 = 1
        guard setsockopt(fd, IPPROTO_IP, IP_RECVDSTADDR,
                         &on, socklen_t(MemoryLayout<Int32>.size)) == 0 else {
            return false
        }

        // Hard deadline: a stale fd never replies, and the recovery orchestrator
        // must not be held open waiting for it.
        var tv = timeval(tv_sec: Int(timeout),
                         tv_usec: Int32((timeout - Double(Int(timeout))) * 1_000_000))
        _ = setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

        // Send to the gateway on UDP/53.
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

        // One receive. `recvmsg` so the control message carrying IP_RECVDSTADDR is
        // available; a plain recv would discard exactly the field that makes the
        // reply admissible.
        var buffer = [UInt8](repeating: 0, count: 1500)
        var control = [UInt8](repeating: 0, count: 256)
        var from = sockaddr_storage()
        var msg = msghdr()
        msg.msg_name = withUnsafeMutablePointer(to: &from) { UnsafeMutableRawPointer($0) }
        msg.msg_namelen = socklen_t(MemoryLayout<sockaddr_storage>.size)

        // Both buffers must stay alive AND pinned for the whole `recvmsg` call,
        // and `msg.msg_control` must be assigned inside the same scope that owns
        // the buffer: assigning it in a nested scope that then exits leaves a
        // dangling pointer and the kernel's control data is never readable (the
        // walk below would see zeros and reject every reply).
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

                // Walk the control-message chain while the buffer is valid.
                //
                // Swift does not import `CMSG_FIRSTHDR`/`CMSG_NXTHDR`/`CMSG_DATA`,
                // so the chain is walked by hand against the verified Darwin
                // layout (`sizeof(cmsghdr) == 12`, `CMSG_DATA` at offset 12,
                // `CMSG_SPACE(n)` aligned to 4).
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
                    // Advance by the aligned length, per `CMSG_NXTHDR` semantics.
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

    /// The IPv4 address configured on `interface`, or nil when it has none.
    ///
    /// Used as the probe's identity anchor: `IP_BOUND_IF` pins which device the
    /// packet leaves by, and this address is what the reply's `IP_RECVDSTADDR`
    /// must match for the reply to count as evidence about that device.
    ///
    /// Read through `getifaddrs` rather than `ifconfig` so no process is forked
    /// on a path that can run every few seconds.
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

    /// Run a *single probe cycle*: short-window spaced retries. Returns the
    /// outcomes of each attempt in order (`true` = data plane answered). The
    /// caller owns the sliding-window health state so actor-isolated counters
    /// never need to cross an `inout` boundary into this helper.
    ///
    /// The cycle covers one short window (first attempt, then retries at the
    /// spacings in `delays`) so the orchestrator never carries a partial counter
    /// across 10-minute cadences. A *first*-attempt success still short-circuits
    /// remaining attempts (a fd that answers instantly is healthy and we want to
    /// stop the cycle in ~1 s — not pay 5 more probes). A failure or a late-cycle
    /// success runs the remaining attempts so a half-dead fd (which only answers
    /// after a beat or two, or intermittently) leaves enough evidence in the
    /// window for the state machine to trip on the next pass.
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
            // Do not short-circuit on a mid-cycle success: a fd that only
            // answers after retry/re-mounting is the precise failure we are
            // trying to surface, not a clean signal that the data plane is back.
            _ = ok
        }
        return outcomes
    }

    /// Re-probe the helper for its version (manual "检查" button feedback).
    func refreshHelperVersion() {
        Task { @MainActor in if let v = await fetchHelperVersion() { self.helperVersion = v } }
    }

    /// Fetch the helper version over a fresh connection (reliable, unlike the
    /// cached helper() proxy). Returns nil if unreachable / timed out.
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

    /// Run a shell snippet with administrator privileges.
    ///
    /// - Parameter prompt: Optional explanation presented in a **native** pre-auth
    ///   dialog (`PrivilegedPrompt`) *before* the system password sheet. The OS
    ///   password dialog cannot carry a custom body, so the install/upgrade
    ///   reason is surfaced here first. Declining aborts without elevating —
    ///   osascript is only reached after an explicit confirm.
    ///
    ///   The dialog used to be an AppleScript `display dialog`, whose generic
    ///   caution styling clashed with the rest of the app; the explanation is now
    ///   SwiftUI built from design tokens, and the only remaining AppleScript is
    ///   the privileged `do shell script` itself (no user text is interpolated
    ///   into it any more, removing that escaping surface entirely).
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
        // Ownership guard for DISABLE (GUI-side, works with Helper 1.0.36 too without
        // requiring an upgrade): never turn off system proxy when macOS's current
        // proxy target is another loopback port (e.g. Clash Verge Rev on 7897).
        if !enabled, port > 0, !Self.effectiveSystemProxyMatches(port: port) {
            // Also check if any enabled loopback service is already off — if current
            // proxy points to a *different* loopback port, it's not ours to touch.
            if let currentPort = Self.currentLoopbackSystemProxyPort(), currentPort != port {
                onLog?("系统代理当前指向端口 \(currentPort)（非本实例 \(port)），跳过关闭以免干扰其他代理应用")
                return true
            }
        }
        // Go through a fresh helper connection (callSystemProxy). The cached
        // helper() proxy silently dropped these calls — the helper never logged
        // them — so the toggle reported "系统代理设置失败". A nil result means the
        // helper was unreachable / errored / timed out; fall back to osascript.
        // XPC-9：Helper 明确回 false（写命令半提交/失败，见 helper.err.log
        // 11-06 案例）与 nil 一样走本地 networksetup 回退——旧实现只兜 nil，
        // false 直接把失败抛给 UI，全链路无重试。
        //
        // 超时权衡（P1-7 调用点评估）：本调用点是用户可感知的开关（withEngineBusy
        // 转圈），超时 nil 后确实会走本地回退。不给它单独传更短超时的理由：
        // 缩短只会更早触发「本地回退与仍活着的 Helper 并发写同一 SC 存储」
        // （XPC-9 的半提交形态），60s 只在 Helper 真正僵死时才等满，而那时本地
        // 回退大概率同样失败——等待换确定性，正常路径是秒级返回。
        if let ok = await XPCManager.shared.callSystemProxy(enabled: enabled, port: port), ok {
            return true
        }
        return await Self.setSystemProxyFallback(enabled: enabled, port: port)
    }

    // MARK: - System proxy: GUI-side application (Helper-free fallback + acceptance)

    /// Non-blocking `networksetup` argv runner. EngineControl is @MainActor, so
    /// every fork hops to a background queue; the per-command cap matches the
    /// Helper's ProxyManager budget.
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

    /// Output variant for readback probes (`-get*proxy`).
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

    /// The exact service list the Helper would configure (shared
    /// `ProxyServicePlan`), resolved off the main actor — enumeration forks
    /// networksetup + ifconfig per service. `forceFresh` bypasses the plan's
    /// short cache (diagnostic coverage reads want the live list).
    static func targetProxyServices(forceFresh: Bool = false) async -> [String] {
        await withCheckedContinuation { cont in
            DispatchQueue.global(qos: .userInitiated).async {
                cont.resume(returning: ProxyServicePlan.liveTargetServices(forceFresh: forceFresh))
            }
        }
    }

    /// Apply per-service with the same argv sequence and three-state
    /// acceptance as the Helper's ProxyManager (shared classify). Only `.full`
    /// counts as success, so a partially-written service set surfaces as
    /// `.partial` instead of silently reporting "on".
    @discardableResult
    static func applySystemProxyLocally(services: [String], enabled: Bool, port: Int) async -> SystemProxyApplyOutcome {
        guard !services.isEmpty else { return .failed }
        // `await` cannot chain through `&&` — run each command in order and
        // stop the sequence at the first failure for the service.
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
                // Bypass domains: the single-source `kProxyBypassDomains`
                // (RFC1918 + link-local + CGNAT + Tailscale control plane), argv
                // form — the shell-quoting pitfalls only exist in the string
                // built for the admin escalation below.
                //
                // `-*proxy` writes host/port but does not reliably flip the
                // enable bit on every macOS build — always follow with
                // `-*proxystate on` (mirrors the Helper).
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

    /// 非阻塞 TCP 回环监听探针的唯一实现（合并原 loopbackListenerAlive 与
    /// isLocalPortListening 两份重复代码）。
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

    /// 自证 127.0.0.1:port 有内核在监听（P1-3 的 GUI 回退侧写点）。
    private static func loopbackListenerAlive(port: Int) -> Bool {
        probeLoopbackTCP(port: port, timeoutMs: 500)
    }

    /// Set/clear the macOS system HTTP/HTTPS/SOCKS proxy without the Helper.
    ///
    /// P0 unification: this fallback used to walk *every* enabled service
    /// while the Helper configured the active non-virtual subset — the same
    /// user action wrote a different footprint depending on Helper
    /// availability. Both sides now share `ProxyServicePlan` selection and the
    /// full/partial/failed classification; local per-service writes run as the
    /// app user, with a single admin-escalation retry over the same service
    /// list when they fail (non-admin account).
    static func setSystemProxyFallback(enabled: Bool, port: Int) async -> Bool {
        let services = await targetProxyServices()
        guard !services.isEmpty else {
            NSLog("[ClashHalo] setSystemProxyFallback: no target network services")
            return false
        }
        // 写点自证（P1-3，GUI 回退侧）：Helper 拒绝/缺席后这里就是最后的写点，
        // enable 落笔前同样断言内核 mixed-port 在监听，否则本地写成功只会把
        // 系统流量指进黑洞。
        if enabled {
            guard loopbackListenerAlive(port: port) else {
                NSLog("[ClashHalo] setSystemProxyFallback: 拒绝写系统代理 — 127.0.0.1:\(port) 无监听（内核未起或端口不符）")
                return false
            }
        } else if port > 0 {
            // Ownership guard: only disable proxy on services currently pointing
            // at OUR loopback port — never turn off Clash Verge Rev's system proxy.
            let owned = services.filter { svc in
                for cmd in ["-getwebproxy", "-getsecurewebproxy", "-getsocksfirewallproxy"] {
                    guard let out = runNetworkSetupOutputSync([cmd, svc], timeout: 1.2) else { continue }
                    let p = ProxyServicePlan.parseGetProxyOutput(out)
                    let loopback = p.host == "127.0.0.1" || p.host == "::1" || p.host == "localhost"
                    if p.enabled && loopback && p.port == port { return true }
                }
                return false
            }
            guard !owned.isEmpty else { return true }
            let outcome = await applySystemProxyLocally(services: owned, enabled: false, port: port)
            return outcome.isSuccess
        }
        let outcome = await applySystemProxyLocally(services: services, enabled: enabled, port: port)
        if outcome.isSuccess { return true }

        // Admin escalation retry: same services, full-success shell exit.
        let shell = adminShell(services: services, enabled: enabled, port: port)
        let escaped = shell.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
        let shellLine = "do shell script \"\(escaped)\" with administrator privileges"
        // 知情同意（P1-4）：提权前先弹中文说明框。转义推演（静态核对）：
        // - 说明文本是纯中文字面量 + 数字端口，不含 `"` 与 `\`；Swift 侧 `\\n`
        //   产出 AppleScript 字符串内的换行转义，合法。
        // - `cancel button "取消"`：点「取消」或按 Esc 都会让 osascript 以
        //   error -128 退出（非零），第二条 -e 的 do shell script 不会执行——
        //   不提权、不写任何东西，函数按既有约定返回 false。
        // - shellLine 的 `\` 与 `"` 已按 runAdmin 同款规则转义；adminShell 里的
        //   单引号在 AppleScript 双引号字符串内无需处理（shell 层转义，往返无损）。
        // - 两条 -e 各为一行脚本，避免在单个 -e 里依赖裸换行作语句分隔。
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

    /// C2（LIFE-1 退出兜底）：Helper 缺席时，`performCleanup` 用的**同步**本地
    /// 关系统代理。服务选择复用 `setSystemProxyFallback` 的 `ProxyServicePlan`
    /// （同一份目标清单），off 命令序列与 `applySystemProxyLocally` 一致。
    ///
    /// 约束：整体限时 ~3s（退出不能挂住）；**不弹管理员授权**——退出时无人可点，
    /// 非管理员账号写失败就返回 false，交 Helper 死亡看门狗与下次启动续修。
    /// 超时返回 false，但后台的 off 命令继续尽力完成（每条按服务原子，进程退出
    /// 后 networksetup 子进程由 launchd 收养跑完，写 off 正是退出意图）。
    /// 可从任意线程调用：不依赖 MainActor，信号处理路径也安全。
    nonisolated static func clearSystemProxyLocalSync() -> Bool {
        final class Outcome { var ok = false }
        let outcome = Outcome()
        let sema = DispatchSemaphore(value: 0)
        DispatchQueue.global(qos: .userInitiated).async {
            defer { sema.signal() }
            let services = ProxyServicePlan.liveTargetServices()
            guard !services.isEmpty else { return }
            // Scope to OUR configured mixed-port so quitting ClashHalo never
            // switches off a co-resident proxy client's system proxy.
            let diskText = try? String(contentsOfFile:
                NSHomeDirectory() + "/Library/Application Support/ClashHalo/config.yaml", encoding: .utf8)
            let ourPort = diskText.flatMap {
                KernelStartupPlan.mixedPort(inValue: KernelStartupPlan.topLevelScalar("mixed-port", in: $0), defaultPort: 7890)
            } ?? 7890
            let ownedServices = services.filter { svc in
                for cmd in ["-getwebproxy", "-getsecurewebproxy", "-getsocksfirewallproxy"] {
                    guard let out = runNetworkSetupOutputSync([cmd, svc], timeout: 1.0) else { continue }
                    let p = ProxyServicePlan.parseGetProxyOutput(out)
                    let loopback = p.host == "127.0.0.1" || p.host == "::1" || p.host == "localhost"
                    if p.enabled && loopback && p.port == ourPort { return true }
                }
                return false
            }
            guard !ownedServices.isEmpty else { return }
            let targetServices = ownedServices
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

    private static func runNetworkSetupOutputSync(_ args: [String], timeout: TimeInterval) -> String? {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/sbin/networksetup")
        p.arguments = args
        let pipe = Pipe()
        p.standardOutput = pipe; p.standardError = Pipe()
        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.global())
        timer.schedule(deadline: .now() + timeout)
        timer.setEventHandler { if p.isRunning { p.terminate() } }
        do {
            try p.run()
            timer.resume()
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            p.waitUntilExit()
            timer.cancel()
            return String(data: data, encoding: .utf8)
        } catch {
            timer.cancel()
            return nil
        }
    }

    /// 同步版 networksetup runner，仅供 `clearSystemProxyLocalSync` 在后台队列
    /// 上使用。与 `runNetworkSetup` 同一套 terminate 兜底；每条命令独立限时。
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

    /// The admin-escalation script. Embedded service list and bypass entries
    /// are single-quoted (POSIX `'` → `'\''`) — bare `*.local` / `*.tailscale.com`
    /// are shell globs that would expand against the CWD and hand networksetup
    /// a mangled bypass list. Exit is full-success only: `applied == total`, so
    /// a partial admin pass still reports failure up-stack.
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

    /// Post-apply acceptance readback: for every target service, confirm
    /// HTTP/HTTPS/SOCKS are each enabled, pointing at 127.0.0.1 and at the
    /// mixed-port we just wrote. The merged SCDynamicStore view
    /// (`syncSystemProxyState`) only reflects the primary service — this is
    /// the per-service check that names *which* uplink stayed direct.
    static func verifySystemProxyCoverage(port: Int) async -> (targets: [String], configured: [String], missing: [String]) {
        // Fresh enumeration: this is the diagnostic path (only reached when the
        // write Bool and the merged SCDynamicStore check disagree), so it must
        // not inherit the write path's cache.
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

    /// TCP-connect probe to 127.0.0.1:<port> — the acceptance gate before the
    /// system proxy may point macOS at the mixed-port. macOS does not fall
    /// back to direct when a configured proxy port is dead, so enabling (or
    /// restoring) the proxy in front of a port nothing is listening on is a
    /// full blackout, which is exactly what the suspend/restore brackets exist
    /// to prevent.
    ///
    /// Non-blocking connect + `poll`: a blocking `connect()` is not bounded by
    /// `SO_SNDTIMEO` on macOS, and this gate sits on the MainActor toggle
    /// path — the wait must be structurally capped, not best-effort.
    static func isLocalPortListening(_ port: Int, timeout: TimeInterval = 1.5) async -> Bool {
        guard port > 0 else { return false }
        let timeoutMs = Int32(max(1, timeout * 1000))
        return await withCheckedContinuation { cont in
            DispatchQueue.global(qos: .userInitiated).async {
                cont.resume(returning: Self.probeLoopbackTCP(port: port, timeoutMs: timeoutMs))
            }
        }
    }

    /// Cached file attributes for readConfigFile — avoids the full line scan
    /// when config.yaml hasn't changed since the last call.
    private var rcfCacheMtime: Date?
    private var rcfCache: [String: Any]?

    /// 供外部事务写者（端口转发、配置回滚等）复用的统一 config.yaml 写盘入口：
    /// 强制 atomic + 0600 + ConfigWriteAudit，避免绕过审计链或遗漏权限。
    @discardableResult
    func writeConfigFile(_ text: String, writer: String = #function) -> Bool {
        writeConfig(text, to: configFilePath, writer: writer)
    }

    /// Single choke point for every config.yaml write: atomic replace + 0600.
    /// The file carries subscription secrets in plain text, so the 0600 promise
    /// must hold for every writer (setTopLevelScalars, setTunEnabled,
    /// hardenControllerConfig, setConfig…), not just the config editor.
    ///
    /// Also the single place where the write is audited. Before this, an
    /// unexplained change to the running config (e.g. an eight-key drift from the
    /// activated profile) left no trace at all, and the only recovery was
    /// comparing `config.yaml.bak-*` snapshots — which could not name the key,
    /// the time, or the writer. `writer` is therefore threaded in explicitly so
    /// the log attributes each change to its call site.
    @discardableResult
    private func writeConfig(_ text: String, to path: String, writer: String = #function) -> Bool {
        // Audit at *flattened* granularity, not top-level. Measured on a real
        // machine: a profile switch that repaired `sniffer.enable: false → true`
        // — a real, sha-changing write — logged "(no changes)", because both
        // sides rendered the whole `sniffer:` block as the opaque "(block)" and
        // the map compared equal. An audit log that reports "no changes" for a
        // write that changed the file is worse than no audit log: it is the
        // same class of false-negative this whole investigation set out to kill.
        let before = (try? String(contentsOfFile: path, encoding: .utf8))
            .map(ConfigWriteAudit.flattenedScalars(in:))
        // P1-6：写盘失败不再被 `try?` 吞掉。写入静默失败时磁盘还是旧内容，
        // 而这正是“界面上写成功了，重载后行为却回退”的根因形态，必须能上报。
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
            // 写盘失败时绝不能把这笔改动记成“已发生”：审计日志是排查“谁改了、
            // 什么时候改的”的唯一凭据，一条假记录比没有记录更糟。
            ConfigWriteAudit.record(writer: writer, path: path, changes: ["(write failed — disk unchanged)"])
        } else if let before {
            ConfigWriteAudit.record(
                writer: writer,
                path: path,
                changes: ConfigWriteAudit.changes(from: before, to: after)
            )
        } else {
            // No readable prior file: this write created the config (first install).
            ConfigWriteAudit.record(
                writer: writer,
                path: path,
                changes: ["(created with \(after.count) top-level keys)"]
            )
        }
        return !writeFailed
    }

    /// Read config.yaml and return a dictionary. Used to read fields that mihomo
    /// API doesn't expose (e.g. sniffer).
    func readConfigFile() -> [String: Any]? {
        // mtime-based cache: if the file hasn't been modified since the last
        // successful parse, return the cached dictionary. This is called from
        // refreshConfigs (now 60 s), liveTunBlock, and a few other paths —
        // without the cache each call does a full line scan of a multi-KB file.
        let fm = FileManager.default
        if let attrs = try? fm.attributesOfItem(atPath: configFilePath),
           let mtime = attrs[.modificationDate] as? Date {
            if rcfCacheMtime == mtime, let cached = rcfCache {
                return cached
            }
            rcfCacheMtime = mtime
        }

        guard let text = try? String(contentsOfFile: configFilePath, encoding: .utf8) else { return nil }
        var result: [String: Any] = [:]
        var currentSection: String? = nil
        var currentDict: [String: Any] = [:]
        var lastKey: String? = nil

        for line in text.components(separatedBy: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty || trimmed.hasPrefix("#") { continue }

            // Top-level key
            if !line.hasPrefix(" ") && !line.hasPrefix("\t") && line.contains(":") {
                if let section = currentSection, !currentDict.isEmpty {
                    result[section] = currentDict
                    currentDict = [:]
                }
                lastKey = nil

                let parts = line.split(separator: ":", maxSplits: 1)
                let key = String(parts[0]).trimmingCharacters(in: .whitespaces)
                if parts.count > 1 {
                    let raw = String(parts[1]).trimmingCharacters(in: .whitespaces)
                    // CFG-7：`dns: # 注释` 是块键不是标量。先按 YamlScalar 口径
                    // 剥行尾注释（# 前须空白、引号内 # 是数据）；整段值都是注释
                    // 时同样视为空。否则 currentSection 不更新，dns 的子键会整段
                    // 误归属进上一个 section（如 tun），喂坏 TUN 自愈判定。
                    let value = raw.hasPrefix("#") ? "" : YamlScalar.stripInlineComment(raw)
                    if value.isEmpty {
                        currentSection = key
                    } else {
                        result[key] = parseValue(value)
                    }
                } else {
                    currentSection = key
                }
            }
            // Nested key (2-space indent)
            else if (line.hasPrefix("  ") && !line.hasPrefix("    ")) && line.contains(":") {
                let parts = line.trimmingCharacters(in: .whitespaces).split(separator: ":", maxSplits: 1)
                let key = String(parts[0]).trimmingCharacters(in: .whitespaces)
                lastKey = key
                if parts.count > 1 {
                    let value = String(parts[1]).trimmingCharacters(in: .whitespaces)
                    if value.isEmpty {
                        currentDict[key] = [] as [String]
                    } else {
                        currentDict[key] = parseValue(value)
                    }
                } else {
                    currentDict[key] = [] as [String]
                }
            }
            // Array items (4-space indent or - prefix)
            else if (line.hasPrefix("    ") || line.hasPrefix("  -") || line.hasPrefix("\t\t")) && trimmed.hasPrefix("-") {
                if let key = lastKey {
                    let value = trimmed.dropFirst().trimmingCharacters(in: .whitespaces)
                    var arr = currentDict[key] as? [String] ?? []
                    if let parsedStr = parseValue(value) as? String {
                        arr.append(parsedStr)
                    } else {
                        // Non-string (a bare number / bool in a list). The raw
                        // text still has to lose its comment — this branch
                        // bypasses `parseValue`'s return value, not its cleanup.
                        arr.append(YamlScalar.stripInlineComment(value))
                    }
                    currentDict[key] = arr
                }
            }
        }

        if let section = currentSection, !currentDict.isEmpty {
            result[section] = currentDict
        }

        rcfCache = result
        return result
    }

    /// Scalar interpretation lives in `YamlScalar` so the regression suite can
    /// compile the real rules instead of re-implementing them.
    private func parseValue(_ raw: String) -> Any { YamlScalar.parse(raw) }
}

// MARK: - TunnelDNSLedger 生产适配器

/// `SystemDNSDriving` 的生产实现：转发到本文件的 networksetup 封装。
/// 放在这里（而不是 TunnelDNSLedger.swift）是为了让 Ledger 保持零 impure
/// 依赖——回归套件 Tests/DNSLedger 单独编译真实 Ledger 源码 + 同名 stub。
/// 这是 DNS 记账链路里**唯一**碰真实系统状态的地方。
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
