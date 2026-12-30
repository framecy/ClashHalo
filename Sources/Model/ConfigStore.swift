import Foundation
import Combine
import SwiftUI

// MARK: - Import-time YAML preview

/// Lightweight, line-based summary of a YAML config — produced without a
/// full YAML parser. Used to show the user what they're importing before
/// committing to a kernel reload. Mirrors the row-scanning strategy used
/// by `EngineControl.readConfigFile` / `EngineControl.proxyProviders` /
/// `YamlRuleASTEngine.extractRules` so the counts stay consistent.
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
    /// 订阅跨 await 操作期间，不允许配置页删/刷新/编辑 profile 绕过业务锁。
    var providerMutationInFlight = false
    @AppStorage("config.active") var activeID = ""

    /// Set by `removeAll()`, cleared by any import.
    ///
    /// Without it the wipe does not survive a relaunch: `load()` seeds a
    /// "默认配置" whenever the manifest is empty, and `EngineControl.
    /// ensureInstalled()` recreates a factory config.yaml whenever the file is
    /// missing — so the next launch would helpfully reconstruct a profile from
    /// the very file the user just deleted.
    @AppStorage("config.wiped") var wiped = false

    private let dir = NSHomeDirectory() + "/Library/Application Support/ClashHalo/profiles"
    private let configPath = NSHomeDirectory() + "/Library/Application Support/ClashHalo/config.yaml"
    private var manifestPath: String { dir + "/manifest.json" }
    private let fm = FileManager.default


    func path(_ id: String) -> String { dir + "/\(id).yaml" }

    /// 抓取远程内容：直连优先，直连遇 DNS/超时/连接拒绝/403 自动回退当前系统代理一次。
    /// 所有调用点都会把实际路径（直连 / 系统代理回退）与失败原因写进启动日志与 app.log。
    // `download(_:)` 已删除：它把「没网 / 401 / 网页 / 非 UTF-8」全部折叠成 nil。
    // 所有调用点改用 `fetchPayload(_:)`，失败原因才能显示到界面上。

    /// profiles/*.yaml 的唯一写盘入口：atomic write 默认落 0644，写完必须收回
    /// 0600——profile 与 config.yaml 含同样的订阅凭据，后者 0600 前者不能裸奔
    /// （CFG-20）。所有写 profile 的路径都走这里，不再各自 try? write。
    @discardableResult
    private func writeProfileFile(_ id: String, _ text: String) -> Bool {
        let p = path(id)
        do {
            try text.write(toFile: p, atomically: true, encoding: .utf8)
            try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: p)
            return try String(contentsOfFile: p, encoding: .utf8) == text
        } catch { return false }
    }

    /// provider 事务只改 profile 内容，元数据等内核确认后再提交；失败由调用方回滚。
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

    /// 覆写前备份（CFG-18）：`<id>.yaml.bak-<时间戳>`，只保留最近 3 份。
    /// 校验再严也可能有盲区，备份让用户能回滚。备份同样 0600。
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

    /// 备份清理：时间戳定宽，字典序即时间序。keeping=0 用于删除 profile 时
    /// 连备份一起清——备份含同样凭据，「删除配置」不能把它们留在盘上。
    private func pruneBackups(_ id: String, keeping: Int) {
        let prefix = (path(id) as NSString).lastPathComponent + ".bak-"
        guard let items = try? fm.contentsOfDirectory(atPath: dir) else { return }
        let baks = items.filter { $0.hasPrefix(prefix) }.sorted()
        for name in baks.dropLast(keeping) {
            try? fm.removeItem(atPath: dir + "/" + name)
        }
    }

    func load() {
        // profiles 目录与 config.yaml 一样装着订阅凭据：0700（CFG-20）。
        // createDirectory 的 attributes 只对新建生效，旧版留下的 0755 目录
        // 需要显式修复一次。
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
        // Seed from the existing config.yaml on first run — but not after an
        // explicit wipe, where an empty list is the state the user asked for.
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
        // Legacy manifests (no `isApplied`) are reconciled once and persisted:
        // every pre-existing profile is marked Applied so the user does not
        // see spurious "待应用" badges after upgrade. The currently active
        // one additionally gets its `appliedHash` stamped so future
        // re-activations can detect no-op reloads.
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
        // 修复存量 profile 权限：旧版写盘是 0644，而它们与 config.yaml 含同样的
        // 订阅凭据（CFG-20）。文件不存在时 setAttributes 静默失败，无副作用。
        for p in profiles {
            try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: path(p.id))
        }
    }

    /// 保存清单与所有订阅 URL（URL 本体进 Keychain，manifest 里清空）。
    ///
    /// 返回 false 表示这次持久化没完全成功（Keychain 写入失败或 manifest 落盘失败），
    /// 失败细节写入 app.log。调用方多数不需要处理返回值（`@discardableResult`），
    /// 但订阅导入/应用这类用户可见路径可以据此提示。
    ///
    /// 隐私不变量（不可破坏）：manifest.json **绝不能**含真实订阅 URL——
    /// 它会被 `ConfigWriteAudit`、备份、用户手动拷贝带出去。URL 只存 Keychain
    /// + 0600 镜像文件，manifest 里一律 `url = nil`。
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
            copy.url = nil          // 隐私不变量：manifest 不留 URL
            return copy
        }
        var ok = true
        if !failedIDs.isEmpty {
            // OSStatus 码没有从 KeychainHelper.save 暴露出来（签名只返回 Bool，
            // 且内部已按「Keychain 失败但镜像存在就算成功」聚合），所以这里
            // 只能记到 key 名粒度。要更细的 errSec* 诊断需要改 KeychainHelper 的
            // 返回值类型——超出本次改动范围。
            let list = failedIDs.map { String($0.prefix(8)) }.joined(separator: ", ")
            AppModel.appendAppLog("配置保存：订阅 URL 写入 Keychain 失败 [id=\(list)]（镜像文件可能仍可用）")
            ok = false
        }
        do {
            let data = try JSONEncoder().encode(sanitized)
            // Atomic — this is the only non-YAML state file in the app, and a
            // torn manifest makes load() silently rebuild a single "默认配置"
            // profile from config.yaml, orphaning every profiles/<id>.yaml.
            try data.write(to: URL(fileURLWithPath: manifestPath), options: [.atomic])
        } catch {
            AppModel.appendAppLog("配置保存：manifest.json 写入失败 \(error.localizedDescription)")
            return false
        }
        return ok
    }

    func content(_ id: String) -> String { (try? String(contentsOfFile: path(id), encoding: .utf8)) ?? "" }

    /// Restore a portable backup into the local store. The current manifest and
    /// profile files are snapshotted first; the caller is responsible for
    /// reloading the kernel and applying preferences after a successful return.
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

    /// Persist a brand-new local YAML onto disk and into the manifest as a
    /// draft (`isApplied = false`). Does **not** write `config.yaml`, does
    /// **not** reload the kernel. The returned id is meant to be passed to
    /// `commit(_:)` once the user explicitly confirms the apply.
    @discardableResult
    func importLocalDraft(name: String, content: String) -> String? {
        let id = UUID().uuidString
        // 写盘失败必须能被界面看见：旧实现丢弃返回值，用户以为导入成功了，
        // 实际上列表里只有一个读不出内容的条目。
        guard writeProfileFile(id, Self.normalizeForWrite(content, context: "导入本地配置「\(name)」")) else {
            AppModel.appendAppLog("[Profiles] 导入「\(name)」失败：写入文件失败")
            return nil
        }
        let p = Profile(id: id, name: name, source: "local", url: nil,
                        importedAt: Date(), updatedAt: Date(), isApplied: false, appliedHash: nil)
        profiles.append(p); wiped = false; save(); return id
    }

    /// Import a remote subscription from pre-downloaded content, persist it as a draft, return its id.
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

    /// 抓取订阅内容的唯一入口：直连 + UA + 编码梯子 + 体积上限 + 可区分的原因。
    ///
    /// 旧实现把「没网 / DNS 失败 / 401 / 200 的 HTML 页面 / GBK 编码」全部折叠成
    /// `nil`，界面只能说「下载失败」，用户无法判断该改链接、换网络还是到期了。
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
            // 内容格式由 `importRemoteDraft(content:)` 里的识别与归一化判定；
            // 这里不再用 `contains(":")` 预筛（base64 字母表不含冒号）。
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

    /// Restore the legacy "import-and-apply in one shot" path for any
    /// existing call sites. Internally funnels through the new draft/commit
    /// split so the lifecycle stays consistent. Returns the profile id.
    @discardableResult
    func addLocal(name: String, content: String) -> String? {
        importLocalDraft(name: name, content: content)
    }

    /// Legacy auto-apply remote import — keeps the same external semantics
    /// but routes through the draft path. Callers still call `activateProfile`
    /// afterwards to push it to the kernel.
    @discardableResult
    func importRemote(name: String, url: String) async -> String? {
        await importRemoteDraft(name: name, url: url)
    }

    /// Refresh a remote subscription's file contents, keeping the existing
    /// `isApplied` flag intact. A profile that was already applied stays
    /// applied; a draft stays a draft (the caller decides when to promote).
    /// Does not overwrite the local file if download fails or returns invalid content.
    /// 刷新结果：带回**可显示的原因**。
    ///
    /// 旧签名是 `-> Bool`，调用方只能二选一（成功/失败），原因是 `nil`；而订阅
    /// 失败最可能的三种原因（链接过期 401、机场返回登录页、base64 需要转换）对
    /// 用户要做的下一步完全不同，所以必须把原因带出去。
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
            // base64 分享链接订阅的 profile 内容是**转换后**的 YAML，刷新时必须
            // 再转换一次；直接覆盖回原始 base64，下一次 reload 必然失败。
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
            // 行扫描白名单没认出来，但文本可能是合法 YAML（如冷门顶层键 / 锚点结构）：
            // 让内置 mihomo `-t` 做权威裁决；内核认可则照样允许更新。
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

        // 内容必须带 mihomo 配置特征：常规订阅在上方 .mihomoYAML 已保证，
        // 若未知结构走到这里仅在内核 `-t` 认可时放行，不再只卡 6 个固定键。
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

    /// 订阅内容是否像 mihomo 配置：先拒 HTML/XML（配置不会以 `<` 开头），
    /// 再要求至少一个顶层配置键。纯节点订阅至少有 proxies:，混合配置会有
    /// proxy-groups:/rules:/mixed-port: 等。
    /// 顶层键判据的**唯一**实现是 `SubscriptionSniff.isClashConfig`。
    ///
    /// 旧实现只认 6 个键（proxies / proxy-groups / rules / mixed-port / port /
    /// socks-port），于是「只有 proxy-providers 的订阅文件」被判成非配置、
    /// 带 UTF-8 BOM 的合法配置也判失败（首键前多了 U+FEFF）。
    private static func looksLikeMihomoConfig(_ content: String) -> Bool {
        SubscriptionSniff.isClashConfig(content)
    }

    /// 把「能导入但可能不是用户想要」的风险写进日志，不拦写入。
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
        /// 是否发生了「分享链接列表 → mihomo YAML」的转换
        var converted: Bool
        /// 转换时被跳过的条目及原因
        var skipped: [String]
    }

    /// 把订阅/导入的原始响应体归一化成可以直接写盘的 mihomo YAML。
    ///
    /// 为什么收敛在存储层：写盘入口有四个（本地导入、远程导入同步版、远程导入
    /// 异步版、订阅刷新），任何一个漏掉都会把 base64 文本存成 profile —— 内核
    /// reload 失败，用户只看到「应用订阅失败」，完全看不出是格式问题。这正
    /// 是 `.txt` + base64 订阅「始终无法使用」的现场。
    ///
    /// 已经是 YAML 或无法识别时**原样返回**：拒绝坏内容的判定仍归
    /// `looksLikeMihomoConfig`（以及调用方），这里不做第二套准入规则。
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

    /// 转换并写 app.log。订阅刷新是静默路径，节点数比订阅页少时只有日志能
    /// 解释是哪几条被跳过了。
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

    /// Kernel-side caches that belong to the profiles being deleted: proxy- and
    /// rule-provider downloads, and the store for fake-ip mappings / selected
    /// group members. All are rebuilt from whatever config comes next; keeping
    /// them would leave a deleted subscription's nodes and rulesets on disk.
    ///
    /// Deliberately excludes everything that is *not* configuration and would be
    /// expensive or breaking to lose: `bin/` and `kernels/` (the mihomo binary),
    /// `ui/` (bundled dashboards), the geo databases, and
    /// `traffic-history.json` (usage stats the user did not ask to erase).
    private var cachePaths: [String] {
        let base = (configPath as NSString).deletingLastPathComponent
        return ["providers", "ruleset", "proxies", "cache.db"].map { base + "/" + $0 }
    }

    /// Delete every profile — YAML files, manifest, Keychain-held subscription
    /// URLs — plus the active `config.yaml` and the kernel caches derived from
    /// them. Returns the names of items that could not be removed.
    ///
    /// Storage only. The caller must first bring the running state down
    /// (`AppModel.deleteAllProfiles`): a system proxy or a TUN left pointing at
    /// a kernel whose config just vanished takes the whole machine offline, and
    /// `forceTUNDisabled()` edits config.yaml, so it has to run while the file
    /// still exists.
    ///
    /// The failure list is not decoration. A kernel that ran as root leaves
    /// `proxies/` (and sometimes `ruleset/`) owned by root, and a user-mode app
    /// cannot unlink files inside a root-owned directory — the delete genuinely
    /// fails. Reporting it beats both silence and escalating this into a
    /// privileged "delete any path as root" XPC call.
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

    /// Stage the profile for hot-apply: write `config.yaml`, update
    /// `activeID`, mark the profile as Pending-Apply. **Does not reload the
    /// kernel** — that's `engine.setConfig`'s job, driven by the caller.
    /// Returns the YAML content the caller should hand to `setConfig`.
    func commit(_ id: String) -> String? {
        guard !providerMutationInFlight else { return nil }
        let text = content(id); guard !text.isEmpty else { return nil }
        // This is the writer that actually repairs drift, so it must appear in
        // the audit trail. It runs *before* `engine.setConfig` → `writeConfig`,
        // which therefore sees the profile already on disk and honestly logs
        // "(no changes)" for its own no-op rewrite — leaving the single write
        // that mattered unattributed. Measured: a switch that repaired
        // `sniffer.enable: false → true` produced no record naming this call.
        let before = (try? String(contentsOfFile: configPath, encoding: .utf8))
            .map(ConfigWriteAudit.flattenedScalars(in:))
        try? text.write(toFile: configPath, atomically: true, encoding: .utf8)
        // config.yaml may carry the tailnet auth-key in plain text — keep the
        // 0600 promise on this writer too (EngineControl covers its own).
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
            // Mark Pending until `markApplied` confirms the kernel reload
            // succeeded; this is what the UI uses to show the spinner/badge.
            profiles[i].isApplied = false
            profiles[i].updatedAt = Date()
        }
        save()
        return text
    }

    /// Finalize a successful apply: the kernel accepted the YAML. Records
    /// the content hash so a future re-activation of identical content can
    /// skip the reload. Pass the same string already written in `commit`.
    func markApplied(_ id: String, hash: String) {
        guard let i = profiles.firstIndex(where: { $0.id == id }) else { return }
        profiles[i].isApplied = true
        profiles[i].appliedHash = hash
        save()
    }

    /// Delete a profile that was imported as a draft but never applied.
    /// Applied profiles keep their file (the user can still deactivate via
    /// the legacy remove path; we just don't auto-clean them here).
    func discardDraft(_ id: String) {
        guard !providerMutationInFlight else { return }
        guard let i = profiles.firstIndex(where: { $0.id == id }) else { return }
        guard profiles[i].isApplied == false else { return }
        _ = remove(id) // 与删除配置共用源/节点清理及回滚，不留下第三个写点。
    }

    /// 结构预览仍以行扫描为主；provider 的块/flow/模板检测复用
    /// ProviderConfiguration，与订阅页及源地址读取保持一致。
    func previewOfContent(_ text: String) -> YAMLPreview {
        // 组名唯一权威仍是 ProviderUsage.groupNames（与规则目标校验同口径），
        // 节点 / 规则 / flow 数组 / 引号键计数交给 YamlTextTools（纯逻辑可回归）。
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

    /// Persist the selected profile as the engine's config.yaml (engine reloads it).
    /// Kept on the legacy name because `EngineControl.setConfig` reads the file
    /// directly — but the active marker (`isApplied/appliedHash`) is now Lazily
    /// updated by `commit` + `markApplied`, not here.
    func makeActiveContent(_ id: String) -> String? {
        commit(id)
    }
}
