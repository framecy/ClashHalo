import SwiftUI
import UniformTypeIdentifiers

// MARK: - Config (dual-mode editor: YAML source + structured form)

struct ConfigPage: View {
    @EnvironmentObject var M: AppModel
    /// 弹窗目标直接存 box：在 sheet 的 Binding get 里现算身份会让每次 body 求值都重建弹窗。
    @State private var editingBox: IDBox? = nil
    /// 每次展示生成新身份，避免导入弹窗的 @State（名称 / URL / stage）沿用上一次的残留值。
    @State private var importSheet: ImportSheetTarget? = nil
    @State private var showWipeConfirm = false
    @State private var confirmDeleteProfile: Profile? = nil
    /// 运行配置与活动 profile 的差异快照，不能放进 body 里算。
    /// `.task(id: M.configContentEpoch)` 在每次配置写盘后重算。
    @State private var drift: [String] = []

    /// 运行配置已偏离 profile 的提示。
    ///
    /// 设置页/规则页/DNS 页直接改运行配置，而 profile 只有「保存并应用」才写。
    /// 两者分叉后切换配置，会把运行配置里的改动整片覆盖。
    @ViewBuilder
    private var driftBanner: some View {
        Card(title: "运行配置已偏离当前配置", icon: "exclamationmark.triangle") {
            VStack(alignment: .leading, spacing: DS.Spacing.s) {
                Text("有 \(drift.count) 项与活动配置不同。设置页、规则页、DNS 页的改动直接写在运行配置里，不会回写到配置。")
                    .font(.dsBody).foregroundColor(.secondary)
                DisclosureGroup("查看差异") {
                    VStack(alignment: .leading, spacing: 2) {
                        ForEach(drift, id: \.self) { line in
                            Text(line).font(.dsMono).foregroundColor(.secondary)
                        }
                    }
                }
                .font(.dsCaption)
                HStack {
                    Spacer()
                    // 两个方向都要给：设置页的改动常常才是用户想要的那一份。
                    Button("把运行配置存回配置") {
                        if M.saveRunningConfigIntoProfile() { drift = [] }
                    }
                    .buttonStyle(.borderless)
                    .controlSize(.small)
                    .disabled(M.engine.isBusy)
                    Button("以配置为准（覆盖运行配置）") {
                        if let id = M.store.profiles.first(where: { $0.id == M.store.activeID })?.id {
                            M.selectForApply(id)
                            drift = []
                        }
                    }
                    .buttonStyle(.borderless)
                    .controlSize(.small)
                    .disabled(M.engine.isBusy)
                }
            }
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            PageToolbar(title: "配置") {
                Button { showWipeConfirm = true } label: { Label("清空全部", systemImage: "trash") }
                    .dsButton(.secondary)
                    .disabled(M.store.profiles.isEmpty || M.engine.isBusy)
                Button { importSheet = ImportSheetTarget(source: .remote) } label: { Label("导入订阅", systemImage: "icloud.and.arrow.down") }
                    .dsButton()
                Button { importSheet = ImportSheetTarget(source: .local) } label: { Label("添加本地", systemImage: "doc.badge.plus") }
                    .dsButton(.prominent)
            }

            if M.store.profiles.isEmpty {
                // 必须放进 ScrollView：满高容器外再叠 padding 会把整个
                // NavigationSplitView 顶出视口，侧栏和详情一起上移。
                ScrollView {
                    GettingStartedCard()
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, DS.Layout.pageContentInset)
                        .padding(.top, DS.Layout.contentTopInset)
                        .padding(.bottom, DS.Layout.contentBottomInset)
                }
            } else {
                ScrollView {
                    VStack(spacing: DS.Spacing.l) {
                        if !drift.isEmpty { driftBanner }
                        ConfigOverlayCard()
                        if GettingStartedCard.shouldShowAboveProfileList(M) {
                            GettingStartedCard()
                        }
                        LazyVGrid(
                            columns: [GridItem(.adaptive(minimum: 280), spacing: DS.Spacing.l)],
                            spacing: DS.Spacing.l
                        ) {
                            ForEach(M.store.profiles) { p in profileCard(p) }
                        }
                    }
                    .padding(.horizontal, DS.Layout.pageContentInset)
                    .padding(.top, DS.Layout.contentTopInset)
                    .padding(.bottom, DS.Layout.contentBottomInset)
                }
                .task(id: M.configContentEpoch) { drift = M.configDriftAgainstActiveProfile() }
            }
        }
        .confirmationDialog("清空全部 \(M.store.profiles.count) 个配置？",
                            isPresented: $showWipeConfirm, titleVisibility: .visible) {
            Button("清空全部", role: .destructive) { M.deleteAllProfiles() }
            Button("取消", role: .cancel) { }
        } message: {
            Text("将删除所有配置文件、订阅链接与当前生效的 config.yaml，"
                 + "并自动关闭系统代理与 TUN、停止内核。此操作不可撤销；"
                 + "重新导入配置后需手动开启系统代理 / TUN。")
        }
        .confirmationDialog("删除配置「\(confirmDeleteProfile?.name ?? "")」？",
                            isPresented: Binding(get: { confirmDeleteProfile != nil },
                                                 set: { if !$0 { confirmDeleteProfile = nil } }),
                            titleVisibility: .visible) {
            Button("删除", role: .destructive) {
                if let p = confirmDeleteProfile { M.store.remove(p.id) }
                confirmDeleteProfile = nil
            }
            Button("取消", role: .cancel) { confirmDeleteProfile = nil }
        } message: {
            Text("将删除该配置文件与其订阅链接，此操作不可撤销。")
        }
        .sheet(item: $importSheet) { target in
            switch target.source {
            case .remote: ImportRemoteSheet()
            case .local:  AddLocalSheet()
            }
        }
        .sheet(item: $editingBox) { box in
            ProfileEditSheet(profileID: box.id)
        }
    }

    struct IDBox: Identifiable { let id: String }

    private func profileCard(_ p: Profile) -> some View {
        let active = M.store.activeID == p.id
        let pendingApply = M.pendingApplyID == p.id
        let draft = p.needsApply && !active

        return VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: DS.Spacing.s) {
                Image(systemName: p.source == "remote" ? "icloud.fill" : "doc.fill")
                    .font(.dsLabel)
                    .foregroundColor(active ? Color.primary : Color.secondary)
                    .frame(width: DS.Icon.md, alignment: .center)
                Text(p.name)
                    .font(.dsLabelBold)
                    .lineLimit(1)
                if draft {
                    Text("待应用")
                        .font(.dsBodyBold)
                        .foregroundColor(DS.Palette.warnText)
                        .padding(.horizontal, DS.Spacing.xs)
                        .padding(.vertical, DS.Spacing.xs / 2)
                        .background(Capsule().fill(DS.Palette.warn.opacity(0.15)))
                }
                Spacer(minLength: 0)
                if active {
                    Text("生效中")
                        .font(.dsBodyBold)
                        .foregroundColor(DS.Palette.accentText)
                        .padding(.horizontal, DS.Spacing.xs)
                        .padding(.vertical, DS.Spacing.xs / 2)
                        .background(Capsule().fill(DS.Palette.accent.opacity(0.12)))
                } else if pendingApply {
                    ProgressView().controlSize(.small)
                } else {
                    Circle()
                        .stroke(DS.Palette.track, lineWidth: 1.5)
                        .frame(width: 12, height: 12)
                }
            }
            .frame(height: DS.Layout.controlHeight, alignment: .center)

            Text(p.source == "remote" ? "远程订阅" : "本地文件")
                .font(.dsBody)
                .foregroundColor(.secondary)
                .padding(.top, DS.Spacing.xs)

            Spacer(minLength: DS.Spacing.m)

            Divider().overlay(DS.Palette.separator)

            HStack(spacing: DS.Spacing.s) {
                Text(relTime(p.updatedAt))
                    .font(.dsBody)
                    .foregroundColor(.secondary)
                    .lineLimit(1)
                Spacer(minLength: 0)
                if active {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundColor(DS.Palette.accentText)
                        .font(.dsLabel)
                } else if draft {
                    Button { M.selectForApply(p.id) } label: { Text("应用此配置") }
                        .dsButton(.warning)
                } else {
                    Button("设为活动") { M.selectForApply(p.id) }
                        .dsButton()
                }
            }
            .frame(height: DS.Layout.controlHeight, alignment: .center)
            .padding(.top, DS.Spacing.m)
        }
        .padding(DS.Spacing.l)
        .frame(maxWidth: .infinity, minHeight: DS.Layout.profileCardMinHeight, alignment: .topLeading)
        .dsCardChrome()
        .overlay {
            if active || draft {
                RoundedRectangle(cornerRadius: DS.Radius.card, style: .continuous)
                    .stroke(active ? DS.Palette.accent.opacity(0.4) : DS.Palette.warn.opacity(0.5),
                            lineWidth: 1.5)
            }
        }
        .contentShape(Rectangle())
        .onTapGesture { if !active && !pendingApply { M.selectForApply(p.id) } }
        .contextMenu {
            if !active {
                Button { M.selectForApply(p.id) } label: { Label("设为活动", systemImage: "checkmark") }
                    .disabled(M.engine.isBusy)
            }
            Button { editingBox = IDBox(id: p.id) } label: { Label("编辑 YAML…", systemImage: "pencil") }
                .disabled(M.engine.isBusy)
            if draft {
                Button(role: .destructive) { M.store.discardDraft(p.id) } label: { Label("放弃导入", systemImage: "trash.slash") }
                    .disabled(M.engine.isBusy)
            }
            if p.source == "remote" {
                Button {
                    Task {
                        switch await M.store.updateRemote(p.id) {
                        case .ok:
                            if active { M.selectForApply(p.id) }
                            // 这里刷的是磁盘上的配置文件，不是内核里的节点缓存（那是订阅页的事），
                            // 文案必须说清是哪一件事。
                            M.showToast("配置文件「\(p.name)」已从订阅源更新", kind: .ok)
                        case .failed(let why):
                            M.showToast("配置文件「\(p.name)」更新失败：\(why.prefix(40))，已保留原文件",
                                        kind: .error)
                        }
                    }
                } label: {
                    Label("更新配置文件", systemImage: "arrow.clockwise")
                }
                .disabled(M.engine.isBusy)
            }
            Divider().overlay(DS.Palette.separator)
            Button(role: .destructive) { confirmDeleteProfile = p } label: { Label("删除", systemImage: "trash") }
                .disabled(active || draft || M.engine.isBusy)
        }
    }

    private func relTime(_ d: Date) -> String {
        let s = Int(Date().timeIntervalSince(d))
        if s < 60 { return "刚刚" }
        if s < 3600 { return "\(s/60) 分钟前" }
        if s < 86400 { return "\(s/3600) 小时前" }
        return "\(s/86400) 天前"
    }
}

// MARK: - Config overlay (merge layer)

struct ConfigOverlayCard: View {
    @EnvironmentObject var M: AppModel
    @State private var text = ""
    @State private var loaded = false

    var body: some View {
        Card(title: "配置覆盖层", icon: "square.3.layers.3d") {
            VStack(alignment: .leading, spacing: DS.Spacing.s) {
                Text("在配置之上应用顶层标量或一层嵌套键（如 mode、dns.enable、fake-ip-filter 流式数组）。应用走备份 → 校验 → 重载 → 失败回滚；未知行不会被重排。")
                    .font(.dsBody).foregroundColor(.secondary)
                TextEditor(text: $text)
                    .font(.dsMono)
                    .frame(minHeight: 100, maxHeight: 160)
                    .padding(DS.Spacing.xs)
                    .background(DS.Palette.controlBg)
                    .clipShape(RoundedRectangle(cornerRadius: DS.Radius.control, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: DS.Radius.control, style: .continuous).stroke(DS.Palette.controlBorder, lineWidth: 1))
                HStack(spacing: DS.Spacing.s) {
                    Button("应用覆盖") { apply() }
                        .dsButton(.prominent)
                        .disabled(M.engine.isBusy)
                    Button("载入上一版") {
                        if let prev = ConfigOverlayStore.loadBackup() { text = prev }
                    }
                    .dsButton()
                    .disabled(ConfigOverlayStore.loadBackup() == nil)
                    Button("清空") { text = "" }
                        .dsButton()
                    Spacer(minLength: 0)
                    Text("保存位置：Application Support/ClashHalo/overrides.yaml")
                        .font(.dsCaption).foregroundColor(.secondary).lineLimit(1)
                }
            }
        }
        .onAppear {
            guard !loaded else { return }
            loaded = true
            text = ConfigOverlayStore.load()
        }
    }

    private func apply() {
        let parsed = ConfigOverlay.parse(text)
        guard !parsed.isEmpty else {
            M.showToast("覆盖层没有可应用的键", kind: .warn)
            return
        }
        do { try ConfigOverlayStore.save(text) }
        catch { M.showToast("覆盖层保存失败：\(error.localizedDescription)", kind: .error); return }
        Task {
            let ok = await M.patchPersistent(parsed)
            if ok { M.logKernel("配置覆盖层已应用：\(parsed.keys.sorted().joined(separator: ", "))") }
        }
    }
}

// MARK: - Profile YAML editor sheet (existing profile edit)
//
// 导入弹窗与 YAML 编辑器放在独立文件，避免本文件巨型表达式导致类型检查超时。

struct ProfileEditSheet: View {
    @EnvironmentObject var M: AppModel
    @Environment(\.dismiss) var dismiss
    let profileID: String
    @State private var text = ""
    /// 写盘失败时保留弹窗并报错，不能拿旧内容去「保存并应用」。
    @State private var saveError: String? = nil
    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("编辑配置").font(.dsCardLabel)
                Spacer()
                Button("格式化") {
                    text = YamlTextTools.format(text).text
                    saveError = nil
                }
                .dsButton().disabled(text.isEmpty)
                Button("导出 YAML…") { exportProfile() }
                    .dsButton().disabled(text.isEmpty)
                Button("取消") { dismiss() }.dsButton()
                Button("保存并应用") { saveAndApply() }
                    .dsButton(.prominent)
                    .keyboardShortcut(.defaultAction)
            }
            .padding(DS.Spacing.m)

            Text(saveError ?? " ")
                .font(.dsBody)
                .foregroundColor(saveError == nil ? .clear : DS.Palette.errorText)
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, DS.Spacing.m)

            Divider().overlay(DS.Palette.separator)
            YAMLEditor(text: $text, onChange: { saveError = nil })
                .padding(DS.Spacing.s)
                .background(DS.Palette.controlBg)
        }
        .frame(minWidth: 680, idealWidth: 720, maxWidth: 900, minHeight: 560, idealHeight: 620, maxHeight: 800)
        .onAppear { text = M.store.content(profileID) }
    }

    private func exportProfile() {
        let profile = M.store.profiles.first(where: { $0.id == profileID })
        let fileName = YamlTextTools.exportFileName(
            name: profile?.name ?? "", content: text,
            groupNames: ProviderUsage.groupNames(in: text))
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.yaml]
        panel.canCreateDirectories = true
        panel.nameFieldStringValue = fileName
        panel.title = "导出 YAML 配置"
        panel.directoryURL = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
        guard panel.runModal() == .OK, let target = panel.url else { return }
        do {
            try text.write(to: target, atomically: true, encoding: .utf8)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: target.path)
            M.showToast("已导出 \(target.lastPathComponent)", kind: .ok)
        } catch {
            saveError = "导出失败：\(error.localizedDescription)"
        }
    }

    private func saveAndApply() {
        let saved = M.store.saveContent(profileID, text)
        guard saved, M.store.content(profileID) == text else {
            saveError = "保存失败：磁盘写入未生效，请检查磁盘空间与权限后重试"
            return
        }
        if M.store.activeID == profileID { M.activateProfile(profileID) }
        dismiss()
    }
}

