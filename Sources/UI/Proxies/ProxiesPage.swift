import SwiftUI
import AppKit

// MARK: - Proxies

struct ProxiesPage: View {
    @EnvironmentObject var M: AppModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var collapsed: Set<String> = []
    @AppStorage("proxies.displayMode") private var displayMode = "list" // list | grid
    @State private var query = ""
    @State private var filter: ProxyFilter = .all
    @State private var sort: ProxySort = .config
    @AppStorage("proxies.favorites") private var favoritesJSON = ""

    private enum ProxyFilter: String, CaseIterable {
        case all, available, lowLatency, timeout, favorites
        var label: String {
            switch self {
            case .all: return "全部"
            case .available: return "可用"
            case .lowLatency: return "低延迟"
            case .timeout: return "超时"
            case .favorites: return "收藏"
            }
        }
    }

    private enum ProxySort: String, CaseIterable {
        case config, delay, name
        var label: String {
            switch self {
            case .config: return "配置顺序"
            case .delay: return "延迟"
            case .name: return "名称"
            }
        }
    }

    private var favorites: Set<String> {
        guard let data = favoritesJSON.data(using: .utf8),
              let list = try? JSONDecoder().decode([String].self, from: data) else { return [] }
        return Set(list)
    }

    private func toggleFavorite(_ name: String) {
        var set = favorites
        if set.contains(name) { set.remove(name) } else { set.insert(name) }
        if let data = try? JSONEncoder().encode(Array(set).sorted()),
           let text = String(data: data, encoding: .utf8) {
            favoritesJSON = text
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            PageToolbar(title: "代理节点") {
                DSSearchField("搜索节点或策略组", text: $query, maxWidth: 150)
                    .frame(height: DS.Layout.controlHeight)

                DSMenuPicker(selection: $filter, choices: ProxyFilter.allCases.map {
                    DSChoice($0.label, $0)
                })
                .frame(width: 80, height: DS.Layout.controlHeight)

                DSMenuPicker(selection: $sort, choices: ProxySort.allCases.map {
                    DSChoice($0.label, $0)
                })
                .frame(width: 100, height: DS.Layout.controlHeight)

                DSSegmentedControl(selection: $displayMode, choices: [
                    DSChoice("", "list", systemImage: "list.bullet"),
                    DSChoice("", "grid", systemImage: "square.grid.2x2")
                ])
                .frame(width: 64, height: DS.Layout.controlHeight)

                if displayMode == "list" {
                    Button {
                        collapsed = collapsed.count == M.groups.count ? [] : Set(M.groups.map(\.id))
                    } label: { Label(collapsed.count == M.groups.count ? "展开" : "折叠", systemImage: "rectangle.expand.vertical") }
                    .dsButton()
                    .frame(height: DS.Layout.controlHeight)
                }

                Button {
                    M.closeOnSwitch.toggle()
                    } label: { Label("断连", systemImage: "bolt.horizontal.circle") }
                .dsButton(.secondary)
                .help("切换节点时自动断开所有现有连接，使流量立即走新节点" + (M.closeOnSwitch ? "（当前已开启）" : ""))
                .overlay(alignment: .topTrailing) {
                    if M.closeOnSwitch {
                        Circle()
                            .fill(DS.Palette.ok)
                            .frame(width: 6, height: 6)
                            .offset(x: -5, y: 5)
                            .allowsHitTesting(false)
                    }
                }
                .accessibilityValue(M.closeOnSwitch ? "已开启" : "已关闭")

                Button { M.testAll() } label: { Label("全部测速", systemImage: "bolt.fill") }
                    .dsButton(.prominent)

                Button { M.selectFastestInAllGroups() } label: { Label("一键选最快", systemImage: "bolt.badge.automatic") }
                    .dsButton()

            }

            if let err = M.proxiesError {
                VStack(spacing: DS.Spacing.m) {
                    Image(systemName: M.reachable ? "exclamationmark.triangle.fill" : "bolt.slash")
                        .font(DS.Icon.font(DS.Icon.xl))
                        .foregroundStyle(.secondary.opacity(0.45))
                        .symbolRenderingMode(.hierarchical)
                    Text(M.reachable ? "加载代理失败" : "内核未连接")
                        .font(.dsBody)
                        .foregroundStyle(.secondary)
                    Text(err)
                        .font(.dsMono)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, DS.Layout.pageContentInset)
                    Button {
                        Task { await M.refreshProxies() }
                    } label: {
                        Label("重试", systemImage: "arrow.clockwise")
                    }
                    .dsButton()
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
            } else if M.groups.isEmpty {
                if M.proxiesLoading {
                    ContentUnavailable("正在加载代理…", "arrow.triangle.2.circlepath")
                } else {
                    ContentUnavailable("暂无可用代理组", "diamond.circle")
                }
            } else if filteredGroups.isEmpty {
                ContentUnavailable("没有匹配的节点", "line.3.horizontal.decrease.circle")
            } else {
                ScrollView {
                    if displayMode == "grid" {
                        LazyVGrid(
                            columns: [
                                GridItem(.flexible(), spacing: DS.Spacing.m),
                                GridItem(.flexible(), spacing: DS.Spacing.m)
                            ],
                            spacing: DS.Spacing.m
                        ) {
                            ForEach(filteredGroups) { g in gridGroupCard(g) }
                        }
                        .padding(.horizontal, DS.Layout.pageContentInset)
                        .padding(.top, DS.Layout.contentTopInset)
                        .padding(.bottom, DS.Layout.contentBottomInset)
                    } else {
                        LazyVStack(spacing: DS.Spacing.m) {
                            ForEach(filteredGroups) { g in groupCard(g) }
                        }
                        .padding(.horizontal, DS.Layout.pageContentInset)
                        .padding(.top, DS.Layout.contentTopInset)
                        .padding(.bottom, DS.Layout.contentBottomInset)
                    }
                }
            }
        }
        .onAppear {
            Task {
                await M.refreshProxies()
            }
        }
        // P3：配置切换后组 id 集合会变，collapsed 里的陈旧 id 会让
        // 「全部折叠/展开」的计数判断（collapsed.count == groups.count）失真。
        .onChange(of: M.groups) { _, groups in
            collapsed.formIntersection(Set(groups.map(\.id)))
        }
    }

    private var filteredGroups: [ProxyGroup] {
        M.groups.compactMap { group in
            let names = visibleNames(in: group)
            return names.isEmpty ? nil : group
        }
    }

    private func visibleNames(in group: ProxyGroup) -> [String] {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let groupMatchesQuery = !q.isEmpty && group.name.lowercased().contains(q)
        var names = group.all.filter { matches(name: $0, query: q) }
        if groupMatchesQuery, filter == .all { names = group.all }
        switch sort {
        case .config:
            break
        case .name:
            names.sort { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
        case .delay:
            names.sort { a, b in
                let da = normalizedDelay(M.nodes[a])
                let db = normalizedDelay(M.nodes[b])
                if da == db { return a.localizedCaseInsensitiveCompare(b) == .orderedAscending }
                return da < db
            }
        }
        return names
    }

    private func normalizedDelay(_ node: Node?) -> Int {
        guard let node else { return Int.max }
        if node.delayStatus == .ok, node.delay > 0 { return node.delay }
        if node.delayStatus == .ok, node.delay == TailscaleLatency.peerOnlySentinel { return 1 }
        return Int.max
    }

    private func matches(name: String, query q: String) -> Bool {
        guard let node = M.nodes[name] else {
            // A nested policy group is not a leaf node; keep it visible when
            // searching by name or when no leaf-node filter is active.
            if filter != .all { return false }
            return q.isEmpty || name.lowercased().contains(q)
        }
        if !q.isEmpty,
           !name.lowercased().contains(q),
           !node.type.lowercased().contains(q) { return false }
        switch filter {
        case .all: return true
        case .available: return node.delayStatus == .ok
        case .lowLatency: return node.delayStatus == .ok && node.delay > 0 && node.delay < 150
        case .timeout: return node.delayStatus == .timeout || node.delayStatus == .error || node.delayStatus == .stale
        case .favorites: return favorites.contains(name)
        }
    }

    private func groupIcon(_ type: String) -> String {
        switch type {
        case "URLTest": return "bolt.badge.automatic.fill"
        case "Fallback": return "arrow.uturn.down.circle.fill"
        case "LoadBalance": return "arrow.left.arrow.right.circle.fill"
        case "Selector": return "hand.tap.fill"
        default: return "circle.grid.2x2.fill"
        }
    }

    /// Compact Grid Card layout for multi-column grid display mode.
    private func gridGroupCard(_ g: ProxyGroup) -> some View {
        let cur = g.now
        let curNode = M.nodes[cur]
        let names = visibleNames(in: g)
        let choices = names.contains(cur) ? names : [cur] + names
        let busy = names.contains { M.testing.contains($0) }
        let c = DS.Palette.accent

        return Card {
            VStack(alignment: .leading, spacing: DS.Spacing.s) {
                HStack(spacing: DS.Spacing.s) {
                    Image(systemName: groupIcon(g.type)).font(.dsBody).foregroundColor(c).frame(width: DS.Icon.sm)
                    Text(g.name).font(.dsBodySemibold).lineLimit(1).truncationMode(.middle)
                    Spacer(minLength: 0)
                    Button { M.testGroup(g) } label: { Image(systemName: "bolt") }
                        .buttonStyle(.borderless).controlSize(.small).font(.dsBody)
                        .accessibilityLabel("测速 \(g.name)")
                }

                HStack(spacing: DS.Spacing.xs) {
                    DSMenuPicker(selection: Binding(
                        get: { g.now },
                        set: { if g.selectable { M.select(group: g.id, name: $0) } }
                    ), choices: choices.map { DSChoice($0, $0) })
                    .frame(maxWidth: .infinity)
                    // UI-13：URLTest/LoadBalance 等不可选组禁止点开下拉——
                    // 旧实现能点、选了又被 set 里的 guard 静默回弹。
                    .disabled(!g.selectable)
                    .opacity(g.selectable ? 1 : 0.55)
                    if curNode != nil {
                        Text(nodeDelayText(for: curNode)).font(.dsMono).foregroundColor(nodeDelayTextColor(for: curNode))
                    }
                    if busy {
                        ProgressView().dsMiniProgress()
                    }
                    Spacer(minLength: 0)
                    Text("\(names.count)/\(g.all.count) 节点").font(.dsBody).foregroundColor(.secondary)
                }
            }
        }
    }

    private func groupCard(_ g: ProxyGroup) -> some View {
        let isOpen = !collapsed.contains(g.id)
        let cur = g.now
        let curNode = M.nodes[cur]
        let names = visibleNames(in: g)
        return Card {
            VStack(spacing: 0) {
                Button {
                    withAnimation(DS.Motion.resolve(DS.Motion.micro, reduce: reduceMotion)) {
                        if isOpen { collapsed.insert(g.id) } else { collapsed.remove(g.id) }
                    }
                } label: {
                    HStack(spacing: DS.Spacing.s) {
                        Image(systemName: "chevron.right").font(.dsBody).foregroundColor(.secondary)
                            .rotationEffect(.degrees(isOpen ? 90 : 0))
                        Image(systemName: groupIcon(g.type)).font(.dsBody).foregroundColor(DS.Palette.accent).frame(width: DS.Icon.lg)
                        VStack(alignment: .leading, spacing: DS.Spacing.xs / 2) {
                            HStack(spacing: DS.Spacing.s) {
                                // UI-15：255 字组名不撑破卡片头。
                                Text(g.name).font(.dsBodySemibold)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                Text(g.type).font(.dsBody).foregroundColor(DS.Palette.badgeText)
                                    .padding(.horizontal, DS.Spacing.xs)
                                    .padding(.vertical, 1)
                                    .background(Capsule().fill(DS.Palette.neutralBadge))
                            }
                            HStack(spacing: DS.Spacing.xs) {
                                Text(cur).font(.dsBody).foregroundColor(DS.Palette.accentText).lineLimit(1)
                                if curNode != nil {
                                    Text(nodeDelayText(for: curNode)).font(.dsMono).foregroundColor(nodeDelayTextColor(for: curNode))
                                    if let last = curNode?.lastTestedAt {
                                        Text("·").font(.dsBody).foregroundColor(.secondary)
                                        Text(last, style: .relative).font(.dsBody).foregroundColor(.secondary)
                                    }
                                }
                            }
                        }
                        Spacer(minLength: 0)
                        if g.selectable {
                            Button { selectFastest(in: g) } label: { Image(systemName: "bolt.badge.automatic") }
                                .buttonStyle(.borderless).controlSize(.small).help("选择延迟最低的节点")
                                .accessibilityLabel("为 \(g.name) 选择最快节点")
                        }
                        Button { M.testGroup(g) } label: { Image(systemName: "bolt") }
                            .buttonStyle(.borderless).controlSize(.small).help("测速")
                            .accessibilityLabel("测速 \(g.name)")
                        Text("\(names.count)").font(.dsBody)
                            .padding(.horizontal, DS.Spacing.s)
                            .padding(.vertical, DS.Spacing.xs / 2)
                            .background(Capsule().fill(DS.Palette.hairline))
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                if isOpen {
                    Divider().overlay(DS.Palette.separator).padding(.vertical, DS.Spacing.s)
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 168), spacing: DS.Spacing.s)], spacing: DS.Spacing.s) {
                        ForEach(names, id: \.self) { name in nodeChip(group: g, name: name) }
                    }
                }
            }
        }
    }

    private func selectFastest(in group: ProxyGroup) {
        guard group.selectable else { return }
        let candidates = group.all.filter { M.nodes[$0] != nil }
        guard let best = candidates.min(by: { normalizedDelay(M.nodes[$0]) < normalizedDelay(M.nodes[$1]) }),
              normalizedDelay(M.nodes[best]) != Int.max else { return }
        M.select(group: group.id, name: best)
    }

    private func nodeChip(group: ProxyGroup, name: String) -> some View {
        let on = (group.now) == name
        let node = M.nodes[name]
        let isGroup = M.groups.contains { $0.id == name }
        let busy = M.testing.contains(name) || node?.delayStatus == .testing
        let favorite = favorites.contains(name)
        return Button {
            if group.selectable { M.select(group: group.id, name: name) }
        } label: {
            VStack(alignment: .leading, spacing: DS.Spacing.xs) {
                HStack(spacing: DS.Spacing.s) {
                    Text(name).font(on ? .dsBodySemibold : .dsBody)
                        .foregroundColor(on ? DS.Palette.accentText : .primary).lineLimit(1)
                    if favorite {
                        Image(systemName: "star.fill").font(.dsCaption).foregroundColor(DS.Palette.warn)
                    }
                    Spacer(minLength: DS.Spacing.xs / 2)
                    if on { Image(systemName: "checkmark.circle.fill").font(.dsBody).foregroundColor(DS.Palette.accent) }
                }
                HStack(spacing: DS.Spacing.s) {
                    Text(isGroup ? "组" : (node?.type ?? "—")).font(.dsBody).foregroundColor(.secondary)
                    Spacer(minLength: DS.Spacing.xs / 2)
                    if busy {
                        ProgressView().dsMiniProgress()
                        Text("测速中").font(.dsMono).foregroundColor(DS.Palette.infoText)
                    } else if !isGroup {
                        Circle().fill(nodeDelayColor(for: node)).frame(width: 6, height: 6)
                        Text(nodeDelayText(for: node)).font(.dsMono).foregroundColor(nodeDelayTextColor(for: node))
                    } else {
                        Image(systemName: "chevron.right.circle").font(.dsBody).foregroundColor(.secondary)
                    }
                }
                // 底部元信息固定两行高度：可选行（最近测速 / 上次成功 / sparkline）
                // 有无数据都不再改变 chip 高度，避免同一组内卡片高矮不一。
                VStack(alignment: .leading, spacing: DS.Spacing.xs / 2) {
                    Group {
                        if !isGroup, !busy {
                            if let last = node?.lastTestedAt {
                                Text("最近测速 \(last.formatted(.relative(presentation: .named)))")
                                    .font(.dsCaption).foregroundColor(.secondary).lineLimit(1)
                            } else if node?.delayStatus == .untested {
                                Text("未测").font(.dsCaption).foregroundColor(.secondary)
                            } else {
                                Text(" ").font(.dsCaption)
                            }
                        } else {
                            Text(" ").font(.dsCaption)
                        }
                    }
                    .frame(height: 13, alignment: .leading)

                    Group {
                        if !isGroup, !busy, let lastKnown = node?.lastKnownDelay, lastKnown > 0,
                           node?.delayStatus != .ok {
                            Text("上次成功 \(lastKnown)ms").font(.dsCaption).foregroundColor(.secondary).lineLimit(1)
                        } else if !isGroup, !busy, let history = node?.delayState.history, history.count >= 2 {
                            MiniDelaySparkline(values: history)
                                .frame(height: 10)
                                .accessibilityHidden(true)
                        } else {
                            Text(" ").font(.dsCaption)
                        }
                    }
                    .frame(height: 13, alignment: .leading)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .padding(.horizontal, DS.Spacing.m)
            .padding(.vertical, DS.Spacing.s)
            .background(RoundedRectangle(cornerRadius: DS.Radius.control, style: .continuous).fill(on ? DS.Palette.accent.opacity(0.12) : DS.Palette.fillFaint))
            .overlay(RoundedRectangle(cornerRadius: DS.Radius.control, style: .continuous).stroke(on ? DS.Palette.accent.opacity(0.45) : Color.clear, lineWidth: 1))
            .contentShape(Rectangle())
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .buttonStyle(.plain)
        .disabled(!group.selectable)
        .contextMenu {
            if !isGroup {
                Button { M.testNode(name) } label: { Label("测速", systemImage: "bolt") }
                Button { M.select(group: group.id, name: name) } label: { Label("设为当前", systemImage: "checkmark.circle") }
                    .disabled(!group.selectable)
                Button { toggleFavorite(name) } label: {
                    Label(favorite ? "取消收藏" : "收藏", systemImage: favorite ? "star.slash" : "star")
                }
                Divider().overlay(DS.Palette.separator)
                Button {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(name, forType: .string)
                } label: { Label("复制名称", systemImage: "doc.on.doc") }
            }
        }
    }

    private func nodeDelayText(for node: Node?) -> String {
        guard let node else { return "—" }
        switch node.delayStatus {
        case .ok:
            if node.delay == TailscaleLatency.peerOnlySentinel { return "对等" }
            return node.delay > 0 ? "\(node.delay)ms" : "正常"
        case .untested: return "未测"
        case .testing: return "测速中"
        case .timeout: return "超时"
        case .error: return "错误"
        case .stale: return "过期"
        }
    }

    private func nodeDelayColor(for node: Node?) -> Color {
        guard let node else { return .secondary }
        switch node.delayStatus {
        case .ok: return delayColor(node.delay)
        case .testing: return DS.Palette.info
        case .timeout, .error: return DS.Palette.error
        case .stale: return DS.Palette.warn
        case .untested: return .secondary
        }
    }

    private func nodeDelayTextColor(for node: Node?) -> Color {
        guard let node else { return .secondary }
        switch node.delayStatus {
        case .ok: return delayTextColor(node.delay)
        case .testing: return DS.Palette.infoText
        case .timeout, .error: return DS.Palette.errorText
        case .stale: return DS.Palette.warnText
        case .untested: return .secondary
        }
    }
}

private struct MiniDelaySparkline: View {
    let values: [Int]

    var body: some View {
        GeometryReader { geo in
            Canvas { context, size in
                guard values.count > 1, size.width > 0, size.height > 0 else { return }
                let maxV = max(values.max() ?? 1, 1)
                let minV = min(values.min() ?? 0, maxV)
                let span = max(maxV - minV, 1)
                let step = size.width / CGFloat(values.count - 1)
                var path = Path()
                for (i, v) in values.enumerated() {
                    let x = CGFloat(i) * step
                    let y = size.height * (1 - CGFloat(v - minV) / CGFloat(span))
                    if i == 0 { path.move(to: CGPoint(x: x, y: y)) } else { path.addLine(to: CGPoint(x: x, y: y)) }
                }
                context.stroke(path, with: .color(DS.Palette.info.opacity(0.75)), lineWidth: 1)
            }
        }
    }
}
