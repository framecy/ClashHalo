import Foundation
import Combine
import SwiftUI

// MARK: - Import-time YAML preview

/// Lightweight, line-based summary of a YAML config, shown before an import is committed.
struct YAMLPreview: Equatable {
    var nodeCount: Int = 0
    var groupCount: Int = 0
    var ruleCount: Int = 0
    var hasProxyProviders: Bool = false
    var bytes: Int = 0
    var nodeNames: [String] = []
}

// MARK: - ConfigStore

@MainActor final class ConfigStore: ObservableObject {
    @Published var profiles: [Profile] = []
    /// 订阅跨 await 操作期间，不允许配置页删除/刷新/编辑 profile。
    var providerMutationInFlight = false
    @AppStorage("config.active") var activeID = ""

    /// Set by `removeAll()`, cleared by any import. Without it the wipe does not survive a
    /// relaunch: `load()` seeds a "默认配置" from config.yaml whenever the manifest is empty.
    @AppStorage("config.wiped") var wiped = false

    private let dir = NSHomeDirectory() + "/Library/Application Support/ClashHalo/profiles"
    private let configPath = NSHomeDirectory() + "/Library/Application Support/ClashHalo/config.yaml"
    private var manifestPath: String { dir + "/manifest.json" }
    private let fm = FileManager.default


    func path(_ id: String) -> String { dir + "/\(id).yaml" }

    /// 抓取远程内容：直连优先，直连遇 DNS/超时/连接拒绝/403 自动回退当前系统代理一次。

    /// profiles/*.yaml 的唯一写盘入口：atomic write 默认落 0644，写完必须收回 0600，
    /// 因为 profile 含订阅凭据。
    @discardableResult
    private func writeProfileFile(_ id: String, _ text: String) -> Bool {
        let p = path(id)
        do {
            try text.write(toFile: p, atomically: true, encoding: .utf8)
            try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: p)
            return try String(contentsOfFile: p, encoding: .utf8) == text
        } catch { return false }
    }

    func writeProviderProfile(_ id: String, text: String) throws {
        guard profiles.contains(where: { $0.id == id }), writeProfileFile(id, text) else {
            throw ProviderOperationError.message("无法写入订阅所属配置，未完成保存")
        }
    }

    func finishProviderProfile(_ id: String, text: String, applied: Bool) -> Bool {
        guard let i = profiles.firstIndex(where: { $0.id == id }) else { return false }
        profiles[i].updatedAt = Date()
        profiles[i].isApplied = applied
        profiles[i].appliedHash = applied ? Sha1.hex(text) : nil
        return save()
    }

    /// 覆写前备份：`<id>.yaml.bak-<时间戳>`，只保留最近 3 份，同样 0600。
    private func backupProfileFile(_ id: String) {
        let src = path(id)
        guard fm.fileExists(atPath: src) else { return }
        let df = DateFormatter()
        df.dateFormat = "yyyyMMdd-HHmmss"
        let dst = src + ".bak-" + df.string(from: Date())
        try? fm.copyItem(atPath: src, toPath: dst)
        try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: dst)
        pruneBackups(id, keeping: 3)
    }

    /// 备份清理：时间戳定宽，字典序即时间序。删除 profile 时用 keeping=0 连备份一起清，
    /// 因为备份含同样的凭据。
    private func pruneBackups(_ id: String, keeping: Int) {
        let prefix = (path(id) as NSString).lastPathComponent + ".bak-"
        guard let items = try? fm.contentsOfDirectory(atPath: dir) else { return }
        let baks = items.filter { $0.hasPrefix(prefix) }.sorted()
        for name in baks.dropLast(keeping) {
            try? fm.removeItem(atPath: dir + "/" + name)
        }
    }

    func load() {
        // profiles 目录装着订阅凭据：0700。createDirectory 的 attributes 只对新建生效，
        // 已存在的 0755 目录需要显式修复。
        try? fm.createDirectory(atPath: dir, withIntermediateDirectories: true,
                                attributes: [.posixPermissions: 0o700])
        try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir)
        if let data = fm.contents(atPath: manifestPath),
           var list = try? JSONDecoder().decode([Profile].self, from: data) {
            for i in list.indices {
                if list[i].source == "remote" {
                    list[i].url = KeychainHelper.read(key: list[i].id)
                }
            }
            profiles = list
        }
        loadProviderSources()
        // Not after an explicit wipe, where an empty list is the state the user asked for.
        if profiles.isEmpty && !wiped {
            let id = UUID().uuidString
            let defaultContent = """
            mixed-port: 7890
            mode: rule
            log-level: info
            geox-url:
              mmdb: https://cdn.jsdelivr.net/gh/MetaCubeX/meta-rules-dat@release/geoip.metadb
              asn: https://github.com/P3TERX/GeoLite.mmdb/raw/download/GeoLite2-ASN.mmdb
              geosite: https://cdn.jsdelivr.net/gh/Loyalsoldier/v2ray-rules-dat@release/geosite.dat
              geoip: https://cdn.jsdelivr.net/gh/Loyalsoldier/v2ray-rules-dat@release/geoip.dat
            """
            var content = (try? String(contentsOfFile: configPath, encoding: .utf8)) ?? defaultContent
            if content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                content = defaultContent
            }
            writeProfileFile(id, content)
            let p = Profile(id: id, name: "默认配置", source: "local", url: nil, importedAt: Date(), updatedAt: Date())
            profiles = [p]; activeID = id; save()
        }
        if activeID.isEmpty { activeID = profiles.first?.id ?? "" }
        var reconciled = false
        for i in profiles.indices where profiles[i].isApplied == nil {
            profiles[i].isApplied = true
            reconciled = true
            if profiles[i].id == activeID,
               let text = try? String(contentsOfFile: path(profiles[i].id), encoding: .utf8) {
                profiles[i].appliedHash = Sha1.hex(text)
            }
        }
        if reconciled { save() }
        // 修复存量 profile 权限：它们含订阅凭据，可能仍是 0644。
        for p in profiles {
            try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: path(p.id))
        }
    }

    @discardableResult
    func save() -> Bool {
        var failedIDs: [String] = []
        let sanitized = profiles.map { p -> Profile in
            if let u = p.url {
                if !KeychainHelper.save(key: p.id, value: u) {
                    failedIDs.append(p.id)
                }
            }
            var copy = p
            copy.url = nil  // 隐私不变量：manifest.json 绝不能含真实订阅 URL，它会随备份和手动拷贝流出
            return copy
        }
        var ok = true
        if !failedIDs.isEmpty {
            let list = failedIDs.map { String($0.prefix(8)) }.joined(separator: ", ")
            AppModel.appendAppLog("配置保存：订阅 URL 写入 Keychain 失败 [id=\(list)]（镜像文件可能仍可用）")
            ok = false
        }
        do {
            let data = try JSONEncoder().encode(sanitized)
            // Atomic: a torn manifest makes load() silently rebuild a single "默认配置"
            // profile from config.yaml, orphaning every profiles/<id>.yaml.
            try data.write(to: URL(fileURLWithPath: manifestPath), options: [.atomic])
        } catch {
            AppModel.appendAppLog("配置保存：manifest.json 写入失败 \(error.localizedDescription)")
            return false
        }
        return ok
    }

    func content(_ id: String) -> String { (try? String(contentsOfFile: path(id), encoding: .utf8)) ?? "" }

    /// Restore a portable backup into the local store. The caller must reload the kernel and
    /// apply preferences after a successful return.
    @discardableResult
    func restoreBackup(_ bundle: BackupBundle) -> Bool {
        guard bundle.schemaVersion <= BackupBundle.currentSchema,
              BackupService.hasSafeProfileIDs(bundle) else { return false }
        let stamp = Int(Date().timeIntervalSince1970)
        let rollbackDir = dir + "/pre-restore-\(stamp)"
        try? fm.createDirectory(atPath: rollbackDir, withIntermediateDirectories: true,
                                attributes: [.posixPermissions: 0o700])
        if fm.fileExists(atPath: manifestPath) {
            try? fm.copyItem(atPath: manifestPath, toPath: rollbackDir + "/manifest.json")
        }
        for p in profiles {
            let src = path(p.id)
            if fm.fileExists(atPath: src) {
                try? fm.copyItem(atPath: src, toPath: rollbackDir + "/\(p.id).yaml")
            }
        }

        for p in bundle.profiles {
            guard writeProfileFile(p.id, p.content) else { return false }
        }

        let restored: [Profile] = bundle.profiles.map { p in
            Profile(id: p.id, name: p.name, source: p.source, url: p.url,
                    importedAt: p.importedAt, updatedAt: p.updatedAt,
                    isApplied: p.isApplied, appliedHash: p.appliedHash)
        }
        profiles = restored
        activeID = restored.contains(where: { $0.id == bundle.activeProfileID })
            ? bundle.activeProfileID
            : (restored.first?.id ?? "")
        wiped = false
        guard save() else { return false }

        if let running = bundle.runningConfig, !running.isEmpty {
            do {
                try running.write(toFile: configPath, atomically: true, encoding: .utf8)
                try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: configPath)
            } catch {
                return false
            }
        }
        return true
    }
    @discardableResult
    func saveContent(_ id: String, _ text: String) -> Bool {
        guard !providerMutationInFlight, writeProfileFile(id, text) else { return false }
        touch(id)
        if let i = profiles.firstIndex(where: { $0.id == id }) {
            profiles[i].appliedHash = nil
            profiles[i].isApplied = false
            return save()
        }
        return false
    }
    private func touch(_ id: String) { if let i = profiles.firstIndex(where: { $0.id == id }) { profiles[i].updatedAt = Date(); save() } }

    /// Persist a new local YAML as a draft (`isApplied = false`). Does **not** write
    /// `config.yaml` or reload the kernel; pass the returned id to `commit(_:)` for that.
    @discardableResult
    func importLocalDraft(name: String, content: String) -> String? {
        let id = UUID().uuidString
        // 写盘失败必须能被界面看见，否则列表里会留下读不出内容的条目。
        guard writeProfileFile(id, Self.normalizeForWrite(content, context: "导入本地配置「\(name)」")) else {
            AppModel.appendAppLog("[Profiles] 导入「\(name)」失败：写入文件失败")
            return nil
        }
        let p = Profile(id: id, name: name, source: "local", url: nil,
                        importedAt: Date(), updatedAt: Date(), isApplied: false, appliedHash: nil)
        profiles.append(p); wiped = false; save(); return id
    }

    @discardableResult
    func importRemoteDraft(name: String, url: String, content: String) -> String? {
        let id = UUID().uuidString
        guard writeProfileFile(id, Self.normalizeForWrite(content, context: "导入订阅「\(name)」")) else {
            AppModel.appendAppLog("[Subscriptions] 导入「\(name)」失败：写入文件失败")
            return nil
        }
        let p = Profile(id: id, name: name, source: "remote", url: url,
                        importedAt: Date(), updatedAt: Date(), isApplied: false, appliedHash: nil)
        profiles.append(p); wiped = false; save(); return id
    }

    /// 抓取订阅内容的唯一入口，失败时带回可区分的原因。
    func fetchPayload(_ url: String, progress: ((String) -> Void)? = nil) async -> Result<RawPayload, SubscriptionFetchFailure> {
        let result = await SubscriptionFetch.fetchWithProxyFallback(url) { msg in
            AppModel.shared.logKernel("[订阅下载] \(msg)")
            progress?(msg)
        }
        switch result {
        case .success(let payload):
            AppModel.shared.logKernel("[订阅下载] 下载成功（\(payload.route.label)，\(payload.byteCount) 字节，编码 \(payload.encoding)）")
        case .failure(let failure):
            AppModel.shared.logKernel("[订阅下载] 下载失败：\(failure.message)（已尝试直连及系统代理回退）")
        }
        return result
    }

    func importRemoteDraft(name: String, url: String) async -> String? {
        switch await fetchPayload(url) {
        case .success(let payload):
            // 不要用 `contains(":")` 预筛：base64 字母表不含冒号。
            let sniff = SubscriptionSniff.detect(payload.text)
            if case .empty = sniff.kind {
                AppModel.shared.logKernel("[订阅导入] 「\(name)」失败：内容为空")
                return nil
            }
            let id = importRemoteDraft(name: name, url: url, content: payload.text)
            if id == nil {
                AppModel.shared.logKernel("[订阅导入] 「\(name)」写入配置文件失败")
            } else {
                AppModel.shared.logKernel("[订阅导入] 「\(name)」已存为草稿（识别：\(sniff.reason)，路径：\(payload.route.label)）")
            }
            return id
        case .failure(let failure):
            AppModel.shared.logKernel("[订阅导入] 「\(name)」失败：\(failure.message)")
            AppModel.appendAppLog("[Subscriptions] 导入「\(name)」失败：\(failure.message)")
            return nil
        }
    }

    @discardableResult
    func addLocal(name: String, content: String) -> String? {
        importLocalDraft(name: name, content: content)
    }

    @discardableResult
    func importRemote(name: String, url: String) async -> String? {
        await importRemoteDraft(name: name, url: url)
    }

    /// 刷新结果：带回**可显示的原因**，因为链接过期、返回登录页等情况需要用户采取不同的处理。
    enum ProfileRefreshOutcome: Equatable {
        case ok
        case failed(String)

        var isSuccess: Bool { if case .ok = self { return true }; return false }
        var message: String? { if case .failed(let m) = self { return m }; return nil }
    }

    func updateRemote(_ id: String) async -> ProfileRefreshOutcome {
        guard !providerMutationInFlight else { return .failed("正在修改订阅，请稍后重试") }
        let before = content(id)
        guard let p = profiles.first(where: { $0.id == id }) else { return .failed("配置文件不存在") }
        guard let url = p.url else { return .failed("该配置没有订阅地址") }

        let payload: RawPayload
        switch await fetchPayload(url) {
        case .success(let value):
            payload = value
        case .failure(let failure):
            let message = ImportDiagnostics.fetchFailure(failure).headline
            AppModel.appendAppLog("[Subscriptions] 刷新「\(p.name)」失败：\(message)")
            return .failed(message)
        }

        let sniff = SubscriptionSniff.detect(payload.text)
        var normalized = ""
        var acceptedViaKernelFallback = false
        switch sniff.kind {
        case .mihomoYAML:
            normalized = SubscriptionSniff.normalize(payload.text)
        case .shareLinks:
            // profile 里存的是**转换后**的 YAML，刷新时必须再转换一次；
            // 直接写入原始 base64 会让下一次 reload 失败。
            let converted = Self.normalizedForProfile(payload.text)
            guard converted.converted, !converted.yaml.isEmpty else {
                let message = "分享链接列表无法转换成配置：\(converted.skipped.joined(separator: "；"))"
                logRefreshFailure(p.name, message)
                return .failed(message)
            }
            normalized = converted.yaml
        case .empty:
            logRefreshFailure(p.name, "订阅返回了空内容（可能是限流或链接失效）")
            return .failed("订阅返回了空内容（可能是限流或链接失效）")
        case .htmlPage, .singboxJSON, .surgeLike:
            let message = ImportDiagnostics.message(for: sniff, asProfile: true).summary
            logRefreshFailure(p.name, message)
            return .failed(message)
        case .unknownText:
            // 行扫描没认出来，但文本可能是合法 YAML（如冷门顶层键 / 锚点结构）：
            // 由内置 mihomo `-t` 裁决。
            let candidate = SubscriptionSniff.normalize(payload.text)
            let verdict = await engineValidate(candidate)
            guard case .valid = verdict else {
                let message = "未识别为 Clash 配置，且内核校验未通过（\(sniff.reason)）"
                logRefreshFailure(p.name, message)
                return .failed(message)
            }
            normalized = candidate
            acceptedViaKernelFallback = true
        }

        if acceptedViaKernelFallback {
            Self.logSubscriptionRisks(sniff: sniff, payload: payload, name: p.name)
            guard !providerMutationInFlight, self.content(id) == before,
                  profiles.contains(where: { $0.id == id }) else { return .failed("刷新期间配置被修改，已放弃写入") }
            backupProfileFile(id)
            guard writeProfileFile(id, normalized) else { return .failed("写入配置文件失败（检查磁盘权限）") }
            touch(id)
            AppModel.shared.logKernel("[订阅刷新] 「\(p.name)」行扫描未命中白名单键，但内核预检通过，已按 YAML 更新（\(payload.route.label)）")
            return .ok
        }

        // 内容必须带 mihomo 配置特征，否则仅在内核 `-t` 认可时放行。
        let looksConfig = Self.looksLikeMihomoConfig(normalized)
        let kernelAccepts = looksConfig ? true : (await engineValidate(normalized) == .valid)
        guard looksConfig || kernelAccepts else {
            logRefreshFailure(p.name, "订阅内容不是 mihomo 配置（缺少 proxies 等顶层键，且内核预检未通过）")
            return .failed("订阅内容不是 mihomo 配置（缺少 proxies 等顶层键）")
        }

        Self.logSubscriptionRisks(sniff: sniff, payload: payload, name: p.name)

        guard !providerMutationInFlight, self.content(id) == before,
              profiles.contains(where: { $0.id == id }) else { return .failed("刷新期间配置被修改，已放弃写入") }
        backupProfileFile(id)
        guard writeProfileFile(id, normalized) else {
            logRefreshFailure(p.name, "写入配置文件失败（检查磁盘权限）")
            return .failed("写入配置文件失败（检查磁盘权限）")
        }
        touch(id)
        AppModel.shared.logKernel("[订阅刷新] 「\(p.name)」配置文件已更新（\(payload.route.label)，\(normalized.utf8.count) 字节）")
        return .ok
    }

    private func logRefreshFailure(_ name: String, _ reason: String) {
        AppModel.shared.logKernel("[订阅刷新] 「\(name)」失败：\(reason)")
        AppModel.appendAppLog("[Subscriptions] 刷新「\(name)」失败：\(reason)")
    }

    private func engineValidate(_ text: String) async -> ConfigValidation {
        await EngineControl.shared.validateConfig(candidate: text)
    }

    /// 顶层键判据的**唯一**实现是 `SubscriptionSniff.isClashConfig`。
    private static func looksLikeMihomoConfig(_ content: String) -> Bool {
        SubscriptionSniff.isClashConfig(content)
    }

    private static func logSubscriptionRisks(sniff: SubscriptionSniff.Result,
                                             payload: RawPayload,
                                             name: String) {
        if sniff.isBase64 {
            AppModel.appendAppLog("[Subscriptions] 「\(name)」是 base64 节点列表，已自动转换")
        }
        if (payload.contentType ?? "").lowercased().contains("html") {
            AppModel.appendAppLog("[Subscriptions] 「\(name)」Content-Type 是 HTML，但内容是 YAML")
        }
        if payload.encoding != "UTF-8" {
            AppModel.appendAppLog("[Subscriptions] 「\(name)」按 \(payload.encoding) 解码")
        }
    }

    // MARK: - 转换后的本地 provider（base64 节点订阅）

    /// 所有源记录由 profileID + providerName 隔离；UI 只看当前配置的能力。
    let providerSourceStore = ProviderSourceStore(baseDirectory: URL(fileURLWithPath:
        NSHomeDirectory() + "/Library/Application Support/ClashHalo"))
    @Published private(set) var providerSourceRevision: UInt64 = 0

    var providerSources: [String: String] {
        Dictionary(uniqueKeysWithValues: providerSourceStore.records
            .filter { $0.profileID == activeID }.map { ($0.name, $0.url) })
    }
    var hasLegacyProviderSources: Bool { !providerSourceStore.legacySources.isEmpty }
    func noteProviderSourcesChanged() { providerSourceRevision &+= 1 }

    private func loadProviderSources() {
        do { try providerSourceStore.load(); noteProviderSourcesChanged() }
        catch { AppModel.appendAppLog("[Subscriptions] 本地订阅索引读取失败，未自动恢复源地址") }
    }

    // MARK: - Base64 分享链接订阅

    struct NormalizedContent {
        var yaml: String
        var converted: Bool
        var skipped: [String]
    }

    /// 把订阅/导入的原始响应体归一化成可以直接写盘的 mihomo YAML。
    ///
    /// 所有写盘入口都必须经过这里，否则 base64 文本会被存成 profile 并让内核 reload 失败。
    /// 已经是 YAML 或无法识别时**原样返回**；拒绝坏内容由 `looksLikeMihomoConfig` 和调用方负责。
    static func normalizedForProfile(_ raw: String) -> NormalizedContent {
        // BOM 与 CRLF 先归一，否则 detect 在带 BOM 的文件上必然判失败。
        let raw = SubscriptionSniff.normalize(raw)
        guard NodeSubscription.detect(raw) == .shareLinks else {
            return NormalizedContent(yaml: raw, converted: false, skipped: [])
        }
        let rendered = NodeSubscription.render(raw)
        guard let yaml = rendered.yaml else {
            return NormalizedContent(yaml: raw, converted: false, skipped: rendered.skipped)
        }
        return NormalizedContent(yaml: yaml, converted: true, skipped: rendered.skipped)
    }

    /// 转换并写 app.log。订阅刷新是静默路径，只有日志能解释哪些节点被跳过。
    private static func normalizeForWrite(_ raw: String, context: String) -> String {
        let n = normalizedForProfile(raw)
        if n.converted {
            let detail = n.skipped.isEmpty
                ? "全部成功"
                : "跳过 \(n.skipped.count) 条：\(n.skipped.joined(separator: "；"))"
            AppModel.appendAppLog("[Subscriptions] \(context)：base64 分享链接订阅已转换为 mihomo 配置（\(detail)）")
        }
        return n.yaml
    }


    @discardableResult
    func remove(_ id: String) -> Bool {
        guard !providerMutationInFlight, id != activeID,
              let oldText = try? String(contentsOfFile: path(id), encoding: .utf8) else { return false }
        let oldProfiles = profiles
        let oldID = activeID
        do {
            // profile 与清单成功移除后，才允许清源；源服务失败自带回滚。
            let target = URL(fileURLWithPath: path(id)).standardizedFileURL
            let root = URL(fileURLWithPath: dir).standardizedFileURL
            guard target.deletingLastPathComponent() == root,
                  target.resolvingSymlinksInPath() == target else { return false }
            try fm.removeItem(at: target)
            profiles.removeAll { $0.id == id }
            if activeID == id { activeID = profiles.first?.id ?? "" }
            guard save() else { throw ProviderOperationError.message("删除配置索引失败") }
            try providerSourceStore.removeProfile(id)
            noteProviderSourcesChanged()
            pruneBackups(id, keeping: 0)
            KeychainHelper.delete(key: id)
            return true
        } catch {
            profiles = oldProfiles
            activeID = oldID
            let restored = writeProfileFile(id, oldText)
            let saved = save()
            AppModel.appendAppLog(restored && saved ? "删除配置失败，已回滚" : "删除配置失败，回滚未完整完成")
            return false
        }
    }

    /// Kernel-side caches derived from the profiles being deleted; keeping them would leave a
    /// deleted subscription's nodes and rulesets on disk. All are rebuilt from the next config.
    ///
    /// Must not include `bin/`, `kernels/`, `ui/`, the geo databases or `traffic-history.json`:
    /// they are not configuration and are expensive or breaking to lose.
    private var cachePaths: [String] {
        let base = (configPath as NSString).deletingLastPathComponent
        return ["providers", "ruleset", "proxies", "cache.db"].map { base + "/" + $0 }
    }

    /// Delete every profile, the active `config.yaml` and the kernel caches derived from them.
    /// Returns the names of items that could not be removed: a kernel that ran as root leaves
    /// root-owned directories a user-mode app cannot delete from.
    ///
    /// The caller must first bring the running state down (`AppModel.deleteAllProfiles`):
    /// a system proxy or TUN pointing at a kernel without a config takes the machine offline.
    @discardableResult
    func removeAll() -> [String] {
        guard !providerMutationInFlight else { return ["订阅操作尚未结束"] }
        var failed: [String] = []
        for p in profiles {
            do { try fm.removeItem(atPath: path(p.id)) }
            catch { failed.append("配置文件") }
            pruneBackups(p.id, keeping: 0)
            KeychainHelper.delete(key: p.id)
        }
        profiles.removeAll()
        activeID = ""
        for path in [manifestPath, configPath] where fm.fileExists(atPath: path) {
            do { try fm.removeItem(atPath: path) }
            catch { failed.append((path as NSString).lastPathComponent) }
        }

        do { try providerSourceStore.removeAll(); noteProviderSourcesChanged() }
        catch { failed.append("本地订阅源与节点缓存") }
        for p in cachePaths where fm.fileExists(atPath: p) {
            do { try fm.removeItem(atPath: p) }
            catch { failed.append((p as NSString).lastPathComponent) }
        }
        wiped = true
        return failed
    }

    // MARK: Apply pipeline (Phase 1: import isolation)

    /// Stage the profile for hot-apply: write `config.yaml`, update `activeID` and mark the
    /// profile as Pending-Apply. **Does not reload the kernel**; the caller hands the returned
    /// YAML to `engine.setConfig`.
    func commit(_ id: String) -> String? {
        guard !providerMutationInFlight else { return nil }
        let text = content(id); guard !text.isEmpty else { return nil }
        // Audit here: this runs before `engine.setConfig` → `writeConfig`, which then sees
        // the profile already on disk and logs "(no changes)".
        let before = (try? String(contentsOfFile: configPath, encoding: .utf8))
            .map(ConfigWriteAudit.flattenedScalars(in:))
        try? text.write(toFile: configPath, atomically: true, encoding: .utf8)
        // config.yaml may carry credentials in plain text, so this writer must keep 0600 too.
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: configPath)
        if let before {
            ConfigWriteAudit.record(
                writer: "ConfigStore.commit(\(id.prefix(8)))",
                path: configPath,
                changes: ConfigWriteAudit.changes(
                    from: before,
                    to: ConfigWriteAudit.flattenedScalars(in: text)
                )
            )
        }
        activeID = id
        if let i = profiles.firstIndex(where: { $0.id == id }) {
            // Pending until `markApplied` confirms the kernel reload succeeded.
            profiles[i].isApplied = false
            profiles[i].updatedAt = Date()
        }
        save()
        return text
    }

    /// Finalize a successful apply. Pass the hash of the same string written in `commit`;
    /// identical content can then skip the reload.
    func markApplied(_ id: String, hash: String) {
        guard let i = profiles.firstIndex(where: { $0.id == id }) else { return }
        profiles[i].isApplied = true
        profiles[i].appliedHash = hash
        save()
    }

    func discardDraft(_ id: String) {
        guard !providerMutationInFlight else { return }
        guard let i = profiles.firstIndex(where: { $0.id == id }) else { return }
        guard profiles[i].isApplied == false else { return }
        _ = remove(id)  // 与删除配置共用源/节点清理及回滚。
    }

    /// 结构预览仍以行扫描为主；provider 的块/flow/模板检测复用
    /// ProviderConfiguration，与订阅页及源地址读取保持一致。
    func previewOfContent(_ text: String) -> YAMLPreview {
        // 组名唯一权威是 ProviderUsage.groupNames（与规则目标校验同口径）。
        let groups = ProviderUsage.groupNames(in: text)
        let hasProv = !ProviderConfiguration.entries(in: text).isEmpty || hasTopLevelKey("proxy-providers", in: text)
        let c = YamlTextTools.counts(in: text, groupNames: groups, hasProxyProviders: hasProv)
        var preview = YAMLPreview()
        preview.nodeCount = c.nodeCount
        preview.groupCount = c.groupCount
        preview.ruleCount = c.ruleCount
        preview.hasProxyProviders = c.hasProxyProviders
        preview.bytes = c.bytes
        preview.nodeNames = Array((groups + c.nodeNames).prefix(20))
        return preview
    }

    private func hasTopLevelKey(_ key: String, in text: String) -> Bool {
        for line in SubscriptionSniff.normalize(text).components(separatedBy: "\n") {
            guard !line.hasPrefix(" "), !line.hasPrefix("\t"), !line.hasPrefix("-") else { continue }
            if SubscriptionSniff.mappingKey(in: line) == key { return true }
        }
        return false
    }

    func makeActiveContent(_ id: String) -> String? {
        commit(id)
    }
}
