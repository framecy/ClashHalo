import Foundation
import Combine
import SwiftUI

@MainActor
final class KernelManager: ObservableObject {
    static let shared = KernelManager()
    @AppStorage("kernel.channel") var channel = "stable"   // stable | alpha
    /// 自定义下载源（镜像 / 直链）。留空则使用 GitHub 官方 release 资源。
    /// 网络下载失败时可改用「从文件导入」，完全绕开网络。
    @AppStorage("kernel.customDownloadURL") var customDownloadURL = ""
    @Published var latestTag = ""
    @Published var assetURL = ""
    @Published var checking = false
    @Published var downloading = false
    @Published var progress = 0.0
    @Published var installedTags: [String] = []
    @Published var note = ""
    @Published var builtinVersion = ""   // version of the bundled kernel, if any
    /// A custom/imported kernel waiting for explicit user confirmation before
    /// it may be enabled. Official kernels never enter this state.
    @Published var pendingCustomTrust: CustomKernelTrust?
    /// Last integrity outcome shown in the kernel management card.
    @Published var lastIntegrityStatus = ""
    @Published var lastKernelSource = ""
    /// Re-entrancy guard for kernel binary swap (activateBuiltin / activate).
    /// Protected by @MainActor; prevents two concurrent swapAndLaunch runs from
    /// stopping the kernel and replacing bin/mihomo underneath each other.
    private(set) var switching = false

    struct CustomKernelTrust: Identifiable, Equatable {
        let id = UUID()
        let sha256: String
        let version: String
        let source: String
        let slot: String
        let displayTag: String
    }

    @AppStorage("kernel.stable.tag") var installedStableTag = ""
    @AppStorage("kernel.alpha.date") var installedAlphaDate = ""
    private var tempPublishDate = ""
    private var tempTagName = ""
    private var tempAssetDigest = ""
    @AppStorage("kernel.trustedCustomHashes") private var trustedCustomHashesJSON = ""

    private let dir = NSHomeDirectory() + "/Library/Application Support/ClashHalo/kernels"
    nonisolated private var binPath: String { NSHomeDirectory() + "/Library/Application Support/ClashHalo/bin/mihomo" }
    @AppStorage("kernel.active") var activeTag = "内置"
    /// Version string of the currently running `bin/mihomo` (e.g. "1.19.28"),
    /// refreshed on scan / after activate. UI uses this to decide "使用中" vs "启用".
    @Published var runningVersion = ""

    /// URLSession for GitHub check/download.
    /// CRITICAL: do NOT use `.default` (inherits system HTTP proxy). When ClashHalo
    /// system proxy is ON, that would send GitHub traffic to 127.0.0.1:mixed-port
    /// through the same mihomo we may be about to replace — hangs, "网络错误", or
    /// multi‑minute stalls that look like the App froze. Force direct egress.
    private let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 30
        config.timeoutIntervalForResource = 180
        config.waitsForConnectivity = true
        config.httpAdditionalHeaders = [
            "User-Agent": "ClashHalo",
            "Accept": "application/vnd.github+json"
        ]
        // Empty proxy dictionary = ignore system proxy / PAC for this session.
        config.connectionProxyDictionary = [:]
        return URLSession(configuration: config)
    }()

    /// Whether a kernel is bundled inside the app.
    var hasBuiltin: Bool {
        Bundle.main.url(forResource: "mihomo", withExtension: nil) != nil
            || FileManager.default.fileExists(atPath: Bundle.main.bundlePath + "/Contents/MacOS/mihomo")
    }

    private var bundledMihomoURL: URL? {
        if let u = Bundle.main.url(forResource: "mihomo", withExtension: nil) { return u }
        let macOS = Bundle.main.bundleURL.appendingPathComponent("Contents/MacOS/mihomo")
        return FileManager.default.fileExists(atPath: macOS.path) ? macOS : nil
    }

    private var bundledManifestEntries: [KernelTrust.Entry] {
        if let url = Bundle.main.url(forResource: "kernel-manifest", withExtension: "json"),
           let data = try? Data(contentsOf: url),
           let entries = try? JSONDecoder().decode([KernelTrust.Entry].self, from: data),
           !entries.isEmpty {
            return entries
        }
        // Plain Xcode Debug builds do not run build-debug.sh. The bundled
        // binary is sealed by the app signature, so its own hash is a safe
        // fallback for the built-in slot.
        guard let bundled = bundledMihomoURL,
              let hash = KernelTrust.sha256(ofFileAt: bundled.path) else { return [] }
        let version = Self.readVersion(at: bundled.path) ?? ""
        return [KernelTrust.Entry(sha256: hash, version: version, source: "bundled", trustedAt: nil)]
    }

    private var trustedCustomHashes: Set<String> {
        guard let data = trustedCustomHashesJSON.data(using: .utf8),
              let list = try? JSONDecoder().decode([String].self, from: data) else { return [] }
        return Set(list.compactMap { KernelTrust.normalizeSHA256($0) })
    }

    private func markCustomHashTrusted(_ hash: String) {
        guard let normalized = KernelTrust.normalizeSHA256(hash) else { return }
        var set = trustedCustomHashes
        set.insert(normalized)
        if let data = try? JSONEncoder().encode(Array(set).sorted()),
           let text = String(data: data, encoding: .utf8) {
            trustedCustomHashesJSON = text
        }
    }

    private func officialEntries() -> [KernelTrust.Entry] {
        bundledManifestEntries + KernelTrust.readEntries(at: KernelTrust.officialManifestPath)
    }

    private func customEntries() -> [KernelTrust.Entry] {
        KernelTrust.readEntries(at: KernelTrust.customTrustPath)
    }

    /// Verify that a staged binary is allowed to run. Official hashes must be
    /// present in the bundled manifest or the root-owned official manifest;
    /// custom hashes need an explicit confirmation (and, when the Helper is
    /// installed, a root-owned custom trust record).
    private func ensureKernelTrustedForActivation(stagedPath: String, displayTag: String,
                                                  slot: String, source: String) async -> Bool {
        let computedHash = await Task.detached(priority: .userInitiated) {
            KernelTrust.sha256(ofFileAt: stagedPath)
        }.value
        guard let hash = computedHash else {
            await MainActor.run { self.note = "无法计算内核 SHA-256，已拒绝启用" }
            return false
        }
        let official = officialEntries()
        if KernelTrust.isTrusted(hash: hash, in: official) {
            // Bundled kernels are safe to register on demand: their hash came
            // from the app bundle, not from a user-writable metadata file.
            if XPCManager.shared.checkStatus() == .enabled,
               !KernelTrust.isTrusted(hash: hash, in: KernelTrust.readEntries(at: KernelTrust.officialManifestPath)) {
                let version = (await Task.detached(priority: .utility) { Self.readVersion(at: stagedPath) }.value) ?? ""
                let ok = await XPCManager.shared.callRegisterKernelHash(
                    sha256: hash, version: version, source: "bundled", custom: false)
                if ok != true {
                    await MainActor.run {
                        self.note = "无法向 Helper 登记官方内核哈希，已拒绝 root 启动"
                        AppModel.shared.logKernel("内核信任登记失败：官方 \(hash)")
                    }
                    return false
                }
            }
            await MainActor.run {
                self.lastIntegrityStatus = "官方校验通过"
                self.lastKernelSource = source.isEmpty ? "官方" : source
            }
            return true
        }

        if KernelTrust.isTrusted(hash: hash, in: customEntries())
            || trustedCustomHashes.contains(hash) {
            // If the Helper is installed, root execution requires the root-owned
            // record; a local-only confirmation is not enough for that path.
            if XPCManager.shared.checkStatus() == .enabled,
               !KernelTrust.isTrusted(hash: hash, in: customEntries()) {
                let version = (await Task.detached(priority: .utility) { Self.readVersion(at: stagedPath) }.value) ?? ""
                await MainActor.run {
                    self.note = "自定义内核尚未在 Helper 中登记信任，请重新确认"
                    self.pendingCustomTrust = CustomKernelTrust(
                        sha256: hash, version: version,
                        source: source, slot: slot, displayTag: displayTag)
                }
                return false
            }
            await MainActor.run {
                self.lastIntegrityStatus = "自定义（未经官方校验）"
                self.lastKernelSource = source.isEmpty ? "自定义" : source
            }
            return true
        }

        let version = (await Task.detached(priority: .utility) { Self.readVersion(at: stagedPath) }.value) ?? ""
        await MainActor.run {
            self.pendingCustomTrust = CustomKernelTrust(
                sha256: hash, version: version, source: source, slot: slot, displayTag: displayTag)
            self.note = "该内核不在官方校验清单中，请先确认信任"
        }
        return false
    }

    /// Read the bundled kernel version (mihomo -v) for display, off the main thread.
    func detectBuiltin() {
        guard let bundled = bundledMihomoURL else {
            DispatchQueue.main.async { self.builtinVersion = "" }; return
        }
        DispatchQueue.global().async {
            let v = Self.readVersion(at: bundled.path) ?? ""
            DispatchQueue.main.async { self.builtinVersion = v }
        }
    }

    /// Parse `mihomo -v` output → "1.19.28" (no leading v). nil if unreadable.
    nonisolated private static func readVersion(at path: String) -> String? {
        guard FileManager.default.isExecutableFile(atPath: path) else { return nil }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: path)
        p.arguments = ["-v"]
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = pipe
        do { try p.run() } catch { return nil }
        p.waitUntilExit()
        let out = String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        guard let r = out.range(of: "v?[0-9]+\\.[0-9]+\\.[0-9]+", options: .regularExpression) else { return nil }
        var v = String(out[r])
        if v.hasPrefix("v") { v = String(v.dropFirst()) }
        return v
    }

    /// Version of the kernel currently in `bin/mihomo` (what the app actually runs).
    private func activeBinaryVersion() async -> String? {
        let path = binPath
        return await Task.detached(priority: .utility) {
            Self.readVersion(at: path)
        }.value
    }

    /// Normalize a release tag / version string to "1.19.29" form.
    private static func normalizeVersion(_ raw: String) -> String {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.hasPrefix("v") || s.hasPrefix("V") { s = String(s.dropFirst()) }
        // Alpha tags like "alpha-..." are not semver — return as-is for inequality.
        if let r = s.range(of: "^[0-9]+\\.[0-9]+\\.[0-9]+", options: .regularExpression) {
            return String(s[r])
        }
        return s
    }

    /// Explicit user confirmation for a custom/imported kernel. Records the
    /// hash locally and, when the Helper is installed, in its root-owned trust
    /// store so the Helper can allow a root start later.
    @discardableResult
    func confirmPendingCustomKernelTrust() async -> Bool {
        guard let pending = pendingCustomTrust else { return true }
        if XPCManager.shared.checkStatus() == .enabled {
            let ok = await XPCManager.shared.callRegisterKernelHash(
                sha256: pending.sha256, version: pending.version,
                source: pending.source, custom: true)
            guard ok == true else {
                await MainActor.run {
                    self.note = "无法在 Helper 中登记自定义内核信任"
                }
                return false
            }
        }
        markCustomHashTrusted(pending.sha256)
        await MainActor.run {
            self.pendingCustomTrust = nil
            self.lastIntegrityStatus = "自定义（已确认信任）"
            self.lastKernelSource = pending.source
            self.note = "已确认信任自定义内核 \(pending.version)，可点击启用"
        }
        await MainActor.run {
            AppModel.shared.logKernel("自定义内核信任已确认：\(pending.sha256) (\(pending.version)) from \(pending.source)")
        }
        return true
    }

    /// Switch the active kernel to the bundled one (copy from app → bin) + restart.
    /// Returns true if the new kernel is reachable after the swap.
    @discardableResult
    func activateBuiltin() async -> Bool {
        guard !switching else {
            note = "已有内核切换正在进行，请稍候"
            AppModel.shared.logKernel("内核切换忽略重复请求：switching=true")
            return false
        }
        switching = true
        defer { switching = false }
        let fm = FileManager.default
        guard let bundled = bundledMihomoURL else {
            await MainActor.run { self.note = "内置内核缺失（打包未含 mihomo）" }
            return false
        }

        await MainActor.run { self.note = "正在准备内置内核…" }

        // Stage the binary first so a failed copy never leaves us without a kernel.
        let staged = await Task.detached(priority: .userInitiated) { () -> String? in
            let tmp = NSTemporaryDirectory() + "mihomo.builtin.\(UUID().uuidString)"
            do {
                if fm.fileExists(atPath: tmp) { try fm.removeItem(atPath: tmp) }
                try fm.copyItem(at: bundled, to: URL(fileURLWithPath: tmp))
                try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: tmp)
                return tmp
            } catch {
                return nil
            }
        }.value

        guard let staged else {
            await MainActor.run {
                self.note = "切换失败：无法复制内置内核"
                AppModel.shared.logKernel("内核切换失败：无法复制内置内核到暂存路径")
            }
            return false
        }

        guard await ensureKernelTrustedForActivation(
            stagedPath: staged, displayTag: "内置", slot: "builtin", source: "内置"
        ) else {
            try? fm.removeItem(atPath: staged)
            return false
        }

        await MainActor.run {
            self.note = "正在切换至内置内核…"
            AppModel.shared.logKernel("内核切换：准备切换至内置内核 \(Self.readVersion(at: staged) ?? "未知版本")")
        }
        let ok = await swapAndLaunch(stagedPath: staged, displayTag: "内置")
        if !ok {
            await MainActor.run { self.note = "内置内核切换失败，可重试或改用已下载版本" }
        }
        return ok
    }

    /// Switch to a downloaded kernel: copy binary to unified bin path + restart.
    /// Returns true if the new kernel is reachable after the swap.
    @discardableResult
    func activate(_ tag: String) async -> Bool {
        if tag == "内置" { return await activateBuiltin() }
        guard !switching else {
            note = "已有内核切换正在进行，请稍候"
            AppModel.shared.logKernel("内核切换忽略重复请求（\(tag)）：switching=true")
            return false
        }
        switching = true
        defer { switching = false }
        let slotName = tag == "正式版" ? "stable" : "alpha"
        let src = dir + "/\(slotName)/mihomo"
        let fm = FileManager.default
        guard fm.fileExists(atPath: src) else {
            await MainActor.run { self.note = "内核文件缺失" }
            return false
        }

        await MainActor.run { self.note = "正在准备 \(tag) 内核…" }

        let staged = await Task.detached(priority: .userInitiated) { () -> String? in
            let tmp = NSTemporaryDirectory() + "mihomo.\(slotName).\(UUID().uuidString)"
            do {
                if fm.fileExists(atPath: tmp) { try fm.removeItem(atPath: tmp) }
                try fm.copyItem(atPath: src, toPath: tmp)
                try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: tmp)
                return tmp
            } catch {
                return nil
            }
        }.value

        guard let staged else {
            await MainActor.run {
                self.note = "启用失败：无法复制内核文件"
                AppModel.shared.logKernel("内核切换失败：无法复制 \(tag) 槽位内核到暂存路径")
            }
            return false
        }

        guard await ensureKernelTrustedForActivation(
            stagedPath: staged, displayTag: tag, slot: slotName, source: "已下载 \(tag)"
        ) else {
            try? fm.removeItem(atPath: staged)
            return false
        }

        await MainActor.run {
            self.note = "正在切换至 \(tag) 内核…"
            AppModel.shared.logKernel("内核切换：准备切换至 \(tag) \(Self.readVersion(at: staged) ?? "未知版本")")
        }
        let ok = await swapAndLaunch(stagedPath: staged, displayTag: tag)
        if !ok {
            await MainActor.run { self.note = "启用 \(tag) 失败，可重试或切回内置内核" }
        }
        return ok
    }

    /// Atomic-ish kernel swap:
    /// 1. Stage already prepared at `stagedPath` (download/copy done BEFORE stop)
    /// 2. Temporarily clear system proxy so a dead 127.0.0.1 proxy can't black-hole the Mac
    /// 3. Stop kernel (bounded XPC + killall)
    /// 4. Replace bin/mihomo
    /// 5. Launch + wait for readiness
    /// 6. Restore system proxy if it was on
    ///
    /// This ordering is the fix for "更新内核版本时卡住 / 全局断网": the old path
    /// stopped the kernel first, then did long work, while system proxy still
    /// pointed at 127.0.0.1:7890.
    private func swapAndLaunch(stagedPath: String, displayTag: String) async -> Bool {
        let fm = FileManager.default
        let port = await MainActor.run { AppModel.shared.proxyPort }
        let wasProxyOn = await MainActor.run { AppModel.shared.systemProxyOn }
        // CONN-5：进入前快照 TUN 意图与 DNS 账本。失败路径不会走 UI 的 reapplyTUN，
        // 而内核启动强制 tun off——账本里的 fake-ip DNS 重定向若不还原就是无主黑洞
        // （198.18.x 只在隧道活着时可达）。成功路径不动，reapplyTUN 由 UI 流程负责。
        let wasTunOn = await MainActor.run { AppModel.shared.tunOn }
        let hadTunDNSLedger = TunnelDNSLedger.record(for: .tun) != nil
        // 回滚锚点：activeTag 只在切换成功后才提交给新版本，失败时恢复旧标签。
        let previousActiveTag = await MainActor.run { self.activeTag }

        // CONN-5：失败路径共用的 DNS 还原（幂等：无账即 no-op）。只在停核之后调用；
        // CONN-6 的「中止切换」路径内核未停、TUN 仍活，绝不能还原。
        func restoreTunDNSOnFailure(_ reason: String) async {
            guard wasTunOn || hadTunDNSLedger else { return }
            await MainActor.run {
                AppModel.shared.logKernel("内核切换失败（\(reason)）：还原 TUN DNS 重定向，防止无主残留")
            }
            let ok = await TunnelDNSLedger.restore(owner: .tun, log: { msg in
                Task { @MainActor in AppModel.shared.logKernel(msg) }
            })
            if !ok {
                await MainActor.run {
                    AppModel.shared.logKernel("内核切换失败（\(reason)）：TUN DNS 还原写入失败，账本保留待巡检重试")
                }
            }
        }

        // Drop system proxy BEFORE killing the kernel so traffic can fall back
        // to direct while the swap is in flight.
        if wasProxyOn {
            await MainActor.run { AppModel.shared.logKernel("内核切换：临时关闭系统代理以防断网") }
            // CONN-6：检查写入结果，失败重试一次；仍失败则中止切换（不停核）。
            // 系统代理仍指着 127.0.0.1 时停核 = 全机断网，宁可本次不切换。
            var proxyOff = await EngineControl.shared.setSystemProxy(enabled: false, port: port)
            if !proxyOff {
                await MainActor.run { AppModel.shared.logKernel("内核切换：关闭系统代理失败，重试一次") }
                proxyOff = await EngineControl.shared.setSystemProxy(enabled: false, port: port)
            }
            guard proxyOff else {
                try? fm.removeItem(atPath: stagedPath)
                await MainActor.run {
                    AppModel.shared.logKernel("内核切换：系统代理无法关闭，已中止切换（内核未停，网络不受影响）")
                    self.note = "切换已中止：无法临时关闭系统代理，内核保持运行"
                }
                return false
            }
            await MainActor.run { AppModel.shared.systemProxyOn = false }
        }

        await EngineControl.shared.stopKernel()

        // 回滚备份：先 move 旧 bin 到临时路径（而非直接 remove），
        // 这样替换失败或新内核起不来时都能把原二进制放回去。
        let backupPath = NSTemporaryDirectory() + "mihomo.rollback.\(UUID().uuidString)"
        var hasBackup = false
        if fm.fileExists(atPath: self.binPath) {
            do {
                try fm.moveItem(atPath: self.binPath, toPath: backupPath)
                hasBackup = true
            } catch {
                // 备份失败 = 无法安全回滚。此时内核已停、代理已关，
                // 旧 bin 仍在原位 —— 立即重启它并恢复代理，放弃本次切换。
                await MainActor.run {
                    AppModel.shared.logKernel("内核切换中止：无法备份当前二进制（\(error.localizedDescription)）")
                }
                await EngineControl.shared.launch()
                let oldReady = await AppModel.shared.waitForKernelReady(maxAttempts: 6)
                await restoreTunDNSOnFailure("无法备份当前内核")
                if wasProxyOn {
                    if oldReady {
                        _ = await AppModel.shared.restoreSystemProxy(reason: "内核切换中止", port: port)
                    } else {
                        await MainActor.run {
                            AppModel.shared.showToast("内核未就绪，系统代理未恢复（避免断网）", kind: .warn)
                        }
                    }
                }
                await MainActor.run {
                    self.note = oldReady ? "切换已中止：无法备份当前内核，已恢复原运行"
                                         : "切换已中止：无法备份当前内核，重启后未就绪"
                }
                try? fm.removeItem(atPath: stagedPath)
                return false
            }
        }

        let destBinPath = self.binPath
        let installed = await Task.detached(priority: .userInitiated) { () -> Bool in
            do {
                try fm.createDirectory(
                    atPath: (destBinPath as NSString).deletingLastPathComponent,
                    withIntermediateDirectories: true
                )
                try fm.moveItem(atPath: stagedPath, toPath: destBinPath)
                try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: destBinPath)
                return true
            } catch {
                try? fm.removeItem(atPath: stagedPath)
                return false
            }
        }.value

        guard installed else {
            // 替换失败：把旧二进制放回去，重启它，恢复代理；activeTag 未改。
            if hasBackup { try? fm.moveItem(atPath: backupPath, toPath: self.binPath) }
            await EngineControl.shared.launch()
            await restoreTunDNSOnFailure("替换二进制失败")
            if wasProxyOn {
                _ = await AppModel.shared.restoreSystemProxy(reason: "内核切换回退", port: port)
            }
            await MainActor.run {
                AppModel.shared.logKernel("内核切换失败：替换二进制失败，已回滚并重启原内核")
                self.note = "切换失败：已回滚到原内核"
            }
            return false
        }

        await MainActor.run {
            self.note = "已安装 \(displayTag)，正在启动…"
            AppModel.shared.logKernel("内核切换：新二进制已就位，正在启动 \(displayTag)")
        }

        await EngineControl.shared.launch()

        // Wait for the new kernel instead of a fixed multi-second sleep.
        let ready = await AppModel.shared.waitForKernelReady(maxAttempts: 10)
        await refreshRunningVersion()

        // 最终是否有可用内核（切换成功 or 回滚后旧内核就绪）——只有它才能决定系统代理是否恢复。
        var finalReady = false
        if ready {
            finalReady = true
            await MainActor.run {
                // activeTag 只在启动成功后提交，避免失败后状态指向并不存在的版本。
                self.activeTag = displayTag
                self.note = "已启用 \(displayTag) 内核" + (self.runningVersion.isEmpty ? "" : " \(self.runningVersion)")
                AppModel.shared.logKernel("内核已切换至 \(displayTag)" + (self.runningVersion.isEmpty ? "" : " (\(self.runningVersion))"))
            }
            try? fm.removeItem(atPath: backupPath)
        } else {
            await MainActor.run {
                AppModel.shared.logKernel("内核切换失败：\(displayTag) 启动超时，正在回滚到原内核")
            }
            await EngineControl.shared.stopKernel()
            if hasBackup {
                do {
                    try fm.removeItem(atPath: self.binPath)
                    try fm.moveItem(atPath: backupPath, toPath: self.binPath)
                    try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: self.binPath)
                } catch {
                    await MainActor.run {
                        AppModel.shared.logKernel("回滚二进制失败：\(error.localizedDescription)")
                    }
                }
            }
            await EngineControl.shared.launch()
            let oldReady = await AppModel.shared.waitForKernelReady(maxAttempts: 6)
            await refreshRunningVersion()
            finalReady = oldReady
            await MainActor.run {
                self.activeTag = previousActiveTag
                if hasBackup && oldReady {
                    self.note = "\(displayTag) 启动超时，已回滚到原内核"
                } else if hasBackup {
                    self.note = "启动超时，回滚后内核仍未就绪，请手动重启内核"
                } else {
                    self.note = "\(displayTag) 启动超时，无备份可回滚，请切回内置内核"
                }
                AppModel.shared.logKernel("内核切换回滚完成：原内核\(oldReady ? "已就绪" : "未就绪")")
            }
            // CONN-5：启动超时不会走 UI 的 reapplyTUN，还原 DNS 重定向。
            await restoreTunDNSOnFailure("启动超时")
        }

        // Restore system proxy only if some kernel is actually listening again.
        if wasProxyOn {
            if finalReady {
                // Unified restore: mixed-port liveness gate + write +
                // SCDynamicStore verification in one place.
                _ = await AppModel.shared.restoreSystemProxy(reason: "内核切换", port: port)
            } else {
                await MainActor.run {
                    AppModel.shared.showToast("内核未就绪，系统代理未恢复（避免断网）", kind: .warn)
                }
            }
        }

        return ready
    }

    func scanInstalled() {
        let fm = FileManager.default
        try? fm.createDirectory(atPath: dir, withIntermediateDirectories: true)
        var tags: [String] = []
        if fm.fileExists(atPath: dir + "/stable/mihomo") {
            tags.append("正式版")
        }
        if fm.fileExists(atPath: dir + "/alpha/mihomo") {
            tags.append("Alpha")
        }
        installedTags = tags
        // Keep runningVersion in sync so "使用中" reflects bin reality, not stale activeTag.
        Task { await refreshRunningVersion() }
    }

    /// Refresh `runningVersion` from bin/mihomo -v (off main thread).
    func refreshRunningVersion() async {
        let v = await activeBinaryVersion() ?? ""
        await MainActor.run {
            if self.runningVersion != v { self.runningVersion = v }
        }
    }

    /// Whether the given list row is the kernel actually in use.
    /// `activeTag` alone is not enough: a failed activate can leave activeTag=正式版
    /// while bin/mihomo is still an older build — UI then hides the 启用 button.
    func isSlotInUse(_ tag: String) -> Bool {
        // Must match the remembered slot first.
        guard activeTag == tag else { return false }
        if tag == "内置" {
            // Builtin: running version should match bundled if we know it.
            if builtinVersion.isEmpty || runningVersion.isEmpty { return true }
            return Self.normalizeVersion(builtinVersion) == Self.normalizeVersion(runningVersion)
        }
        // Downloaded slot: compare bin version to the recorded download tag
        // (stable) or accept activeTag when we can't read versions.
        if tag == "正式版" {
            let recorded = Self.normalizeVersion(installedStableTag)
            let run = Self.normalizeVersion(runningVersion)
            if !recorded.isEmpty && !run.isEmpty {
                return recorded == run
            }
            // No recorded tag — trust activeTag only if slot binary version matches bin.
            return true
        }
        if tag == "Alpha" {
            // Alpha tracked by publish date, not semver — if activeTag says Alpha
            // and bin exists, treat as in-use unless we later add alpha version stamps.
            return !runningVersion.isEmpty
        }
        return activeTag == tag
    }

    /// True when the stable slot has a newer binary than the running bin.
    var stableNeedsActivate: Bool {
        guard installedTags.contains("正式版") else { return false }
        let recorded = Self.normalizeVersion(installedStableTag)
        let run = Self.normalizeVersion(runningVersion)
        if !recorded.isEmpty && !run.isEmpty { return recorded != run }
        return activeTag != "正式版"
    }

    func check() async {
        await MainActor.run {
            checking = true
            note = "正在检查更新…"
        }
        defer { Task { @MainActor in self.checking = false } }

        let api = channel == "alpha"
            ? "https://api.github.com/repos/MetaCubeX/mihomo/releases/tags/Prerelease-Alpha"
            : "https://api.github.com/repos/MetaCubeX/mihomo/releases/latest"
        guard let url = URL(string: api) else { return }
        var req = URLRequest(url: url)
        req.timeoutInterval = 30

        let data: Data
        let resp: URLResponse
        do {
            (data, resp) = try await session.data(for: req)
        } catch {
            await MainActor.run {
                self.note = "检查失败：\(Self.shortError(error))（已直连，不经系统代理）"
            }
            return
        }
        if let h = resp as? HTTPURLResponse {
            if h.statusCode == 403 {
                await MainActor.run { self.note = "GitHub API 限流，请稍后再试" }
                return
            }
            if h.statusCode != 200 {
                await MainActor.run { self.note = "检查失败：HTTP \(h.statusCode)" }
                return
            }
        }

        struct Asset: Decodable { let name: String; let browser_download_url: String; let digest: String? }
        struct Release: Decodable {
            let tag_name: String
            let published_at: String
            let assets: [Asset]
        }
        guard let r = try? JSONDecoder().decode(Release.self, from: data) else {
            await MainActor.run { self.note = "解析失败" }
            return
        }

        // darwin-arm64 资源：优先非 compatible / 非 go1xx 变体。
        let arm64Asset = r.assets.first(where: { $0.name.contains("darwin-arm64") && $0.name.hasSuffix(".gz") && !$0.name.contains("compatible") && !$0.name.contains("go1") })
            ?? r.assets.first(where: { $0.name.contains("darwin-arm64") && $0.name.hasSuffix(".gz") })
        let customSource = await MainActor.run {
            self.customDownloadURL.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if customSource.lowercased().hasPrefix("http://") {
            await MainActor.run {
                self.note = "自定义下载源必须使用 HTTPS（已拒绝 http://）"
                self.tempAssetDigest = ""
            }
            return
        }

        await MainActor.run {
            self.latestTag = r.tag_name
            self.tempPublishDate = r.published_at
            self.tempTagName = Self.normalizeVersion(r.tag_name)
            self.tempAssetDigest = arm64Asset?.digest ?? ""
            // 不再因为「已是最新」或「slot 已有新版本」而清空 assetURL ——
            // 那会让「下载内核」按钮直接消失，看起来就像下载失败。
            self.assetURL = customSource.isEmpty ? (arm64Asset?.browser_download_url ?? "") : customSource
        }

        let remoteVersion = Self.normalizeVersion(r.tag_name)
        // Source of truth: bin/mihomo (what the app actually runs), NOT
        // kernel.stable.tag (last successful download record). A download that
        // never activated left stable.tag=1.19.29 while bin stayed 1.19.28 —
        // check then falsely reported "已是最新".
        let runningVersion = await activeBinaryVersion()
        let slotPath = dir + "/\(channel == "alpha" ? "alpha" : "stable")/mihomo"
        let slotHasBinary = FileManager.default.fileExists(atPath: slotPath)
        let currentVersion = runningVersion
            ?? (channel == "stable" && !installedStableTag.isEmpty
                ? Self.normalizeVersion(installedStableTag) : nil)

        if channel == "stable", let current = currentVersion, current == remoteVersion {
            await MainActor.run {
                self.note = "当前运行 \(current) 已是最新；可重新下载，或切换通道"
            }
            return
        }
        if channel == "alpha",
           activeTag == "Alpha",
           installedAlphaDate == r.published_at,
           runningVersion != nil {
            await MainActor.run {
                self.note = "当前运行 Alpha 内核已是最新；可重新下载"
            }
            return
        }

        // If slot already has remoteVersion but bin is older, still keep the download
        // entry visible: the user may want to re-download a corrupt staged file.
        if channel == "stable", slotHasBinary, let run = runningVersion, run != remoteVersion {
            let slotVer = await Task.detached(priority: .utility) {
                Self.readVersion(at: slotPath)
            }.value
            if slotVer == remoteVersion {
                await MainActor.run {
                    self.note = "已下载 \(remoteVersion)（当前运行 \(run)）：点「启用已下载」切换，或重新下载"
                }
                await MainActor.run { self.scanInstalled() }
                return
            }
        }

        if !customSource.isEmpty {
            await MainActor.run {
                self.note = "发现新版本 \(r.tag_name)（当前 \(currentVersion ?? "未知")）；使用自定义下载源"
            }
        } else if arm64Asset != nil {
            await MainActor.run {
                if let current = currentVersion {
                    self.note = "发现新版本 \(r.tag_name)（当前运行 \(current)），可下载"
                } else {
                    self.note = "发现新版本 \(r.tag_name)，可下载"
                }
            }
        } else {
            await MainActor.run {
                self.note = "未找到 darwin-arm64 资源；可填写自定义下载源或「从文件导入」"
            }
        }
    }

    /// 下载 + 校验 + 解压暂存到通道 slot。
    /// C9 契约：**只下载+校验+暂存，不切换运行中的内核**——切换是独立的用户动作
    /// （`activate(_:)`），由 UI 流程拿到暂存 tag 后自行发起并负责 reapplyTUN。
    /// 下载期间当前内核仍在服务流量，本函数不碰 stopKernel / 系统代理。
    /// 兜底：网络失败自动重试 1 次；支持自定义下载源；彻底失败可改用 importLocalKernel。
    ///
    /// Returns the staged display tag ("正式版" / "Alpha") on success, nil on failure.
    @discardableResult
    func download() async -> String? {
        let custom = Self.cleanCustomURL(customDownloadURL)
        let useCustom = !custom.isEmpty
        if !useCustom, !customDownloadURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            await MainActor.run {
                self.note = "自定义下载源必须使用 HTTPS（已拒绝非 HTTPS 地址）"
            }
            return nil
        }
        guard let url = URL(string: useCustom ? custom : assetURL),
              useCustom || !latestTag.isEmpty else {
            await MainActor.run { self.note = "请先检查更新，或填写自定义下载源" }
            return nil
        }
        await MainActor.run {
            self.downloading = true
            self.progress = 0.05
            self.note = "正在下载 \(useCustom ? "自定义内核" : latestTag)…（直连）"
            AppModel.shared.logKernel("内核下载：开始从 \(useCustom ? "自定义源" : "GitHub") 下载 \(latestTag)")
        }
        defer { Task { @MainActor in self.downloading = false } }

        let tmp: URL
        do {
            tmp = try await Self.downloadWithRetry(from: url, session: session, note: { msg in
                Task { @MainActor in self.note = msg }
            })
        } catch {
            await MainActor.run {
                self.note = "下载失败：\(Self.shortError(error)) — 可改用「从文件导入」"
                self.progress = 0
                AppModel.shared.logKernel("内核下载失败：\(Self.shortError(error))，可改用本地导入")
            }
            return nil
        }
        defer { try? FileManager.default.removeItem(at: tmp) }

        // 先落到临时输出，校验通过后再写入 slot —— 失败不破坏已有暂存版本。
        let fm = FileManager.default
        let staged = NSTemporaryDirectory() + "mihomo.stage.\(UUID().uuidString)"
        defer { try? fm.removeItem(atPath: staged) }

        await MainActor.run { self.progress = 0.5; self.note = "正在校验内核文件…" }

        let isGzip = url.pathExtension.lowercased() == "gz"
        let prepared = await Task.detached(priority: .userInitiated) { () -> Bool in
            if isGzip {
                let p = Process(); p.executableURL = URL(fileURLWithPath: "/usr/bin/gunzip")
                p.arguments = ["-c", tmp.path]
                guard FileManager.default.createFile(atPath: staged, contents: nil),
                      let fh = FileHandle(forWritingAtPath: staged) else { return false }
                p.standardOutput = fh
                do { try p.run(); p.waitUntilExit(); try? fh.close(); return p.terminationStatus == 0 }
                catch { return false }
            } else {
                do { try FileManager.default.copyItem(at: tmp, to: URL(fileURLWithPath: staged)); return true }
                catch { return false }
            }
        }.value

        guard prepared else {
            await MainActor.run {
                self.note = "解压失败：文件不是有效的 gzip 或无法读取"
                self.progress = 0
            }
            return nil
        }
        try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: staged)

        var validatedVersion = ""
        switch await Self.validateKernelBinary(at: staged, expectedVersion: useCustom ? nil : tempTagName) {
        case let .invalid(reason):
            await MainActor.run {
                self.note = "内核校验失败：\(reason)"
                self.progress = 0
                AppModel.shared.logKernel("内核下载校验失败：\(reason)，已丢弃")
            }
            return nil
        case let .valid(version):
            validatedVersion = version
            await MainActor.run {
                AppModel.shared.logKernel("内核下载校验通过：\(version)（arm64）")
                if tempTagName.isEmpty { tempTagName = version }
            }
        }

        let computedStagedHash = await Task.detached(priority: .userInitiated) {
            KernelTrust.sha256(ofFileAt: staged)
        }.value
        guard let stagedHash = computedStagedHash else {
            await MainActor.run { self.note = "内核校验失败：无法计算 SHA-256" }
            return nil
        }

        var customTrust: CustomKernelTrust?
        if useCustom {
            customTrust = CustomKernelTrust(
                sha256: stagedHash, version: validatedVersion,
                source: custom, slot: channel == "alpha" ? "alpha" : "stable",
                displayTag: channel == "alpha" ? "Alpha" : "正式版")
            await MainActor.run {
                self.lastIntegrityStatus = "自定义（未经官方校验）"
                self.lastKernelSource = custom
                AppModel.shared.logKernel("自定义内核 SHA-256：\(stagedHash)，等待用户确认信任")
            }
        } else {
            guard let expected = KernelTrust.normalizeSHA256(tempAssetDigest) else {
                await MainActor.run {
                    self.note = "官方 Release 未提供 SHA-256 校验值，已拒绝下载"
                    self.progress = 0
                    AppModel.shared.logKernel("官方内核校验失败：Release 资产缺少 digest，已丢弃")
                }
                return nil
            }
            guard stagedHash == expected else {
                await MainActor.run {
                    self.note = "内核校验失败：SHA-256 与官方 Release 不一致"
                    self.progress = 0
                    AppModel.shared.logKernel("官方内核校验失败：期望 \(expected)，实际 \(stagedHash)")
                }
                return nil
            }
            let source = "github:\(latestTag)"
            if XPCManager.shared.checkStatus() == .enabled {
                let registered = await XPCManager.shared.callRegisterKernelHash(
                    sha256: stagedHash, version: validatedVersion, source: source, custom: false)
                if registered != true {
                    await MainActor.run {
                        AppModel.shared.logKernel("官方内核哈希登记失败：\(stagedHash)，root 启动前需重新登记")
                    }
                }
            }
            await MainActor.run {
                self.lastIntegrityStatus = "官方校验通过"
                self.lastKernelSource = source
                AppModel.shared.logKernel("官方内核 SHA-256 校验通过：\(stagedHash)")
            }
        }

        let slotName = channel == "alpha" ? "alpha" : "stable"
        let tagDir = dir + "/\(slotName)"
        let out = tagDir + "/mihomo"
        do {
            try fm.createDirectory(atPath: tagDir, withIntermediateDirectories: true)
            if fm.fileExists(atPath: out) { try fm.removeItem(atPath: out) }
            try fm.moveItem(atPath: staged, toPath: out)
            try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: out)
        } catch {
            await MainActor.run {
                self.note = "暂存失败：\(Self.shortError(error))"
                self.progress = 0
            }
            return nil
        }

        await MainActor.run {
            self.progress = 0.9
            if channel == "stable" {
                installedStableTag = tempTagName
            } else {
                installedAlphaDate = tempPublishDate
            }
            scanInstalled()
            if let customTrust {
                self.pendingCustomTrust = customTrust
            }
        }
        let tag = channel == "alpha" ? "Alpha" : "正式版"
        await MainActor.run {
            self.progress = 1
            self.note = customTrust == nil
                ? "已下载 \(tag) \(self.tempTagName)，点下方「启用」切换"
                : "已下载自定义内核 \(tag) \(self.tempTagName)，请先确认信任后再启用"
        }
        return tag
    }

    /// 网络下载失败时的兜底：从本地 .gz / 裸二进制导入内核。
    /// 校验 arm64 + 版本可读后写入当前通道 slot，完全绕开网络。
    @discardableResult
    func importLocalKernel(from url: URL) async -> String? {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let fm = FileManager.default
        let tmp = NSTemporaryDirectory() + "mihomo.import.\(UUID().uuidString)"
        let staged = NSTemporaryDirectory() + "mihomo.import.bin.\(UUID().uuidString)"
        defer { try? fm.removeItem(atPath: tmp); try? fm.removeItem(atPath: staged) }

        await MainActor.run { self.note = "正在读取本地内核文件…" }
        do {
            try fm.copyItem(at: url, to: URL(fileURLWithPath: tmp))
        } catch {
            await MainActor.run { self.note = "导入失败：无法读取文件（\(Self.shortError(error))）" }
            return nil
        }

        let isGzip = url.pathExtension.lowercased() == "gz"
        let prepared = await Task.detached(priority: .userInitiated) { () -> Bool in
            if isGzip {
                let p = Process(); p.executableURL = URL(fileURLWithPath: "/usr/bin/gunzip")
                p.arguments = ["-c", tmp]
                guard FileManager.default.createFile(atPath: staged, contents: nil),
                      let fh = FileHandle(forWritingAtPath: staged) else { return false }
                p.standardOutput = fh
                do { try p.run(); p.waitUntilExit(); try? fh.close(); return p.terminationStatus == 0 }
                catch { return false }
            } else {
                do { try FileManager.default.copyItem(atPath: tmp, toPath: staged); return true }
                catch { return false }
            }
        }.value
        guard prepared else {
            await MainActor.run { self.note = "导入失败：文件不是有效的 gzip 或无法读取" }
            return nil
        }
        try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: staged)

        switch await Self.validateKernelBinary(at: staged, expectedVersion: nil) {
        case let .invalid(reason):
            await MainActor.run { self.note = "导入失败：\(reason)" }
            return nil
        case let .valid(version):
            await MainActor.run {
                tempTagName = version
                AppModel.shared.logKernel("本地内核导入校验通过：\(version)")
            }
        }

        let computedImportedHash = await Task.detached(priority: .userInitiated) {
            KernelTrust.sha256(ofFileAt: staged)
        }.value
        guard let importedHash = computedImportedHash else {
            await MainActor.run { self.note = "导入失败：无法计算 SHA-256" }
            return nil
        }

        let slotName = channel == "alpha" ? "alpha" : "stable"
        let tagDir = dir + "/\(slotName)"
        let out = tagDir + "/mihomo"
        do {
            try fm.createDirectory(atPath: tagDir, withIntermediateDirectories: true)
            if fm.fileExists(atPath: out) { try fm.removeItem(atPath: out) }
            try fm.moveItem(atPath: staged, toPath: out)
            try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: out)
        } catch {
            await MainActor.run { self.note = "导入失败：无法写入内核目录（\(Self.shortError(error))）" }
            return nil
        }

        await MainActor.run {
            if channel == "stable" {
                installedStableTag = tempTagName
            } else {
                installedAlphaDate = ISO8601DateFormatter().string(from: Date())
            }
            scanInstalled()
            let displayTag = channel == "alpha" ? "Alpha" : "正式版"
            self.pendingCustomTrust = CustomKernelTrust(
                sha256: importedHash, version: tempTagName,
                source: url.path, slot: slotName, displayTag: displayTag)
            self.lastIntegrityStatus = "自定义（未经官方校验）"
            self.lastKernelSource = url.lastPathComponent
            note = "已导入 \(displayTag) \(tempTagName)，请先确认信任后再启用"
        }
        return channel == "alpha" ? "Alpha" : "正式版"
    }

    // MARK: - Download integrity & fallbacks

    private static func cleanCustomURL(_ raw: String) -> String {
        let s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard s.lowercased().hasPrefix("https://"), let url = URL(string: s),
              url.scheme?.lowercased() == "https", url.host != nil else { return "" }
        return s
    }

    private enum DownloadError: LocalizedError {
        case httpStatus(Int)
        var errorDescription: String? {
            switch self {
            case let .httpStatus(code):
                if code == 403 { return "HTTP 403（GitHub 限流或拒绝访问）" }
                if code == 404 { return "HTTP 404（资源不存在）" }
                return "HTTP \(code)"
            }
        }
    }

    /// 下载失败自动重试 1 次（退避 2s）；4xx 立即失败（重试无意义）。
    private static func downloadWithRetry(from url: URL, session: URLSession,
                                          note: @escaping (String) -> Void) async throws -> URL {
        let attempts = 2
        var lastError: Error = DownloadError.httpStatus(0)
        for i in 1...attempts {
            do {
                let (file, resp) = try await session.download(from: url)
                if let h = resp as? HTTPURLResponse, !(200...399).contains(h.statusCode) {
                    try? FileManager.default.removeItem(at: file)
                    throw DownloadError.httpStatus(h.statusCode)
                }
                return file
            } catch {
                lastError = error
                var fatal = false
                if let de = error as? DownloadError, case let .httpStatus(code) = de {
                    fatal = (400...499).contains(code)
                }
                if !fatal && i < attempts {
                    note("下载失败（\(shortError(error))），2 秒后自动重试…")
                    try? await Task.sleep(nanoseconds: 2_000_000_000)
                }
            }
        }
        throw lastError
    }

    private enum KernelValidation {
        case valid(version: String)
        case invalid(String)
    }

    /// 校验暂存二进制：大小 >1MB + Mach-O arm64 + `mihomo -v` 版本可读。
    /// GitHub release 不提供 .sha256 资产，旧校验永远降级为大小检查——
    /// 这里用「能执行且版本符合预期」替代虚假的安全承诺。
    private static func validateKernelBinary(at path: String, expectedVersion: String? = nil) async -> KernelValidation {
        let fm = FileManager.default
        guard fm.fileExists(atPath: path) else { return .invalid("文件不存在") }
        let size = (try? fm.attributesOfItem(atPath: path)[.size] as? NSNumber)?.intValue ?? 0
        guard size > 1_000_000 else { return .invalid("文件过小（\(size) 字节），可能不完整") }
        guard isArm64MachO(at: path) else { return .invalid("不是 arm64 架构的可执行文件") }
        guard let v = readVersion(at: path) else { return .invalid("无法读取内核版本（mihomo -v 失败）") }
        if let expected = expectedVersion, !expected.isEmpty {
            let want = normalizeVersion(expected)
            if !want.isEmpty && normalizeVersion(v) != want {
                return .invalid("版本不符：期望 \(expected)，实际 \(v)")
            }
        }
        return .valid(version: v)
    }

    /// 读取 Mach-O header 判断 arm64（thin 64-bit 或 universal）。
    private static func isArm64MachO(at path: String) -> Bool {
        guard let fh = FileHandle(forReadingAtPath: path),
              let header = try? fh.read(upToCount: 8), header.count >= 8 else { return false }
        try? fh.close()
        let b = [UInt8](header)
        let magic = UInt32(b[0]) | (UInt32(b[1]) << 8) | (UInt32(b[2]) << 16) | (UInt32(b[3]) << 24)
        if magic == 0xfeedfacf { // MH_MAGIC_64 (little-endian file)
            let cpu = UInt32(b[4]) | (UInt32(b[5]) << 8) | (UInt32(b[6]) << 16) | (UInt32(b[7]) << 24)
            return cpu == 0x0100000c // CPU_TYPE_ARM64 | CPU_ARCH_ABI64
        }
        return magic == 0xcafebabe || magic == 0xbebafeca // universal binary
    }

    /// Compact, user-facing error text (no huge URLSession dump).
    private static func shortError(_ error: Error) -> String {
        let ns = error as NSError
        if ns.domain == NSURLErrorDomain {
            switch ns.code {
            case NSURLErrorTimedOut: return "连接超时"
            case NSURLErrorNotConnectedToInternet: return "无网络"
            case NSURLErrorNetworkConnectionLost: return "连接中断"
            case NSURLErrorCannotFindHost, NSURLErrorDNSLookupFailed: return "无法解析主机"
            case NSURLErrorCannotConnectToHost: return "无法连接主机"
            case NSURLErrorSecureConnectionFailed: return "TLS 失败"
            default: break
            }
        }
        let s = error.localizedDescription
        return s.count > 80 ? String(s.prefix(80)) + "…" : s
    }
}
