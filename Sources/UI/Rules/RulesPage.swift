import SwiftUI

struct RulesPage: View {
    @EnvironmentObject var M: AppModel
    @StateObject private var model = RuleEditorModel(targetFilePath: "")
    @State private var q = ""
    @State private var selection = Set<UUID>()
    /// 弹窗目标。用 `.sheet(item:)` 而不是 `.sheet(isPresented:)`：
    /// `RuleFormView` 的 `@State`（type/match/action…）是在 `init` 里赋初值的，
    /// 而 SwiftUI 只会在**视图身份首次出现**时采用初值。用 isPresented 时弹窗内容
    /// 身份不变，第一次如果开的是「添加规则」（match 为空），之后每次「编辑」都会
    /// 沿用那次空值——这就是「编辑弹窗没带入原匹配内容」的根因。
    /// 每次赋值生成新 UUID → 新身份 → 重新走 init。
    struct RuleEditTarget: Identifiable {
        let id = UUID()
        let node: RuleNode?
        /// 打开弹窗那一刻的真实目标名快照（策略组 + 节点 + 内置 + config.yaml 里的组）。
        /// 用快照而不是每次求值：`AppModel.ruleTargetNames` 会读一次 config.yaml，
        /// 不能放在 body / sheet 闭包的渲染路径上反复执行。
        let knownTargets: Set<String>
        /// 同一刻的节点名快照（内存态，无读盘），供目标下拉区分节点与组（CFG-17）。
        let nodeNames: Set<String>
    }
    struct RuleTypeGroup: Identifiable {
        let type: MihomoRuleType
        let rules: [RuleNode]
        var id: String { type.rawValue }
    }
    @State private var editTarget: RuleEditTarget? = nil
    /// UI-10：删除确认（批量与单条共用）。此前「删除」直接执行，
    /// 其余破坏性操作（删订阅/删转发/清空配置）都有确认弹窗。
    @State private var pendingDeleteIDs: Set<UUID> = []
    @State private var showDeleteConfirm = false
    @State private var typeFilter = "ALL"
    @State private var actionFilter = "ALL"
    @State private var onlyEnabled = false
    @AppStorage("rules.groupByType") private var groupByType = false
    @State private var showRuleProviders = false

    private func matches(_ r: RuleNode) -> Bool {
        let pg = r.proxyGroup ?? ""
        if typeFilter != "ALL", r.type.rawValue != typeFilter { return false }
        if actionFilter != "ALL", r.action.rawValue != actionFilter { return false }
        if onlyEnabled, !r.isEnabled { return false }
        return q.isEmpty || "\(r.type.rawValue)\(r.match)\(pg)".localizedCaseInsensitiveContains(q)
    }

    var body: some View {
        let rows = model.nodes.filter(matches)

        VStack(spacing: 0) {
            // P2-3：手搓顶栏改为共享 PageToolbar（左侧搜索，右侧批量操作/刷新/添加）
            PageToolbar(leading: {
                HStack(spacing: DS.Spacing.s) {
                    Image(systemName: "magnifyingglass")
                        .foregroundColor(.secondary)
                        .font(.dsBody)
                    TextField("搜索规则类型 / 内容 / 策略", text: $q)
                        .textFieldStyle(.plain)
                        .font(.dsBody)
                }
                .dsSearchFieldChrome(maxWidth: 320)
            }, actions: {
                if !selection.isEmpty {
                    Text("已选 \(selection.count) 项")
                        .font(.dsBody)
                        .foregroundColor(.secondary)

                    // UI-9：内核 busy 时所有写操作禁用——保存事务本身抢不到锁
                    // 只会弹 toast，按钮看起来能点却必然失败，不如直接禁用。
                    Button("启用") {
                        model.toggleNodes(ids: selection, isEnabled: true)
                        saveAndReloadKernel()
                    }
                    .dsButton()
                    .disabled(M.engine.isBusy)


                    Button("禁用") {
                        model.toggleNodes(ids: selection, isEnabled: false)
                        saveAndReloadKernel()
                    }
                    .dsButton()
                    .disabled(M.engine.isBusy)


                    Button("删除") {
                        pendingDeleteIDs = selection
                        showDeleteConfirm = true
                    }
                    .dsButton(.destructive)
                    .disabled(M.engine.isBusy)

                }

                Button { reloadModel() } label: { Label("刷新", systemImage: "arrow.clockwise") }
                    .dsButton()
                    .disabled(M.engine.isBusy)

                Button { showRuleProviders = true } label: { Label("规则集", systemImage: "square.stack.3d.up") }
                    .dsButton()


                Button(action: {
                    editTarget = RuleEditTarget(node: nil, knownTargets: M.ruleTargetNames,
                                                nodeNames: Set(M.nodes.keys))
                }) {
                    Label("添加规则", systemImage: "plus")
                }
                .dsButton(.prominent)
                .disabled(M.engine.isBusy)
            })

            ruleFilterBar
            if model.hasPendingChanges, q.isEmpty, typeFilter == "ALL", actionFilter == "ALL" {
                pendingChangesBanner
            }

            if let err = model.errorMessage {
                ContentUnavailable("加载出错: \(err)", "exclamationmark.triangle")
            } else if model.nodes.isEmpty {
                ContentUnavailable("没有规则 (未找到 rules: 节点)", "list.bullet.rectangle")
            } else {
                if groupByType || !q.isEmpty || typeFilter != "ALL" || actionFilter != "ALL" {
                    List(selection: $selection) {
                        ForEach(ruleGroups(rows), id: \.type) { group in
                            Section(group.type.rawValue) {
                                ForEach(group.rules) { r in row(r).tag(r.id) }
                            }
                        }
                    }
                    .listStyle(.inset(alternatesRowBackgrounds: true))
                } else {
                    List(selection: $selection) {
                        ForEach(rows) { r in
                            row(r).tag(r.id)
                        }
                        .onMove { indices, newOffset in
                            // Drag reorder is previewed first; the banner below
                            // the toolbar shows the affected range before Apply.
                            model.nodes.move(fromOffsets: indices, toOffset: newOffset)
                        }
                    }
                    .listStyle(.inset(alternatesRowBackgrounds: true))
                }
            }
        }
        .onAppear {
            reloadModel()
        }
        .onChange(of: M.engine.configFilePath) { _ in
            reloadModel()
        }
        // Path is stable across profile/gateway/rule rewrites; epoch tracks content.
        .onChange(of: M.configContentEpoch) { _ in
            reloadModel()
        }
        .sheet(item: $editTarget) { target in
            // `knownTargets` 供保存前的存在性校验：规则引用了已被删除的策略组/节点时，
            // 内核 reload 会拒绝整份配置（用户只看到一条英文报错），这里在表单里拦住。
            RuleFormView(existingNode: target.node,
                         proxyGroups: M.groups.map { $0.name },
                         knownTargets: target.knownTargets,
                         nodeNames: target.nodeNames) { newNode, finished in
                if target.node != nil {
                    model.updateNode(id: newNode.id, with: newNode)
                } else {
                    model.addNode(newNode)
                }
                // UI-9：保存失败（写入被拒 / reload 回滚 / 抢不到锁）时回滚
                // 内存模型，并让表单保留弹窗——编辑内容不丢。
                M.applyRuleEditorSave(save: { self.model.save() }) { ok in
                    if !ok { self.reloadModel() }
                    finished(ok)
                }
            }
        }
        .sheet(isPresented: $showRuleProviders) {
            RuleProviderSheet()
                .environmentObject(M)
        }
        // UI-10：删规则（批量/单条）统一走确认弹窗，对齐删订阅范式。
        .confirmationDialog("删除 \(pendingDeleteIDs.count) 条规则？",
                            isPresented: $showDeleteConfirm, titleVisibility: .visible) {
            Button("删除", role: .destructive) {
                model.deleteNodes(ids: pendingDeleteIDs)
                selection.subtract(pendingDeleteIDs)
                pendingDeleteIDs = []
                saveAndReloadKernel()
            }
            Button("取消", role: .cancel) { pendingDeleteIDs = [] }
        } message: {
            Text("删除后会立即重载内核配置；失败会自动回滚磁盘。")
        }
    }

    private func row(_ r: RuleNode) -> some View {
        let shadowed = isShadowed(r)
        return HStack(spacing: DS.Spacing.s) {
            DSCompactSwitch(isOn: r.isEnabled, isEnabled: !M.engine.isBusy, accessibilityText: "启用规则") {
                model.toggleNode(id: r.id)
                saveAndReloadKernel()
            }

            Text(r.type.rawValue).font(.dsBodyMedium)
                .padding(.horizontal, DS.Spacing.s - 2).padding(.vertical, 2)
                .background(Capsule().fill(DS.Palette.hairline))
                .frame(width: 150, alignment: .leading)
                .opacity(r.isEnabled ? 1.0 : 0.5)

            Text(r.match.isEmpty ? "—" : r.match)
                .font(.dsMono).lineLimit(1)
                .strikethrough(!r.isEnabled)
                .opacity(r.isEnabled ? 1.0 : 0.5)

            if shadowed {
                Image(systemName: "exclamationmark.triangle")
                    .font(.dsCaption)
                    .foregroundColor(DS.Palette.warn)
                    .help("可能被前序规则遮蔽：相同匹配或更早的 MATCH 已先命中")
            }

            Spacer()

            let actionStr = r.action == .proxy ? (r.proxyGroup ?? "PROXY") : r.action.rawValue
            Text(actionStr).font(.dsBody).foregroundColor(DS.Palette.accent)
                .opacity(r.isEnabled ? 1.0 : 0.5)
        }
        .padding(.vertical, DS.Spacing.xs)
        .contentShape(Rectangle())
        .contextMenu {
            Button {
                editTarget = RuleEditTarget(node: r, knownTargets: M.ruleTargetNames,
                                            nodeNames: Set(M.nodes.keys))
            } label: { Label("编辑", systemImage: "pencil") }
                .disabled(M.engine.isBusy)

            Button {
                model.toggleNode(id: r.id)
                saveAndReloadKernel()
            } label: { Label(r.isEnabled ? "禁用" : "启用", systemImage: r.isEnabled ? "eye.slash" : "eye") }
                .disabled(M.engine.isBusy)

            Divider()

            Button(role: .destructive) {
                pendingDeleteIDs = [r.id]
                showDeleteConfirm = true
            } label: { Label("删除", systemImage: "trash") }
                .disabled(M.engine.isBusy)
        }
    }

    private func reloadModel() {
        if !M.engine.configFilePath.isEmpty {
            model.setTargetPath(M.engine.configFilePath)
            model.load()
        }
    }

    private var ruleFilterBar: some View {
        HStack(spacing: DS.Spacing.s) {
            DSMenuPicker(selection: $typeFilter, choices: [DSChoice("类型：全部", "ALL")] + MihomoRuleType.allCases.map {
                DSChoice($0.rawValue, $0.rawValue)
            }).frame(width: 150)

            DSMenuPicker(selection: $actionFilter, choices: [DSChoice("动作：全部", "ALL")] + RuleAction.allCases.map {
                DSChoice($0.rawValue, $0.rawValue)
            }).frame(width: 150)

            Toggle("仅启用", isOn: $onlyEnabled)
                .toggleStyle(.checkbox)
                .font(.dsBody)

            Toggle("按类型分组", isOn: $groupByType)
                .toggleStyle(.checkbox)
                .font(.dsBody)

            Spacer(minLength: 0)
            Text("\(model.nodes.filter(matches).count)/\(model.nodes.count) 条")
                .font(.dsBody).foregroundColor(.secondary)
        }
        .padding(.horizontal, DS.Layout.pageContentInset)
        .padding(.vertical, DS.Spacing.s)
        .background(DS.Palette.windowBg)
        .overlay(alignment: .bottom) { Divider().overlay(DS.Palette.separator) }
    }

    private var pendingChangesBanner: some View {
        HStack(spacing: DS.Spacing.s) {
            Image(systemName: "arrow.triangle.2.circlepath")
                .foregroundColor(DS.Palette.info)
            Text("待应用：\(model.pendingDiffSummary)" + (model.pendingAffectedRange.isEmpty ? "" : " · 受影响 \(model.pendingAffectedRange)"))
                .font(.dsBody)
            Spacer(minLength: 0)
            Button("应用更改") { saveAndReloadKernel() }
                .dsButton(.prominent)
                .disabled(M.engine.isBusy)
        }
        .padding(.horizontal, DS.Layout.pageContentInset)
        .padding(.vertical, DS.Spacing.s)
        .background(DS.Palette.info.opacity(0.08))
        .overlay(alignment: .bottom) { Divider().overlay(DS.Palette.separator) }
    }

    private func ruleGroups(_ rows: [RuleNode]) -> [RuleTypeGroup] {
        var order: [MihomoRuleType] = []
        var map: [MihomoRuleType: [RuleNode]] = [:]
        for row in rows {
            if map[row.type] == nil { order.append(row.type) }
            map[row.type, default: []].append(row)
        }
        return order.map { RuleTypeGroup(type: $0, rules: map[$0] ?? []) }
    }

    private func isShadowed(_ node: RuleNode) -> Bool {
        guard node.isEnabled, let idx = model.nodes.firstIndex(where: { $0.id == node.id }) else { return false }
        for prev in model.nodes.prefix(idx) where prev.isEnabled {
            if prev.type == .match { return true }
            if prev.type == node.type && prev.match == node.match { return true }
        }
        return false
    }

    /// Transactional save: isBusy + disk backup + reload (or disk-only when
    /// kernel is down) + refreshRules. On reload failure the disk is rolled back
    /// and the in-memory model is reloaded from the restored file.
    private func saveAndReloadKernel() {
        M.applyRuleEditorSave(save: { self.model.save() }) { ok in
            if !ok { self.reloadModel() }
        }
    }
}

/// Rule-provider management entry. The kernel exposes `/providers/rules`; this
/// sheet lists them, shows behavior/vehicle/count/last update, and refreshes a
/// single provider. Structural enable/disable still requires editing the
/// profile, so it is deliberately not a fake toggle.
struct RuleProviderSheet: View {
    @EnvironmentObject var M: AppModel
    @Environment(\.dismiss) private var dismiss
    @State private var providers: [RuleProviderEntry] = []
    @State private var loading = true
    @State private var busy: Set<String> = []
    @State private var toggling: Set<String> = []
    @State private var configText = ""
    @State private var error: String? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: DS.Spacing.m) {
            HStack(spacing: DS.Spacing.s) {
                Label("规则集 / Rule Providers", systemImage: "square.stack.3d.up")
                    .font(.dsCardLabel)
                Spacer()
                Button { Task { await reload() } } label: { Label("刷新", systemImage: "arrow.clockwise") }
                    .dsButton()
                Button("关闭") { dismiss() }
                    .dsButton()
            }
            if loading {
                ProgressView().controlSize(.small).frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let error {
                VStack(spacing: DS.Spacing.s) {
                    Text(error).font(.dsBody).foregroundColor(DS.Palette.errorText)
                    Text("规则集由配置中的 rule-providers 定义；内核连接后可查看与更新。")
                        .font(.dsCaption).foregroundColor(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if providers.isEmpty {
                ContentUnavailable("当前配置未定义 rule-providers", "square.stack.3d.up")
            } else {
                ScrollView {
                    VStack(spacing: DS.Spacing.s) {
                        ForEach(providers.sorted { $0.name < $1.name }, id: \.name) { p in
                            row(p)
                        }
                    }
                }
            }
            Text("启用/禁用规则集需要在配置中增删对应 provider 与 RULE-SET 规则；此处提供只读状态与单条更新，避免误写配置。")
                .font(.dsCaption).foregroundColor(.secondary)
        }
        .padding(DS.Spacing.xl)
        .frame(width: 620, height: 440)
        .task { await reload() }
    }

    private func row(_ p: RuleProviderEntry) -> some View {
        let stats = YamlRuleASTEngine.ruleSetRuleStats(name: p.name, in: configText)
        let total = stats.enabled + stats.disabled
        let enabled = stats.enabled > 0
        return HStack(spacing: DS.Spacing.s) {
            VStack(alignment: .leading, spacing: 2) {
                Text(p.name).font(.dsBodySemibold).lineLimit(1)
                HStack(spacing: DS.Spacing.s) {
                    Text(p.vehicleType).font(.dsCaption).foregroundColor(.secondary)
                    if let behavior = p.behavior { Text(behavior).font(.dsCaption).foregroundColor(.secondary) }
                    if let count = p.ruleCount { Text("\(count) 条").font(.dsCaption).foregroundColor(.secondary) }
                    Text("启用 \(stats.enabled) / 停用 \(stats.disabled)")
                        .font(.dsCaption).foregroundColor(.secondary)
                    if let updated = p.updatedAt, !updated.isEmpty {
                        Text(updated.prefix(19).replacingOccurrences(of: "T", with: " "))
                            .font(.dsCaption).foregroundColor(.secondary)
                    }
                }
            }
            Spacer(minLength: 0)
            if busy.contains(p.name) { ProgressView().controlSize(.mini) }
            Button { toggleRuleSet(p.name, enabled: !enabled) } label: {
                if toggling.contains(p.name) { ProgressView().controlSize(.mini) }
                else { Label(enabled ? "停用" : "启用", systemImage: enabled ? "pause.circle" : "play.circle") }
            }
            .dsButton(enabled ? .secondary : .prominent)
            .disabled(total == 0 || toggling.contains(p.name) || M.engine.isBusy)
            .help(total == 0 ? "当前配置没有引用该规则集的 RULE-SET 规则" : (enabled ? "停用所有引用该规则集的 RULE-SET 规则" : "启用引用该规则集的 RULE-SET 规则"))
            Button { update(p) } label: { Label("更新", systemImage: "arrow.clockwise") }
                .dsButton()
                .disabled(busy.contains(p.name) || M.engine.isBusy)
        }
        .padding(DS.Spacing.m)
        .background(DS.Palette.fillFaint)
        .clipShape(RoundedRectangle(cornerRadius: DS.Radius.chip, style: .continuous))
    }

    private func reload() async {
        loading = true
        defer { loading = false }
        configText = (try? String(contentsOfFile: M.engine.configFilePath, encoding: .utf8)) ?? ""
        guard M.reachable else { error = "内核未连接，无法读取 rule-providers 状态"; return }
        do {
            providers = Array(try await M.api.fetchRuleProviders().providers.values)
            error = nil
        } catch {
            self.error = "读取规则集失败：\(error.localizedDescription)"
        }
    }

    private func update(_ p: RuleProviderEntry) {
        busy.insert(p.name)
        Task {
            defer { Task { @MainActor in busy.remove(p.name) } }
            do {
                try await M.api.updateRuleProvider(p.name)
                await reload()
                await MainActor.run { M.showToast("规则集 \(p.name) 已更新", kind: .ok) }
            } catch {
                await MainActor.run { M.showToast("规则集更新失败：\(error.localizedDescription)", kind: .error) }
            }
        }
    }

    private func toggleRuleSet(_ name: String, enabled: Bool) {
        let path = M.engine.configFilePath
        guard !path.isEmpty,
              let original = try? String(contentsOfFile: path, encoding: .utf8),
              let next = YamlRuleASTEngine.setRuleSetEnabled(name, enabled: enabled, in: original) else {
            M.showToast("没有找到引用 \(name) 的 RULE-SET 规则", kind: .warn)
            return
        }
        toggling.insert(name)
        M.applyRuleEditorSave(save: {
            do {
                try next.write(toFile: path, atomically: true, encoding: .utf8)
                try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: path)
                return true
            } catch { return false }
        }) { ok in
            Task { @MainActor in
                toggling.remove(name)
                if ok {
                    await reload()
                    M.showToast(enabled ? "规则集 \(name) 已启用" : "规则集 \(name) 已停用", kind: .ok)
                }
            }
        }
    }
}
