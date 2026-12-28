import SwiftUI

// MARK: - Config (dual-mode editor: YAML source + structured form)

struct ConfigPage: View {
    @EnvironmentObject var M: AppModel
    /// UI-3：弹窗目标直接存 box（与 NetworkPages.swift 声明的范式统一），
    /// 不在 sheet 的 Binding get 里现算身份——那样每次 body 求值都生成新
    /// 实例，属于反复重建弹窗的脆弱写法。
    @State private var editingBox: IDBox? = nil
    /// 导入弹窗唯一入口：每次展示生成新身份，避免 `ImportRemoteSheet` /
    /// `AddLocalSheet` 的 @State（名称 / URL / stage）沿用上一次打开的残留值。
    @State private var importSheet: ImportSheetTarget? = nil
    @State private var showWipeConfirm = false
    /// UI-10：删单个配置的确认目标（对齐删订阅的 confirmationDialog 范式）。
    @State private var confirmDeleteProfile: Profile? = nil
    /// 运行配置与活动 profile 的差异快照。页面出现时算一次，不进 body；
    /// `.task(id: M.configContentEpoch)` 挂在 Model 的配置内容代际号上
    /// （noteConfigContentChanged 覆盖全部配置写盘点），页面在屏期间配置
    /// 一变即重算，不再依赖页面重新出现。
    @State private var drift: [String] = []

    /// 运行配置已偏离 profile 的提示。
    ///
    /// 这不是装饰：设置页/规则页/DNS 页直接改运行配置，而 profile 只有
    /// 「保存并应用」才写。两者分叉后，用户点一次「切换配置」就会把运行配置里的
    /// 改动（含 TUN 的 mtu 与排除网段、find-process-mode、API secret）整片覆盖。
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
                    // 两个方向都要给：只给「以配置为准」等于默认运行配置是脏的，
                    // 而实际上设置页的改动常常才是用户想要的那一份。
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
                // 顶对齐铺满一行；放进 ScrollView 是硬要求：满高容器外再叠
                // padding 会把整个 NavigationSplitView 顶出视口（侧栏和详情
                // 一起上移的严重错位）。卡片已用 fillHeight:false 取内容高度，
                // 不需要 fixedSize。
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
                        // 接管还没开时，把三步清单压在配置列表上方：导入成功后
                        // 「第 1 步变勾」就在原地可见，接管一开即退场。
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
                    // 顶距与 pageContentInset 节奏一致，避免卡片贴死 chrome 分割线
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
        // UI-10：删单个配置也要确认（此前右键「删除」直接执行，其余破坏性
        // 操作都有确认弹窗）。活动/草稿配置在菜单里已 disabled，这里只兜非活动。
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
        // Drafts are visually distinct from inactive-but-already-applied
        // profiles: amber outline + a small badge instead of the empty
        // circle + "设为活动" CTA used by inactive applied ones.
        let draft = p.needsApply && !active

        return VStack(alignment: .leading, spacing: 0) {
            // Header row — fixed height so badges don't stretch cards unevenly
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

            // Footer row — locked to controlHeight so active checkmark / CTA share size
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
        // P3：页面网格上的兄弟卡一律 dsCardChrome（Light 双层阴影 / Dark 抬升色），
        // 不再手写 background+stroke 分叉；活动/草稿的状态环叠在标准 chrome 之上。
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
                            // P2-2（方案 B）：这里刷的是**磁盘上的配置文件**，不是
                            // 内核里的节点缓存。文案必须说清是哪一件事，否则用户在两个
                            // 页面都能看到“已更新”，却更新的不是一个东西。
                            M.showToast("配置文件「\(p.name)」已从订阅源更新", kind: .ok)
                        case .failed(let why):
                            M.showToast("配置文件「\(p.name)」更新失败：\(why.prefix(40))，已保留原文件",
                                        kind: .error)
                        }
                    }
                } label: {
                    // 配置页的“更新”= 用订阅源重写磁盘配置文件（节点缓存不刷新，
                    // 那是订阅页的事）。菜单项文案跟着说清。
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

// MARK: - Import / edit sheets

// MARK: - Two-stage import sheets (Phase 1: import isolation)
//
// Both sheets share the same lifecycle: `.pick` → `.preview`. The preview
// stage is reached **without touching the kernel**: the YAML is downloaded
// (remote) or read from disk (local), then a lightweight row-scan summary
// is shown. The user then chooses:
//   - 放弃 / 取消        : in-memory draft is dropped, nothing on disk
//   - 添加到配置列表      : profile lands on disk as `isApplied = false` (a
//                          draft, visible in the card list with a 「待应用」
//                          badge until the user taps it)
//   - 导入并应用          : draft lands on disk and is immediately pushed to
//                          the running kernel via `selectForApply`

struct ImportRemoteSheet: View {
    @EnvironmentObject var M: AppModel
    @Environment(\.dismiss) var dismiss
    @State private var name = ""
    @State private var url = ""
    @State private var busy = false
    /// UI-11：nil = 无错误。错误行固定占位（Text(err ?? " ")），出现/消失
    /// 不改变表单高度、不挤动底部按钮（design.md §6.4）。
    @State private var err: String? = nil
    @State private var stage: Stage = .pick
    @State private var previewContent = ""
    @State private var preview = YAMLPreview()
    /// 非 nil = 这次下载的内容是 base64 分享链接订阅，已自动转成配置。
    /// 订阅源给「N 个节点」而预览是别的数字时，这行是唯一的解释。
    @State private var conversionNote: String? = nil
    /// 识别结论（「Clash 配置」/「base64 节点链接列表」/「网页」）。预览页第一行，
    /// 让用户一眼知道拿到的是什么——旧实现只回一句「不是 YAML」。
    @State private var headline: String? = nil
    /// 非 nil = 识别失败或内核预检失败：禁止「导入并应用」，但保留「添加到配置列表」
    /// （写进列表后用户仍可手动修，不被半坏的内容写进运行配置）。
    @State private var diagnosis: ImportDiagnostics.Diagnosis? = nil
    @State private var showDiagnosis = false
    /// 预检结论（通过 / 跳过及其原因）。失败时 diagnosis 承担原因。
    @State private var preflightNote: String? = nil
    enum Stage { case pick, preview }

    var body: some View {
        VStack(alignment: .leading, spacing: DS.Spacing.l) {
            if stage == .pick {
                Text("导入远程配置或订阅").font(.dsCardLabel)
                TextField("名称", text: $name).inputStyle()
                    .onSubmit { Task { await fetchPreview() } }
                TextField("https://…/clash 或订阅链接", text: $url).inputStyle().font(.dsMono)
                    .onSubmit { Task { await fetchPreview() } }
                messageRow
                HStack {
                    Button("取消") { dismiss() }.dsButton()
                    Spacer()
                    Button { Task { await fetchPreview() } } label: {
                        if busy { ProgressView().controlSize(.small) } else { Text("下载预览") }
                    }
                    .dsButton(.prominent).disabled(url.isEmpty || busy)
                    .keyboardShortcut(.defaultAction)
                }

            } else {
                Text("导入预览").font(.dsCardLabel)
                if let headline {
                    Label(headline, systemImage: "doc.text.magnifyingglass")
                        .font(.dsBody).foregroundColor(.secondary)
                }
                previewSummary
                if let preflightNote {
                    Label(preflightNote, systemImage: "checkmark.shield")
                        .font(.dsBody).foregroundColor(.secondary)
                }
                messageRow
                HStack {
                    Button("放弃") { stage = .pick }.dsButton()
                    Spacer()
                    Button("添加到配置列表") { Task { await saveOnly() } }.dsButton()
                        .disabled(name.isEmpty || busy)
                    Button("导入并应用") { Task { await saveAndApply() } }
                        .dsButton(.prominent)
                        .disabled(name.isEmpty || busy || diagnosis != nil)
                        .keyboardShortcut(.defaultAction)
                }

            }
        }
        .padding(DS.Spacing.xl).frame(minWidth: 440, idealWidth: 480, maxWidth: 600)
        .sheet(isPresented: $showDiagnosis) {
            if let diagnosis { ImportDiagnosisSheet(diagnosis: diagnosis) }
        }
    }

    /// 错误行 + 「查看详情」。固定占位，出现/消失不挤动按钮（design.md §6.4）。
    private var messageRow: some View {
        HStack(alignment: .firstTextBaseline, spacing: DS.Spacing.s) {
            Text(err ?? " ")
                .font(.dsBody)
                .foregroundColor(err == nil ? .clear : DS.Palette.errorText)
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)
            if diagnosis != nil {
                Button("查看详情") { showDiagnosis = true }
                    .dsButton(.plain)
            }
        }
    }

    private var previewSummary: some View {
        VStack(alignment: .leading, spacing: DS.Spacing.s) {
            Text("检测到 \(preview.nodeCount) 个节点、\(preview.groupCount) 个分组、\(preview.ruleCount) 条规则")
                .font(.dsBody).foregroundColor(.secondary)
            Text("文件大小：\(preview.bytes) 字节")
                .font(.dsBody).foregroundColor(.secondary)
            if preview.hasProxyProviders {
                Label("包含 proxy-providers，将在线拉取节点", systemImage: "icloud.and.arrow.down")
                    .font(.dsBody).foregroundColor(.secondary)
            }
            if let conversionNote {
                Label(conversionNote, systemImage: "arrow.triangle.2.circlepath")
                    .font(.dsBody).foregroundColor(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    /// 下载 → 识别 → 预检 → 进预览。
    ///
    /// 旧实现用 `URLSession.shared`（继承系统代理，换内核的 30 s 窗口里必然失败）
    /// + `String(data:encoding:.utf8)`（非 UTF-8 直接变空串→「下载失败」）
    /// + `contains(":")`（base64 没有冒号，于是所有 .txt 订阅被判成非 YAML）。
    private func fetchPreview() async {
        busy = true; err = nil; diagnosis = nil; headline = nil; preflightNote = nil
        guard URL(string: url) != nil else { err = "链接无效"; busy = false; return }
        let payload: RawPayload
        switch await M.store.fetchPayload(url) {
        case .success(let value):
            payload = value
        case .failure(let failure):
            let d = ImportDiagnostics.fetchFailure(failure)
            err = d.headline
            diagnosis = d
            busy = false
            return
        }
        await apply(payload.text, suggestedName: URL(string: url)?.host)
        busy = false
    }

    /// 把已拿到的原文变成预览（两个导入入口共用这里的判定与预检）。
    private func apply(_ text: String, suggestedName: String?) async {
        let built = ImportPreviewBuilder.build(text: text, store: M.store)
        headline = built.headline
        if let failure = built.failure {
            err = failure.headline
            diagnosis = failure
            return
        }
        previewContent = built.content
        preview = built.preview
        conversionNote = built.note
        if name.isEmpty, let suggestedName { name = suggestedName }
        switch await ImportPreflight.run(content: built.content, engine: M.engine) {
        case .passed:
            preflightNote = "内核预检通过"
        case .skipped(let reason):
            preflightNote = "已跳过内核预检（\(reason)）"
        case .failed(let d):
            preflightNote = nil
            err = d.headline
            diagnosis = d
        }
        stage = .preview
    }

    private func saveOnly() async {
        guard !previewContent.isEmpty else {
            err = "内容没有被识别成可用配置，无法保存"
            return
        }
        let nameToUse = name.isEmpty ? (URL(string: url)?.host ?? "远程配置") : name
        let saved: String?
        if url.lowercased().hasPrefix("http://") || url.lowercased().hasPrefix("https://") {
            saved = M.store.importRemoteDraft(name: nameToUse, url: url, content: previewContent)
        } else {
            saved = M.store.importLocalDraft(name: nameToUse, content: previewContent)
        }
        guard saved != nil else {
            err = "写入配置文件失败（检查磁盘空间与权限）"
            return
        }
        dismiss()
    }

    private func saveAndApply() async {
        guard !previewContent.isEmpty, diagnosis == nil else { dismiss(); return }
        let nameToUse = name.isEmpty ? (URL(string: url)?.host ?? "远程配置") : name
        let saved: String?
        if url.lowercased().hasPrefix("http://") || url.lowercased().hasPrefix("https://") {
            saved = M.store.importRemoteDraft(name: nameToUse, url: url, content: previewContent)
        } else {
            saved = M.store.importLocalDraft(name: nameToUse, content: previewContent)
        }
        guard let id = saved else {
            err = "写入配置文件失败（检查磁盘空间与权限）"
            return
        }
        M.selectForApply(id)
        dismiss()
    }
}

struct AddLocalSheet: View {
    @EnvironmentObject var M: AppModel
    @Environment(\.dismiss) var dismiss
    @State private var name = ""
    @State private var stage: Stage = .pick
    @State private var draftContent = ""
    @State private var preview = YAMLPreview()
    /// 非 nil = 选中的文件是 base64 分享链接订阅（.txt），已转成配置。
    @State private var conversionNote: String? = nil
    @State private var headline: String? = nil
    @State private var busy = false
    @State private var err: String? = nil
    @State private var diagnosis: ImportDiagnostics.Diagnosis? = nil
    @State private var showDiagnosis = false
    @State private var preflightNote: String? = nil
    enum Stage { case pick, preview }

    var body: some View {
        VStack(alignment: .leading, spacing: DS.Spacing.l) {
            if stage == .pick {
                Text("添加本地配置").font(.dsCardLabel)
                TextField("名称", text: $name).inputStyle()
                messageRow
                HStack {
                    Button("从文件导入…") { pickFile() }.dsButton()
                    Spacer()
                    Button("取消") { dismiss() }.dsButton()
                }

            } else {
                Text("导入预览").font(.dsCardLabel)
                if let headline {
                    Label(headline, systemImage: "doc.text.magnifyingglass")
                        .font(.dsBody).foregroundColor(.secondary)
                }
                Text("检测到 \(preview.nodeCount) 个节点、\(preview.groupCount) 个分组、\(preview.ruleCount) 条规则")
                    .font(.dsBody).foregroundColor(.secondary)
                Text("文件大小：\(preview.bytes) 字节")
                    .font(.dsBody).foregroundColor(.secondary)
                if preview.hasProxyProviders {
                    Label("包含 proxy-providers，将在线拉取节点", systemImage: "icloud.and.arrow.down")
                        .font(.dsBody).foregroundColor(.secondary)
                }
                if let conversionNote {
                    Label(conversionNote, systemImage: "arrow.triangle.2.circlepath")
                        .font(.dsBody).foregroundColor(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if let preflightNote {
                    Label(preflightNote, systemImage: "checkmark.shield")
                        .font(.dsBody).foregroundColor(.secondary)
                }
                messageRow
                HStack {
                    Button("放弃") { stage = .pick }.dsButton()
                    Spacer()
                    Button("添加到配置列表") { Task { await saveDraft(apply: false) } }.dsButton()
                        .disabled(name.isEmpty || busy)
                    Button("导入并应用") { Task { await saveDraft(apply: true) } }
                        .dsButton(.prominent)
                        .disabled(name.isEmpty || busy || diagnosis != nil)
                        .keyboardShortcut(.defaultAction)
                }

            }
        }
        .padding(DS.Spacing.xl).frame(minWidth: 440, idealWidth: 480, maxWidth: 600)
        .sheet(isPresented: $showDiagnosis) {
            if let diagnosis { ImportDiagnosisSheet(diagnosis: diagnosis) }
        }
    }

    private var messageRow: some View {
        HStack(alignment: .firstTextBaseline, spacing: DS.Spacing.s) {
            Text(err ?? " ")
                .font(.dsBody)
                .foregroundColor(err == nil ? .clear : DS.Palette.errorText)
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)
            if diagnosis != nil {
                Button("查看详情") { showDiagnosis = true }
                    .dsButton(.plain)
            }
        }
    }

    private func pickFile() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.yaml, .plainText]
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        Task { await load(url) }
    }

    /// 读取本地文件 → 识别 → 预检。
    ///
    /// 旧实现只 `String(contentsOf:encoding:.utf8)`：GBK / UTF-16 导出的配置
    /// 直接抛错或读成乱码；base64 的 `.txt` 又因为不转换而显示 0 个节点。
    private func load(_ url: URL) async {
        busy = true; err = nil; diagnosis = nil; headline = nil; preflightNote = nil
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let text: String
        switch SubscriptionFetch.readLocal(url) {
        case .success(let payload):
            text = payload.text
        case .failure(let failure):
            let d = ImportDiagnostics.fetchFailure(failure)
            err = d.headline
            diagnosis = d
            busy = false
            return
        }
        let built = ImportPreviewBuilder.build(text: text, store: M.store)
        headline = built.headline
        if let failure = built.failure {
            err = failure.headline
            diagnosis = failure
            busy = false
            return
        }
        draftContent = built.content
        preview = built.preview
        conversionNote = built.note
        if name.isEmpty { name = url.deletingPathExtension().lastPathComponent }
        switch await ImportPreflight.run(content: built.content, engine: M.engine) {
        case .passed:
            preflightNote = "内核预检通过"
        case .skipped(let reason):
            preflightNote = "已跳过内核预检（\(reason)）"
        case .failed(let d):
            preflightNote = nil
            err = d.headline
            diagnosis = d
        }
        stage = .preview
        busy = false
    }

    private func saveDraft(apply: Bool) async {
        guard diagnosis == nil else { dismiss(); return }
        guard !draftContent.isEmpty else {
            err = "内容没有被识别成可用配置，无法保存"
            return
        }
        guard let id = M.store.importLocalDraft(name: name.isEmpty ? "未命名配置" : name,
                                               content: draftContent) else {
            err = "写入配置文件失败（检查磁盘空间与权限）"
            return
        }
        if apply { M.selectForApply(id) }
        dismiss()
    }
}

// MARK: - 导入预览 / 预检 / 诊断（两个导入弹窗共用一套口径）

/// 原始文本 → 可写盘内容 + 预览 + 识别结论 + 失败诊断。
struct ImportPreview {
    var content = ""
    var preview = YAMLPreview()
    var headline = ""
    var note: String?
    var failure: ImportDiagnostics.Diagnosis?
}

/// 导入预览的唯一构建入口（远程 / 本地两个弹窗共用）。
///
/// 旧实现有三套判据：ConfigPage 用 `contains(":")`、ConfigStore 用 6 个顶层键、
/// NodeSubscription 又自带一份——同一条订阅在两条入口命运不同。现在统一走
/// `SubscriptionSniff` + `ConfigStore.normalizedForProfile`。
@MainActor
enum ImportPreviewBuilder {
    static func build(text: String, store: ConfigStore) -> ImportPreview {
        let sniff = SubscriptionSniff.detect(text)
        var result = ImportPreview()
        result.headline = headline(for: sniff)
        switch sniff.kind {
        case .mihomoYAML:
            let yaml = SubscriptionSniff.normalize(text)
            result.content = yaml
            result.preview = store.previewOfContent(yaml)
        case .shareLinks:
            let normalized = ConfigStore.normalizedForProfile(text)
            guard normalized.converted, !normalized.yaml.isEmpty else {
                result.failure = ImportDiagnostics.message(for: sniff)
                return result
            }
            result.content = normalized.yaml
            result.preview = store.previewOfContent(normalized.yaml)
            result.note = normalized.skipped.isEmpty
                ? "已从节点链接列表转换为 mihomo 配置"
                : "已转换；\(normalized.skipped.count) 条被跳过：\(normalized.skipped.joined(separator: "；"))"
        case .empty, .htmlPage, .singboxJSON, .surgeLike, .unknownText:
            result.failure = ImportDiagnostics.message(for: sniff)
        }
        return result
    }

    static func headline(for sniff: SubscriptionSniff.Result) -> String {
        switch sniff.kind {
        case .mihomoYAML: return "Clash 配置"
        case .shareLinks: return sniff.isBase64 ? "base64 节点链接列表" : "节点链接列表"
        case .singboxJSON: return "sing-box 配置（JSON）"
        case .surgeLike: return "Surge / Quantumult X 格式"
        case .htmlPage: return "网页（HTML）"
        case .unknownText: return "无法识别的文本"
        case .empty: return "空内容"
        }
    }
}

/// 写盘/应用前的内核预检：复用 `EngineControl.validateConfig(candidate:)` 的
/// `-t` 调用（约 1 s），不另起一套进程管理。
@MainActor
enum ImportPreflight {
    enum Verdict: Equatable {
        case passed
        case skipped(String)
        case failed(ImportDiagnostics.Diagnosis)
    }

    static func run(content: String, engine: EngineControl) async -> Verdict {
        switch await engine.validateConfig(candidate: content) {
        case .valid:
            return .passed
        case .unavailable(let message):
            return .skipped(message)
        case .invalid(let message):
            return .failed(ImportDiagnostics.translateKernel(message) { line in
                ImportDiagnostics.excerpt(line: line, in: content)
            })
        }
    }
}

/// 诊断详情：内核原文 + 中文结论 + 出错行 + 建议，可整段复制给支持/机场。
struct ImportDiagnosisSheet: View {
    let diagnosis: ImportDiagnostics.Diagnosis
    @Environment(\.dismiss) var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: DS.Spacing.m) {
            Text(diagnosis.title).font(.dsCardLabel)
            if !diagnosis.summary.isEmpty {
                Text(diagnosis.summary)
                    .font(.dsBody)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let line = diagnosis.lineNumber, let excerpt = diagnosis.lineExcerpt {
                VStack(alignment: .leading, spacing: DS.Spacing.xs) {
                    Text("出问题的行（第 \(line) 行）").font(.dsBody).foregroundColor(.secondary)
                    Text(excerpt)
                        .font(.dsMono)
                        .textSelection(.enabled)
                        .padding(DS.Spacing.s)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(DS.Palette.insetBg, in: RoundedRectangle(cornerRadius: DS.Radius.control))
                        .overlay(RoundedRectangle(cornerRadius: DS.Radius.control).stroke(DS.Palette.border))
                }
            }
            if let detail = diagnosis.detail, !detail.isEmpty {
                Text(detail)
                    .font(.dsBody)
                    .foregroundColor(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if !diagnosis.suggestion.isEmpty {
                Label(diagnosis.suggestion, systemImage: "lightbulb")
                    .font(.dsBody)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let raw = diagnosis.rawMessage, !raw.isEmpty {
                ScrollView {
                    Text(raw)
                        .font(.dsMono)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(maxHeight: 120)
                .padding(DS.Spacing.s)
                .background(DS.Palette.insetBg, in: RoundedRectangle(cornerRadius: DS.Radius.control))
                        .overlay(RoundedRectangle(cornerRadius: DS.Radius.control).stroke(DS.Palette.border))
            }
            HStack {
                Button("复制诊断") {
                    let text = Self.copyText(for: diagnosis)
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(text, forType: .string)
                }.dsButton()
                Spacer()
                Button("关闭") { dismiss() }.dsButton(.prominent)
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(DS.Spacing.xl)
        .frame(minWidth: 460, idealWidth: 560, maxWidth: 720)
    }

    private static func copyText(for diagnosis: ImportDiagnostics.Diagnosis) -> String {
        var rows: [String] = [diagnosis.title]
        if !diagnosis.summary.isEmpty { rows.append(diagnosis.summary) }
        if let line = diagnosis.lineNumber {
            rows.append("第 \(line) 行：\(diagnosis.lineExcerpt ?? "")")
        }
        if let detail = diagnosis.detail, !detail.isEmpty { rows.append(detail) }
        if !diagnosis.suggestion.isEmpty { rows.append("建议：\(diagnosis.suggestion)") }
        if let raw = diagnosis.rawMessage, !raw.isEmpty { rows.append("内核原文：\(raw)") }
        return rows.joined(separator: "\n")
    }
}

struct ProfileEditSheet: View {
    @EnvironmentObject var M: AppModel
    @Environment(\.dismiss) var dismiss
    let profileID: String
    @State private var text = ""
    /// UI-14：写盘失败时保留弹窗并报错，不再拿旧内容去「保存并应用」。
    @State private var saveError: String? = nil
    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("编辑配置").font(.dsCardLabel)
                Spacer()
                Button("取消") { dismiss() }.dsButton()
                Button("保存并应用") { saveAndApply() }
                    .dsButton(.prominent)
                    .keyboardShortcut(.defaultAction)
            }
            .padding(DS.Spacing.m)

            // 错误行固定占位（§6.4）：出现/消失不挤动编辑器与按钮。
            Text(saveError ?? " ")
                .font(.dsBody)
                .foregroundColor(saveError == nil ? .clear : DS.Palette.errorText)
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, DS.Spacing.m)

            Divider().overlay(DS.Palette.separator)
            // 输入过程中只清除错误，不新报错（§6.4）。
            YAMLEditor(text: $text, onChange: { saveError = nil })
        }
        .frame(minWidth: 680, idealWidth: 720, maxWidth: 900, minHeight: 560, idealHeight: 620, maxHeight: 800)
        .onAppear { text = M.store.content(profileID) }
    }

    private func saveAndApply() {
        M.store.saveContent(profileID, text)
        // UI-14：saveContent 目前吞掉写盘错误（配置域将把返回值改为 Bool，
        // 届时直接消费返回值）。签名未变前先读回验证：磁盘内容不等于提交
        // 内容 = 写入未生效，保留弹窗报错，绝不继续 apply 旧内容。
        guard M.store.content(profileID) == text else {
            saveError = "保存失败：磁盘写入未生效，请检查磁盘空间与权限后重试"
            return
        }
        if M.store.activeID == profileID { M.activateProfile(profileID) }
        dismiss()
    }
}

// MARK: - YAML syntax-highlighting editor (NSTextView)

struct YAMLEditor: NSViewRepresentable {
    @Binding var text: String
    var onChange: () -> Void

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSTextView.scrollableTextView()
        guard let tv = scroll.documentView as? NSTextView else { return scroll }
        tv.delegate = context.coordinator
        tv.isRichText = false
        tv.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        tv.isAutomaticQuoteSubstitutionEnabled = false
        tv.isAutomaticDashSubstitutionEnabled = false
        tv.allowsUndo = true
        tv.backgroundColor = .textBackgroundColor
        tv.textContainerInset = NSSize(width: 8, height: 8)
        context.coordinator.textView = tv
        tv.string = text
        context.coordinator.highlight()
        return scroll
    }

    func updateNSView(_ nsView: NSScrollView, context: Context) {
        guard let tv = context.coordinator.textView else { return }
        if tv.string != text {
            tv.string = text
            context.coordinator.highlight()
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    final class Coordinator: NSObject, NSTextViewDelegate {
        let parent: YAMLEditor
        weak var textView: NSTextView?
        private var highlightTimer: Timer?
        init(_ p: YAMLEditor) { parent = p }

        func textDidChange(_ notification: Notification) {
            guard let tv = textView else { return }
            parent.text = tv.string
            parent.onChange()
            scheduleHighlight()
        }

        /// Debounce highlight: wait 150ms of idle after the last keystroke
        /// before running the full regex pass. Prevents stutter on large files.
        private func scheduleHighlight() {
            highlightTimer?.invalidate()
            highlightTimer = Timer.scheduledTimer(withTimeInterval: 0.15, repeats: false) { [weak self] _ in
                self?.highlight()
            }
        }

        // Lightweight line-based YAML highlighter.
        // P3：颜色走 DS.Palette（Light/Dark 动态色），不再用 raw 系统色。
        // NSColor(Color) 对 Color(nsColor:) 取回原动态 NSColor，主题切换仍自适应；
        // 注释走系统语义灰（design.md §3.1 文本优先系统语义）。
        func highlight() {
            guard let tv = textView, let storage = tv.textStorage else { return }
            let full = tv.string as NSString
            let sel = tv.selectedRange()
            storage.beginEditing()
            storage.addAttribute(.foregroundColor, value: NSColor.textColor, range: NSRange(location: 0, length: full.length))
            storage.addAttribute(.font, value: NSFont.monospacedSystemFont(ofSize: 12, weight: .regular), range: NSRange(location: 0, length: full.length))
            apply(#"#[^\n]*"#, .secondaryLabelColor, full, storage)                  // comments
            apply(#"^\s*[-]?\s*[\w.\-]+(?=\s*:)"#, NSColor(DS.Palette.info), full, storage)      // keys
            apply(#":\s*[\"'][^\"'\n]*[\"']"#, NSColor(DS.Palette.download), full, storage)      // quoted values
            apply(#":\s*-?\d+(\.\d+)?\b"#, NSColor(DS.Palette.warn), full, storage)             // numbers
            apply(#"\b(true|false|null)\b"#, NSColor(DS.Palette.accent), full, storage)         // literals
            storage.endEditing()
            tv.setSelectedRange(sel)
        }
        private func apply(_ pattern: String, _ color: NSColor, _ s: NSString, _ storage: NSTextStorage) {
            guard let re = try? NSRegularExpression(pattern: pattern, options: [.anchorsMatchLines]) else { return }
            re.enumerateMatches(in: s as String, range: NSRange(location: 0, length: s.length)) { m, _, _ in
                if let r = m?.range { storage.addAttribute(.foregroundColor, value: color, range: r) }
            }
        }
    }
}

