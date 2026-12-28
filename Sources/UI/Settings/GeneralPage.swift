import SwiftUI
import AppKit
import UniformTypeIdentifiers

// MARK: - Settings

struct GeneralPage: View {
    @EnvironmentObject var M: AppModel
    @ObservedObject private var engine = EngineControl.shared
    @State private var selectedTab = "general"
    @State private var helperBusy = false
    @State private var confirmUninstallHelper = false
    @State private var settingsQuery = ""

    private func cardVisible(title: String, rows: [(label: String, key: String)]) -> Bool {
        SettingsSearch.isCardVisible(query: settingsQuery, cardTitle: title, rows: rows)
    }

    private struct SectionItem: Identifiable {
        let id: String
        let title: String
        let icon: String
    }

    private static let sections: [SectionItem] = [
        .init(id: "general",   title: "通用与外观",   icon: "paintbrush"),
        .init(id: "engine",    title: "内核与路由",   icon: "cpu"),
        .init(id: "backup",    title: "备份与同步",   icon: "externaldrive.badge.icloud"),
        .init(id: "advanced",  title: "高级与诊断",   icon: "slider.horizontal.3"),
        .init(id: "privilege", title: "权限与 Helper", icon: "shield"),
        .init(id: "mcp",       title: "AI 接入",      icon: "sparkles"),
        .init(id: "about",     title: "关于 ClashHalo", icon: "info.circle")
    ]

    private static let generalSectionCards: [(title: String, rows: [(label: String, key: String)])] = [
        ("菜单栏", [("显示策略组选择", "menuBarGroups")]),
        ("外部面板", [("Zashboard URL", "zashboardURL")])
    ]

    private static let engineSectionCards: [(title: String, rows: [(label: String, key: String)])] = [
        ("路由与连接", [("日志级别", "log-level"), ("TCP 并发连接", "tcp-concurrent"),
                      ("统一延迟测速", "unified-delay"), ("绑定网卡", "interface-name"),
                      ("进程匹配", "find-process-mode"), ("Keep-Alive 间隔 (秒)", "keep-alive-interval"),
                      ("Keep-Alive 空闲 (秒)", "keep-alive-idle"), ("禁用 Keep-Alive", "disable-keep-alive")]),
        ("GEO 数据库", [("DAT 模式", "geodata-mode"), ("加载器", "geodata-loader"),
                      ("自动更新", "geo-auto-update"), ("更新间隔 (小时)", "geo-update-interval")]),
        ("GEO 下载源", [("GeoIP", "geox-url.geoip"), ("GeoSite", "geox-url.geosite"),
                      ("MMDB", "geox-url.mmdb"), ("ASN", "geox-url.asn")])
    ]

    private static let backupSectionCards: [(title: String, rows: [(label: String, key: String)])] = [
        ("备份与恢复", [("导出备份", "backup.export"), ("导入并预览", "backup.import"),
                      ("自动本地备份", "backup.auto"), ("WebDAV", "backup.webdav"), ("导出诊断包", "diagnostic")])
    ]

    private static let advancedSectionCards: [(title: String, rows: [(label: String, key: String)])] = [
        ("入站与控制接口", [("TCP 多路径 (MPTCP)", "inbound-mptcp"), ("API 监听地址", "external-controller")]),
        ("YAML 配置直编", [("配置文件", "config.yaml"), ("规则与节点", "rules proxies")])
    ]

    private static let privilegeSectionCards: [(title: String, rows: [(label: String, key: String)])] = [
        ("系统权限", [("特权辅助程序", "helper"), ("版本", "helper.version")])
    ]

    private static let mcpSectionCards: [(title: String, rows: [(label: String, key: String)])] = [
        ("MCP 服务", [("启用 MCP 服务", "mcp"), ("Claude Code 命令", "mcp stdio")]),
        ("远程 HTTP 访问", [("启用 HTTP 服务", "mcp http"), ("允许局域网访问", "mcp lan"),
                        ("端口", "mcp.port"), ("访问令牌", "mcp token")]),
        ("写操作策略", [("每次在 App 内确认", "mcp confirm"), ("默认信任", "mcp trusted")]),
        ("操作审计", [("审计日志", "mcp audit")])
    ]

    private static let aboutSectionCards: [(title: String, rows: [(label: String, key: String)])] = [
        ("关于", [("版本", "version"), ("检查更新", "update")])
    ]

    private func cardsForSection(_ id: String) -> [(title: String, rows: [(label: String, key: String)])] {
        switch id {
        case "engine": return Self.engineSectionCards
        case "backup": return Self.backupSectionCards
        case "advanced": return Self.advancedSectionCards
        case "privilege": return Self.privilegeSectionCards
        case "mcp": return Self.mcpSectionCards
        case "about": return Self.aboutSectionCards
        default: return Self.generalSectionCards
        }
    }

    private func matchCount(in sectionID: String) -> Int {
        let q = settingsQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return 0 }
        return cardsForSection(sectionID).filter { cardVisible(title: $0.title, rows: $0.rows) }.count
    }

    private func hasSettingsMatch(in sectionID: String) -> Bool {
        cardsForSection(sectionID).contains { cardVisible(title: $0.title, rows: $0.rows) }
    }

    private var hasSettingsMatch: Bool { hasSettingsMatch(in: selectedTab) }

    private var otherMatchingSections: [(id: String, title: String, count: Int)] {
        let q = settingsQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return [] }
        return Self.sections.compactMap { sec -> (id: String, title: String, count: Int)? in
            guard sec.id != selectedTab else { return nil }
            let c = matchCount(in: sec.id)
            return c > 0 ? (sec.id, sec.title, c) : nil
        }
    }

    private var selectedTabLabel: String {
        Self.sections.first { $0.id == selectedTab }?.title ?? "通用与外观"
    }

    var body: some View {
        VStack(spacing: 0) {
            PageToolbar(title: "设置") {
                DSSearchField("搜索设置项…", text: $settingsQuery, maxWidth: 240)
            }

            HStack(alignment: .top, spacing: 0) {
                VStack(alignment: .leading, spacing: DS.Layout.navRowSpacing) {
                    ForEach(Self.sections) { sec in
                        let active = selectedTab == sec.id
                        Button {
                            selectedTab = sec.id
                        } label: {
                            HStack(spacing: DS.Spacing.s) {
                                Image(systemName: sec.icon)
                                    .font(DS.Icon.font(DS.Icon.md, weight: .medium))
                                    .symbolRenderingMode(.monochrome)
                                    .foregroundStyle(active ? DS.Palette.accent : Color.secondary)
                                    .frame(width: DS.Icon.lg, height: DS.Icon.lg, alignment: .center)
                                Text(sec.title)
                                    .font(active ? .dsBodySemibold : .dsBodyMedium)
                                    .foregroundColor(active ? .primary : .secondary)
                                    .lineLimit(1)
                                Spacer(minLength: DS.Spacing.xs)
                                if matchCount(in: sec.id) > 0 {
                                    Text("\(matchCount(in: sec.id))")
                                        .font(.dsCaption)
                                        .foregroundColor(DS.Palette.accentStrong)
                                        .padding(.horizontal, DS.Spacing.xs)
                                        .padding(.vertical, 1)
                                        .background(Capsule().fill(DS.Palette.accentSoft))
                                }
                            }
                            .padding(.horizontal, DS.Spacing.s)
                            .padding(.vertical, DS.Spacing.s)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(
                                RoundedRectangle(cornerRadius: DS.Radius.control, style: .continuous)
                                    .fill(active ? DS.Palette.segSelected : Color.clear)
                            )
                            .contentShape(RoundedRectangle(cornerRadius: DS.Radius.control, style: .continuous))
                        }
                        .buttonStyle(.plain)
                        .accessibilityAddTraits(active ? .isSelected : [])
                    }
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, DS.Spacing.m)
                .padding(.top, DS.Layout.contentTopInset)
                .padding(.bottom, DS.Layout.contentBottomInset)
                .frame(width: 208)
                .frame(maxHeight: .infinity, alignment: .topLeading)
                .background(DS.Palette.sidebarBg)

                Divider().overlay(DS.Palette.separator)

                ScrollView {
                    VStack(spacing: DS.Spacing.l) {
                        HStack(alignment: .firstTextBaseline) {
                            Text(selectedTabLabel)
                                .font(.dsCardLabel)
                            Text(sectionSubtitle(selectedTab))
                                .font(.dsCaption)
                                .foregroundColor(.secondary)
                            Spacer(minLength: 0)
                        }

                        if !settingsQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !hasSettingsMatch {
                            VStack(alignment: .leading, spacing: DS.Spacing.m) {
                                if otherMatchingSections.isEmpty {
                                    ContentUnavailable("没有匹配的设置", "magnifyingglass")
                                        .frame(minHeight: 200)
                                } else {
                                    Label("当前「\(selectedTabLabel)」没有匹配项，其它分区有匹配结果", systemImage: "magnifyingglass")
                                        .font(.dsBody)
                                        .foregroundColor(.secondary)
                                    HStack(spacing: DS.Spacing.s) {
                                        ForEach(otherMatchingSections, id: \.id) { hit in
                                            Button("\(hit.title)（\(hit.count)）") {
                                                selectedTab = hit.id
                                            }
                                            .dsButton(.secondary)
                                        }
                                        Spacer(minLength: 0)
                                    }
                                }
                            }
                            .padding(DS.Spacing.l)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .dsInsetChrome()
                        } else {
                            sectionContent
                        }

                        if !otherMatchingSections.isEmpty && hasSettingsMatch {
                            HStack(spacing: DS.Spacing.xs) {
                                Text("其它分区也有匹配：")
                                    .font(.dsCaption).foregroundColor(.secondary)
                                ForEach(otherMatchingSections, id: \.id) { hit in
                                    Button(hit.title) { selectedTab = hit.id }
                                        .dsButton(.plain)
                                }
                                Spacer(minLength: 0)
                            }
                        }
                    }
                    .padding(.horizontal, DS.Layout.pageContentInset)
                    .padding(.top, DS.Layout.contentTopInset)
                    .padding(.bottom, DS.Layout.contentBottomInset)
                    .frame(maxWidth: .infinity, alignment: .topLeading)
                    .environment(\.settingsSearchQuery, settingsQuery)
                }
            }
        }
    }

    private func sectionSubtitle(_ id: String) -> String {
        switch id {
        case "engine": return "连接参数、日志级别与地理数据库"
        case "backup": return "配置清单导出、WebDAV 与诊断包"
        case "advanced": return "底层入站协议与控制接口参数"
        case "privilege": return "特权服务安装、版本检查与维护"
        case "mcp": return "让本机与局域网的 AI 代理查询 ClashHalo"
        case "about": return "版本信息、更新与开源项目链接"
        default: return "外观偏好、菜单栏行为与外部面板"
        }
    }

    @ViewBuilder
    private var sectionContent: some View {
        switch selectedTab {
        case "general":
            if cardVisible(title: "菜单栏", rows: Self.generalSectionCards[0].rows) {
                menuBarCard.environment(\.settingsSearchCardTitle, "菜单栏")
            }
            if cardVisible(title: "外部面板", rows: Self.generalSectionCards[1].rows) {
                externalPanelCard.environment(\.settingsSearchCardTitle, "外部面板")
            }
        case "engine":
            if cardVisible(title: "路由与连接", rows: Self.engineSectionCards[0].rows) {
                routingCard.environment(\.settingsSearchCardTitle, "路由与连接")
            }
            if cardVisible(title: "GEO 数据库", rows: Self.engineSectionCards[1].rows) {
                geoDatabaseCard.environment(\.settingsSearchCardTitle, "GEO 数据库")
            }
            if cardVisible(title: "GEO 下载源", rows: Self.engineSectionCards[2].rows) {
                geoURLCard.environment(\.settingsSearchCardTitle, "GEO 下载源")
            }
        case "backup":
            if cardVisible(title: "备份与恢复", rows: Self.backupSectionCards[0].rows) {
                BackupCard().environment(\.settingsSearchCardTitle, "备份与恢复")
            }
        case "advanced":
            if cardVisible(title: "入站与控制接口", rows: Self.advancedSectionCards[0].rows) {
                Card(title: "入站与控制接口", icon: "network") {
                    VStack(spacing: 2) {
                        ToggleRow("TCP 多路径 (MPTCP)", key: "inbound-mptcp", persistent: true)
                        TextRow("API 监听地址", key: "external-controller", placeholder: "127.0.0.1:9092", persistent: true)
                    }
                    Text("API 监听地址默认应保持在 127.0.0.1 回环；改成 0.0.0.0 会让局域网访问控制面。")
                        .font(.dsBody).foregroundColor(.secondary).padding(.top, DS.Spacing.s)
                }
                .environment(\.settingsSearchCardTitle, "入站与控制接口")
            }
            if cardVisible(title: "YAML 配置直编", rows: Self.advancedSectionCards[1].rows) {
                Card(title: "YAML 配置直编", icon: "doc.text.magnifyingglass") {
                    Text("需要直接编辑 rules、proxy-groups 或底层 YAML 键时，请前往「配置」页使用带行号诊断与备份回滚的配置编辑器。")
                        .font(.dsBody).foregroundColor(.secondary)
                    HStack {
                        Button("前往配置编辑器") { M.route = "config" }
                            .dsButton(.secondary)
                        Spacer(minLength: 0)
                    }
                    .padding(.top, DS.Spacing.s)
                }
                .environment(\.settingsSearchCardTitle, "YAML 配置直编")
            }
        case "privilege":
            privilegeCards
        case "mcp":
            if cardVisible(title: "MCP 服务", rows: Self.mcpSectionCards[0].rows) {
                MCPSettingsSection(mcp: M.mcp)
                    .environment(\.settingsSearchCardTitle, "MCP 服务")
            }
        case "about":
            if cardVisible(title: "关于", rows: Self.aboutSectionCards[0].rows) {
                aboutView.environment(\.settingsSearchCardTitle, "关于")
            }
        default:
            EmptyView()
        }
    }

    private var menuBarCard: some View {
        Card(title: "菜单栏", icon: "menubar.rectangle") {
            HStack {
                HStack(spacing: DS.Spacing.s) {
                    Text("显示策略组选择").font(.dsBody).lineLimit(1)
                    SettingsModifiedIndicator(label: "显示策略组选择", isEnabled: !M.engine.isBusy, isModified: !M.menuBarGroups) {
                        M.menuBarGroups = true
                    }
                }
                Spacer(minLength: DS.Spacing.s)
                DSCompactSwitch(isOn: M.menuBarGroups, accessibilityText: "显示策略组选择") {
                    M.menuBarGroups.toggle()
                }
                .frame(width: DS.Layout.fieldTrailing, alignment: .trailing)
            }
            Text("开启后菜单栏面板内可逐组切换节点；策略组较多时可关闭以保持面板紧凑，节点切换仍可在「策略」页操作。")
                .font(.dsBody).foregroundColor(.secondary).padding(.top, DS.Spacing.s)
        }
    }

    private var externalPanelCard: some View {
        Card(title: "外部面板", icon: "macwindow.on.rectangle") {
            VStack(alignment: .leading, spacing: DS.Spacing.xs) {
                HStack(spacing: DS.Spacing.s) {
                    Text("Zashboard URL").font(.dsBody).foregroundColor(.secondary)
                    SettingsModifiedIndicator(isModified: M.zashboardURL != "https://board.zash.run.place/") {
                        M.zashboardURL = "https://board.zash.run.place/"
                    }
                }
                TextField("https://board.zash.run.place/", text: $M.zashboardURL)
                    .inputStyle()
                    .font(.dsMono)
            }
        }
    }

    private var routingCard: some View {
        Card(title: "路由与连接", icon: "arrow.triangle.branch") {
            VStack(spacing: 2) {
                PickerRow("日志级别", key: "log-level", options: AppModel.logLevelOptions.map { ($0.value, $0.label) }, persistent: true)
                ToggleRow("TCP 并发连接", key: "tcp-concurrent", persistent: true)
                ToggleRow("统一延迟测速", key: "unified-delay", persistent: true)
                TextRow("绑定网卡", key: "interface-name", placeholder: "自动", persistent: true)
                PickerRow("进程匹配", key: "find-process-mode", options: [("always","总是"),("strict","严格"),("off","关闭")], persistent: true)
                NumRow("Keep-Alive 间隔 (秒)", key: "keep-alive-interval", persistent: true)
                NumRow("Keep-Alive 空闲 (秒)", key: "keep-alive-idle", persistent: true)
                ToggleRow("禁用 Keep-Alive", key: "disable-keep-alive", persistent: true)
            }
            Text("TCP 并发能极大加快多节点测速；统一延迟将握手时间计入以反映真实体感延迟；进程匹配使 macOS 能按 App 名分流。")
                .font(.dsBody).foregroundColor(.secondary).padding(.top, DS.Spacing.s)
        }
    }

    private var geoDatabaseCard: some View {
        Card(title: "GEO 数据库", icon: "globe.asia.australia") {
            VStack(spacing: 2) {
                ToggleRow("DAT 模式", key: "geodata-mode", persistent: true)
                PickerRow("加载器", key: "geodata-loader", options: [("memconservative","内存优先"),("standard","标准")], persistent: true)
                ToggleRow("自动更新", key: "geo-auto-update", persistent: true)
                NumRow("更新间隔 (小时)", key: "geo-update-interval", persistent: true)
            }
            Text("DAT 模式使用 v2ray (.dat) 替代 MaxMind (.mmdb) 进行 GeoIP 匹配，文件更小；推荐“内存优先”加载器以降低后台占用。")
                .font(.dsBody).foregroundColor(.secondary).padding(.top, DS.Spacing.s)
        }
    }

    private var geoURLCard: some View {
        Card(title: "GEO 下载源", icon: "arrow.down.circle") {
            VStack(spacing: 2) {
                GeoURLRow("GeoIP", sub: "geoip", defaultURL: "https://cdn.jsdelivr.net/gh/Loyalsoldier/v2ray-rules-dat@release/geoip.dat")
                GeoURLRow("GeoSite", sub: "geosite", defaultURL: "https://cdn.jsdelivr.net/gh/Loyalsoldier/v2ray-rules-dat@release/geosite.dat")
                GeoURLRow("MMDB", sub: "mmdb", defaultURL: "https://cdn.jsdelivr.net/gh/MetaCubeX/meta-rules-dat@release/geoip.metadb")
                GeoURLRow("ASN", sub: "asn", defaultURL: "https://github.com/P3TERX/GeoLite.mmdb/raw/download/GeoLite2-ASN.mmdb")
            }
            Text("修改下载源 URL 后会在下次更新时生效。")
                .font(.dsBody).foregroundColor(.secondary).padding(.top, DS.Spacing.s)
        }
    }

    private var privilegeCards: some View {
        VStack(alignment: .leading, spacing: DS.Spacing.s) {
            if cardVisible(title: "系统权限", rows: Self.privilegeSectionCards[0].rows) {
                Card(title: "系统权限", icon: "shield") {
                    VStack(alignment: .leading, spacing: DS.Spacing.l) {
                        HStack(spacing: DS.Spacing.m) {
                            Image(systemName: engine.isRoot ? "shield.checkmark.fill" : "shield.fill")
                                .font(DS.Icon.font(DS.Icon.lg))
                                .foregroundColor(engine.isRoot ? DS.Palette.ok : .secondary)

                            VStack(alignment: .leading, spacing: 2) {
                                Text("特权辅助程序")
                                    .font(.dsCardLabel)
                                    .foregroundColor(engine.isRoot ? DS.Palette.ok : .primary)
                                Text(engine.isRoot ? "已启用特权服务，日常操作免密" : "未安装或未启用特权服务")
                                    .font(.dsBody)
                                    .foregroundColor(.secondary)
                            }

                            Spacer()

                            Button(action: {
                                if engine.isRoot && !helperNeedsUpdate {
                                    confirmUninstallHelper = true
                                } else {
                                    Task { await toggleHelper() }
                                }
                            }) {
                                if helperBusy {
                                    ProgressView().controlSize(.small)
                                } else if helperNeedsUpdate {
                                    Text("更新")
                                } else {
                                    Text(engine.isRoot ? "卸载" : "安装")
                                }
                            }
                            .dsButton(helperNeedsUpdate ? .warning : (engine.isRoot ? .secondary : .prominent))
                            .disabled(helperBusy || uninstallBlocked)
                            .help(uninstallBlocked ? "TUN 或网关正在运行，请先关闭后再卸载特权服务" : "")
                        }

                        Divider()

                        HStack {
                            Text("版本").font(.dsBody)
                            Spacer()
                            if helperNeedsUpdate {
                                Text("\(engine.helperVersion) → \(EngineControl.kExpectedHelperVersion)")
                                    .font(.dsMono)
                                    .foregroundColor(DS.Palette.warnText)
                                Image(systemName: "exclamationmark.triangle.fill")
                                    .foregroundColor(DS.Palette.warn)
                                    .font(.dsBody)
                            } else {
                                Text(engine.helperVersion)
                                    .font(.dsMono)
                                    .foregroundColor(.secondary)
                            }
                            Button("检查") {
                                Task {
                                    let v = await engine.fetchHelperVersion()
                                    if let v {
                                        engine.helperVersion = v
                                        if !engine.isBusy { engine.isRoot = true }
                                        M.showToast("Helper 连通正常 · v\(v)", kind: .ok)
                                    } else {
                                        M.showToast("Helper 未连通", kind: .error)
                                    }
                                }
                            }
                            .dsButton()
                        }
                    }
                    .padding(.vertical, DS.Spacing.xs)
                }
                .environment(\.settingsSearchCardTitle, "系统权限")
                .confirmationDialog("卸载特权辅助程序？",
                                    isPresented: $confirmUninstallHelper,
                                    titleVisibility: .visible) {
                    Button("卸载", role: .destructive) { Task { await toggleHelper() } }
                    Button("取消", role: .cancel) { }
                } message: {
                    Text("卸载后将停止特权后台服务；依赖 root 的 TUN 与部分路由修复需重新安装后才能使用。系统代理的常规开关不受影响。")
                }
            }
            Text("ClashHalo 需要“特权辅助程序”才能安全地为您接管系统网络路由及代理设置。")
                .font(.dsBody).foregroundColor(.secondary)
        }
    }

    /// 关于页：工具型 Card 堆叠（design.md §1/§6），禁止居中 hero / 营销文案。
    private var aboutView: some View {
        let appVersion = ContentView.appVersion
        let appBuild = ContentView.appBuild
        let helperVersion = engine.helperVersion.isEmpty || engine.helperVersion == "?"
            ? "—"
            : engine.helperVersion
        let kernelVersion = M.reachable ? M.version : "—"
        let projectURL = URL(string: "https://github.com/\(M.updater.repoOwner)/\(M.updater.repoName)")!
        let mihomoURL = URL(string: "https://github.com/MetaCubeX/mihomo")!
        let issuesURL = URL(string: "https://github.com/\(M.updater.repoOwner)/\(M.updater.repoName)/issues")!

        return VStack(alignment: .leading, spacing: DS.Spacing.m) {
            // 应用身份：左 icon + 名称版本，右状态点（非营销 hero）
            Card {
                HStack(spacing: DS.Spacing.m) {
                    Image(nsImage: NSApp.applicationIconImage ?? NSImage())
                        .resizable()
                        .interpolation(.high)
                        .frame(width: DS.Icon.xl, height: DS.Icon.xl)
                        .clipShape(RoundedRectangle(cornerRadius: DS.Radius.control, style: .continuous))

                    VStack(alignment: .leading, spacing: DS.Spacing.xs / 2) {
                        Text("ClashHalo")
                            .font(.dsCardLabel)
                        Text("v\(appVersion) · build \(appBuild)")
                            .font(.dsMono)
                            .foregroundStyle(.secondary)
                    }

                    Spacer(minLength: 0)

                    HStack(spacing: DS.Spacing.s) {
                        Circle()
                            .fill(M.reachable ? DS.Palette.ok : DS.Palette.error)
                            .frame(width: 6, height: 6)
                        Text(M.reachable ? "核心运行中" : "核心已停止")
                            .font(.dsBody)
                            .foregroundStyle(.secondary)
                    }
                }
            }

            // 版本明细
            Card(title: "版本信息", icon: "info.circle") {
                VStack(spacing: 0) {
                    aboutKVRow("应用版本", "v\(appVersion)")
                    aboutKVRow("构建号", appBuild)
                    aboutKVRow("内核 (mihomo)", kernelVersion)
                    aboutKVRow("特权 Helper", helperVersion, last: true)
                }
            }

            // 更新
            Card(title: "应用更新", icon: "arrow.down.circle") {
                VStack(alignment: .leading, spacing: DS.Spacing.m) {
                    HStack(alignment: .center, spacing: DS.Spacing.m) {
                        Circle()
                            .fill(updateStatusColor)
                            .frame(width: 6, height: 6)
                        VStack(alignment: .leading, spacing: DS.Spacing.xs / 2) {
                            Text(updateStatusTitle)
                                .font(.dsBodyMedium)
                                .foregroundStyle(updateStatusColor == DS.Palette.warn ? DS.Palette.warn : .primary)
                            if let detail = updateStatusDetail {
                                Text(detail)
                                    .font(.dsBody)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(2)
                            }
                        }
                        Spacer(minLength: 0)

                        if M.updater.updateAvailable {
                            Button("下载更新") {
                                Task {
                                    M.showToast("开始下载更新...")
                                    let ok = await M.updater.performUpdate()
                                    M.showToast(ok ? "更新包已打开，请按提示安装" : "更新下载失败", kind: ok ? .ok : .error)
                                }
                            }
                            .dsButton(.warning)
                            .disabled(M.updater.isDownloading)
                        }

                        Button {
                            Task { _ = await M.updater.checkForUpdates() }
                        } label: {
                            if M.updater.isChecking {
                                ProgressView().controlSize(.small)
                            } else {
                                Text("检查更新")
                            }
                        }
                        .dsButton()
                        .disabled(M.updater.isChecking || M.updater.isDownloading)
                    }

                    if M.updater.isDownloading {
                        VStack(alignment: .leading, spacing: DS.Spacing.xs) {
                            ProgressView(value: M.updater.downloadProgress)
                                .progressViewStyle(.linear)
                                .tint(DS.Palette.accent)
                            Text("下载中 \(Int(M.updater.downloadProgress * 100))%")
                                .font(.dsCaption)
                                .foregroundStyle(.secondary)
                        }
                    }

                    if M.updater.updateAvailable, let notes = M.updater.releaseNotes, !notes.isEmpty {
                        Text(notes)
                            .font(.dsBody)
                            .foregroundStyle(.secondary)
                            .lineLimit(6)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(DS.Spacing.m)
                            .background(
                                RoundedRectangle(cornerRadius: DS.Radius.control, style: .continuous)
                                    .fill(DS.Palette.fillFaint)
                            )
                    }
                }
            }

            // 链接与许可
            Card(title: "开源与链接", icon: "link") {
                VStack(spacing: 0) {
                    aboutLinkRow("项目主页", "GitHub · \(M.updater.repoOwner)/\(M.updater.repoName)", url: projectURL)
                    aboutLinkRow("问题反馈", "Issues", url: issuesURL)
                    aboutLinkRow("代理内核", "mihomo (Clash.Meta)", url: mihomoURL, last: true)
                }
            }

            Card(title: "说明", icon: "doc.text") {
                VStack(alignment: .leading, spacing: DS.Spacing.s) {
                    Text("macOS 原生 SwiftUI 客户端，直接编排 mihomo 内核。特权操作经独立 Helper (XPC) 执行；订阅 URL 存 Keychain。")
                        .font(.dsBody)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Text("仅用于网络技术学习与管理，不提供任何代理节点服务。请遵守所在地法律法规。")
                        .font(.dsBody)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Text("© 2026 ClashHalo · MIT License")
                        .font(.dsCaption)
                        .foregroundStyle(.secondary)
                        .padding(.top, DS.Spacing.xs)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var updateStatusColor: Color {
        if M.updater.isChecking || M.updater.isDownloading { return DS.Palette.info }
        if M.updater.updateAvailable { return DS.Palette.warn }
        if M.updater.latestVersion != nil { return DS.Palette.ok }
        return DS.Palette.separator
    }

    private var updateStatusTitle: String {
        if M.updater.isChecking { return "正在检查更新…" }
        if M.updater.isDownloading { return "正在下载更新…" }
        if M.updater.updateAvailable, let v = M.updater.latestVersion {
            return "发现新版本 v\(v)"
        }
        if M.updater.latestVersion != nil { return "当前已是最新版本" }
        return "尚未检查更新"
    }

    private var updateStatusDetail: String? {
        if M.updater.isChecking || M.updater.isDownloading { return nil }
        if M.updater.updateAvailable {
            return "当前 v\(ContentView.appVersion) (build \(ContentView.appBuild)) · 可从 GitHub Releases 下载"
        }
        if let latest = M.updater.latestVersion {
            return "远端最新 v\(latest) · 本地 v\(ContentView.appVersion) (build \(ContentView.appBuild))"
        }
        return "通过 GitHub Releases 检查新版本"
    }

    private func aboutKVRow(_ label: String, _ value: String, last: Bool = false) -> some View {
        VStack(spacing: 0) {
            HStack(spacing: DS.Spacing.s) {
                Text(label)
                    .font(.dsBody)
                    .foregroundStyle(.secondary)
                Spacer(minLength: 0)
                Text(value)
                    .font(.dsMono)
                    .foregroundStyle(.primary)
                    .textSelection(.enabled)
                    .lineLimit(1)
            }
            .padding(.vertical, DS.Spacing.s)
            if !last {
                Divider().overlay(DS.Palette.separator)
            }
        }
    }

    private func aboutLinkRow(_ title: String, _ subtitle: String, url: URL, last: Bool = false) -> some View {
        VStack(spacing: 0) {
            Link(destination: url) {
                HStack(spacing: DS.Spacing.s) {
                    VStack(alignment: .leading, spacing: DS.Spacing.xs / 2) {
                        Text(title)
                            .font(.dsBodyMedium)
                            .foregroundStyle(.primary)
                        Text(subtitle)
                            .font(.dsCaption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    Spacer(minLength: 0)
                    Image(systemName: "arrow.up.right")
                        .font(DS.Icon.font(DS.Icon.sm))
                        .foregroundStyle(.secondary)
                }
                .padding(.vertical, DS.Spacing.s)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            if !last {
                Divider().overlay(DS.Palette.separator)
            }
        }
    }

    var statusLine: String {
        if !M.reachable { return "未连接内核" }
        return "已连接 · mihomo \(M.version)"
    }
    func field(_ l: String, text: Binding<String>, placeholder: String) -> some View {
        HStack {
            Text(l).font(.dsBody).foregroundColor(.secondary).frame(width: 50, alignment: .leading)
            TextField(placeholder, text: text).inputStyle()
        }
    }


    /// True when helper is installed but its version is below the expected version.
    private var helperNeedsUpdate: Bool { engine.helperNeedsUpdate }

    /// XPC-4：卸载会让 root 内核失去托管——TUN/网关开启时禁止卸载。
    private var uninstallBlocked: Bool {
        engine.isRoot && !helperNeedsUpdate && (M.tunOn || M.gatewayModeOn)
    }

    /// Install / uninstall / upgrade the privileged helper with progress + clear feedback.
    /// - Installed + outdated → upgrade (uninstall then reinstall, full cycle)
    /// - Installed + current  → uninstall
    /// - Not installed        → install
    private func toggleHelper() async {
        helperBusy = true
        defer { helperBusy = false }
        if engine.isRoot && helperNeedsUpdate {
            M.showToast("正在更新特权服务（v\(engine.helperVersion) → v\(EngineControl.kExpectedHelperVersion)）…")
            let upgraded = await engine.checkAndUpgradeHelperIfNeeded()
            guard upgraded else { M.showToast("更新失败或已取消", kind: .error); return }
            await M.reconnect()
            M.showToast("特权服务已更新 ✓", kind: .ok)
        } else if engine.isRoot {
            // XPC-4：TUN/网关开启时内核以 root 运行、由 Helper 托管。此时卸载
            // 会留下无主 root 内核（GUI 无法 signal 它），utun/路由/DNS/转发
            // 全部残留。拒绝并说明先关闭，而不是卸载后再补救。
            if M.tunOn || M.gatewayModeOn {
                M.showToast("TUN 或网关正在运行，请先关闭后再卸载特权服务", kind: .warn)
                return
            }
            M.showToast("正在请求授权卸载特权服务…")
            let ok = await engine.uninstallPrivileged()
            await M.reconnect()
            M.showToast(ok ? "特权辅助程序已卸载" : "卸载失败或已取消", kind: ok ? .ok : .error)
        } else {
            M.showToast("正在请求授权安装特权服务…")
            let ok = await engine.installPrivileged()
            guard ok else { M.showToast("安装失败或已取消", kind: .error); return }
            // installPrivileged osascript 成功即视为安装完成；连通状态由 pollStatus 异步更新
            engine.isRoot = true
            await waitForHelper()
            await M.reconnect()
            M.showToast("特权辅助程序已安装 ✓", kind: .ok)
        }
    }

    /// Poll verifyConnectivity up to 15s; return regardless (state updated async by pollStatus).
    private func waitForHelper() async {
        for _ in 0..<30 {
            if await XPCManager.shared.verifyConnectivity() { return }
            try? await Task.sleep(nanoseconds: 500_000_000)
        }
    }
}

// MARK: - Menu Bar

struct MenuBarPanel: View {
    @EnvironmentObject var M: AppModel
    @Environment(\.openWindow) private var openWindow
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// MBP-1：滚动区内容的真实布局高度，驱动 ScrollView 的显式 frame。
    /// 初值取中位（320），首帧后立即被 PreferenceKey 实测值替换。
    @State private var contentHeight: CGFloat = 320

    private struct MBPContentHeight: PreferenceKey {
        static var defaultValue: CGFloat = 0
        static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = max(value, nextValue()) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: DS.Spacing.s) {
            // Header + inline status (serves as toast surface when the main window is hidden)
            HStack(spacing: DS.Spacing.s) {
                Image(systemName: "bolt.fill").font(DS.Icon.font(DS.Icon.md)).foregroundColor(DS.Palette.accent)
                VStack(alignment: .leading, spacing: 1) {
                    Text("ClashHalo").font(.dsCardLabel)
                    if let toast = M.toast {
                        HStack(spacing: DS.Spacing.xs) {
                            Circle().fill(menuBarToastColor(toast.kind)).frame(width: 5, height: 5)
                            Text(toast.text)
                                .font(.dsBody)
                                .foregroundColor(.secondary)
                                .lineLimit(1)
                        }
                    } else {
                        let connecting = M.engine.isBusy && !M.reachable
                        HStack(spacing: DS.Spacing.xs) {
                            Circle()
                                .fill(M.reachable ? DS.Palette.ok : (connecting ? DS.Palette.warn : DS.Palette.error))
                                .frame(width: 5, height: 5)
                            Text(menuBarStatusText(connecting: connecting))
                                .font(.dsBody).foregroundColor(.secondary).lineLimit(1)
                        }
                    }
                }
                Spacer()
            }
            .padding(.horizontal, DS.Spacing.xs).padding(.top, DS.Spacing.xs)
            .animation(DS.Motion.resolve(DS.Motion.toast, reduce: reduceMotion), value: M.toast)

            // UI-12：中部包 ScrollView——20 组 + 10 配置时内容远超屏幕高度，
            // 旧实现没有滚动容器，底部「退出」键不可达。头部（toast 面）与
            // 底部动作行固定在滚动区外，任何内容长度下都可见可点。
            //
            // MBP-1（macOS 27 实测回归）：MenuBarExtra(.window) 的窗口尺寸协商
            // 对 ScrollView 不取 ideal 高度——面板坍缩成 header+footer 的
            // 110pt 空壳、中部 0 高（v1.5.0 a8c267a 引入滚动容器后出现；
            // v1.4.2 纯 VStack 无此路径；fixedSize 申报 ideal 高度实测无效，
            // 27.2.1 的协商压根不读它）。改为 PreferenceKey 显式测量内容高度
            // 驱动 ScrollView frame：短内容 = 原生 VStack 式自适应，
            // 超过 560 封顶转滚动；160 是测量失败时的地板值。
            ScrollView {
                VStack(alignment: .leading, spacing: DS.Spacing.s) {
            if !M.mcp.pendingApprovals.isEmpty {
                MCPApprovalBanner(mcp: M.mcp)
            }
            // Switches card
            card {
                switchRow("Proxy", icon: "globe",
                          isOn: Binding(
                            get: { M.systemProxyOn },
                            set: { newValue in
                                guard newValue != M.systemProxyOn else { return }
                                M.toggleSystemProxy()
                            }))
                switchRow("TUN", icon: "shield", accent: true,
                          isOn: Binding(
                            get: { M.tunOn },
                            set: { newValue in
                                guard newValue != M.tunOn else { return }
                                M.toggleTUN()
                            }))
                // Partial-coverage surfacing: the toggle reads on, but some
                // target network services stayed direct at the last
                // acceptance check (SystemProxyStatus). Traffic on those
                // uplinks bypasses mihomo even though the switch says on.
                if M.systemProxyStatus.mode == .partial {
                    let failed = M.systemProxyStatus.failedServices
                    Text(failed.isEmpty
                         ? "部分网络服务未配置代理（详情见内核日志）"
                         : "部分网络服务未配置代理：\(failed.joined(separator: "、"))")
                        .font(.dsCaption)
                        .foregroundColor(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }

            // Proxy card: mode · per-group node selectors · live rate · test
            card {
                DSSegmentedControl(selection: Binding(
                    get: { M.mode },
                    set: { M.setMode($0) }
                ), choices: [
                    DSChoice("规则", "rule"),
                    DSChoice("全局", "global"),
                    DSChoice("直连", "direct")
                ])

                if M.menuBarGroups {
                    let selectable = M.groups.filter { $0.selectable }
                    if selectable.isEmpty {
                        Text(M.reachable ? "无可选策略组" : "未连接内核")
                            .font(.dsBody).foregroundColor(.secondary)
                    } else {
                        VStack(spacing: 0) {
                            ForEach(Array(selectable.enumerated()), id: \.element.id) { idx, g in
                                groupSelector(g)
                                if idx < selectable.count - 1 { Divider().opacity(0.25) }
                            }
                        }
                    }
                }

                Divider().opacity(0.4)

                MenuBarRateRow(live: M.live)
                if M.menuBarGroups {
                    Button { M.testAll() } label: {
                        HStack(spacing: DS.Spacing.xs) {
                            Image(systemName: "bolt.fill").font(.dsBody)
                            Text("全部测速").font(.dsBody)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, DS.Spacing.s)
                        .background(RoundedRectangle(cornerRadius: DS.Radius.control, style: .continuous).fill(DS.Palette.fill))
                        .foregroundColor(DS.Palette.accent)
                    }.buttonStyle(.plain).disabled(M.groups.isEmpty)
                }
            }

            // Config card: profile list (tap to switch) + update subscriptions
            card {
                HStack {
                    Text("配置").font(.dsBodyMedium)
                    Spacer()
                    if M.store.profiles.contains(where: { $0.source == "remote" }) {
                        Button { M.updateAllSubscriptions() } label: {
                            HStack(spacing: DS.Spacing.xs) {
                                Image(systemName: "arrow.clockwise").font(.dsBody)
                                Text("更新订阅").font(.dsBody)
                            }.foregroundColor(DS.Palette.accent)
                        }.buttonStyle(.plain)
                    }
                }
                if M.store.profiles.isEmpty {
                    Text("无配置，请在「配置编辑」导入").font(.dsBody).foregroundColor(.secondary)
                } else {
                    VStack(spacing: 0) {
                        ForEach(Array(M.store.profiles.enumerated()), id: \.element.id) { idx, p in
                            profileRow(p)
                            if idx < M.store.profiles.count - 1 { Divider().opacity(0.25) }
                        }
                    }
                }
            }

            // Memory usage card
            card {
                MenuBarMemoryRow(live: M.live)
            }

            // Quick actions (pill tiles)
            HStack(spacing: DS.Spacing.s) {
                pill("复制命令", "terminal") { M.copyProxyCommand() }
                pill("重载", "arrow.clockwise") { M.reloadActiveConfig() }
                pill("清 DNS", "trash") { M.clearAllCache() }
            }
            // Navigation (pill tiles)
            HStack(spacing: DS.Spacing.s) {
                pill("仪表盘", "gauge") { go("dashboard") }
                pill("连接", "link") { go("connections") }
                pill("日志", "doc.plaintext.fill") { go("logs") }
                pill("目录", "folder") { M.openConfigDir() }
            }

            // Preferences card
            card {
                switchRow("开机自启动", icon: "power",
                          isOn: Binding(get: { M.launchAtLoginOn }, set: { M.setLaunchAtLogin($0) }))
                switchRow("显示 Dock 图标", icon: "dock.rectangle",
                          isOn: Binding(get: { M.showDock }, set: { M.setShowDock($0) }))
            }
                }
                .background(
                    GeometryReader { geo in
                        Color.clear.preference(key: MBPContentHeight.self, value: geo.size.height)
                    }
                )
            }
            .frame(height: min(max(contentHeight, 160), DS.Layout.menuBarPanelMaxHeight))
            .onPreferenceChange(MBPContentHeight.self) { h in
                if h > 0 { contentHeight = h }
            }

            Divider().overlay(DS.Palette.separator)
            // Action row — open the external Zashboard panel / quit
            HStack {
                Button { M.openZashboard() } label: {
                    HStack(spacing: DS.Spacing.xs) {
                        Image(systemName: "safari").font(DS.Icon.font(DS.Icon.sm))
                        Text("打开 Zashboard").font(.dsCardLabel)
                    }
                    .foregroundColor(M.reachable ? DS.Palette.accent : .secondary)
                }
                .buttonStyle(.plain)
                .disabled(!M.reachable)
                .help(M.reachable ? "在浏览器打开 Zashboard 面板" : "内核未运行")
                Spacer()
                Button { NSApplication.shared.terminate(nil) } label: {
                    Image(systemName: "power").font(DS.Icon.font(DS.Icon.sm)).foregroundColor(.secondary)
                }.buttonStyle(.plain).help("退出 ClashHalo")
            }
            .padding(.horizontal, DS.Spacing.xs)
            .frame(height: DS.Layout.controlHeight)
        }
        .padding(DS.Spacing.m)
        .frame(width: 300)
        .onAppear { M.isMenuBarVisible = true }
        .onDisappear { M.isMenuBarVisible = false }
    }

    /// Open the main window focused on a given route.
    private func go(_ route: String) {
        M.route = route
        M.activateApp()
        openWindow(id: "main")
    }

    private func menuBarToastColor(_ kind: ToastKind) -> Color {
        switch kind {
        case .info: return DS.Palette.info
        case .ok: return DS.Palette.ok
        case .warn: return DS.Palette.warn
        case .error: return DS.Palette.error
        }
    }

    /// Idle status line for the menu-bar header: reflects connection plus which
    /// forwarding modes are actually active, so the panel communicates state
    /// even when the custom menu-bar glyph can't (it's a 2-state template).
    private func menuBarStatusText(connecting: Bool) -> String {
        if connecting { return "连接中…" }
        guard M.reachable else { return "未连接" }
        var modes: [String] = []
        if M.tunOn { modes.append("TUN") }
        if M.systemProxyOn { modes.append("代理") }
        if M.gatewayModeOn { modes.append("网关") }
        return modes.isEmpty ? "已连接 · 空闲" : "已连接 · " + modes.joined(separator: " / ")
    }

    /// Rounded card container (Burrow-style elevated surface).
    @ViewBuilder
    private func card<C: View>(@ViewBuilder _ content: () -> C) -> some View {
        VStack(alignment: .leading, spacing: DS.Spacing.s) { content() }
            .padding(DS.Spacing.m)
            .frame(maxWidth: .infinity, alignment: .leading)
            .dsCardChrome()
    }

    /// One profile row: tap to activate; active = accent checkmark + primary text.
    private func profileRow(_ p: Profile) -> some View {
        let active = p.id == M.store.activeID
        return Button { M.selectForApply(p.id) } label: {
            HStack(spacing: DS.Spacing.s) {
                Image(systemName: active ? "checkmark.circle.fill" : "circle")
                    .font(.dsBody).foregroundColor(active ? DS.Palette.accent : .secondary)
                Image(systemName: p.source == "remote" ? "icloud.fill" : "doc.fill")
                    .font(.dsBody).foregroundColor(.secondary).frame(width: 14)
                Text(p.name).font(.dsBodyMedium).foregroundColor(active ? .primary : .secondary).lineLimit(1)
                Spacer()
            }
            .padding(.vertical, DS.Spacing.xs)
            .contentShape(Rectangle())
        }.buttonStyle(.plain)
    }

    /// One policy-group row: name on the left, a menu of its nodes on the right
    /// showing the current selection with a latency-coloured dot.
    private func groupSelector(_ g: ProxyGroup) -> some View {
        HStack(spacing: DS.Spacing.s) {
            Text(g.name).font(.dsBody).foregroundColor(.secondary).lineLimit(1)
            Spacer(minLength: DS.Spacing.s)
            DSMenuPicker(selection: Binding(
                get: { g.now },
                set: { M.select(group: g.id, name: $0) }
            ), choices: g.all.map { DSChoice($0, $0) })
            .frame(width: 180)
        }
        .padding(.vertical, DS.Spacing.xs)
    }

    /// Compact toggle row: status dot + icon + label + mini switch (DS-styled).
    /// When the engine is busy, the switch is disabled and a mini Progress is shown
    /// so menu-bar toggles match the sidebar's busy affordance.
    private func switchRow(_ label: String, icon: String, accent: Bool = false,
                           isOn: Binding<Bool>) -> some View {
        let busy = M.engine.isBusy
        return HStack(spacing: DS.Spacing.s) {
            Circle()
                .fill(isOn.wrappedValue ? (accent ? DS.Palette.accent : DS.Palette.ok) : Color.secondary.opacity(0.3))
                .frame(width: 6, height: 6)
            Image(systemName: icon).font(.dsBody)
                .foregroundColor(isOn.wrappedValue ? .primary : .secondary)
                .frame(width: 16)
            Text(label).font(.dsBodyMedium)
                .foregroundColor(busy ? .secondary : (isOn.wrappedValue ? .primary : .secondary))
            Spacer()
            if busy {
                ProgressView().dsMiniProgress()
            }
            DSCompactSwitch(isOn: isOn.wrappedValue,
                            onColor: accent ? DS.Palette.accent : DS.Palette.ok,
                            isEnabled: !busy,
                            accessibilityText: label) {
                isOn.wrappedValue.toggle()
            }
        }
    }

    /// Equal-width action tile: icon over caption. Uses the same solid surface +
    /// border as the cards (not a translucent fill) so every block reads identically
    /// over the menu-bar's vibrancy background.
    private func pill(_ label: String, _ icon: String, _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: DS.Spacing.xs) {
                Image(systemName: icon).font(.dsBody)
                Text(label).font(.dsBody)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, DS.Spacing.s)
            .dsControlChrome()
            .foregroundColor(.primary)
        }.buttonStyle(.plain)
    }
}

// MARK: - Shared empty state
//
// design.md §6.6：居中、弱图标、单行/两行说明，无插画。
// 调用方放在 chrome 下方的剩余区域即可；组件自身填满并垂直居中，
// 禁止再叠 padding.top / minHeight 魔术数，否则各页图标位置会漂移。

struct ContentUnavailable: View {
    let text: String
    let icon: String
    /// UI-6：不可达态给一条能走通的路（重试），而不是把「内核没连上」
    /// 画成「列表是空的」。可选，默认无动作，既有调用点不受影响。
    var actionTitle: String
    var action: (() -> Void)?

    init(_ text: String, _ icon: String, actionTitle: String = "重试", action: (() -> Void)? = nil) {
        self.text = text
        self.icon = icon
        self.actionTitle = actionTitle
        self.action = action
    }

    var body: some View {
        VStack(spacing: DS.Spacing.m) {
            Image(systemName: icon)
                .font(DS.Icon.font(DS.Icon.xl))
                .foregroundStyle(.secondary.opacity(0.45))
                .symbolRenderingMode(.hierarchical)
            Text(text)
                .font(.dsBody)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
            if let action {
                Button(actionTitle, action: action)
                    .dsButton()
            }
        }
        .padding(.horizontal, DS.Spacing.xxl)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
        // ScrollView 内无界高度时仍保持可扫描的最小占位，避免塌成一条
        .frame(minHeight: 240)
    }
}


#Preview("Settings") {
    GeneralPage().environmentObject(AppModel.shared)
        .frame(minWidth: 900, idealWidth: 1000, maxWidth: 1200, minHeight: 720, idealHeight: 800, maxHeight: 1000)
}

// MARK: - Menu-bar live telemetry
//
// Same reasoning as the dashboard's `TrafficLiveBody`: these observe
// `LiveMetrics` directly so a per-second traffic or memory tick redraws two
// labels instead of the whole menu-bar panel. Reading them through
// `@EnvironmentObject var M: AppModel` would not update at all — a nested
// ObservableObject does not notify the outer object's observers.

/// Down/up rate line in the menu-bar panel.
struct MenuBarRateRow: View {
    @ObservedObject var live: LiveMetrics

    var body: some View {
        HStack(spacing: DS.Spacing.s) {
            Label(fmtRate(Double(live.curDown)), systemImage: "arrow.down").font(.dsMono)
            Spacer()
            Label(fmtRate(Double(live.curUp)), systemImage: "arrow.up")
                .font(.dsMono).foregroundColor(.secondary)
        }
    }
}

/// Kernel / app memory pair in the menu-bar panel.
struct MenuBarMemoryRow: View {
    @ObservedObject var live: LiveMetrics

    var body: some View {
        HStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: DS.Spacing.xs) {
                    // P3：核心内存是中性数据，用 info；roleOray 是网络角色色，
                    // 挪用到这里属于语义漂移。
                    Image(systemName: "memorychip").font(.dsBody).foregroundColor(DS.Palette.info)
                    Text("核心内存").font(.dsBodyMedium).foregroundColor(.secondary)
                }
                Text(fmtBytes(Double(live.memory))).font(.dsCardLabel)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            Rectangle().fill(DS.Palette.separator).frame(width: 1, height: 24)
                .padding(.horizontal, DS.Spacing.m)

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: DS.Spacing.xs) {
                    Image(systemName: "app.dashed").font(.dsBody).foregroundColor(DS.Palette.warn)
                    Text("应用内存").font(.dsBodyMedium).foregroundColor(.secondary)
                }
                Text(String(format: "%.0f MB", live.appMemoryMB)).font(.dsCardLabel)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

// MARK: - Backup & restore (local + WebDAV)

struct BackupCard: View {
    @EnvironmentObject var M: AppModel
    @State private var pendingRestore: PendingBackup? = nil
    @State private var webdavURL = ""
    @State private var webdavUser = ""
    @State private var webdavPassword = ""
    @State private var webdavBusy = false
    @AppStorage("backup.autoIntervalMinutes") private var autoInterval = 0
    @State private var lastAutoBackup = Date.distantPast

    struct PendingBackup: Identifiable {
        let id = UUID()
        let bundle: BackupBundle
    }

    private let timer = Timer.publish(every: 60, on: .main, in: .common).autoconnect()

    var body: some View {
        Card(title: "备份与恢复", icon: "externaldrive") {
            VStack(alignment: .leading, spacing: DS.Spacing.m) {
                Text("备份包含配置、运行配置与少量界面偏好。文件含订阅凭据，请妥善保管；恢复前会先预览并从当前状态做一份快照。")
                    .font(.dsBody).foregroundColor(.secondary)
                HStack(spacing: DS.Spacing.s) {
                    Button { exportLocal() } label: { Label("导出备份", systemImage: "square.and.arrow.up") }
                        .dsButton(.prominent)
                    Button { importLocal() } label: { Label("导入并预览", systemImage: "square.and.arrow.down") }
                        .dsButton()
                    Button { exportDiagnostics() } label: { Label("导出诊断包", systemImage: "stethoscope") }
                        .dsButton()
                    if let latest = BackupService.listAutoBackups().first {
                        Button { loadForPreview(latest) } label: { Label("恢复最近自动备份", systemImage: "clock.arrow.circlepath") }
                            .dsButton()
                    }
                    Spacer(minLength: 0)
                }

                Divider().overlay(DS.Palette.separator)

                HStack(spacing: DS.Spacing.s) {
                    Text("自动本地备份").font(.dsBody)
                    Spacer()
                    DSMenuPicker(selection: $autoInterval, choices: [
                        DSChoice("关闭", 0), DSChoice("每小时", 60), DSChoice("每 6 小时", 360),
                        DSChoice("每天", 1440)
                    ]).frame(width: 140)
                }

                Divider().overlay(DS.Palette.separator)

                Text("WebDAV（仅支持 HTTPS）").font(.dsBodyMedium)
                TextField("https://dav.example.com/ClashHalo/", text: $webdavURL)
                    .inputStyle().font(.dsMono)
                HStack(spacing: DS.Spacing.s) {
                    TextField("用户名", text: $webdavUser).inputStyle().font(.dsMono)
                    SecureField("密码 / 应用专用密码", text: $webdavPassword).inputStyle().font(.dsMono)
                }
                HStack(spacing: DS.Spacing.s) {
                    Button { uploadWebDAV() } label: { Label("上传到 WebDAV", systemImage: "icloud.and.arrow.up") }
                        .dsButton()
                    Button { downloadWebDAV() } label: { Label("从 WebDAV 预览", systemImage: "icloud.and.arrow.down") }
                        .dsButton()
                    if webdavBusy { ProgressView().controlSize(.small) }
                }
                .disabled(webdavBusy)
            }
        }
        .onReceive(timer) { now in
            guard autoInterval > 0, !webdavBusy,
                  now.timeIntervalSince(lastAutoBackup) >= TimeInterval(autoInterval * 60) else { return }
            lastAutoBackup = now
            do {
                _ = try BackupService.writeAutoBackup(makeBundle())
                M.logKernel("自动本地备份完成")
            } catch {
                M.logKernel("自动本地备份失败：\(error.localizedDescription)")
            }
        }
        .sheet(item: $pendingRestore) { item in
            BackupPreviewSheet(bundle: item.bundle,
                               onCancel: { pendingRestore = nil },
                               onConfirm: { restore(item.bundle); pendingRestore = nil })
        }
    }

    private func makeBundle() -> BackupBundle {
        let profiles = M.store.profiles.map { p in
            BackupProfile(id: p.id, name: p.name, source: p.source, url: p.url,
                          importedAt: p.importedAt, updatedAt: p.updatedAt,
                          isApplied: p.isApplied, appliedHash: p.appliedHash,
                          content: M.store.content(p.id))
        }
        var prefs: [String: String] = [:]
        for key in BackupService.preferenceKeys {
            if let value = UserDefaults.standard.object(forKey: key) {
                prefs[key] = "\(value)"
            }
        }
        let running = try? String(contentsOfFile: M.engine.configFilePath, encoding: .utf8)
        return BackupBundle(appVersion: ContentView.appVersion, profiles: profiles,
                            activeProfileID: M.store.activeID, runningConfig: running,
                            preferences: prefs)
    }

    private func exportLocal() {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "ClashHalo-\(BackupService.fileExtension)"
        panel.allowedContentTypes = [.json]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try BackupService.write(makeBundle(), to: url)
            M.showToast("备份已导出", kind: .ok)
        } catch {
            M.showToast("导出失败：\(error.localizedDescription)", kind: .error)
        }
    }

    private func importLocal() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.json]
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        loadForPreview(url)
    }

    private func loadForPreview(_ url: URL) {
        do {
            let bundle = try BackupService.read(from: url)
            pendingRestore = PendingBackup(bundle: bundle)
        } catch {
            M.showToast("无法读取备份：\(error.localizedDescription)", kind: .error)
        }
    }

    private func exportDiagnostics() {
        let appLog = (try? String(contentsOfFile: NSHomeDirectory() + "/Library/Logs/ClashHalo/app.log", encoding: .utf8)) ?? ""
        let kernelLog = (try? String(contentsOfFile: EngineControl.rootKernelLogPath, encoding: .utf8)) ?? ""
        let configText = try? String(contentsOfFile: M.engine.configFilePath, encoding: .utf8)
        let text = DiagnosticPackage.build(
            appVersion: ContentView.appVersion,
            helperVersion: M.engine.helperVersion,
            helperInstalled: M.engine.isRoot,
            reachable: M.reachable,
            engineVersion: M.version,
            tunOn: M.tunOn,
            proxyOn: M.systemProxyOn,
            gatewayOn: M.gatewayModeOn,
            profileCount: M.store.profiles.count,
            nodeCount: M.nodes.count,
            ruleCount: M.rules.count,
            configText: configText,
            appLog: appLog,
            kernelLog: kernelLog
        )
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "ClashHalo-diagnostic.txt"
        panel.allowedContentTypes = [.plainText]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try text.write(to: url, atomically: true, encoding: .utf8)
            M.showToast("诊断包已导出（已脱敏）", kind: .ok)
        } catch {
            M.showToast("诊断包导出失败：\(error.localizedDescription)", kind: .error)
        }
    }

    private func restore(_ bundle: BackupBundle) {
        guard M.store.restoreBackup(bundle) else {
            M.showToast("恢复失败：无法写入配置", kind: .error)
            return
        }
        for (key, value) in bundle.preferences {
            if value == "true" || value == "false" {
                UserDefaults.standard.set(value == "true", forKey: key)
            } else if let double = Double(value) {
                UserDefaults.standard.set(double, forKey: key)
            } else {
                UserDefaults.standard.set(value, forKey: key)
            }
        }
        M.logKernel("已从备份恢复：\(bundle.profiles.count) 个配置")
        Task {
            await M.refreshConfigs()
            M.reloadActiveConfig()
        }
        M.showToast("备份已恢复，正在重载配置", kind: .ok)
    }

    private func webDAVTarget() -> URL? {
        guard let base = URL(string: webdavURL.trimmingCharacters(in: .whitespacesAndNewlines)) else { return nil }
        return base.hasDirectoryPath ? base.appendingPathComponent(BackupService.fileExtension)
                                     : base.deletingLastPathComponent().appendingPathComponent(BackupService.fileExtension)
    }

    private func uploadWebDAV() {
        guard let url = webDAVTarget() else { M.showToast("WebDAV 地址无效", kind: .error); return }
        do {
            let data = try BackupService.encode(makeBundle())
            let req = try BackupService.webDAVRequest(url: url, method: "PUT", username: webdavUser,
                                                      password: webdavPassword, body: data)
            webdavBusy = true
            Task {
                defer { Task { @MainActor in webdavBusy = false } }
                do {
                    let (_, resp) = try await URLSession(configuration: .ephemeral).data(for: req)
                    if let h = resp as? HTTPURLResponse, !(200..<300).contains(h.statusCode) {
                        throw BackupError.http(h.statusCode)
                    }
                    await MainActor.run { M.showToast("WebDAV 备份已上传", kind: .ok) }
                } catch {
                    await MainActor.run { M.showToast("WebDAV 上传失败：\(error.localizedDescription)", kind: .error) }
                }
            }
        } catch {
            M.showToast("WebDAV 配置错误：\(error.localizedDescription)", kind: .error)
        }
    }

    private func downloadWebDAV() {
        guard let url = webDAVTarget() else { M.showToast("WebDAV 地址无效", kind: .error); return }
        do {
            let req = try BackupService.webDAVRequest(url: url, method: "GET", username: webdavUser,
                                                      password: webdavPassword)
            webdavBusy = true
            Task {
                defer { Task { @MainActor in webdavBusy = false } }
                do {
                    let (data, resp) = try await URLSession(configuration: .ephemeral).data(for: req)
                    if let h = resp as? HTTPURLResponse, !(200..<300).contains(h.statusCode) {
                        throw BackupError.http(h.statusCode)
                    }
                    let bundle = try BackupService.decode(data)
                    await MainActor.run { pendingRestore = PendingBackup(bundle: bundle) }
                } catch {
                    await MainActor.run { M.showToast("WebDAV 下载失败：\(error.localizedDescription)", kind: .error) }
                }
            }
        } catch {
            M.showToast("WebDAV 配置错误：\(error.localizedDescription)", kind: .error)
        }
    }
}

struct BackupPreviewSheet: View {
    let bundle: BackupBundle
    let onCancel: () -> Void
    let onConfirm: () -> Void

    var body: some View {
        let p = BackupService.preview(of: bundle)
        VStack(alignment: .leading, spacing: DS.Spacing.l) {
            Text("恢复备份预览").font(.dsCardLabel)
            VStack(alignment: .leading, spacing: DS.Spacing.s) {
                previewRow("创建时间", p.createdAt.formatted(date: .abbreviated, time: .shortened))
                previewRow("应用版本", p.appVersion)
                previewRow("配置数量", "\(p.profileCount)")
                previewRow("当前配置", p.activeProfileName ?? "—")
                previewRow("运行配置", fmtBytes(Double(p.runningConfigBytes)))
                previewRow("偏好项", "\(p.preferenceCount)")
                previewRow("覆盖层", p.hasOverrides ? "包含" : "无")
            }
            Text("确认后会先快照当前 profiles 与 manifest，再覆盖本地配置并重载内核。")
                .font(.dsBody).foregroundColor(.secondary)
            HStack {
                Spacer()
                Button("取消", action: onCancel).dsButton()
                Button("确认恢复", action: onConfirm).dsButton(.prominent)
            }
        }
        .padding(DS.Spacing.xl)
        .frame(width: 420)
    }

    private func previewRow(_ label: String, _ value: String) -> some View {
        HStack {
            Text(label).font(.dsBody).foregroundColor(.secondary)
            Spacer()
            Text(value).font(.dsMono)
        }
    }
}
