import SwiftUI

struct ContentView: View {
    @EnvironmentObject var M: AppModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    struct Tab { let id, label, icon: String }

    private let monitorTabs: [Tab] = [
        .init(id: "dashboard",   label: "仪表盘",   icon: "gauge.with.dots.needle.67percent"),
        .init(id: "connections", label: "连接",     icon: "link"),
        .init(id: "logs",        label: "日志",     icon: "doc.text"),
    ]
    private let proxyTabs: [Tab] = [
        .init(id: "proxies", label: "代理节点", icon: "diamond"),
        .init(id: "rules",   label: "规则",     icon: "list.bullet.rectangle"),
        .init(id: "subscriptions", label: "订阅", icon: "icloud.and.arrow.down"),
    ]
    private let configTabs: [Tab] = [
        .init(id: "config",  label: "配置", icon: "slider.horizontal.3"),
        .init(id: "network", label: "网络", icon: "network"),
        .init(id: "map",     label: "网络拓扑", icon: "point.3.connected.trianglepath.dotted"),
        .init(id: "general", label: "设置", icon: "gearshape"),
    ]

    static let appVersion = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "—"
    static let appBuild = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "0"

    var body: some View {
        NavigationSplitView {
            sidebar.navigationSplitViewColumnWidth(min: DS.Layout.sidebarMin, ideal: DS.Layout.sidebarIdeal, max: DS.Layout.sidebarMax)
        } detail: { detail }
        .tint(DS.Palette.accent)
        // 负责拦截窗口关闭：⌘W 只收起窗口、不退出应用。
        .background(MainWindowCloseGuard())
        .overlay(alignment: .topTrailing) {
            MCPApprovalOverlay(mcp: M.mcp)
        }
        .sheet(isPresented: $M.commandPaletteVisible) {
            CommandPaletteView()
                .environmentObject(M)
        }
        .onAppear { M.isMainWindowVisible = true }
        .onDisappear { M.isMainWindowVisible = false }
        // macOS 最小化不触发 onDisappear，需单独监听窗口通知
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didMiniaturizeNotification)) { _ in
            M.isMainWindowVisible = false
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didDeminiaturizeNotification)) { _ in
            M.isMainWindowVisible = true
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { note in
            // 只认主窗口：菜单栏面板、授权提示、打开/保存面板都是 NSPanel，它们
            // 成为 key 不代表主窗口可见。这里不判断内核是否可达，内核不可达时
            // 重开主窗口也必须让前台轮询恢复。
            guard let window = note.object as? NSWindow, !(window is NSPanel) else { return }
            M.isMainWindowVisible = true
        }
    }

    // MARK: Sidebar
    //
    // 不用系统 List(.sidebar)：它会叠加 2–4pt 系统内边距，footer 无法与导航对齐。

    private var sidebar: some View {
        VStack(spacing: 0) {
            appHeader
            Divider().overlay(DS.Palette.separator)

            ScrollView {
                VStack(alignment: .leading, spacing: DS.Layout.navRowSpacing) {
                    sidebarSection("监控", tabs: monitorTabs, first: true)
                    sidebarSection("代理", tabs: proxyTabs)
                    sidebarSection("配置", tabs: configTabs)
                }
                .padding(.horizontal, DS.Layout.pageContentInset)
                .padding(.bottom, DS.Spacing.s)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(minHeight: 0)

            Divider().overlay(DS.Palette.separator)
            statusFooter
        }
        .background(DS.Palette.sidebarBg)
    }

    @ViewBuilder
    private func sidebarSection(_ title: String, tabs: [Tab], first: Bool = false) -> some View {
        Text(title)
            .font(.dsCaption)
            .fontWeight(.semibold)
            .foregroundStyle(.secondary)
            .textCase(nil)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.top, first ? DS.Layout.sidebarSectionTop : DS.Spacing.l)
            .padding(.bottom, DS.Spacing.xs)
            .padding(.leading, DS.Spacing.s)

        ForEach(tabs, id: \.id) { t in
            sidebarNavRow(t)
        }
    }

    private func sidebarNavRow(_ t: Tab) -> some View {
        let selected = M.route == t.id
        return Button {
            M.route = t.id
        } label: {
            HStack(spacing: DS.Spacing.s) {
                sidebarIcon(t.icon)
                    .foregroundStyle(selected ? Color.primary : Color.primary.opacity(0.78))
                Text(t.label)
                    .font(selected ? .dsBodySemibold : .dsBodyMedium)
                    .foregroundStyle(selected ? Color.primary : Color.primary.opacity(0.78))
                    .lineLimit(1)
                Spacer(minLength: 0)
            }
            .padding(.vertical, DS.Layout.sidebarRowVInset)
            .padding(.horizontal, DS.Spacing.s)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: DS.Radius.control, style: .continuous)
                    .fill(selected ? DS.Palette.segSelected : Color.clear)
            )
            .contentShape(RoundedRectangle(cornerRadius: DS.Radius.control, style: .continuous))
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func sidebarIcon(_ name: String) -> some View {
        Image(systemName: name)
            .font(DS.Icon.font(DS.Icon.md, weight: .medium))
            .symbolRenderingMode(.monochrome)
            .frame(width: DS.Icon.lg, height: DS.Icon.lg, alignment: .center)
            .contentShape(Rectangle())
    }

    private var appHeader: some View {
        HStack(spacing: DS.Spacing.m) {
            Image(nsImage: NSApp.applicationIconImage ?? NSImage())
                .resizable()
                .interpolation(.high)
                .frame(width: DS.Layout.controlHeight, height: DS.Layout.controlHeight)
                .clipShape(RoundedRectangle(cornerRadius: DS.Radius.control, style: .continuous))

            VStack(alignment: .leading, spacing: 1) {
                Text("ClashHalo")
                    .font(.dsLabelBold)
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                Text("v\(Self.appVersion) · \(Self.appBuild)")
                    .font(.dsCaption)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                    .lineLimit(1)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, DS.Layout.pageContentInset)
        .frame(height: DS.Layout.chromeHeight, alignment: .center)
        .frame(maxWidth: .infinity, alignment: .leading)
        .layoutPriority(1)
        .background(DS.Palette.sidebarBg)
    }

    private var statusFooter: some View {
        VStack(alignment: .leading, spacing: DS.Layout.navRowSpacing) {
            if M.engine.helperNeedsUpdate {
                Button { M.route = "general" } label: {
                    SidebarStatusRow(
                        icon: "exclamationmark.shield",
                        iconTint: DS.Palette.warn,
                        title: "特权服务待更新",
                        titleTint: Color.primary
                    ) {
                        Image(systemName: "chevron.right").font(.dsCaption).foregroundStyle(.secondary)
                    }
                    .background(
                        RoundedRectangle(cornerRadius: DS.Radius.control, style: .continuous)
                            .fill(DS.Palette.warn.opacity(0.12))
                    )
                    .contentShape(RoundedRectangle(cornerRadius: DS.Radius.control, style: .continuous))
                }
                .buttonStyle(.plain)
                .accessibilityLabel("特权服务待更新，点击前往权限设置")
            }

            statusToggle(
                "Proxy",
                icon: "globe",
                isOn: Binding(
                    get: { M.systemProxyOn },
                    set: { newValue in
                        guard newValue != M.systemProxyOn else { return }
                        M.toggleSystemProxy()
                    }
                ),
                onColor: DS.Palette.ok
            )
            statusToggle(
                "TUN",
                icon: "shield",
                isOn: Binding(
                    get: { M.tunOn },
                    set: { newValue in
                        guard newValue != M.tunOn else { return }
                        M.toggleTUN()
                    }
                ),
                onColor: DS.Palette.accent
            )

            SidebarStatusRow(
                dotColor: M.reachable ? DS.Palette.ok : (M.engine.isBusy ? DS.Palette.warn : DS.Palette.error),
                title: "内核",
                titleTint: .secondary
            ) {
                Text(M.reachable ? (M.version.isEmpty || M.version == "?" ? "—" : M.version)
                                 : (M.engine.isBusy ? "连接中…" : "未连接"))
                    .font(M.reachable ? .dsMono : .dsBody)
                    .foregroundStyle(M.reachable ? .primary : .secondary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
            }
        }
        .padding(.horizontal, DS.Layout.pageContentInset)
        .padding(.top, DS.Spacing.m)
        .padding(.bottom, DS.Layout.contentBottomInset)
        .layoutPriority(1)
        .background(DS.Palette.sidebarBg)
    }

    private func statusToggle(_ label: String, icon: String, isOn: Binding<Bool>, onColor: Color) -> some View {
        let busy = M.engine.isBusy
        return SidebarStatusRow(
            icon: icon,
            iconTint: isOn.wrappedValue ? onColor : .secondary,
            title: label,
            titleTint: busy ? .secondary : (isOn.wrappedValue ? .primary : .secondary)
        ) {
            if busy {
                ProgressView().dsMiniProgress()
            }
            DSCompactSwitch(isOn: isOn.wrappedValue, onColor: onColor,
                            isEnabled: !busy, accessibilityText: label) {
                isOn.wrappedValue.toggle()
            }
        }
    }

    // MARK: Detail

    private var detail: some View {
        VStack(spacing: 0) {
            Group {
                switch M.route {
                case "connections": ConnectionsPage()
                case "proxies": ProxiesPage()
                case "rules": RulesPage()
                case "subscriptions": SubscriptionsPage()
                case "config": ConfigPage()
                case "logs": LogsPage()
                case "general": GeneralPage()
                case "network": NetworkHubPage()
                case "map": SdwanPage()

                default: DashboardPage()
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .background(DS.Palette.windowBg)
        .overlay(alignment: .bottom) {
            VStack(spacing: DS.Spacing.s) {
                if M.engine.isBusy, let step = M.engine.busyStep {
                    busyBanner(step)
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                }
                if let t = M.toast {
                    toastBanner(t)
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                }
            }
            .padding(.bottom, DS.Spacing.xxl)
        }
        .animation(DS.Motion.resolve(DS.Motion.toast, reduce: reduceMotion), value: M.toast)
        .animation(DS.Motion.resolve(DS.Motion.toast, reduce: reduceMotion), value: M.engine.busyStep)
        .animation(DS.Motion.resolve(DS.Motion.toast, reduce: reduceMotion), value: M.engine.isBusy)
    }

    private func busyBanner(_ text: String) -> some View {
        HStack(spacing: DS.Spacing.s) {
            EmptyView().dsMiniProgress()
            Text(text)
                .font(.dsBody)
                .foregroundStyle(.primary)
                .lineLimit(1)
        }
        .padding(.horizontal, DS.Spacing.l)
        .padding(.vertical, DS.Spacing.s)
        .background(Capsule(style: .continuous).fill(DS.Palette.overlayBg))
        .overlay(Capsule(style: .continuous).strokeBorder(DS.Palette.accent.opacity(0.45), lineWidth: 1))
        .clipShape(Capsule(style: .continuous))
        .shadow(color: DS.Palette.overlayShadow, radius: 12, x: 0, y: 4)
    }

    private func toastBanner(_ t: ToastPayload) -> some View {
        let accent: Color = {
            switch t.kind {
            case .info: return DS.Palette.info
            case .ok: return DS.Palette.ok
            case .warn: return DS.Palette.warn
            case .error: return DS.Palette.error
            }
        }()
        let icon: String = {
            switch t.kind {
            case .info: return "info.circle.fill"
            case .ok: return "checkmark.circle.fill"
            case .warn: return "exclamationmark.triangle.fill"
            case .error: return "xmark.octagon.fill"
            }
        }()
        return HStack(spacing: DS.Spacing.s) {
            Image(systemName: icon)
                .font(DS.Icon.font(DS.Icon.sm, weight: .semibold))
                .foregroundStyle(accent)
            Text(t.text)
                .font(.dsBody)
                .foregroundStyle(.primary)
                .lineLimit(2)
        }
        .padding(.horizontal, DS.Spacing.l)
        .padding(.vertical, DS.Spacing.s)
        .background(Capsule(style: .continuous).fill(DS.Palette.overlayBg))
        .overlay(Capsule(style: .continuous).strokeBorder(DS.Palette.overlayBorder, lineWidth: 1))
        .clipShape(Capsule(style: .continuous))
        .shadow(color: DS.Palette.overlayShadow, radius: 16, x: 0, y: 6)
    }
}

// MARK: - Components

/// Page top bar — the single chrome contract for every page. 高度与侧栏
/// `appHeader` 一致，不要在页面里另写顶栏。
struct PageToolbar<Leading: View, Actions: View>: View {
    var title: String?
    @ViewBuilder var leading: () -> Leading
    @ViewBuilder var actions: () -> Actions

    init(title: String? = nil,
         @ViewBuilder leading: @escaping () -> Leading,
         @ViewBuilder actions: @escaping () -> Actions) {
        self.title = title
        self.leading = leading
        self.actions = actions
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: DS.Spacing.m) {
                if let title, !title.isEmpty {
                    Text(title)
                        .font(.dsPageTitle)
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                }
                leading()
                Spacer(minLength: 0)
                HStack(spacing: DS.Spacing.s) {
                    actions()
                }
                .fixedSize(horizontal: true, vertical: false)
            }
            .padding(.horizontal, DS.Layout.pageContentInset)
            .frame(height: DS.Layout.chromeHeight, alignment: .center)
            .frame(maxWidth: .infinity)
            .clipped()
            .background(DS.Palette.chromeBg)

            Divider().overlay(DS.Palette.separator)
        }
    }
}

/// Single source for every sidebar footer row (Proxy / TUN / Kernel / Helper banner).
struct SidebarStatusRow<Trailing: View>: View {
    var icon: String? = nil
    var dotColor: Color? = nil
    var iconTint: Color = .secondary
    let title: String
    var titleTint: Color = .secondary
    @ViewBuilder var trailing: () -> Trailing

    init(icon: String, iconTint: Color = .secondary, title: String, titleTint: Color = .secondary,
         @ViewBuilder trailing: @escaping () -> Trailing) {
        self.icon = icon
        self.dotColor = nil
        self.iconTint = iconTint
        self.title = title
        self.titleTint = titleTint
        self.trailing = trailing
    }

    init(dotColor: Color, title: String, titleTint: Color = .secondary,
         @ViewBuilder trailing: @escaping () -> Trailing) {
        self.icon = nil
        self.dotColor = dotColor
        self.iconTint = .secondary
        self.title = title
        self.titleTint = titleTint
        self.trailing = trailing
    }

    var body: some View {
        HStack(spacing: DS.Spacing.s) {
            if let icon {
                Image(systemName: icon)
                    .font(DS.Icon.font(DS.Icon.md, weight: .medium))
                    .symbolRenderingMode(.monochrome)
                    .foregroundStyle(iconTint)
                    .frame(width: DS.Icon.lg, height: DS.Icon.lg, alignment: .center)
            } else if let dotColor {
                Circle()
                    .fill(dotColor)
                    .frame(width: 6, height: 6)
                    .frame(width: DS.Icon.lg, height: DS.Icon.lg, alignment: .center)
            }
            Text(title)
                .font(.dsBodyMedium)
                .foregroundStyle(titleTint)
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
            Spacer(minLength: DS.Spacing.s)
            trailing()
        }
        .frame(height: DS.Layout.sidebarStatusRowHeight)
        .padding(.horizontal, DS.Spacing.s)
    }
}

extension PageToolbar where Leading == EmptyView {
    /// 尾随闭包永远表示 actions，避免与页内控件槽产生重载歧义。
    init(title: String? = nil, @ViewBuilder actions: @escaping () -> Actions) {
        self.init(title: title, leading: { EmptyView() }, actions: actions)
    }
}

// MARK: - Reusable card container

struct Card<Content: View, Actions: View>: View {
    var title: String?
    var icon: String?
    var pad: Bool
    /// 内容型卡片必须用 false：`maxHeight: .infinity` + 内部 Spacer 会把它拉到
    /// 整窗高，在满高容器里把内容顶出视口。
    var fillHeight: Bool
    @ViewBuilder var actions: () -> Actions
    @ViewBuilder var content: () -> Content

    init(title: String? = nil, icon: String? = nil, pad: Bool = true, fillHeight: Bool = true, @ViewBuilder actions: @escaping () -> Actions, @ViewBuilder content: @escaping () -> Content) {
        self.title = title
        self.icon = icon
        self.pad = pad
        self.fillHeight = fillHeight
        self.actions = actions
        self.content = content
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if title != nil || Actions.self != EmptyView.self {
                HStack(spacing: DS.Spacing.s) {
                    if let title {
                        if let icon {
                            Image(systemName: icon)
                                .font(.dsBody)
                                .foregroundColor(.secondary)
                        }
                        Text(title).font(.dsCardLabel).foregroundColor(.primary)
                    }
                    Spacer(minLength: 0)
                    actions()
                }
                .padding(.horizontal, DS.Spacing.l)
                .padding(.top, DS.Spacing.m)
                .padding(.bottom, DS.Spacing.s)
            }
            content()
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, pad ? DS.Spacing.l : 0)
                .padding(.bottom, pad ? DS.Spacing.l : 0)
                .padding(.top, (title == nil && pad) ? DS.Spacing.l : 0)
            if fillHeight { Spacer(minLength: 0) }
        }
        .frame(maxWidth: .infinity, maxHeight: fillHeight ? .infinity : nil, alignment: .topLeading)
        .clipped()
        .dsCardChrome()
    }
}

extension Card where Actions == EmptyView {
    init(title: String? = nil, icon: String? = nil, pad: Bool = true, fillHeight: Bool = true, @ViewBuilder content: @escaping () -> Content) {
        self.init(title: title, icon: icon, pad: pad, fillHeight: fillHeight, actions: { EmptyView() }, content: content)
    }
}

// MARK: - Command palette (⌘K)

struct CommandPaletteView: View {
    @EnvironmentObject var M: AppModel
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""
    @FocusState private var searchFocused: Bool

    private struct Item: Identifiable {
        let id: String
        let title: String
        let subtitle: String
        let icon: String
        let run: () -> Void
    }

    private static let pages: [(id: String, title: String, icon: String)] = [
        ("dashboard", "仪表盘", "gauge.with.dots.needle.67percent"),
        ("connections", "连接", "link"),
        ("logs", "日志", "doc.text"),
        ("proxies", "代理节点", "diamond"),
        ("rules", "规则", "list.bullet.rectangle"),
        ("subscriptions", "订阅", "icloud.and.arrow.down"),
        ("config", "配置", "slider.horizontal.3"),
        ("network", "网络", "network"),
        ("map", "网络拓扑", "point.3.connected.trianglepath.dotted"),
        ("general", "设置", "gearshape")
    ]

    private var items: [Item] {
        var out: [Item] = []
        for page in Self.pages {
            out.append(Item(id: "page:\(page.id)", title: page.title, subtitle: "页面", icon: page.icon) {
                M.route = page.id
                dismiss()
            })
        }
        for profile in M.store.profiles {
            out.append(Item(id: "profile:\(profile.id)", title: profile.name,
                            subtitle: profile.id == M.store.activeID ? "配置 · 当前" : "配置", icon: "doc.on.doc") {
                M.activateProfile(profile.id)
                M.route = "config"
                dismiss()
            })
        }
        for (group, node) in M.nodes {
            let name = node.name
            let targetGroup = M.groups.first(where: { $0.selectable && $0.all.contains(name) })?.id ?? group
            out.append(Item(id: "node:\(group):\(name)", title: name,
                            subtitle: "节点 · \(node.type)", icon: "diamond") {
                M.select(group: targetGroup, name: name)
                M.route = "proxies"
                dismiss()
            })
        }
        out.append(contentsOf: [
            Item(id: "action:proxy", title: M.systemProxyOn ? "关闭系统代理" : "开启系统代理",
                 subtitle: "动作", icon: "globe") { M.toggleSystemProxy(); dismiss() },
            Item(id: "action:tun", title: M.tunOn ? "关闭 TUN" : "开启 TUN",
                 subtitle: "动作", icon: "shield") { M.toggleTUN(); dismiss() },
            Item(id: "action:reload", title: "重载配置", subtitle: "动作", icon: "arrow.clockwise") {
                M.reloadActiveConfig(); dismiss()
            },
            Item(id: "action:reconnect", title: "重新连接内核", subtitle: "动作", icon: "arrow.triangle.2.circlepath") {
                Task { await M.reconnect() }; dismiss()
            }
        ])
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return out }
        return out.filter { $0.title.lowercased().contains(q) || $0.subtitle.lowercased().contains(q) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: DS.Spacing.m) {
            DSSearchField("搜索页面、配置、节点或动作…", text: $query, maxWidth: nil, focus: $searchFocused)

            if items.isEmpty {
                ContentUnavailable("没有匹配项", "magnifyingglass")
                    .frame(maxWidth: .infinity, minHeight: 180)
            } else {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(items) { item in
                            Button { item.run() } label: {
                                HStack(spacing: DS.Spacing.m) {
                                    Image(systemName: item.icon)
                                        .font(.dsBody)
                                        .foregroundColor(DS.Palette.accent)
                                        .frame(width: DS.Icon.lg)
                                    Text(item.title).font(.dsBody).lineLimit(1)
                                    Spacer(minLength: DS.Spacing.s)
                                    Text(item.subtitle).font(.dsCaption).foregroundColor(.secondary).lineLimit(1)
                                }
                                .padding(.horizontal, DS.Spacing.m)
                                .padding(.vertical, DS.Spacing.s)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            Divider().overlay(DS.Palette.separator)
                        }
                    }
                }
            }
        }
        .padding(DS.Spacing.l)
        .frame(width: 560, height: 420)
        .dsOverlayChrome(radius: DS.Radius.panel)
        .onAppear { searchFocused = true }
    }
}
