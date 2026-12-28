import SwiftUI
import AppKit
import CoreImage
import CoreImage.CIFilterBuiltins

// MARK: - Subscriptions (proxy providers)

/// 打开弹窗那一刻的快照。用 `.sheet(item:)` 承载初值：SwiftUI 只在视图身份
/// 首次出现时采用 `@State` 初值，复用同一身份会让「编辑」沿用上一次的勾选
/// （规则页 2026-10-20 的同款根因）。
struct SubscriptionDraft: Identifiable {
    enum Mode { case add, editFull, editGroups, bindSource }
    let id = UUID()
    let mode: Mode
    let name: String
    let url: String
    let selected: Set<String>
    let originalName: String?
}

struct SubscriptionsPage: View {
    @EnvironmentObject var M: AppModel
    @State private var providers: [ProviderEntry] = []
    /// 磁盘 config.yaml 里的订阅清单，读取不需要内核。内核未连接 / 配置未应用时
    /// 订阅依然要能添加、编辑、删除——旧实现整页被「内核未连接」空态挡住。
    @State private var localProviders: [(name: String, url: String)] = []
    @State private var busy: Set<String> = []
    /// UI-6：loading ≠ empty——首次 reload 完成前不画「无订阅」空态。
    @State private var loaded = false
    /// P3：「全部刷新节点」重入守卫，防两条更新链并行互相覆盖 reload。
    @State private var updatingAll = false
    @State private var draft: SubscriptionDraft?
    @State private var confirmDelete: String? = nil
    /// provider 名 → 显式引用它的策略组名（`use:`）。随 reload 一起刷新。
    @State private var memberships: [String: [String]] = [:]
    /// 配置里的策略组清单（含 include-all 标记），弹窗与卡片共用。
    @State private var groups: [ProviderGroupBinding.Group] = []
    /// 已被 App 转成本地文件的 provider（`type: file`）。这些的节点由 App 维护，
    /// 编辑 URL 没有意义，也不该再走 http 模板重写。
    @State private var localFileProviders: Set<String> = []
    @State private var managedFileProviders: Set<String> = []
    @State private var draftProfileID = ""
    @State private var reloadGeneration = 0
    @State private var qrTarget: QRShareTarget? = nil
    @AppStorage("subscriptions.autoRefreshMinutes") private var autoRefreshMinutes = 0
    @State private var lastAutoRefresh = Date.distantPast

    struct QRShareTarget: Identifiable {
        let id = UUID()
        let name: String
        let url: String
    }

    private let autoTimer = Timer.publish(every: 60, on: .main, in: .common).autoconnect()

    /// 以磁盘清单为准渲染；内核在线时把节点数 / 协议 / 流量等运行时信息补上。
    /// 只用 `/providers` 的数据会让「配置里有、内核还没加载」的订阅整个消失。
    private var displayed: [ProviderEntry] {
        localProviders.map { local in
            providers.first { $0.name == local.name }
                ?? ProviderEntry(name: local.name, type: "Proxy", vehicleType: "HTTP",
                                 proxies: nil, updatedAt: nil, subscriptionInfo: nil)
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            PageToolbar(title: "订阅") {
                DSMenuPicker(selection: $autoRefreshMinutes, choices: [
                    DSChoice("自动刷新：关闭", 0),
                    DSChoice("每 30 分钟", 30),
                    DSChoice("每小时", 60),
                    DSChoice("每 6 小时", 360)
                ])
                .frame(width: 150)
                // P2-2（方案 B）：本页刷的是**内核里的 proxy-provider 缓存**，不重写
                // 磁盘配置文件（那是配置页的事）。文案必须让两者分得开。
                Button { Task { await updateAll() } } label: { Label("全部刷新节点", systemImage: "arrow.clockwise") }
                    .dsButton()
                    .disabled(updatingAll || M.engine.isBusy || localProviders.isEmpty)
                if !M.store.providerSources.isEmpty {
                    Button { Task { await M.refreshLocalProviders() } } label: {
                        Label("刷新本地订阅", systemImage: "arrow.triangle.2.circlepath")
                    }
                    .dsButton()
                    .disabled(updatingAll || M.engine.isBusy)
                }
                Button { openAdd() } label: { Label("添加订阅", systemImage: "plus") }
                    .dsButton(.prominent)
                    .disabled(M.engine.isBusy)
            }
            if !loaded {
                VStack(spacing: DS.Spacing.m) {
                    ProgressView().controlSize(.small)
                    Text("正在加载订阅…")
                        .font(.dsBody).foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if displayed.isEmpty {
                ContentUnavailable("还没有订阅 · 点右上角「添加订阅」", "icloud")
            } else {
                ScrollView {
                    VStack(spacing: DS.Spacing.m) {
                        if !M.reachable {
                            // 内核未连接只影响「节点信息」，不该挡住订阅管理。
                            HStack(spacing: DS.Spacing.s) {
                                Image(systemName: "exclamationmark.triangle")
                                    .font(DS.Icon.font(DS.Icon.md, weight: .medium))
                                    .symbolRenderingMode(.monochrome)
                                    .foregroundStyle(DS.Palette.warn)
                                Text("内核未连接，节点信息不可用；订阅仍可添加、编辑和删除，改动会在内核启动后生效。")
                                    .font(.dsBody).foregroundStyle(.secondary)
                                Spacer(minLength: 0)
                                Button("重试") { Task { await M.reconnect(); await reload() } }
                                    .dsButton()
                            }
                            .padding(DS.Spacing.m)
                            .dsCardChrome()
                        }
                        ForEach(displayed, id: \.name) { p in card(p) }
                    }
                    .padding(.horizontal, DS.Layout.pageContentInset)
                    .padding(.top, DS.Layout.contentTopInset)
                    .padding(.bottom, DS.Layout.contentBottomInset)
                }
            }
        }
        .task { await reload() }
        .onReceive(autoTimer) { now in
            guard autoRefreshMinutes > 0, !updatingAll, M.reachable,
                  now.timeIntervalSince(lastAutoRefresh) >= TimeInterval(autoRefreshMinutes * 60) else { return }
            lastAutoRefresh = now
            Task { await updateAll() }
        }
        // UI-6：内核恢复后自动重取，不需要切走再切回。
        .onChange(of: M.reachable) { _, _ in Task { await reload() } }
        .onChange(of: M.configContentEpoch) { _, _ in Task { await reload() } }
        .onChange(of: M.store.activeID) { _, _ in
            draft = nil
            Task { await reload() }
        }
        .sheet(item: $draft) { d in
            SubscriptionSheet(
                draft: d,
                groups: groups,
                onCancel: { draft = nil },
                onSave: { name, url, selected in
                    await save(name: name, url: url, selected: selected,
                               mode: d.mode, originalName: d.originalName)
                }
            )
        }
        .sheet(item: $qrTarget) { target in
            QRShareSheet(target: target)
        }
        .confirmationDialog("删除订阅「\(confirmDelete ?? "")」？", isPresented: Binding(get: { confirmDelete != nil }, set: { if !$0 { confirmDelete = nil } }), titleVisibility: .visible) {
            Button("删除", role: .destructive) { if let n = confirmDelete { Task { await delete(n) } }; confirmDelete = nil }
        } message: {
            if let n = confirmDelete, let refs = memberships[n], !refs.isEmpty {
                Text("将从配置中移除该 proxy-provider，并从 \(refs.count) 个策略组（\(refs.joined(separator: "、"))) 中移除引用。")
            } else {
                Text("将从配置中移除该 proxy-provider 及其在策略组中的引用。")
            }
        }
    }

    // MARK: - Card

    private func card(_ p: ProviderEntry) -> some View {
        Card {
            VStack(alignment: .leading, spacing: DS.Spacing.s) {
                HStack(spacing: DS.Spacing.s) {
                    Image(systemName: "icloud.fill").foregroundColor(DS.Palette.accent)
                    Text(p.name).font(.dsBodySemibold)
                    // 失败订阅的节点数是 0，但那是「没拉到」而不是「拉到了空订阅」：
                    // 有失败原因时显示「未加载」，避免把失败读成订阅真的没有节点。
                    Text(nodeCountLabel(p)).font(.dsBody).foregroundColor(DS.Palette.badgeText)
                        .padding(.horizontal, DS.Spacing.xs)
                        .padding(.vertical, 1)
                        .background(Capsule().fill(DS.Palette.neutralBadge))
                        .help(M.providerIssues[p.name] ?? "内核返回的节点数")
                    if localFileProviders.contains(p.name) {
                        Text("本地")
                            .font(.dsCaption).foregroundColor(DS.Palette.badgeText)
                            .padding(.horizontal, DS.Spacing.xs)
                            .padding(.vertical, 1)
                            .background(Capsule().fill(DS.Palette.neutralBadge))
                            .help("节点由 App 下载并转换成本地文件，内核直接读取")
                    }
                    Spacer(minLength: 0)
                    if busy.contains(p.name) {
                        ProgressView().controlSize(.small)
                    } else {
                        Button { Task { await update(p.name) } } label: { Image(systemName: "arrow.clockwise") }
                            .buttonStyle(.borderless).help("刷新内核节点（不重写配置文件）")
                            .accessibilityLabel("刷新 \(p.name)")
                            .disabled(M.engine.isBusy || (!M.reachable && !managedFileProviders.contains(p.name)))
                        Button { Task { await healthCheck(p.name) } } label: { Image(systemName: "gauge.with.dots.needle.67percent") }
                            .buttonStyle(.borderless).help("健康检查：触发全部节点测速")
                            .accessibilityLabel("健康检查 \(p.name)")
                            .disabled(M.engine.isBusy || !M.reachable)
                        if let url = localProviders.first(where: { $0.name == p.name })?.url, !url.isEmpty {
                            Button { qrTarget = QRShareTarget(name: p.name, url: url) } label: { Image(systemName: "qrcode") }
                                .buttonStyle(.borderless).help("二维码分享 / 导入")
                                .accessibilityLabel("二维码分享 \(p.name)")
                        }
                        if localFileProviders.contains(p.name) {
                            Button { openBindSource(p.name) } label: {
                                Image(systemName: "link")
                            }
                            .buttonStyle(.borderless)
                            .help("绑定远程源到当前配置；旧版同名源不会自动跨配置继承")
                            .accessibilityLabel("绑定远程源 \(p.name)")
                            .disabled(M.engine.isBusy)
                        } else {
                            Button { openEdit(p.name) } label: { Image(systemName: "pencil") }
                                .buttonStyle(.borderless).help("编辑订阅（名称 / 链接 / 策略组）")
                                .accessibilityLabel("编辑 \(p.name)")
                                .disabled(M.engine.isBusy)
                            // base64 节点订阅（.txt）内核解析不了，转成本地文件才有节点。
                            Button { Task { await M.convertProviderToLocalFile(name: p.name) } } label: {
                                Image(systemName: "square.and.arrow.down")
                            }
                            .buttonStyle(.borderless)
                            .help("转为本地订阅：把节点链接列表固化成文件，不再依赖远程源；标准 YAML 订阅直接刷新即可")
                            .accessibilityLabel("转为本地订阅 \(p.name)")
                            .disabled(M.engine.isBusy)
                        }
                        Button { confirmDelete = p.name } label: { Image(systemName: "trash") }
                            .buttonStyle(.borderless).foregroundColor(DS.Palette.error).help("删除")
                            .accessibilityLabel("删除订阅 \(p.name)")
                            .disabled(M.engine.isBusy)
                    }
                }
                // 协议分布：一眼看出这份订阅是什么货色（VLESS 61 · HYSTERIA2 25 · SS 2）。
                // `proxies` 为 nil（provider 还没下载完）或为空时不显示——显示「0」会
                // 被读成订阅坏了，而事实是还没拉取。
                if let proxies = p.proxies, !proxies.isEmpty {
                    let summary = ProviderProtocols.summarize(proxies.map { $0.type })
                    if !summary.isEmpty {
                        Text(summary.text)
                            .font(.dsMono)
                            .foregroundColor(.secondary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                            .help("按协议统计的节点数，合计 \(summary.total) 个")
                    }
                }
                let duplicates = duplicateCount(for: p)
                if duplicates > 0 {
                    Label("\(duplicates) 个节点名与其他订阅重复", systemImage: "exclamationmark.triangle")
                        .font(.dsCaption).foregroundColor(DS.Palette.warnText)
                        .help("同名节点可能互相覆盖；检查是否需要重命名或停用其中一个订阅")
                }
                if localFileProviders.contains(p.name) && !managedFileProviders.contains(p.name) {
                    Text("该文件未绑定当前配置的远程源；点击链接图标绑定后可下载刷新。")
                        .font(.dsCaption).foregroundStyle(.secondary)
                }
                // 刷新失败的原因：内核只在 PUT 的 503 正文里给一次，刷新结束就没了，
                // 所以留在这里直到下次刷新。它是用户区分「链接过期」和「机场返回
                // 登录页」的唯一依据。
                if let issue = M.providerIssues[p.name] {
                    Label(issue, systemImage: "exclamationmark.triangle.fill")
                        .font(.dsCaption)
                        .foregroundColor(DS.Palette.errorText)
                        .lineLimit(3)
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                }
                groupRow(p)
                if let s = p.subscriptionInfo, let total = s.Total, total > 0 {
                    let used = (s.Upload ?? 0) + (s.Download ?? 0)
                    let frac = min(1, Double(used) / Double(total))
                    HStack(spacing: DS.Spacing.m) {
                        UsageRing(fraction: frac)
                        VStack(alignment: .leading, spacing: DS.Spacing.xs) {
                            Text("\(fmtBytes(Double(used))) / \(fmtBytes(Double(total)))")
                                .font(.dsMono).foregroundColor(.secondary)
                            ProgressView(value: frac).tint(frac > 0.85 ? DS.Palette.error : DS.Palette.accent)
                            if let exp = s.Expire, exp > 0 {
                                let days = Int((Double(exp) - Date().timeIntervalSince1970) / 86400)
                                Text((days >= 0 ? "剩 \(days) 天 · " : "已过期 · ") + dateStr(exp))
                                    .font(.dsMono).foregroundColor(days >= 0 ? .secondary : DS.Palette.errorText)
                            }
                        }
                    }
                }
                if let u = p.updatedAt, !u.hasPrefix("0001") {
                    Text("更新于 " + String(u.prefix(19)).replacingOccurrences(of: "T", with: " "))
                        .font(.dsBody).foregroundColor(.secondary)
                }
            }
        }
    }

    private func nodeCountLabel(_ p: ProviderEntry) -> String {
        if let issue = M.providerIssues[p.name] {
            return p.proxies?.isEmpty ?? true ? "未加载" : "\(p.proxies?.count ?? 0) 节点"
        }
        return "\(p.proxies?.count ?? 0) 节点"
    }

    /// 归属行：显式 `use:` 的组名 chips + 「编辑分组」；一个组都没有时给出可操作提示。
    @ViewBuilder
    private func groupRow(_ p: ProviderEntry) -> some View {
        let refs = memberships[p.name] ?? []
        let includeAll = groups.filter(\.includesAllProviders).map(\.name)
        if refs.isEmpty && includeAll.isEmpty {
            HStack(spacing: DS.Spacing.s) {
                Label("尚未加入任何策略组，节点不会出现在「代理节点」页",
                      systemImage: "exclamationmark.triangle.fill")
                    .font(.dsCaption)
                    .foregroundColor(DS.Palette.warnText)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
                Button("选择策略组") { openGroups(p.name) }
                    .dsButton(.plain)
                    .disabled(M.engine.isBusy)
            }
        } else {
            HStack(spacing: DS.Spacing.s) {
                Text("策略组").font(.dsCaption).foregroundColor(.secondary)
                if refs.isEmpty {
                    // 仅靠 include-all-providers 生效：说清来源，不误报成用户勾选。
                    Text("已由 " + includeAll.joined(separator: "、") + " 自动包含")
                        .font(.dsCaption)
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                } else {
                    let shown = refs.prefix(3)
                    Text(shown.joined(separator: " · "))
                        .font(.dsCaption)
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                    if refs.count > shown.count {
                        Text("+\(refs.count - shown.count)")
                            .font(.dsCaption)
                            .foregroundColor(.secondary)
                            .help(refs.joined(separator: "、"))
                    }
                }
                Spacer(minLength: 0)
                Button("编辑分组") { openGroups(p.name) }
                    .dsButton(.plain)
                    .disabled(M.engine.isBusy || busy.contains(p.name))
            }
        }
    }

    // MARK: - Drafts

    private func openAdd() {
        draftProfileID = M.store.activeID
        // 「默认全选」：勾上全部可加入的组；include-all-providers 组置灰展示。
        draft = SubscriptionDraft(mode: .add, name: "", url: "",
                                  selected: Set(groups.filter { !$0.includesAllProviders }.map(\.name)),
                                  originalName: nil)
    }

    private func openGroups(_ name: String) {
        draftProfileID = M.store.activeID
        draft = SubscriptionDraft(mode: .editGroups, name: name, url: "", selected: Set(memberships[name] ?? []),
                                  originalName: name)
    }

    private func openBindSource(_ name: String) {
        draftProfileID = M.store.activeID
        draft = SubscriptionDraft(mode: .bindSource, name: name, url: "", selected: [], originalName: name)
    }

    private func openEdit(_ name: String) {
        draftProfileID = M.store.activeID
        draft = SubscriptionDraft(mode: .editFull, name: name,
                                  url: M.engine.proxyProviders().first { $0.name == name }?.url ?? "",
                                  selected: Set(memberships[name] ?? []),
                                  originalName: name)
    }

    // MARK: - Persist

    private func save(name rawName: String, url rawURL: String, selected: Set<String>,
                      mode: SubscriptionDraft.Mode, originalName: String?) async -> String? {
        guard !M.engine.isBusy else { return "内核正忙，请稍后再试" }
        guard draftProfileID == M.store.activeID else { return "配置已切换，请重新打开编辑框" }
        let name = rawName.trimmingCharacters(in: .whitespaces)
        let url = rawURL.trimmingCharacters(in: .whitespaces)
        if mode == .bindSource {
            let ok = await M.convertProviderToLocalFile(name: originalName ?? name, sourceURL: url)
            await reload()
            if ok { draft = nil; return nil }
            return "绑定未完成，未使用旧版共享源；请检查地址及配置格式"
        }
        var list = M.engine.proxyProviders()

        if mode != .editGroups {
            guard !name.isEmpty else { return "请填写订阅名称" }
            guard url.hasPrefix("http") else { return "订阅链接必须以 http 开头" }
            let conflict = list.contains { $0.name == name && $0.name != originalName }
            if conflict { return "已存在同名订阅「\(name)」，请换个名字" }
            if let old = originalName, let i = list.firstIndex(where: { $0.name == old }) {
                list[i] = (name: name, url: url)
            } else if let i = list.firstIndex(where: { $0.name == name }) {
                list[i] = (name: name, url: url)   // upsert by name
            } else {
                list.append((name: name, url: url))
            }
        }

        // 以保存那一刻的磁盘配置为准：弹窗打开期间组可能被外部删掉。
        let text = (try? String(contentsOfFile: M.engine.configFilePath, encoding: .utf8)) ?? ""
        let liveGroups = ProviderGroupBinding.groups(in: text)
        guard !liveGroups.isEmpty else {
            return "配置里还没有策略组。请先导入含 proxy-groups 的配置，或在 config.yaml 添加策略组后重试。"
        }
        let selectable = Set(liveGroups.filter { !$0.includesAllProviders }.map(\.name))
        let chosen = selected.intersection(selectable)
        let hasIncludeAll = liveGroups.contains(where: \.includesAllProviders)
        guard !chosen.isEmpty || hasIncludeAll else {
            return "至少选择一个策略组；不选的话订阅节点不会出现在「代理节点」页。"
        }

        let targetName = mode == .editGroups ? (originalName ?? name) : name
        var renamed: [String: String] = [:]
        if mode != .editGroups, let old = originalName, old != name { renamed[old] = name }

        let ok = await M.saveProxyProviders(list, memberships: [targetName: chosen], renamed: renamed)
        await reload()
        if ok {
            draft = nil
            return nil
        }
        return "保存未完成，请查看提示并检查配置后重试"
    }

    private func delete(_ name: String) async {
        var list = M.engine.proxyProviders()
        list.removeAll { $0.name == name }
        guard await M.saveProxyProviders(list) else { return }
        // 源地址和节点文件由保存事务按 profileID 清理，UI 不再拥有第二个写点。
        await reload()
    }

    private func reload() async {
        // 旧请求不能在切配置/新请求之后覆盖当前快照。
        reloadGeneration &+= 1
        let generation = reloadGeneration
        let profileID = M.store.activeID
        // 磁盘清单先落地：即使内核不可达、fetchProviders 抛错，页面也有东西可管。
        let configText = (try? String(contentsOfFile: M.engine.configFilePath, encoding: .utf8)) ?? ""
        let configured = ProviderConfiguration.entries(in: configText)
        localProviders = configured.map { (name: $0.name, url: $0.url) }
        localFileProviders = Set(configured.filter { $0.type.lowercased() == "file" }.map(\.name))
        managedFileProviders = Set(configured.filter {
            $0.type.lowercased() == "file" && M.store.providerSourceStore.source(profileID: profileID, name: $0.name)?.path == $0.path
        }.map(\.name))
        groups = ProviderGroupBinding.groups(in: configText)
        memberships = ProviderGroupBinding.membership(in: configText)
        defer { loaded = true }
        let fetched = try? await M.api.fetchProviders()
        guard generation == reloadGeneration, profileID == M.store.activeID else { return }
        guard let p = fetched else { providers = []; return }
        // HTTP 与 File 都要留在运行时清单里：转成本地 provider 的订阅（type: file）
        // 节点由 App 维护，但节点数 / 协议分布只存在于 `/providers` 的返回里。
        // 只留 HTTP 会让这类订阅回落到 displayed 的兜底条目，卡片显示「0 节点」
        // ——看上去就像整条订阅挂了（2026-11-17 现场）。
        providers = p.providers.values
            .filter { $0.vehicleType == "HTTP" || $0.vehicleType == "File" }
            .sorted { $0.name < $1.name }
    }
    private func update(_ name: String) async {
        guard !busy.contains(name), !M.engine.isBusy else { return }
        busy.insert(name)
        defer { busy.remove(name) }
        _ = await M.refreshProviderNodes(names: [name])
        await reload()
    }
    private func updateAll() async {
        guard !updatingAll, !M.engine.isBusy else { return }
        updatingAll = true
        defer { updatingAll = false }
        _ = await M.refreshProviderNodes()
        await reload()
    }

    private func healthCheck(_ name: String) async {
        guard !busy.contains(name), M.reachable else { return }
        busy.insert(name)
        defer { busy.remove(name) }
        do {
            try await M.api.healthCheckProvider(name)
            _ = await M.refreshProviderNodes(names: [name])
            await reload()
            M.showToast("订阅「\(name)」健康检查已触发", kind: .ok)
        } catch {
            M.showToast("健康检查失败：\(error.localizedDescription)", kind: .error)
        }
    }

    private func duplicateCount(for p: ProviderEntry) -> Int {
        let own = Set((p.proxies ?? []).map(\.name))
        guard !own.isEmpty else { return 0 }
        let others = Set(displayed.filter { $0.name != p.name }.flatMap { ($0.proxies ?? []).map(\.name) })
        return own.intersection(others).count
    }
    // 到期日只渲染为墙上日期；formatter 构建一次（LogsPage.logDF 同款写法），
    // 不随每行每次 body 求值重建（DateFormatter 初始化是重对象操作）。
    private static let dateDF: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd"
        return f
    }()

    private func dateStr(_ unix: Int64) -> String {
        Self.dateDF.string(from: Date(timeIntervalSince1970: TimeInterval(unix)))
    }
}

// MARK: - Add / edit sheet

private struct SubscriptionSheet: View {
    let draft: SubscriptionDraft
    let groups: [ProviderGroupBinding.Group]
    let onCancel: () -> Void
    let onSave: (_ name: String, _ url: String, _ selected: Set<String>) async -> String?

    @State private var name: String
    @State private var url: String
    @State private var selected: Set<String>
    @State private var search = ""
    @State private var error: String?
    @State private var saving = false

    init(draft: SubscriptionDraft,
         groups: [ProviderGroupBinding.Group],
         onCancel: @escaping () -> Void,
         onSave: @escaping (_ name: String, _ url: String, _ selected: Set<String>) async -> String?) {
        self.draft = draft
        self.groups = groups
        self.onCancel = onCancel
        self.onSave = onSave
        _name = State(initialValue: draft.name)
        _url = State(initialValue: draft.url)
        _selected = State(initialValue: draft.selected)
    }

    private var canEditName: Bool { draft.mode != .editGroups }
    private var selectableGroups: [ProviderGroupBinding.Group] {
        groups.filter { !$0.includesAllProviders }
    }
    private var includeAllGroups: [ProviderGroupBinding.Group] {
        groups.filter(\.includesAllProviders)
    }
    private var visibleGroups: [ProviderGroupBinding.Group] {
        let q = search.trimmingCharacters(in: .whitespaces)
        guard !q.isEmpty else { return groups }
        return groups.filter { $0.name.localizedCaseInsensitiveContains(q) }
    }
    private var chosenCount: Int { selected.intersection(Set(selectableGroups.map(\.name))).count }
    private var canSave: Bool {
        guard !saving else { return false }
        if draft.mode == .bindSource {
            return URL(string: url.trimmingCharacters(in: .whitespaces)).map {
                ["http", "https"].contains($0.scheme?.lowercased() ?? "") && $0.host != nil
            } ?? false
        }
        guard !groups.isEmpty else { return false }
        if canEditName {
            guard !name.trimmingCharacters(in: .whitespaces).isEmpty,
                  url.trimmingCharacters(in: .whitespaces).hasPrefix("http") else { return false }
        }
        return chosenCount > 0 || !includeAllGroups.isEmpty
    }
    /// 取消某个组后它会失去唯一的订阅来源（保存时会自动补 DIRECT），提前说清楚。
    private var emptyGroupWarning: String? {
        guard draft.mode != .add, let original = draft.originalName else { return nil }
        for g in groups where !g.includesAllProviders && !g.includesAllProxies {
            guard !selected.contains(g.name), g.proxyCount == 0,
                  g.providers.filter({ $0 != original }).isEmpty,
                  g.providers.contains(original) else { continue }
            return "取消后「\(g.name)」将没有节点来源，保存时会自动补 DIRECT"
        }
        return nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: DS.Spacing.l) {
            Text(title).font(.dsCardLabel)

            if canEditName {
                VStack(alignment: .leading, spacing: DS.Spacing.s) {
                    Text("名称").font(.dsBody).foregroundColor(.secondary)
                    TextField("如 US-Premium（不含空格）", text: $name)
                        .disabled(draft.mode == .bindSource)
                        .inputStyle()
                        .font(.dsMono)
                        .onSubmit { Task { await submit() } }
                    Text("订阅链接").font(.dsBody).foregroundColor(.secondary)
                    TextField("https://…", text: $url)
                        .inputStyle()
                        .font(.dsMono)
                        .onSubmit { Task { await submit() } }
                }
            } else {
                HStack(spacing: DS.Spacing.s) {
                    Text(name).font(.dsBodySemibold)
                    Text("只修改策略组归属，名称与链接保持不变")
                        .font(.dsCaption).foregroundColor(.secondary)
                    Spacer(minLength: 0)
                }
            }

            if draft.mode == .bindSource {
                Text("仅为当前配置绑定源并转换节点，不继承其他配置的同名地址，原策略组保持不变。")
                    .font(.dsCaption).foregroundStyle(.secondary)
            } else {
                groupPicker
            }
            if draft.mode != .bindSource, let warning = emptyGroupWarning {
                Text(warning)
                    .font(.dsCaption)
                    .foregroundColor(DS.Palette.warnText)
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack {
                Button("取消") { onCancel() }
                    .dsButton()
                Spacer()
                if saving { ProgressView().controlSize(.small) }
                Button("保存") { Task { await submit() } }
                    .dsButton(.prominent)
                    .disabled(!canSave)
                    .keyboardShortcut(.defaultAction)
            }

            // 固定占位：出现/消失不改变弹窗高度（design.md §6.4）。
            Text(error ?? " ")
                .font(.dsBody)
                .foregroundColor(DS.Palette.errorText)
                .lineLimit(2)
                .frame(minHeight: 16, alignment: .leading)
        }
        .padding(DS.Spacing.xl)
        .frame(width: 520)
        .onChange(of: name) { _, _ in error = nil }
        .onChange(of: url) { _, _ in error = nil }
        .onChange(of: selected) { _, _ in error = nil }
    }

    private var title: String {
        switch draft.mode {
        case .add: return "添加订阅"
        case .editFull: return "编辑订阅"
        case .editGroups: return "编辑策略组归属"
        case .bindSource: return "绑定本地订阅的远程源"
        }
    }

    @ViewBuilder
    private var groupPicker: some View {
        if groups.isEmpty {
            VStack(alignment: .leading, spacing: DS.Spacing.xs) {
                Label("配置里还没有策略组", systemImage: "exclamationmark.triangle.fill")
                    .font(.dsBodySemibold)
                    .foregroundColor(DS.Palette.warnText)
                Text("订阅节点必须加入至少一个策略组，才能在「代理节点」页使用。请先导入含 proxy-groups 的配置，或在 config.yaml 添加策略组后回到本页重试。")
                    .font(.dsBody)
                    .foregroundColor(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(DS.Spacing.m)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(DS.Shape.control().fill(DS.Palette.insetBg))
            .overlay(DS.Shape.control().stroke(DS.Palette.border, lineWidth: 1))
        } else {
            VStack(alignment: .leading, spacing: DS.Spacing.s) {
                HStack(spacing: DS.Spacing.s) {
                    Text("加入策略组").font(.dsBodySemibold)
                    Text("已选 \(chosenCount) / \(selectableGroups.count)")
                        .font(.dsCaption)
                        .foregroundColor(.secondary)
                    Spacer(minLength: 0)
                    Button("全选") { selected.formUnion(selectableGroups.map(\.name)) }
                        .dsButton(.plain)
                    Button("反选") {
                        for g in selectableGroups {
                            if selected.contains(g.name) { selected.remove(g.name) }
                            else { selected.insert(g.name) }
                        }
                    }
                    .dsButton(.plain)
                    Button("清空") { selected.subtract(Set(selectableGroups.map(\.name))) }
                        .dsButton(.plain)
                }
                if groups.count > 8 {
                    DSSearchField("搜索策略组", text: $search, maxWidth: nil)
                }
                ScrollView {
                    VStack(alignment: .leading, spacing: 0) {
                        ForEach(visibleGroups, id: \.name) { g in
                            HStack(spacing: DS.Spacing.s) {
                                Toggle("", isOn: binding(for: g))
                                    .labelsHidden()
                                    .toggleStyle(.checkbox)
                                    .disabled(g.includesAllProviders)
                                Text(g.name)
                                    .font(.dsBody)
                                    .lineLimit(1)
                                Spacer(minLength: DS.Spacing.s)
                                if let caption = caption(for: g) {
                                    Text(caption)
                                        .font(.dsCaption)
                                        .foregroundColor(.secondary)
                                        .lineLimit(1)
                                }
                            }
                            .padding(.vertical, DS.Spacing.xs)
                            .contentShape(Rectangle())
                        }
                    }
                    .padding(.horizontal, DS.Spacing.s)
                    .padding(.vertical, DS.Spacing.xs)
                }
                .frame(maxHeight: 200)
                .background(DS.Shape.control().fill(DS.Palette.insetBg))
                .overlay(DS.Shape.control().stroke(DS.Palette.border, lineWidth: 1))
                if includeAllGroups.isEmpty {
                    // 固定占位：提示出现/消失不改变弹窗高度。
                    Text(chosenCount == 0
                         ? "至少选择一个策略组；不选的话订阅节点不会出现在「代理节点」页。"
                         : " ")
                        .font(.dsCaption)
                        .foregroundColor(chosenCount == 0 ? DS.Palette.errorText : .clear)
                        .frame(minHeight: 14, alignment: .leading)
                }
            }
        }
    }

    private func binding(for g: ProviderGroupBinding.Group) -> Binding<Bool> {
        Binding(
            get: { g.includesAllProviders || selected.contains(g.name) },
            set: { on in
                guard !g.includesAllProviders else { return }
                if on { selected.insert(g.name) } else { selected.remove(g.name) }
            }
        )
    }

    private func caption(for g: ProviderGroupBinding.Group) -> String? {
        if g.includesAllProviders { return "已包含全部订阅" }
        if g.includesAllProxies { return "已包含全部普通节点（不含订阅）" }
        guard !g.providers.isEmpty else { return nil }
        return "已有 \(g.providers.count) 个订阅"
    }

    private func submit() async {
        guard canSave else { return }
        saving = true
        defer { saving = false }
        if let err = await onSave(name, url, selected) {
            error = err
        }
    }
}

struct QRShareSheet: View {
    let target: SubscriptionsPage.QRShareTarget
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: DS.Spacing.m) {
            Text(target.name).font(.dsCardLabel).lineLimit(1)
            if let image = qrImage {
                Image(nsImage: image)
                    .interpolation(.none)
                    .resizable()
                    .frame(width: 220, height: 220)
                    .padding(DS.Spacing.s)
                    // QR 码需保持纯白底，Dark 模式也不反转（design-audit-allow: raw-color）
                    .background(Color.white, in: RoundedRectangle(cornerRadius: DS.Radius.control, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: DS.Radius.control, style: .continuous).stroke(DS.Palette.border))
                    .clipShape(RoundedRectangle(cornerRadius: DS.Radius.control, style: .continuous))
            } else {
                ContentUnavailable("无法生成二维码", "qrcode")
                    .frame(width: 220, height: 220)
            }
            Text(target.url)
                .font(.dsMono)
                .foregroundColor(.secondary)
                .textSelection(.enabled)
                .lineLimit(3)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 320)
            Text("二维码包含订阅地址，请只分享给你信任的人。")
                .font(.dsCaption).foregroundColor(.secondary)
            Button("关闭") { dismiss() }
                .dsButton(.prominent)
        }
        .padding(DS.Spacing.xl)
        .frame(width: 400)
    }

    private var qrImage: NSImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(target.url.utf8)
        filter.correctionLevel = "M"
        guard let output = filter.outputImage else { return nil }
        let scaled = output.transformed(by: CGAffineTransform(scaleX: 10, y: 10))
        let context = CIContext()
        guard let cg = context.createCGImage(scaled, from: scaled.extent) else { return nil }
        return NSImage(cgImage: cg, size: NSSize(width: 220, height: 220))
    }
}

struct UsageRing: View {
    let fraction: Double

    var body: some View {
        let clamped = min(max(fraction, 0), 1)
        let tint = clamped > 0.85 ? DS.Palette.error : DS.Palette.accent
        ZStack {
            Circle().stroke(DS.Palette.track, lineWidth: 4)
            Circle()
                .trim(from: 0, to: clamped)
                .stroke(tint, style: StrokeStyle(lineWidth: 4, lineCap: .round))
                .rotationEffect(.degrees(-90))
            Text("\(Int(clamped * 100))%")
                .font(.dsCaption).monospacedDigit()
        }
        .frame(width: 42, height: 42)
        .accessibilityElement()
        .accessibilityLabel("订阅流量已用 \(Int(clamped * 100))%")
    }
}
