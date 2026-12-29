import SwiftUI
import AppKit
import UniformTypeIdentifiers

// MARK: - 导入配置（远程订阅 / 本地文件 / 直接粘贴三合一 + 内置 YAML 编辑器）

/// 统一导入弹窗：
/// - `.remote`：顶部链接输入 + 下载（直连优先、失败走系统代理并实时记日志），也可粘贴 YAML / 选文件
/// - `.local`：从文件导入或直接粘贴 YAML 到下方编辑器
/// - 内置 YAML 编辑器支持：语法高亮、格式化、复制、导出自动命名 `.yaml`、
///   识别失败时在编辑器里直接修改后「重新校验」，不再被一句「无法识别」挡死。
/// - 所有识别/下载/预检/导出结果都写入「网络 → 内核 → 启动日志」（logKernel + app.log）。
struct YamlImportSheet: View {
    @EnvironmentObject var M: AppModel
    @Environment(\.dismiss) var dismiss

    let source: ProfileSourceKind
    enum ProfileSourceKind { case remote, local }

    @State private var name = ""
    @State private var url = ""
    @State private var stage: Stage = .pick
    @State private var draft = ""               // 编辑器与预览共用的唯一内容
    @State private var savedContent = ""        // 上次通过识别/预检的内容快照（检测手动改后未重校验）
    @State private var preview = YAMLPreview()
    @State private var headline: String? = nil
    @State private var conversionNote: String? = nil
    @State private var preflightNote: String? = nil
    @State private var fetchNote: String? = nil
    @State private var err: String? = nil
    @State private var diagnosis: ImportDiagnostics.Diagnosis? = nil
    @State private var showDiagnosis = false
    @State private var fatalContent = false     // HTML 网页 / 空内容等非配置，拦截「导入并应用」
    @State private var busy = false
    @State private var statusMessage = ""       // 成功类状态（绿色/次级文字），与错误固定占位分离
    @State private var interfaceWarning: String? = nil

    enum Stage { case pick, preview }

    var body: some View {
        VStack(alignment: .leading, spacing: DS.Spacing.m) {
            headerRow
            inputBar
            if stage == .preview { summaryBanner }
            editorToolbar
            editorArea
            messageRow
            bottomButtons
        }
        .padding(DS.Spacing.xl)
        .frame(minWidth: 720, idealWidth: 820, maxWidth: 1080,
               minHeight: 600, idealHeight: 680, maxHeight: 920)
        .sheet(isPresented: $showDiagnosis) {
            if let diagnosis { ImportDiagnosisSheet(diagnosis: diagnosis) }
        }
    }

    // MARK: - Subviews

    private var headerRow: some View {
        HStack(spacing: DS.Spacing.s) {
            Text(stage == .pick
                 ? (source == .remote ? "导入远程配置或订阅" : "添加本地配置")
                 : "导入预览与 YAML 编辑")
                .font(.dsCardLabel)
            Spacer()
            Text("支持粘贴 YAML、从文件导入或下载订阅")
                .font(.dsCaption).foregroundColor(.secondary)
        }
    }

    private var inputBar: some View {
        VStack(alignment: .leading, spacing: DS.Spacing.s) {
            HStack(spacing: DS.Spacing.s) {
                TextField("名称（导出文件名默认取此名称）", text: $name)
                    .inputStyle()
                    .frame(maxWidth: 260)
                if source == .remote && stage == .pick {
                    TextField("https://…/clash 或订阅链接", text: $url)
                        .inputStyle().font(.dsMono)
                        .onSubmit { Task { await fetchFromURL() } }
                    Button { Task { await fetchFromURL() } } label: {
                        if busy { ProgressView().controlSize(.small) } else { Text("下载订阅") }
                    }
                    .dsButton(.secondary)
                    .disabled(url.trimmingCharacters(in: .whitespaces).isEmpty || busy)
                } else if source == .remote && !url.isEmpty {
                    Text(url)
                        .font(.dsMono).foregroundColor(.secondary)
                        .lineLimit(1).truncationMode(.middle)
                        .help(url)
                }
                Spacer(minLength: DS.Spacing.s)
            }

            HStack(spacing: DS.Spacing.s) {
                Button("从文件导入…") { pickFile() }
                    .dsButton().disabled(busy)
                Button("从剪贴板粘贴") { pasteFromClipboard() }
                    .dsButton().disabled(busy)
                if stage == .preview {
                    Button("下一步预览校验") { Task { await validateDraft(showPreviewStage: true) } }
                        .dsButton(.secondary).disabled(draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || busy)
                }
                Spacer(minLength: 0)
            }
        }
    }

    @MainActor
    private func computeInterfaceWarning(for text: String) async -> String? {
        let iface = KernelStartupPlan.topLevelScalar("interface-name", in: text)
        guard iface != nil else { return nil }
        let defaultIface = await EngineControl.defaultInterface()
        let active = Set(NetScanner.interfaces().filter { $0.isUp && !$0.ipv4.isEmpty }.map { $0.name })
        return ImportDiagnostics.interfaceNameMismatchWarning(
            interfaceName: iface, defaultInterface: defaultIface, activeUpInterfaces: active)
    }

    private var summaryBanner: some View {
        VStack(alignment: .leading, spacing: DS.Spacing.xs) {
            HStack(spacing: DS.Spacing.m) {
                Label(headline ?? "配置预览", systemImage: fatalContent ? "exclamationmark.triangle" : "doc.text.magnifyingglass")
                    .font(.dsBodyMedium).foregroundColor(fatalContent ? DS.Palette.errorText : .primary)
                Text("检测到 \(preview.nodeCount) 个节点、\(preview.groupCount) 个分组、\(preview.ruleCount) 条规则 · \(preview.bytes) 字节")
                    .font(.dsBody).foregroundColor(.secondary)
                Spacer(minLength: 0)
            }
            if preview.hasProxyProviders {
                Label("包含 proxy-providers，将在内核加载后在线拉取节点", systemImage: "icloud.and.arrow.down")
                    .font(.dsCaption).foregroundColor(.secondary)
            }
            if let conversionNote {
                Label(conversionNote, systemImage: "arrow.triangle.2.circlepath")
                    .font(.dsCaption).foregroundColor(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let interfaceWarning {
                Label(interfaceWarning, systemImage: "network.badge.shield.half.filled")
                    .font(.dsCaption).foregroundColor(DS.Palette.warnText)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let preflightNote {
                Label(preflightNote, systemImage: preflightNote.contains("通过") ? "checkmark.shield" : "info.circle")
                    .font(.dsCaption)
                    .foregroundColor(preflightNote.contains("通过") ? DS.Palette.okText : DS.Palette.warnText)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if draft != savedContent {
                Text("编辑器内容有未校验修改 — 点「重新校验」后才会按新内容应用；导出始终按编辑器当前内容。")
                    .font(.dsCaption).foregroundColor(DS.Palette.warnText)
            }
        }
        .padding(DS.Spacing.s)
        .frame(maxWidth: .infinity, alignment: .leading)
        .dsInsetChrome()
    }

    private var editorToolbar: some View {
        HStack(spacing: DS.Spacing.s) {
            Text("YAML 内容").font(.dsBodySemibold)
            Text("\(draft.components(separatedBy: "\n").count) 行")
                .font(.dsCaption).foregroundColor(.secondary)
            if !statusMessage.isEmpty {
                Text(statusMessage)
                    .font(.dsCaption).foregroundColor(DS.Palette.okText).lineLimit(1)
            }
            Spacer(minLength: DS.Spacing.s)
            Button("格式化") { formatDraft() }
                .dsButton().controlSize(.small).disabled(draft.isEmpty || busy)
            Button("重新校验") { Task { await validateDraft(showPreviewStage: true) } }
                .dsButton().controlSize(.small).disabled(draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || busy)
            Button("复制") { copyDraft() }
                .dsButton().controlSize(.small).disabled(draft.isEmpty)
            Button("导出 YAML…") { exportYAML() }
                .dsButton().controlSize(.small).disabled(draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || busy)
        }
    }

    private var editorArea: some View {
        ZStack(alignment: .topLeading) {
            RoundedRectangle(cornerRadius: DS.Radius.control, style: .continuous)
                .fill(DS.Palette.controlBg)
                .overlay(RoundedRectangle(cornerRadius: DS.Radius.control, style: .continuous)
                    .stroke(DS.Palette.controlBorder, lineWidth: 1))
            YAMLEditor(
                text: $draft,
                isEditable: !busy,
                onChange: {
                    err = nil
                    diagnosis = nil
                    statusMessage = ""
                }
            )
            .clipShape(RoundedRectangle(cornerRadius: DS.Radius.control, style: .continuous))

            if draft.isEmpty {
                VStack(alignment: .leading, spacing: DS.Spacing.s) {
                    Text("在此直接粘贴 mihomo / Clash YAML 配置，或点上方「下载订阅 / 从文件导入 / 从剪贴板粘贴」。")
                        .font(.dsMono).foregroundColor(.secondary)
                    Text("proxies:\n  - name: 示例节点\n    type: ss\n    server: 1.2.3.4\n    port: 8388\n    cipher: aes-128-gcm\n    password: 在此填写")
                        .font(.dsMono).foregroundColor(.secondary)
                }
                .padding(.leading, 52)
                .padding(.top, 10)
                .allowsHitTesting(false)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var messageRow: some View {
        HStack(alignment: .firstTextBaseline, spacing: DS.Spacing.s) {
            Text(err ?? (fetchNote ?? " "))
                .font(.dsBody)
                .foregroundColor(err != nil ? DS.Palette.errorText : .secondary)
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: DS.Spacing.s)
            if diagnosis != nil {
                Button("查看详情") { showDiagnosis = true }
                    .dsButton(.plain)
            }
        }
        .frame(minHeight: 34, alignment: .topLeading)
    }

    private var bottomButtons: some View {
        HStack(spacing: DS.Spacing.s) {
            if stage == .preview {
                Button("返回修改") { stage = .pick }
                    .dsButton().disabled(busy)
            }
            Button("取消") { dismiss() }
                .dsButton().disabled(busy)
            Spacer(minLength: 0)
            if stage == .pick {
                Button("下一步：预览校验") { Task { await validateDraft(showPreviewStage: true) } }
                    .dsButton()
                    .disabled(draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || busy)
            } else {
                Button("添加到配置列表") { Task { await save(apply: false) } }
                    .dsButton()
                    .disabled(!canSaveDraft || busy || fatalContent || name.trimmingCharacters(in: .whitespaces).isEmpty)
                Button("导入并应用") { Task { await save(apply: true) } }
                    .dsButton(.prominent)
                    .disabled(!canSaveDraft || busy || draft != savedContent || fatalContent || diagnosis != nil)
                    .keyboardShortcut(.defaultAction)
            }
        }
    }

    private var canSaveDraft: Bool {
        !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    // MARK: - Actions

    private func fetchFromURL() async {
        let trimmedURL = url.trimmingCharacters(in: .whitespacesAndNewlines)
        guard URL(string: trimmedURL) != nil, !trimmedURL.isEmpty else {
            err = "链接无效：请输入 http:// 或 https:// 开头的完整订阅地址"
            log("[订阅导入] 链接无效：\(trimmedURL.isEmpty ? "（空）" : trimmedURL.prefix(60))")
            return
        }
        guard !busy else { return }
        busy = true
        err = nil; diagnosis = nil; statusMessage = ""; fetchNote = nil
        log("[订阅导入] 开始下载订阅 \(redactedURLHost(trimmedURL))")

        let payloadResult = await M.store.fetchPayload(trimmedURL)
        switch payloadResult {
        case .success(let payload):
            fetchNote = "下载完成（\(payload.route.label) · \(payload.byteCount) 字节 · \(payload.encoding)）"
            await process(text: payload.text, sourceURL: trimmedURL, suggestedName: URL(string: trimmedURL)?.host, goPreview: false)
        case .failure(let failure):
            let d = ImportDiagnostics.fetchFailure(failure)
            err = d.headline
            diagnosis = d
            log("[订阅导入] 下载失败：\(d.headline)；建议：\(d.suggestion)")
        }
        busy = false
    }

    private func pickFile() {
        guard !busy else { return }
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.yaml, .plainText]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        guard panel.runModal() == .OK, let fileURL = panel.url else { return }
        Task { await loadLocalFile(fileURL) }
    }

    private func loadLocalFile(_ fileURL: URL) async {
        busy = true
        err = nil; diagnosis = nil; statusMessage = ""; fetchNote = nil
        let scoped = fileURL.startAccessingSecurityScopedResource()
        defer { if scoped { fileURL.stopAccessingSecurityScopedResource() } }

        switch SubscriptionFetch.readLocal(fileURL) {
        case .success(let payload):
            log("[本地导入] 读取文件 \(fileURL.lastPathComponent)（\(payload.byteCount) 字节，\(payload.encoding)）")
            if name.isEmpty { name = fileURL.deletingPathExtension().lastPathComponent }
            await process(text: payload.text, sourceURL: nil, suggestedName: fileURL.deletingPathExtension().lastPathComponent, goPreview: false)
        case .failure(let failure):
            let d = ImportDiagnostics.fetchFailure(failure)
            err = d.headline
            diagnosis = d
            log("[本地导入] 读取 \(fileURL.lastPathComponent) 失败：\(d.headline)")
        }
        busy = false
    }

    private func pasteFromClipboard() {
        guard let clip = NSPasteboard.general.string(forType: .string), !clip.isEmpty else {
            err = "剪贴板里没有文本内容"
            return
        }
        draft = clip
        err = nil; diagnosis = nil
        statusMessage = "已粘贴 \(clip.utf8.count) 字节"
        if name.isEmpty { name = "粘贴的配置" }
        Task { await validateDraft(showPreviewStage: true) }
    }

    /// 识别 + 预检共用管道；无论成败都写启动日志。
    private func process(text: String, sourceURL: String?, suggestedName: String?, goPreview: Bool) async {
        let built = ImportPreviewBuilder.build(text: text, store: M.store)
        headline = built.headline
        conversionNote = built.note
        fetchNote = fetchNote ?? (sourceURL != nil ? "已读取订阅内容" : nil)

        if let failure = built.failure {
            // 特殊兜底：行扫描没认出来的结构化 YAML，交给内置内核 `-t` 裁决（Verge 同样以内核解析为准）。
            if built.canTryKernelFallback {
                draft = SubscriptionSniff.normalize(text)
                log("[订阅导入] 行扫描未命中白名单键（\(built.headline)），内容疑似 YAML，正在交由内置 mihomo -t 内核预检裁决…")
                await runValidation(preserveEditorText: true, prebuilt: built, allowKernelAccept: true)
                if name.isEmpty, let suggestedName { name = suggestedName }
                if goPreview { stage = .preview }
                return
            }

            err = failure.headline
            diagnosis = failure
            fatalContent = true
            draft = SubscriptionSniff.normalize(text)   // 保留原文让用户在编辑器里查看/修复/导出
            preview = M.store.previewOfContent(draft)
            savedContent = draft
            log("[订阅导入] 识别失败：\(failure.title) — \(failure.summary)（可在下方 YAML 编辑器修改后点「重新校验」）")
            if goPreview { stage = .preview }
            if name.isEmpty, let suggestedName { name = suggestedName }
            return
        }

        draft = built.content
        preview = built.preview
        fatalContent = false
        if name.isEmpty, let suggestedName { name = suggestedName }
        await runValidation(preserveEditorText: false, prebuilt: built, allowKernelAccept: false)
        stage = .preview
    }

    private func validateDraft(showPreviewStage: Bool) async {
        guard !busy else { return }
        busy = true
        await runValidation(preserveEditorText: true)
        if showPreviewStage { stage = .preview }
        busy = false
    }

    /// 核心校验流程：不改动外部 `busy`（调用方可能已持有 busy，如下载完成后），
    /// 也绝不覆盖用户在编辑器里手动写的内容（`preserveEditorText == true`）。
    private func runValidation(preserveEditorText: Bool, prebuilt: ImportPreview? = nil, allowKernelAccept: Bool = false) async {
        err = nil; diagnosis = nil
        let content = SubscriptionSniff.normalize(draft)
        interfaceWarning = await computeInterfaceWarning(for: content)

        let built = prebuilt ?? ImportPreviewBuilder.build(text: content, store: M.store)
        headline = built.headline
        conversionNote = built.note
        if !preserveEditorText {
            draft = built.failure == nil ? built.content : content
        } else {
            draft = content
        }
        preview = M.store.previewOfContent(draft)
        if let warning = interfaceWarning {
            log("[导入预检] 出网网卡提示：\(warning)")
        }

        if let failure = built.failure, !(allowKernelAccept && built.canTryKernelFallback) {
            fatalContent = built.isFatalKind
            err = failure.headline
            diagnosis = failure
            preflightNote = nil
            savedContent = draft
            log("[导入预检] 格式识别未通过：\(failure.title) — \(failure.summary)")
            return
        }

        fatalContent = false
        switch await ImportPreflight.run(content: draft, engine: M.engine) {
        case .passed:
            preflightNote = interfaceWarning == nil
                ? (built.failure == nil ? "内核预检通过（mihomo -t）" : "内核预检通过（已通过内置 mihomo 解析确认为有效配置）")
                : "内核预检通过，但存在上方出网网卡提示——如内核启动后无法联网，请先处理 interface-name"
            if built.failure != nil { headline = "YAML 配置（经内核确认）" }
            diagnosis = nil
            savedContent = draft
            statusMessage = "校验通过"
            log("[导入预检] 通过：节点 \(preview.nodeCount)、分组 \(preview.groupCount)、规则 \(preview.ruleCount)")
        case .skipped(let reason):
            preflightNote = "未完成内核预检（下载/网络原因）：当前环境无法在线拉取 GeoIP 或规则数据完成预检，内核加载时同样会联网拉取——请确保能访问外网 CDN（或本机网卡正确）后再导入。原因：\(reason.prefix(160))"
            diagnosis = nil
            savedContent = draft
            log("[导入预检] 网络/环境原因未完成预检（导入与应用时内核仍需联网下载 GeoIP）：\(reason)")
        case .failed(let d):
            preflightNote = nil
            err = d.headline
            diagnosis = d
            savedContent = draft
            log("[导入预检] 内核预检未通过：\(d.headline)\(d.lineNumber.map { "（第 \($0) 行）" } ?? "") —— 可在编辑器中修改后点「重新校验」，也可「导出 YAML」备份")
        }
    }

    private func formatDraft() {
        guard !draft.isEmpty else { return }
        let (formatted, note) = YamlTextTools.format(draft)
        draft = formatted
        statusMessage = note
        // 格式化只做空格/Tab/空行归一；若内容非空则立即重新预检刷新快照。
        Task { await validateDraft(showPreviewStage: false) }
    }

    private func copyDraft() {
        guard !draft.isEmpty else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(draft, forType: .string)
        statusMessage = "已复制到剪贴板"
        M.showToast("YAML 已复制", kind: .ok)
    }

    private func exportYAML() {
        guard !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        let groups = ProviderUsage.groupNames(in: draft)
        let fileName = YamlTextTools.exportFileName(name: name, content: draft, groupNames: groups)

        let panel = NSSavePanel()
        panel.allowedContentTypes = [.yaml]
        panel.canCreateDirectories = true
        panel.nameFieldStringValue = fileName
        panel.title = "导出 YAML 配置"
        panel.directoryURL = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
        guard panel.runModal() == .OK, let target = panel.url else { return }

        let scoped = target.startAccessingSecurityScopedResource()
        defer { if scoped { target.stopAccessingSecurityScopedResource() } }
        do {
            try draft.write(to: target, atomically: true, encoding: .utf8)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: target.path)
            let readBack = try String(contentsOf: target, encoding: .utf8)
            guard readBack == draft else {
                throw NSError(domain: "YamlExport", code: 1, userInfo: [NSLocalizedDescriptionKey: "写入后读回内容不一致"])
            }
            statusMessage = "已导出 \(target.lastPathComponent)"
            M.showToast("已导出 \(target.lastPathComponent)", kind: .ok)
            log("[YAML 导出] 已导出到 \(target.path)（\(draft.utf8.count) 字节）")
        } catch {
            err = "导出失败：\(error.localizedDescription)"
            log("[YAML 导出] 写入 \(target.lastPathComponent) 失败：\(error.localizedDescription)")
        }
    }

    private func save(apply: Bool) async {
        guard canSaveDraft else { return }
        if apply, draft != savedContent {
            // 安全兜底：用户改了编辑器但没点重新校验就按了快捷键
            await validateDraft(showPreviewStage: true)
            guard draft == savedContent, !fatalContent, diagnosis == nil else { return }
        }
        guard !apply || (!fatalContent && diagnosis == nil) else { return }

        let nameToUse = name.trimmingCharacters(in: .whitespaces).isEmpty
            ? (URL(string: url)?.host ?? "未命名配置") : name.trimmingCharacters(in: .whitespaces)
        let isHTTP = url.lowercased().hasPrefix("http://") || url.lowercased().hasPrefix("https://")
        let id: String?
        if source == .remote && isHTTP {
            id = M.store.importRemoteDraft(name: nameToUse, url: url, content: draft)
        } else {
            id = M.store.importLocalDraft(name: nameToUse, content: draft)
        }
        guard let savedID = id else {
            err = "写入配置文件失败（检查磁盘空间与权限）"
            log("[配置导入] 「\(nameToUse)」写盘失败")
            return
        }
        log("[配置导入] 「\(nameToUse)」已\(apply ? "导入并应用" : "添加到配置列表")（节点 \(preview.nodeCount)、分组 \(preview.groupCount)）")
        if apply { M.selectForApply(savedID) }
        dismiss()
    }

    private func log(_ message: String) {
        M.logKernel(message)
    }

    private func redactedURLHost(_ raw: String) -> String {
        guard let u = URL(string: raw), let host = u.host else { return "<订阅链接>" }
        return "https://\(host)/…（路径与 token 已省略）"
    }
}

// 便捷入口：保持旧两个 Sheet 名称可用，内部走统一实现
struct ImportRemoteSheet: View {
    var body: some View { YamlImportSheet(source: .remote) }
}

struct AddLocalSheet: View {
    var body: some View { YamlImportSheet(source: .local) }
}

// MARK: - 导入预览 / 预检（两个入口共用同一套判定）

struct ImportPreview {
    var content = ""
    var preview = YAMLPreview()
    var headline = ""
    var note: String?
    var failure: ImportDiagnostics.Diagnosis?
    var canTryKernelFallback = false
    var isFatalKind = false
    var interfaceWarning: String? = nil
}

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
            if normalized.converted, !normalized.yaml.isEmpty {
                result.content = normalized.yaml
                result.preview = store.previewOfContent(normalized.yaml)
                result.headline = "节点链接列表（已转 YAML）"
                result.note = normalized.skipped.isEmpty
                    ? "已从节点链接列表转换为 mihomo 配置"
                    : "已转换；跳过 \(normalized.skipped.count) 条：\(normalized.skipped.prefix(3).joined(separator: "；"))\(normalized.skipped.count > 3 ? " 等" : "")"
            } else {
                // 链接列表解析全军覆没时同样进编辑器可改，不要直接清空让用户丢内容
                result.failure = ImportDiagnostics.message(for: sniff)
                result.content = SubscriptionSniff.normalize(text)
                result.note = normalized.skipped.isEmpty ? nil : normalized.skipped.prefix(3).joined(separator: "；")
            }
        case .unknownText:
            result.failure = ImportDiagnostics.message(for: sniff)
            result.content = SubscriptionSniff.normalize(text)
            result.canTryKernelFallback = SubscriptionSniff.looksLikeStructuredYAML(text)
            result.isFatalKind = false
        case .htmlPage, .singboxJSON, .surgeLike, .empty:
            result.failure = ImportDiagnostics.message(for: sniff)
            result.content = sniff.kind == .empty ? "" : SubscriptionSniff.normalize(text)
            result.isFatalKind = true
        }
        return result
    }

    static func headline(for sniff: SubscriptionSniff.Result) -> String {
        switch sniff.kind {
        case .mihomoYAML: return "Clash / mihomo 配置"
        case .shareLinks: return sniff.isBase64 ? "base64 节点链接列表" : "节点链接列表"
        case .singboxJSON: return "sing-box 配置（JSON）"
        case .surgeLike: return "Surge / Quantumult X 格式"
        case .htmlPage: return "网页（HTML）"
        case .unknownText: return "未直接匹配到顶层配置键"
        case .empty: return "空内容"
        }
    }
}

/// 写盘/应用前的内核预检（`runValidationProcess` 自带 12s 硬超时，不会无限转圈）。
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
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(Self.copyText(for: diagnosis), forType: .string)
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
