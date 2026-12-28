import SwiftUI
import AppKit

// MARK: - Settings → AI 接入 (MCP)

struct MCPSettingsSection: View {
    @EnvironmentObject var M: AppModel
    @ObservedObject var mcp: MCPController
    @State private var tokenName = ""
    @State private var portText = ""
    @State private var allowWriteScope = false
    @State private var allowPrivilegedScope = false
    @State private var copiedHint: String?

    var body: some View {
        VStack(spacing: DS.Spacing.l) {
            serviceCard
            remoteCard
            tokensCard
            policyCard
            auditCard
        }
        .onAppear { portText = String(mcp.port) }
    }

    private var serviceCard: some View {
        Card(title: "MCP 服务", icon: "sparkles") {
            VStack(alignment: .leading, spacing: DS.Spacing.s) {
                HStack(spacing: DS.Spacing.s) {
                    Text("启用 MCP 服务").font(.dsBody).lineLimit(1)
                    Spacer(minLength: DS.Spacing.s)
                    DSCompactSwitch(isOn: mcp.enabled, accessibilityText: "启用 MCP 服务") {
                        mcp.enabled.toggle()
                    }
                    .frame(width: DS.Layout.fieldTrailing, alignment: .trailing)
                }
                Text("本机 AI 客户端通过 stdio 桥接接入（同一 App 二进制的 --mcp-stdio 模式）。P0 只提供只读查询与模拟工具，不修改任何配置或系统状态。")
                    .font(.dsCaption).foregroundColor(.secondary)

                if mcp.runtime.running {
                    Label("运行中 · UDS \(mcp.runtime.udsPath)", systemImage: "checkmark.circle")
                        .font(.dsCaption).foregroundColor(DS.Palette.okText)
                        .textSelection(.enabled)
                } else if let error = mcp.lastError {
                    Label("未运行：\(error)", systemImage: "exclamationmark.triangle")
                        .font(.dsCaption).foregroundColor(DS.Palette.errorText)
                } else {
                    Label(mcp.enabled ? "未运行" : "未启用", systemImage: "circle.dashed")
                        .font(.dsCaption).foregroundColor(.secondary)
                }

                Divider()

                Text("Claude Code 一键接入命令").font(.dsBodyMedium)
                Text(mcp.claudeCodeCommand)
                    .font(.dsMono)
                    .textSelection(.enabled)
                    .padding(DS.Spacing.s)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .dsInsetChrome()
                HStack(spacing: DS.Spacing.s) {
                    Button("复制命令") { copy(mcp.claudeCodeCommand, label: "已复制 Claude Code 命令") }
                        .dsButton(.secondary)
                    Button("复制通用 MCP JSON") { copy(mcp.genericMCPConfig, label: "已复制通用 MCP JSON") }
                        .dsButton(.secondary)
                    Spacer(minLength: 0)
                }
                if let copiedHint {
                    Text(copiedHint).font(.dsCaption).foregroundColor(.secondary)
                }
            }
        }
    }

    private var remoteCard: some View {
        Card(title: "远程 HTTP 访问", icon: "network") {
            VStack(alignment: .leading, spacing: DS.Spacing.s) {
                HStack(spacing: DS.Spacing.s) {
                    Text("启用 HTTP 服务").font(.dsBody).lineLimit(1)
                    Spacer(minLength: DS.Spacing.s)
                    DSCompactSwitch(isOn: mcp.httpEnabled, accessibilityText: "启用 HTTP 服务") {
                        mcp.httpEnabled.toggle()
                    }
                    .frame(width: DS.Layout.fieldTrailing, alignment: .trailing)
                }
                HStack(spacing: DS.Spacing.s) {
                    Text("允许局域网 / 手机访问").font(.dsBody).lineLimit(1)
                    Spacer(minLength: DS.Spacing.s)
                    DSCompactSwitch(isOn: mcp.allowLAN, accessibilityText: "允许局域网访问") {
                        mcp.allowLAN.toggle()
                    }
                    .frame(width: DS.Layout.fieldTrailing, alignment: .trailing)
                }
                Text("HTTP 访问始终需要 Bearer 令牌。允许局域网访问时会绑定所有网卡；远程会话执行可能切断自身连接的操作时强制 App 内确认（自锁保护）。")
                    .font(.dsCaption).foregroundColor(.secondary)

                HStack(spacing: DS.Spacing.s) {
                    Text("端口").font(.dsBody)
                    TextField("39217", text: $portText)
                        .inputStyle()
                        .font(.dsMono)
                        .frame(width: 96)
                    Button("应用") {
                        mcp.applyPort(portText)
                        portText = String(mcp.port)
                    }
                    .dsButton(.secondary)
                    Spacer(minLength: 0)
                }

                if mcp.httpEnabled {
                    Text("回环：\(mcp.loopbackURL)")
                        .font(.dsMono).textSelection(.enabled)
                    if mcp.allowLAN {
                        if mcp.lanURLs.isEmpty {
                            Text("未检测到可用的局域网 IPv4 地址").font(.dsCaption).foregroundColor(.secondary)
                        } else {
                            ForEach(mcp.lanURLs, id: \.self) { url in
                                Text(url).font(.dsMono).textSelection(.enabled)
                            }
                        }
                    }
                    if let httpError = mcp.runtime.httpError {
                        Text("HTTP 监听失败：\(httpError)")
                            .font(.dsCaption).foregroundColor(DS.Palette.errorText)
                    }
                }
            }
        }
    }

    private var tokensCard: some View {
        Card(title: "访问令牌", icon: "key") {
            VStack(alignment: .leading, spacing: DS.Spacing.s) {
                HStack(spacing: DS.Spacing.s) {
                    TextField("令牌名称（例如：iPhone / Claude）", text: $tokenName)
                        .inputStyle()
                    Button("新建令牌") {
                        var scopes: [MCPScope] = [.observe, .simulate]
                        if allowWriteScope { scopes.append(.operate) }
                        if allowPrivilegedScope { scopes.append(.privileged) }
                        if mcp.createToken(name: tokenName, scopes: scopes) != nil {
                            tokenName = ""
                        }
                    }
                    .dsButton(.prominent)
                }
                HStack(spacing: DS.Spacing.s) {
                    Text("允许写操作（operate 作用域）").font(.dsBody).lineLimit(1)
                    Spacer(minLength: DS.Spacing.s)
                    DSCompactSwitch(isOn: allowWriteScope, accessibilityText: "允许写操作") {
                        allowWriteScope.toggle()
                    }
                    .frame(width: DS.Layout.fieldTrailing, alignment: .trailing)
                }
                HStack(spacing: DS.Spacing.s) {
                    Text("允许特权操作（privileged：TUN / 网关 / 内核重启）").font(.dsBody).lineLimit(1)
                    Spacer(minLength: DS.Spacing.s)
                    DSCompactSwitch(isOn: allowPrivilegedScope, accessibilityText: "允许特权操作") {
                        allowPrivilegedScope.toggle()
                    }
                    .frame(width: DS.Layout.fieldTrailing, alignment: .trailing)
                }
                Text("写操作受「写操作策略」约束：每次在 App 内确认，或（本机）默认信任；远程会话的所有特权操作与自锁风险操作始终需要确认。")
                    .font(.dsCaption).foregroundColor(.secondary)

                if let plaintext = mcp.newTokenPlaintext {
                    Text("新令牌（只显示一次，请立即复制）").font(.dsBodyMedium)
                    Text(plaintext)
                        .font(.dsMono)
                        .textSelection(.enabled)
                        .padding(DS.Spacing.s)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .dsInsetChrome()
                    HStack(spacing: DS.Spacing.s) {
                        Button("复制令牌") { copy(plaintext, label: "已复制令牌") }
                            .dsButton(.secondary)
                        Button("我已保存，隐藏") { mcp.newTokenPlaintext = nil }
                            .dsButton(.plain)
                        Spacer(minLength: 0)
                    }
                }

                if mcp.tokens.isEmpty {
                    Text("还没有令牌。远程客户端接入前需要先创建一个。")
                        .font(.dsCaption).foregroundColor(.secondary)
                } else {
                    ForEach(mcp.tokens, id: \.id) { token in
                        HStack(spacing: DS.Spacing.s) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(token.name).font(.dsBodyMedium)
                                Text("权限：\(token.scopes.joined(separator: ", ")) · 创建于 \(formatDate(token.createdAt))")
                                    .font(.dsCaption).foregroundColor(.secondary)
                            }
                            Spacer(minLength: DS.Spacing.s)
                            Button("撤销") { mcp.revokeToken(id: token.id) }
                                .dsButton(.secondary)
                        }
                    }
                }
                Text("默认令牌只含 observe / simulate（只读与模拟）；写操作需开启 operate，特权操作需开启 privileged。")
                    .font(.dsCaption).foregroundColor(.secondary)
            }
        }
    }

    private var policyCard: some View {
        Card(title: "写操作策略", icon: "hand.raised") {
            VStack(alignment: .leading, spacing: DS.Spacing.s) {
                Picker("写操作确认", selection: $mcp.writePolicy) {
                    Text(MCPWritePolicy.confirm.label).tag(MCPWritePolicy.confirm)
                    Text(MCPWritePolicy.trusted.label).tag(MCPWritePolicy.trusted)
                }
                .pickerStyle(.segmented)
                .labelsHidden()

                Text("「默认信任」只对在本机发起的写操作生效。来自局域网/手机的远程会话：所有特权操作（TUN / 网关 / 内核重启 / 自愈 / 直连排除）以及可能切断自身连接的操作（关闭系统代理、撤销等）始终需要在 App 内确认。")
                    .font(.dsCaption).foregroundColor(.secondary)
            }
        }
    }

    private var auditCard: some View {
        Card(title: "操作审计", icon: "list.bullet.clipboard") {
            VStack(alignment: .leading, spacing: DS.Spacing.s) {
                Text("每次 MCP 工具调用写入追加式审计日志（0600，参数已脱敏）：")
                    .font(.dsCaption).foregroundColor(.secondary)
                Text(MCPTransportPaths.auditLogPath)
                    .font(.dsMono)
                    .textSelection(.enabled)
                    .padding(DS.Spacing.s)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .dsInsetChrome()
            }
        }
    }

    private func copy(_ text: String, label: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        copiedHint = label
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
