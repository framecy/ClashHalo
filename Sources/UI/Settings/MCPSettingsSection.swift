import SwiftUI
import AppKit

// MARK: - Settings → AI 接入 (MCP)

struct MCPSettingsSection: View {
    @EnvironmentObject var M: AppModel
    @Environment(\.settingsSearchQuery) private var settingsQuery
    @ObservedObject var mcp: MCPController
    @State private var tokenName = ""
    @State private var portText = ""
    @State private var allowWriteScope = false
    @State private var allowPrivilegedScope = false
    @State private var copiedHint: String?
    @State private var pendingRevoke: MCPTokenRecord?

    private let writePolicyChoices: [DSChoice<MCPWritePolicy>] = [
        DSChoice("每次在 App 内确认", MCPWritePolicy.confirm),
        DSChoice("默认信任（常开）", MCPWritePolicy.trusted)
    ]

    var body: some View {
        VStack(alignment: .leading, spacing: DS.Spacing.l) {
            if visible("MCP 服务", [("启用 MCP 服务", "mcp"), ("Claude Code 命令", "mcp stdio")]) {
                serviceCard
            }
            if visible("远程 HTTP 访问", [("启用 HTTP 服务", "mcp http"), ("允许局域网 / 手机访问", "mcp lan"), ("端口", "mcp.port")]) {
                remoteCard
            }
            if visible("访问令牌", [("新建令牌", "mcp token"), ("允许写操作", "operate"), ("允许特权操作", "privileged")]) {
                tokensCard
            }
            if visible("写操作策略", [("写操作确认", "mcp confirm"), ("每次在 App 内确认", "mcp confirm"), ("默认信任", "mcp trusted")]) {
                policyCard
            }
            if visible("操作审计", [("审计日志", "mcp audit")]) {
                auditCard
            }
        }
        .onAppear {
            if portText.isEmpty { portText = String(mcp.port) }
        }
        .confirmationDialog("撤销访问令牌「\(pendingRevoke?.name ?? "")」？",
                            isPresented: Binding(get: { pendingRevoke != nil },
                                                 set: { if !$0 { pendingRevoke = nil } }),
                            titleVisibility: .visible) {
            Button("撤销", role: .destructive) {
                if let token = pendingRevoke { mcp.revokeToken(id: token.id) }
                pendingRevoke = nil
            }
            Button("取消", role: .cancel) { pendingRevoke = nil }
        } message: {
            Text("撤销后使用该令牌的远程 AI 客户端将立即无法连接。")
        }
    }

    private func visible(_ cardTitle: String, _ rows: [(String, String)]) -> Bool {
        SettingsSearch.isCardVisible(query: settingsQuery, cardTitle: cardTitle, rows: rows)
    }

    private func rowVisible(_ cardTitle: String, _ label: String, _ key: String) -> Bool {
        SettingsSearch.isRowVisible(query: settingsQuery, cardTitle: cardTitle, label: label, key: key)
    }

    private var trimmedTokenName: String {
        tokenName.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // MARK: MCP 服务

    private var serviceCard: some View {
        Card(title: "MCP 服务", icon: "sparkles") {
            VStack(alignment: .leading, spacing: DS.Spacing.m) {
                if rowVisible("MCP 服务", "启用 MCP 服务", "mcp") {
                    SettingsSwitchRow("启用 MCP 服务", isOn: mcp.enabled) {
                        mcp.enabled.toggle()
                    }

                    HStack(spacing: DS.Spacing.xs) {
                        Image(systemName: mcp.runtime.running ? "checkmark.circle.fill" : (mcp.lastError != nil ? "exclamationmark.triangle.fill" : "circle.dashed"))
                            .font(DS.Icon.font(DS.Icon.sm))
                            .foregroundColor(mcp.runtime.running ? DS.Palette.ok : (mcp.lastError != nil ? DS.Palette.warn : Color.secondary))
                        if mcp.runtime.running {
                            Text("运行中").font(.dsCaption).foregroundColor(.secondary)
                            Text(mcp.runtime.udsPath)
                                .font(.dsMono).foregroundColor(.secondary)
                                .lineLimit(1).truncationMode(.middle)
                                .textSelection(.enabled)
                                .help(mcp.runtime.udsPath)
                        } else if let error = mcp.lastError {
                            Text("未运行：\(error)")
                                .font(.dsCaption).foregroundColor(DS.Palette.errorText)
                                .lineLimit(2)
                        } else {
                            Text(mcp.enabled ? "未运行" : "未启用")
                                .font(.dsCaption).foregroundColor(.secondary)
                        }
                        Spacer(minLength: 0)
                    }

                    Text("本机 AI 客户端通过 stdio 桥接入（同一 App 二进制的 --mcp-stdio 模式）。只读工具默认可用；写工具受下方「写操作策略」约束，特权工具还需令牌具备 privileged 权限。")
                        .font(.dsBody).foregroundColor(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                if rowVisible("MCP 服务", "Claude Code 命令", "mcp stdio") {
                    Divider().overlay(DS.Palette.separator)

                    VStack(alignment: .leading, spacing: DS.Spacing.s) {
                        Text("Claude Code 一键接入").font(.dsBody).foregroundColor(.secondary)
                        codeBlock(mcp.claudeCodeCommand)
                        HStack(spacing: DS.Spacing.s) {
                            Button { copy(mcp.claudeCodeCommand, label: "已复制 Claude Code 命令") } label: {
                                Label("复制命令", systemImage: "doc.on.doc")
                            }
                            .dsButton(.secondary)
                            Button { copy(mcp.genericMCPConfig, label: "已复制通用 MCP JSON") } label: {
                                Label("复制通用 MCP JSON", systemImage: "curlybraces")
                            }
                            .dsButton(.secondary)
                            if let copiedHint {
                                Text(copiedHint).font(.dsCaption).foregroundColor(.secondary)
                                    .lineLimit(1)
                            }
                            Spacer(minLength: 0)
                        }
                        .padding(.top, DS.Spacing.xs)
                    }
                }
            }
        }
    }

    // MARK: 远程 HTTP 访问

    private var remoteCard: some View {
        Card(title: "远程 HTTP 访问", icon: "network") {
            VStack(alignment: .leading, spacing: 0) {
                if rowVisible("远程 HTTP 访问", "启用 HTTP 服务", "mcp http") {
                    SettingsSwitchRow("启用 HTTP 服务", isOn: mcp.httpEnabled) {
                        mcp.httpEnabled.toggle()
                    }
                    .padding(.vertical, DS.Spacing.xs)
                    Divider().overlay(DS.Palette.separator)
                }

                if rowVisible("远程 HTTP 访问", "允许局域网 / 手机访问", "mcp lan") {
                    SettingsSwitchRow("允许局域网 / 手机访问", isOn: mcp.allowLAN, isEnabled: mcp.httpEnabled) {
                        mcp.allowLAN.toggle()
                    }
                    .padding(.vertical, DS.Spacing.xs)
                    Divider().overlay(DS.Palette.separator)
                }

                if rowVisible("远程 HTTP 访问", "端口", "mcp.port") {
                    HStack(spacing: DS.Spacing.s) {
                        Text("端口").font(.dsBody).lineLimit(1)
                        Spacer(minLength: DS.Spacing.s)
                        TextField("39217", text: $portText)
                            .inputStyle()
                            .font(.dsMono)
                            .multilineTextAlignment(.trailing)
                            .frame(width: 96)
                            .onSubmit { applyPortInput() }
                        Button("应用") { applyPortInput() }
                            .dsButton(.secondary)
                            .disabled(Int(portText.trimmingCharacters(in: .whitespaces)) == mcp.port)
                    }
                    .padding(.vertical, DS.Spacing.s)
                }

                VStack(alignment: .leading, spacing: DS.Spacing.s) {
                    Text("HTTP 访问始终需要 Bearer 令牌。允许局域网访问时会绑定所有网卡；远程会话执行可能切断自身连接的操作时强制 App 内确认（自锁保护）。")
                        .font(.dsBody).foregroundColor(.secondary)
                        .fixedSize(horizontal: false, vertical: true)

                    if mcp.httpEnabled {
                        addressRow("回环", mcp.loopbackURL)
                        if mcp.allowLAN {
                            if mcp.lanURLs.isEmpty {
                                Text("未检测到可用的局域网 IPv4 地址")
                                    .font(.dsCaption).foregroundColor(.secondary)
                            } else {
                                ForEach(mcp.lanURLs, id: \.self) { url in
                                    addressRow("局域网", url)
                                }
                            }
                        }
                        if let httpError = mcp.runtime.httpError {
                            Label("HTTP 监听失败：\(httpError)", systemImage: "exclamationmark.triangle")
                                .font(.dsCaption).foregroundColor(DS.Palette.errorText)
                        }
                    }
                }
                .padding(.top, DS.Spacing.s)
            }
        }
    }

    private func applyPortInput() {
        mcp.applyPort(portText)
        portText = String(mcp.port)
    }

    private func addressRow(_ tag: String, _ url: String) -> some View {
        HStack(spacing: DS.Spacing.s) {
            Text(tag).font(.dsCaption).foregroundColor(.secondary).frame(width: 44, alignment: .leading)
            Text(url)
                .font(.dsMono).lineLimit(1).truncationMode(.middle)
                .textSelection(.enabled)
                .help(url)
            Spacer(minLength: 0)
            Button { copy(url, label: "已复制 \(tag) 地址") } label: {
                Image(systemName: "doc.on.doc")
            }
            .buttonStyle(.borderless)
            .foregroundColor(.secondary)
            .help("复制 \(tag) 地址")
            .accessibilityLabel("复制 \(tag) 地址")
        }
        .padding(.horizontal, DS.Spacing.s)
        .padding(.vertical, DS.Spacing.xs)
        .dsInsetChrome()
    }

    // MARK: 访问令牌

    private var tokensCard: some View {
        Card(title: "访问令牌", icon: "key") {
            VStack(alignment: .leading, spacing: DS.Spacing.m) {
                VStack(alignment: .leading, spacing: DS.Spacing.xs) {
                    HStack(spacing: DS.Spacing.s) {
                        TextField("令牌名称（例如：iPhone / Claude）", text: $tokenName)
                            .inputStyle()
                            .onSubmit { createToken() }
                        Button("新建令牌") { createToken() }
                            .dsButton(.prominent)
                            .disabled(trimmedTokenName.isEmpty)
                    }
                    if trimmedTokenName.isEmpty {
                        Text("填写名称后可新建令牌")
                            .font(.dsCaption).foregroundColor(.secondary)
                    }
                }

                VStack(alignment: .leading, spacing: 0) {
                    SettingsSwitchRow("允许写操作（operate）", isOn: allowWriteScope) {
                        allowWriteScope.toggle()
                        if !allowWriteScope { allowPrivilegedScope = false }
                    }
                    .padding(.vertical, DS.Spacing.xs)
                    Divider().overlay(DS.Palette.separator)
                    SettingsSwitchRow("允许特权操作（TUN / 网关 / 内核重启）", isOn: allowPrivilegedScope) {
                        allowPrivilegedScope.toggle()
                        if allowPrivilegedScope { allowWriteScope = true }
                    }
                    .padding(.vertical, DS.Spacing.xs)
                }

                Text("默认只含只读与模拟权限（observe / simulate）；写操作需开启 operate。远程会话的所有特权操作与自锁风险操作始终需要在 App 内确认。")
                    .font(.dsBody).foregroundColor(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                if let plaintext = mcp.newTokenPlaintext {
                    VStack(alignment: .leading, spacing: DS.Spacing.s) {
                        HStack(spacing: DS.Spacing.xs) {
                            Image(systemName: "exclamationmark.circle.fill")
                                .font(DS.Icon.font(DS.Icon.sm))
                                .foregroundColor(DS.Palette.warn)
                            Text("新令牌（只显示这一次，请立即保存）").font(.dsBodyMedium)
                                .foregroundColor(DS.Palette.warnText)
                        }
                        codeBlock(plaintext)
                        HStack(spacing: DS.Spacing.s) {
                            Button { copy(plaintext, label: "已复制令牌") } label: {
                                Label("复制令牌", systemImage: "doc.on.doc")
                            }
                            .dsButton(.prominent)
                            Button("我已保存，隐藏") { mcp.newTokenPlaintext = nil }
                                .dsButton(.secondary)
                            Spacer(minLength: 0)
                        }
                    }
                    .padding(DS.Spacing.m)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .dsInsetChrome()
                }

                if mcp.tokens.isEmpty {
                    Text("还没有令牌。远程客户端接入前需要先创建一个。")
                        .font(.dsBody).foregroundColor(.secondary)
                } else {
                    VStack(spacing: 0) {
                        ForEach(Array(mcp.tokens.enumerated()), id: \.element.id) { index, token in
                            HStack(spacing: DS.Spacing.m) {
                                VStack(alignment: .leading, spacing: DS.Spacing.xs) {
                                    Text(token.name).font(.dsBodyMedium).lineLimit(1)
                                    Text("权限：\(token.scopes.joined(separator: ", ")) · 创建于 \(formatDate(token.createdAt))")
                                        .font(.dsCaption).foregroundColor(.secondary).lineLimit(1)
                                }
                                Spacer(minLength: DS.Spacing.s)
                                Button("撤销") { pendingRevoke = token }
                                    .dsButton(.secondary)
                            }
                            .padding(.vertical, DS.Spacing.s)
                            if index < mcp.tokens.count - 1 {
                                Divider().overlay(DS.Palette.separator)
                            }
                        }
                    }
                }
            }
        }
    }

    private func createToken() {
        guard !trimmedTokenName.isEmpty else { return }
        var scopes: [MCPScope] = [.observe, .simulate]
        if allowWriteScope { scopes.append(.operate) }
        if allowPrivilegedScope { scopes.append(.privileged) }
        if mcp.createToken(name: trimmedTokenName, scopes: scopes) != nil {
            tokenName = ""
        }
    }

    // MARK: 写操作策略

    private var policyCard: some View {
        Card(title: "写操作策略", icon: "hand.raised") {
            VStack(alignment: .leading, spacing: DS.Spacing.m) {
                HStack(spacing: DS.Spacing.s) {
                    Text("写操作确认").font(.dsBody).lineLimit(1)
                    Spacer(minLength: DS.Spacing.s)
                    DSSegmentedControl(selection: $mcp.writePolicy, choices: writePolicyChoices)
                        .frame(width: 300)
                }

                Text("「默认信任」只对在本机发起的写操作生效。来自局域网 / 手机的远程会话：所有特权操作（TUN / 网关 / 内核重启 / 自愈 / 直连排除）以及可能切断自身连接的操作（关闭系统代理、撤销等）始终需要在 App 内确认。")
                    .font(.dsBody).foregroundColor(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    // MARK: 操作审计

    private var auditCard: some View {
        Card(title: "操作审计", icon: "list.bullet.clipboard") {
            VStack(alignment: .leading, spacing: DS.Spacing.s) {
                Text("每次 MCP 工具调用都会写入追加式审计日志（0600，参数已脱敏）：")
                    .font(.dsBody).foregroundColor(.secondary)
                HStack(spacing: DS.Spacing.s) {
                    Text(MCPTransportPaths.auditLogPath)
                        .font(.dsMono).foregroundColor(.secondary)
                        .lineLimit(1).truncationMode(.middle)
                        .textSelection(.enabled)
                        .help(MCPTransportPaths.auditLogPath)
                    Spacer(minLength: 0)
                    Button { copy(MCPTransportPaths.auditLogPath, label: "已复制审计日志路径") } label: {
                        Image(systemName: "doc.on.doc")
                    }
                    .buttonStyle(.borderless)
                    .foregroundColor(.secondary)
                    .help("复制审计日志路径")
                    .accessibilityLabel("复制审计日志路径")
                }
                .padding(.horizontal, DS.Spacing.s)
                .padding(.vertical, DS.Spacing.xs)
                .dsInsetChrome()
            }
        }
    }

    // MARK: 共用

    private func codeBlock(_ text: String) -> some View {
        Text(text)
            .font(.dsMono)
            .foregroundColor(.primary)
            .textSelection(.enabled)
            .padding(DS.Spacing.s)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(DS.Shape.control().fill(DS.Palette.controlBg))
            .overlay(DS.Shape.control().strokeBorder(DS.Palette.controlBorder, lineWidth: 1))
    }

    private func copy(_ text: String, label: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        copiedHint = label
        M.showToast(label, kind: .ok)
    }

    private func formatDate(_ ts: Double) -> String {
        Date(timeIntervalSince1970: ts).formatted(date: .abbreviated, time: .shortened)
    }
}

// MARK: - Approval UI (main window overlay + menu bar banner)

/// Prominent card shown in the main window while an MCP write request waits
/// for the user's decision. Never blocks the app; a toast + dock attention
/// request fire at the same time.
struct MCPApprovalOverlay: View {
    @ObservedObject var mcp: MCPController

    var body: some View {
        if let request = mcp.pendingApprovals.first {
            VStack(alignment: .leading, spacing: DS.Spacing.s) {
                HStack(spacing: DS.Spacing.s) {
                    Image(systemName: "exclamationmark.shield")
                        .font(DS.Icon.font(DS.Icon.md, weight: .medium))
                        .foregroundColor(DS.Palette.warn)
                    Text("AI 请求执行写操作").font(.dsCardLabel)
                    Spacer(minLength: DS.Spacing.s)
                    if mcp.pendingApprovals.count > 1 {
                        Text("还有 \(mcp.pendingApprovals.count - 1) 条待确认")
                            .font(.dsCaption).foregroundColor(.secondary)
                    }
                }
                Text(request.summary).font(.dsBodySemibold)
                Text("来源：\(request.client ?? "未知")\(request.remote ? "（远程）" : "（本机）") · 工具：\(request.tool)\(request.privileged ? " · 特权操作" : "")")
                    .font(.dsCaption).foregroundColor(request.privileged ? DS.Palette.warnText : .secondary)
                if request.privileged {
                    Text("此操作会修改系统级设置（TUN / 网关 / 内核 / 路由排除），请确认后再批准。")
                        .font(.dsCaption).foregroundColor(DS.Palette.warnText)
                }
                Text(request.args)
                    .font(.dsMono)
                    .foregroundColor(.secondary)
                    .lineLimit(3)
                    .textSelection(.enabled)
                    .padding(DS.Spacing.s)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .dsInsetChrome()
                HStack(spacing: DS.Spacing.s) {
                    Button("拒绝") { mcp.resolveApproval(id: request.id, approved: false) }
                        .dsButton(.secondary)
                        .disabled(mcp.resolvingApprovals.contains(request.id))
                    Button("批准并执行") { mcp.resolveApproval(id: request.id, approved: true) }
                        .dsButton(.prominent)
                        .disabled(mcp.resolvingApprovals.contains(request.id))
                    Spacer(minLength: 0)
                }
            }
            .padding(DS.Spacing.l)
            .frame(width: 360)
            .dsOverlayChrome(radius: DS.Radius.card)
            .padding(DS.Spacing.l)
        }
    }
}

/// Compact approval banner for the menu bar panel (visible when the main
/// window is closed).
struct MCPApprovalBanner: View {
    @ObservedObject var mcp: MCPController

    var body: some View {
        if let request = mcp.pendingApprovals.first {
            VStack(alignment: .leading, spacing: DS.Spacing.xs) {
                HStack(spacing: DS.Spacing.xs) {
                    Image(systemName: "exclamationmark.shield")
                        .foregroundColor(DS.Palette.warn)
                    Text("AI 请求确认").font(.dsBodySemibold)
                    Spacer(minLength: 0)
                }
                Text(request.summary).font(.dsCaption).lineLimit(2)
                if request.privileged {
                    Text("特权操作 · 会修改系统级设置").font(.dsCaption).foregroundColor(DS.Palette.warnText)
                }
                HStack(spacing: DS.Spacing.xs) {
                    Button("拒绝") { mcp.resolveApproval(id: request.id, approved: false) }
                        .dsButton(.secondary)
                        .disabled(mcp.resolvingApprovals.contains(request.id))
                    Button("批准") { mcp.resolveApproval(id: request.id, approved: true) }
                        .dsButton(.prominent)
                        .disabled(mcp.resolvingApprovals.contains(request.id))
                    Spacer(minLength: 0)
                }
            }
            .padding(DS.Spacing.s)
            .frame(maxWidth: .infinity, alignment: .leading)
            .dsInsetChrome()
        }
    }
}
