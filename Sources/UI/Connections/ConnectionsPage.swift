import SwiftUI
import AppKit

struct ConnectionsPage: View {
    @EnvironmentObject var M: AppModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @StateObject private var VM = ConnectionsViewModel()
    @State private var q = ""
    @State private var showConfirmDisconnect = false
    @State private var showFilters = false
    private var activeFilterCount: Int {
        (protocolFilter != "ALL" ? 1 : 0) + (originFilter != "ALL" ? 1 : 0) + (categoryFilter != "ALL" ? 1 : 0) + (groupFilter != "ALL" ? 1 : 0) + (processFilter != "ALL" ? 1 : 0)
    }
    @State private var selectedTab = 0
    @State private var protocolFilter = "ALL"
    @State private var originFilter = "ALL"
    @State private var categoryFilter = "ALL"
    @State private var groupFilter = "ALL"
    @State private var processFilter = "ALL"
    @State private var paused = false
    @State private var aggregateBy: AggregateDimension = .host

    private enum AggregateDimension: String, CaseIterable {
        case host, process, rule, chain
        var label: String {
            switch self {
            case .host: return "按域名"
            case .process: return "按进程"
            case .rule: return "按规则"
            case .chain: return "按链路"
            }
        }
    }

    struct RuleEditContext: Identifiable {
        let id = UUID()
        let node: RuleNode?
        let conn: Conn
        /// 打开弹窗那一刻的快照。`AppModel.ruleTargetNames` 会读一次 config.yaml，
        /// 不能放在 body / sheet 闭包里反复求值。
        let knownTargets: Set<String>
        /// 同一刻的节点名快照。目标下拉要区分节点与文件独有组，只有 knownTargets 推不出类型。
        let nodeNames: Set<String>
    }

    struct ConnGroup: Identifiable {
        let id: String
        var host: String
        var dstIPHint: String
        var processes: String
        var rule: String
        var chain: String
        var count: Int
        var isDirect: Bool
        var upRate: Int64
        var downRate: Int64
        var upTotal: Int64
        var downTotal: Int64
        var members: [Conn]
    }

    @State private var sortOrder = [KeyPathComparator(\Conn.downRate, order: .reverse)]
    @State private var selection: Conn.ID? = nil

    @StateObject private var ruleModel = RuleEditorModel(targetFilePath: "")
    @State private var activeRuleEdit: RuleEditContext? = nil

    @State private var filteredRows: [Conn] = []
    @State private var filterFingerprint: String = ""

    private func recomputeFilteredRowsIfNeeded() {
        let source = selectedTab == 0 ? VM.conns : VM.closedConnections
        let rateSum = source.reduce(into: Int64(0)) { $0 += $1.downRate &+ $1.upRate }
        let head = source.first?.id ?? "-"
        let tail = source.last?.id ?? "-"
        let sortKey = sortOrder.map { "\($0.keyPath):\($0.order == .forward ? "f" : "r")" }.joined(separator: ",")
        let filters = "\(protocolFilter)|\(originFilter)|\(categoryFilter)|\(groupFilter)|\(processFilter)|\(aggregateBy.rawValue)"
        let fp = "\(selectedTab)|\(q)|\(source.count)|\(head)|\(tail)|\(rateSum)|\(sortKey)|\(filters)"
        guard fp != filterFingerprint else { return }
        filterFingerprint = fp
        filteredRows = source.filter { matches($0) }.sorted(using: sortOrder)
    }

    var body: some View {
        // 聚合 tab 的计数与列表必须同源：此时 filteredRows 取的是已关闭连接，不能拿来计数。
        let aggGroups = selectedTab == 2 ? aggregateGroups() : []
        return VStack(spacing: 0) {
            PageToolbar(title: "连接", leading: {
                DSSegmentedControl(selection: $selectedTab, choices: [
                    DSChoice("连接中", 0),
                    DSChoice("已关闭", 1),
                    DSChoice("聚合", 2)
                ])
                .frame(width: 216)

                DSSearchField("搜索域名 / IP / 进程 / 规则", text: $q, maxWidth: 220)

                DSMenuPicker(selection: $protocolFilter, choices: [
                    DSChoice("全部协议", "ALL"), DSChoice("TCP", "TCP"), DSChoice("UDP", "UDP")
                ])
                .frame(width: 118)
            }, actions: {
                Text("\(filteredRows.count)")
                    .font(.dsBody)
                    .foregroundColor(.secondary)
                    .frame(height: DS.Layout.controlHeight)

                Button { paused.toggle(); if !paused { recomputeFilteredRowsIfNeeded() } } label: {
                    Label(paused ? "继续" : "暂停", systemImage: paused ? "play.fill" : "pause.fill")
                }
                .dsButton()

                Button { showFilters.toggle() } label: {
                    Label(activeFilterCount > 0 ? "筛选 \(activeFilterCount)" : "筛选", systemImage: "line.3.horizontal.decrease.circle")
                }
                .dsButton()
                .popover(isPresented: $showFilters, arrowEdge: .bottom) {
                    VStack(alignment: .leading, spacing: DS.Spacing.m) {
                        HStack {
                            Text("连接筛选").font(.dsCardLabel)
                            Spacer(minLength: 0)
                            Button("重置") {
                                protocolFilter = "ALL"; originFilter = "ALL"; categoryFilter = "ALL"
                                groupFilter = "ALL"; processFilter = "ALL"
                            }
                            .dsButton(.plain)
                            .disabled(activeFilterCount == 0)
                        }
                        HStack {
                            Text("来源").font(.dsBody).frame(width: 64, alignment: .leading)
                            DSMenuPicker(selection: $originFilter, choices: [
                                DSChoice("全部", "ALL"), DSChoice("本机", "local"),
                                DSChoice("局域网", "lan"), DSChoice("外部", "external"), DSChoice("未知", "unknown")
                            ])
                        }
                        HStack {
                            Text("类别").font(.dsBody).frame(width: 64, alignment: .leading)
                            DSMenuPicker(selection: $categoryFilter, choices: [
                                DSChoice("全部", "ALL"), DSChoice("直连", "direct"),
                                DSChoice("代理", "proxy"), DSChoice("拦截", "reject")
                            ])
                        }
                        HStack {
                            Text("策略组").font(.dsBody).frame(width: 64, alignment: .leading)
                            DSMenuPicker(selection: $groupFilter, choices: [DSChoice("全部", "ALL")] + M.groups.map { DSChoice($0.name, $0.name) })
                        }
                        HStack {
                            Text("进程").font(.dsBody).frame(width: 64, alignment: .leading)
                            let procs = Array(Set(VM.conns.map(\.process).filter { $0 != "—" })).sorted()
                            DSMenuPicker(selection: $processFilter, choices: [DSChoice("全部", "ALL")] + procs.map { DSChoice($0, $0) })
                        }
                        if selectedTab == 2 {
                            HStack {
                                Text("聚合维度").font(.dsBody).frame(width: 64, alignment: .leading)
                                DSMenuPicker(selection: $aggregateBy, choices: AggregateDimension.allCases.map { DSChoice($0.label, $0) })
                            }
                        }
                    }
                    .padding(DS.Spacing.l)
                    .frame(width: 320)
                }

                if !M.systemProxyOn || M.tunOn {
                    Button { showConfirmDisconnect = true } label: { Label("断开全部", systemImage: "xmark.circle") }
                        .dsButton(.secondary)
                }
            })

            if selectedTab == 2 {
                ConnAggregateView(
                    groups: aggGroups,
                    query: q,
                    onDisconnectOne: { id in M.closeConnection(id: id) },
                    onDisconnectHost: { host in M.closeConnections(host: host) },
                    onPrepareRuleEdit: prepareRuleEdit(for:)
                )
            } else if filteredRows.isEmpty {
                ContentUnavailable(
                    q.isEmpty
                        ? (selectedTab == 0 ? "暂无活跃连接" : "暂无已关闭连接")
                        : "无匹配结果",
                    "point.3.connected.trianglepath.dotted"
                )
                .onTapGesture { selection = nil }
            } else {
                connTable

            }
        }
        .onAppear {
            VM.start()
            recomputeFilteredRowsIfNeeded()
            if !M.engine.configFilePath.isEmpty {
                ruleModel.setTargetPath(M.engine.configFilePath)
                ruleModel.load()
            }
        }
        .onDisappear {
            VM.stop()
            filteredRows = []
            filterFingerprint = ""
        }
        .onChange(of: M.engine.configFilePath) { _, path in
            if !path.isEmpty {
                ruleModel.setTargetPath(path)
                ruleModel.load()
            }
        }
        .onChange(of: selectedTab) { _, _ in recomputeFilteredRowsIfNeeded() }
        .onChange(of: q) { _, _ in recomputeFilteredRowsIfNeeded() }
        .onChange(of: protocolFilter) { _, _ in recomputeFilteredRowsIfNeeded() }
        .onChange(of: originFilter) { _, _ in recomputeFilteredRowsIfNeeded() }
        .onChange(of: categoryFilter) { _, _ in recomputeFilteredRowsIfNeeded() }
        .onChange(of: groupFilter) { _, _ in recomputeFilteredRowsIfNeeded() }
        .onChange(of: processFilter) { _, _ in recomputeFilteredRowsIfNeeded() }
        .onChange(of: aggregateBy) { _, _ in recomputeFilteredRowsIfNeeded() }
        .onChange(of: sortOrder) { _, _ in recomputeFilteredRowsIfNeeded() }
        .onChange(of: VM.conns) { _, _ in if !paused { recomputeFilteredRowsIfNeeded() } }
        .onChange(of: VM.closedConnections) { _, _ in if !paused { recomputeFilteredRowsIfNeeded() } }
        // 内核未就绪时 start() 会直接返回，所以 reachable 变真时必须补一次 start（幂等），
        // 否则页面一直收不到数据。
        .onChange(of: M.reachable) { _, up in
            if up { VM.start() }
        }
        .overlay(alignment: .trailing) {
            if let id = selection, let c = (VM.conns + VM.closedConnections).first(where: { $0.id == id }) {
                ConnDetailCard(conn: c) { selection = nil }
                    .padding(.vertical, DS.Spacing.l)
                    .padding(.trailing, DS.Spacing.l)
                    .transition(.move(edge: .trailing).combined(with: .opacity))
            }
        }
        .confirmationDialog("确定要断开所有连接吗？", isPresented: $showConfirmDisconnect, titleVisibility: .visible) {
            Button("确定断开", role: .destructive) { M.closeAllConnections() }
        } message: {
            Text("这将中断所有正在进行的网络会话")
        }
        .sheet(item: $activeRuleEdit) { ctx in
            RuleFormView(existingNode: ctx.node,
                         proxyGroups: M.groups.map { $0.name },
                         knownTargets: ctx.knownTargets,
                         nodeNames: ctx.nodeNames,
                         contextConn: ctx.conn) { newNode, finished in
                if let old = ctx.node, ruleModel.nodes.contains(where: { $0.id == old.id }) {
                    ruleModel.updateNode(id: old.id, with: newNode)
                } else {
                    ruleModel.addNode(newNode)
                }

                // Must go through the transactional path: backup, reload, and rollback on failure.
                M.applyRuleEditorSave(save: { ruleModel.save() }) { ok in
                    if ok {
                        M.closeConnection(id: ctx.conn.id)
                    }
                    // 保存失败时弹窗保留，编辑内容不丢。
                    finished(ok)
                }
            }
        }
    }

    private func matches(_ c: Conn) -> Bool {
        if protocolFilter != "ALL", c.network != protocolFilter { return false }
        if originFilter != "ALL", origin(for: c).kind.rawValue != originFilter { return false }
        if categoryFilter != "ALL", c.category != categoryFilter { return false }
        if groupFilter != "ALL", c.group != groupFilter { return false }
        if processFilter != "ALL", c.process != processFilter { return false }
        return q.isEmpty
            || c.host.localizedCaseInsensitiveContains(q)
            || c.dstIP.localizedCaseInsensitiveContains(q)
            || c.srcIP.localizedCaseInsensitiveContains(q)
            || c.port.localizedCaseInsensitiveContains(q)
            || c.process.localizedCaseInsensitiveContains(q)
            || c.chain.localizedCaseInsensitiveContains(q)
            || c.rule.localizedCaseInsensitiveContains(q)
    }

    /// 本机地址用 `M.localIPs`，不在这里调 `getifaddrs`：每行都会执行一次。
    /// `srcIP == "?"` 表示字段缺失，必须当空串交给判定器。
    private func origin(for c: Conn) -> ConnOrigin {
        ConnOriginClassifier.classify(
            inboundName: c.inboundName,
            inboundPort: c.inboundPort,
            sourceIP: c.srcIP == "?" ? "" : c.srcIP,
            localIPs: M.localIPs
        )
    }

    /// `Table` 的列构造器是巨型表达式，必须独立成属性、单元格也各自拆成方法，否则类型检查超时
    /// （实测 8 列即触发）。
    ///
    /// 「来源」列不做显隐切换：`TableColumnBuilder` 的条件列需要 macOS 14.4+，部署目标是 14.0；
    /// `TableColumnCustomization` 会多出表头右键的控制路径，与自绘开关不同步。
    private var connTable: some View {
        Table(filteredRows, selection: $selection, sortOrder: $sortOrder) {
            TableColumn("目标", value: \.host) { c in
                targetCell(c)
            }.width(min: 180, ideal: 240)
            TableColumn("进程", value: \.process) { c in
                processCell(c)
            }.width(min: 80, ideal: 120)
            TableColumn("来源") { c in
                sourceCell(c)
            }.width(min: 88, ideal: 118)
            TableColumn("规则", value: \.rule) { c in
                ruleCell(c)
            }.width(min: 100, ideal: 150)
            TableColumn("链路", value: \.chain) { c in
                chainCell(c)
            }.width(min: 120, ideal: 180)
            TableColumn("↓", value: \.downRate) { c in
                downCell(c)
            }.width(70)
            TableColumn("↑", value: \.upRate) { c in
                upCell(c)
            }.width(70)
            TableColumn("") { c in
                actionCell(c)
            }.width(36)
        }
        .dsTableSurface()
        .contextMenu(forSelectionType: Conn.ID.self) { ids in
            if let id = ids.first, let c = filteredRows.first(where: { $0.id == id }) {
                Button("复制整行") {
                    let line = "\(c.host)\t\(c.dstIP):\(c.port)\t\(c.process)\t\(c.rule)\t\(c.chain)\t↓\(c.downRate)B/s ↑\(c.upRate)B/s"
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(line, forType: .string)
                }
                Button("复制域名 / IP") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(c.host, forType: .string)
                }
                Divider().overlay(DS.Palette.separator)
                Button("添加/修改分流规则...") {
                    prepareRuleEdit(for: c)
                }

                // 决策在 `QuickRule`，这里只把结果交给既有事务，不另起保存路径。
                Divider().overlay(DS.Palette.separator)
                quickRuleSection(for: c)

                if selectedTab == 0 {
                    Divider().overlay(DS.Palette.separator)
                    Button("断开连接", role: .destructive) {
                        M.closeConnection(id: c.id)
                    }
                }
            }
        }
    }

    // MARK: - 表格单元格

    /// 系统 Table 的选中行是强调色实心高亮，显式设置了颜色的文字不会自动反白
    /// （accent 压在蓝底上对比只有 1.31:1），所以选中行要统一切到白字。
    private func isRowSelected(_ c: Conn) -> Bool { selection == c.id }

    @ViewBuilder
    private func targetCell(_ c: Conn) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(c.host).font(.dsBodyMedium).foregroundColor(Color.primary.dsSelectable(isRowSelected(c))).lineLimit(1)
            Text("\(c.dstIP):\(c.port)")
                .font(.dsMono)
                .foregroundColor(Color.secondary.dsSelectable(isRowSelected(c)))
                .lineLimit(1)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private func processCell(_ c: Conn) -> some View {
        Text(c.process)
            .font(.dsBody)
            .foregroundColor(Color.secondary.dsSelectable(isRowSelected(c)))
            .lineLimit(1)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private func ruleCell(_ c: Conn) -> some View {
        Text(c.rule)
            .font(.dsMono)
            .foregroundColor(Color.secondary.dsSelectable(isRowSelected(c)))
            .lineLimit(1)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private func chainCell(_ c: Conn) -> some View {
        HStack(spacing: DS.Spacing.xs) {
            Text(c.chain)
                .font(.dsBodySemibold)
                .foregroundColor(DS.Palette.accentText.dsSelectable(isRowSelected(c)))
                .lineLimit(1)
            Text(c.node)
                .font(.dsMono)
                .foregroundColor(Color.secondary.dsSelectable(isRowSelected(c)))
                .lineLimit(1)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private func downCell(_ c: Conn) -> some View {
        Text(fmtRate(Double(c.downRate)))
            .font(.dsMono)
            .foregroundColor(Color.primary.dsSelectable(isRowSelected(c)))
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private func upCell(_ c: Conn) -> some View {
        Text(fmtRate(Double(c.upRate)))
            .font(.dsMono)
            .foregroundColor(Color.secondary.dsSelectable(isRowSelected(c)))
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private func actionCell(_ c: Conn) -> some View {
        if selectedTab == 0 {
            Button { M.closeConnection(id: c.id) } label: { Image(systemName: "xmark.circle") }
                .buttonStyle(.borderless)
                .foregroundColor(Color.secondary.dsSelectable(isRowSelected(c)))
                .help("断开此连接")
                .accessibilityLabel("断开连接 \(c.host)")
        }
    }

    /// 单独抽成 `@ViewBuilder` 方法，避免 `Table` 列构造器的类型检查超时。
    @ViewBuilder
    private func sourceCell(_ c: Conn) -> some View {
        let o = origin(for: c)
        Text(o.shortLabel)
            .font(.dsBody)
            .foregroundColor(Color.secondary.dsSelectable(isRowSelected(c)))
            .lineLimit(1)
            .frame(maxWidth: .infinity, alignment: .leading)
            .help(sourceHelp(c, o))
    }

    private func sourceHelp(_ c: Conn, _ o: ConnOrigin) -> String {
        let src = c.srcIP == "?" ? "" : c.srcIP
        return "\(o.title(process: c.process)) · \(o.subtitle(sourceIP: src))"
    }

    /// 单 IP 转 CIDR 的唯一口径：v4 写 /32，v6 写 /128。
    /// v6 的 /32 覆盖 2^96 个地址：DIRECT 时整段绕过代理，REJECT 时整段断网。
    static func singleIPCIDR(_ ip: String) -> (type: MihomoRuleType, match: String) {
        ip.contains(":") ? (.ipCidr6, "\(ip)/128") : (.ipCidr, "\(ip)/32")
    }

    private func prepareRuleEdit(for c: Conn) {
        let parts = c.rule.components(separatedBy: ",")
        var matchedExisting: RuleNode? = nil

        let rType = parts.count >= 1 ? parts[0] : ""
        let rMatch = parts.count >= 2 ? parts[1] : ""

        if parts.count >= 2 {
            if let existing = ruleModel.nodes.first(where: { $0.type.rawValue == rType && $0.match == rMatch }) {
                matchedExisting = existing
            }
        }

        var finalNode: RuleNode
        if let existing = matchedExisting {
            finalNode = existing
        } else {
            var type: MihomoRuleType
            var match: String

            if let parsedType = MihomoRuleType(rawValue: rType) {
                type = parsedType
                switch type {
                case .domain, .domainSuffix, .domainKeyword, .domainWildcard, .domainRegex:
                    match = c.host != c.dstIP ? c.host : c.dstIP
                case .ipCidr, .ipCidr6:
                    // 前缀长度必须按地址 family 取，见 `singleIPCIDR`。
                    let cidr = Self.singleIPCIDR(c.dstIP)
                    type = cidr.type
                    match = cidr.match
                case .ipSuffix, .ipAsn:
                    match = "\(c.dstIP)/32"
                case .srcIpCidr:
                    match = Self.singleIPCIDR(c.srcIP).match
                case .port, .dstPort, .inPort:
                    match = c.port
                case .srcPort:
                    match = ""
                case .processPath:
                    let rawPath = c.processPath != "—" && !c.processPath.isEmpty ? c.processPath : c.process
                    match = rawPath != "—" ? rawPath : ""
                case .processName, .processNameWildcard, .processNameRegex:
                    let raw = c.process != "—" ? c.process : ""
                    match = (raw as NSString).lastPathComponent
                case .network:
                    match = c.network
                case .geosite, .geoip, .srcGeoip, .dscp, .ruleSet, .subRule, .and, .or, .not, .match:
                    let isIP = c.host == c.dstIP
                    if isIP {
                        let cidr = Self.singleIPCIDR(c.dstIP)
                        type = cidr.type
                        match = cidr.match
                    } else {
                        type = .domainSuffix
                        match = c.host
                    }
                }
            } else {
                let isIP = c.host == c.dstIP
                if isIP {
                    let cidr = Self.singleIPCIDR(c.dstIP)
                    type = cidr.type
                    match = cidr.match
                } else {
                    type = .domainSuffix
                    match = c.host
                }
            }

            finalNode = RuleNode(type: type, match: match, action: .proxy, sort: 0, proxyGroup: c.group, note: c.process != "—" ? c.process : "")
        }

        activeRuleEdit = RuleEditContext(node: finalNode, conn: c,
                                         knownTargets: M.ruleTargetNames,
                                         nodeNames: Set(M.nodes.keys))
    }

    // MARK: - 一键「独立制裁」

    private var canWriteQuickRule: Bool {
        !M.engine.configFilePath.isEmpty && !M.engine.isBusy
    }

    private func quickContext(_ c: Conn) -> QuickRuleContext {
        QuickRuleContext(host: c.host,
                         dstIP: c.dstIP,
                         remoteDestination: c.remoteDestination,
                         process: c.process,
                         group: c.group,
                         availableGroups: M.groups.map { $0.name })
    }

    /// 同主机名的活跃连接数——「拉黑」会连坐这些连接，必须先说清数量。
    private func sameHostCount(_ c: Conn) -> Int {
        let key = c.host.isEmpty ? c.dstIP : c.host
        return VM.conns.reduce(into: 0) { n, other in
            if (other.host.isEmpty ? other.dstIP : other.host) == key { n += 1 }
        }
    }

    @ViewBuilder
    private func quickRuleSection(for c: Conn) -> some View {
        let ctx = quickContext(c)
        let direct = QuickRule.plan(.direct, context: ctx, existing: ruleModel.nodes)
        let reject = QuickRule.plan(.reject, context: ctx, existing: ruleModel.nodes)
        let process = QuickRule.plan(.processGroup, context: ctx, existing: ruleModel.nodes)
        let host = c.host.isEmpty ? c.dstIP : c.host

        Button("让 \(host) 直连") { applyQuickRule(.direct, for: c) }
            .disabled(!canWriteQuickRule || direct == nil)

        Button("拉黑 \(host)（影响 \(sameHostCount(c)) 条连接）") { applyQuickRule(.reject, for: c) }
            .disabled(!canWriteQuickRule || reject == nil)

        Button(process?.proxyGroup.map { "这个 App 走「\($0)」" } ?? "这个 App 走当前策略组") {
            applyQuickRule(.processGroup, for: c)
        }
        .disabled(!canWriteQuickRule || process == nil)
    }

    private func applyQuickRule(_ kind: QuickRuleKind, for c: Conn) {
        let path = M.engine.configFilePath
        guard !path.isEmpty else {
            M.showToast("配置尚未加载，无法写入规则", kind: .warn)
            return
        }
        // 以磁盘上的最新内容为基线：页面停留期间配置可能已被改写。
        guard let current = try? String(contentsOfFile: path, encoding: .utf8) else {
            M.showToast("读取配置失败，未写入任何规则", kind: .error)
            return
        }
        let existing = YamlRuleASTEngine.extractRules(from: current)
        guard let plan = QuickRule.plan(kind, context: quickContext(c), existing: existing) else {
            M.showToast("这条连接缺少可写规则的目标信息", kind: .warn)
            return
        }
        let host = c.host.isEmpty ? c.dstIP : c.host

        guard !plan.isNoop else {
            closeAfterQuickRule(kind, conn: c, host: host)
            M.showToast("规则已存在，已按现有规则断开", kind: .ok)
            return
        }

        // 手术式写入，不用 `RuleEditorModel.save()`：后者按节点重建整个规则块，会丢掉用户的注释与空行。
        // 事务仍复用 `applyRuleEditorSave`（备份 → reload → 失败回滚磁盘）。
        M.applyRuleEditorSave(save: {
            var text = current
            for node in existing where plan.replaceIDs.contains(node.id) {
                text = YamlRuleASTEngine.removeRuleLines(type: node.type, match: node.match, from: text)
            }
            let newNode = RuleNode(type: plan.type, match: plan.match, action: plan.action,
                                   sort: 0, proxyGroup: plan.proxyGroup)
            guard let next = YamlRuleASTEngine.insertRuleLine(
                YamlRuleASTEngine.serialize(node: newNode), into: text) else { return false }
            do {
                try next.write(toFile: path, atomically: true, encoding: .utf8)
            } catch {
                return false
            }
            // 与 RuleEditorModel.save 一致：config.yaml 里有 tailnet auth-key 明文。
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: path)
            return true
        }) { ok in
            // 失败时也要重新加载，让页面里的规则快照回到磁盘真实状态。
            ruleModel.load()
            if ok {
                M.logKernel("[连接页] 写入规则 \(plan.type.rawValue),\(plan.match),"
                    + "\(plan.proxyGroup ?? plan.action.rawValue)"
                    + (plan.replaceIDs.isEmpty ? "" : "（替换同匹配旧规则 \(plan.replaceIDs.count) 条）"))
                closeAfterQuickRule(kind, conn: c, host: host)
            }
        }
    }

    /// 拉黑会连坐同域名的所有会话，一并断开；直连/换组只断当前这一条。
    private func closeAfterQuickRule(_ kind: QuickRuleKind, conn: Conn, host: String) {
        if kind == .reject {
            M.closeConnections(host: host)
        } else {
            M.closeConnection(id: conn.id)
        }
    }

    private func aggregateGroups() -> [ConnGroup] {
        var map: [String: ConnGroup] = [:]
        for c in VM.conns where matches(c) {
            let key: String
            switch aggregateBy {
            case .host: key = c.host.isEmpty ? c.dstIP : c.host
            case .process: key = c.process.isEmpty ? "未知进程" : c.process
            case .rule: key = c.rule.isEmpty ? "未命中规则" : c.rule
            case .chain: key = c.chain.isEmpty ? c.node : c.chain
            }
            let isDirect = c.category == "direct"
            if var g = map[key] {
                g.count += 1
                g.upRate += max(0, c.upRate)
                g.downRate += max(0, c.downRate)
                g.upTotal += c.up
                g.downTotal += c.down
                g.members.append(c)
                map[key] = g
            } else {
                map[key] = ConnGroup(
                    id: key,
                    host: key,
                    dstIPHint: "\(c.dstIP):\(c.port)",
                    processes: c.process,
                    rule: c.rule,
                    chain: c.chain,
                    count: 1,
                    isDirect: isDirect,
                    upRate: max(0, c.upRate),
                    downRate: max(0, c.downRate),
                    upTotal: c.up,
                    downTotal: c.down,
                    members: [c]
                )
            }
        }
        var groups = Array(map.values)
        for i in groups.indices {
            let sorted = groups[i].members.sorted { $0.downRate + $0.upRate > $1.downRate + $1.upRate }
            groups[i].members = sorted
            if let hot = sorted.first {
                groups[i].dstIPHint = "\(hot.dstIP):\(hot.port)"
                groups[i].rule = hot.rule
                groups[i].chain = hot.chain
            }
            let unique = Array(Set(groups[i].members.map { $0.process })).filter { $0 != "—" }
            if unique.count <= 2 {
                groups[i].processes = unique.joined(separator: ", ")
            } else {
                groups[i].processes = "\(unique.prefix(2).joined(separator: ", ")) (+\(unique.count - 2))"
            }
        }
        let query = q.trimmingCharacters(in: .whitespaces)
        if !query.isEmpty {
            groups = groups.filter { g in
                g.host.localizedCaseInsensitiveContains(query)
                    || g.processes.localizedCaseInsensitiveContains(query)
                    || g.chain.localizedCaseInsensitiveContains(query)
                    || g.rule.localizedCaseInsensitiveContains(query)
            }
        }
        groups.sort { lhs, rhs in
            (lhs.downRate + lhs.upRate, lhs.count) > (rhs.downRate + rhs.upRate, rhs.count)
        }
        return groups
    }
}

// MARK: - Aggregate View (per-host collapse)
struct ConnAggregateView: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let groups: [ConnectionsPage.ConnGroup]
    let query: String
    let onDisconnectOne: (String) -> Void
    let onDisconnectHost: (String) -> Void
    let onPrepareRuleEdit: (Conn) -> Void

    @State private var expanded: Set<String> = []

    var body: some View {
        if groups.isEmpty {
            ContentUnavailable(
                query.isEmpty ? "暂无活跃连接" : "无匹配结果",
                "point.3.connected.trianglepath.dotted"
            )
        } else {
            ScrollView {
                LazyVStack(spacing: DS.Spacing.s) {
                    ForEach(groups) { g in
                        ConnAggregateRow(
                            group: g,
                            isExpanded: expanded.contains(g.id),
                            onToggle: {
                                withAnimation(DS.Motion.resolve(DS.Motion.micro, reduce: reduceMotion)) {
                                    if expanded.contains(g.id) { expanded.remove(g.id) }
                                    else { expanded.insert(g.id) }
                                }
                            },
                            onDisconnectOne: onDisconnectOne,
                            onDisconnectHost: onDisconnectHost,
                            onPrepareRuleEdit: onPrepareRuleEdit
                        )
                    }
                }
                .padding(.horizontal, DS.Layout.pageContentInset)
                .padding(.top, DS.Layout.contentTopInset)
                .padding(.bottom, DS.Layout.contentBottomInset)
            }
        }
    }
}

private struct ConnAggregateRow: View {
    let group: ConnectionsPage.ConnGroup
    let isExpanded: Bool
    let onToggle: () -> Void
    let onDisconnectOne: (String) -> Void
    let onDisconnectHost: (String) -> Void
    let onPrepareRuleEdit: (Conn) -> Void

    private var tint: Color { group.isDirect ? DS.Palette.info : DS.Palette.accent }

    var body: some View {
        VStack(spacing: 0) {
            header
            if isExpanded {
                VStack(spacing: 0) {
                    Rectangle().fill(tint.opacity(0.25)).frame(height: 0.6)
                    ForEach(group.members) { c in
                        memberRow(c)
                        if c.id != group.members.last?.id {
                            Rectangle().fill(DS.Palette.separator).frame(height: 0.5)
                        }
                    }
                }
                .padding(.bottom, DS.Spacing.xs)
            }
        }
        .modifier(NestedControlSurface(tint: tint, dashed: false))
    }

    private var header: some View {
        HStack(spacing: DS.Spacing.m) {
            Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                .font(.dsBody)
                .foregroundColor(.secondary)
                .frame(width: 14)
            Text(group.host)
                .font(.dsBodyMedium)
                .lineLimit(1)
                .truncationMode(.middle)
                .layoutPriority(1)

            // 文字用文字安全色：图形色 tint 直接当文字色时，Light 下 info 只有 3.34:1。
            if group.count > 1 {
                Text("\(group.count)")
                    .font(.dsMono)
                    .foregroundColor(group.isDirect ? DS.Palette.infoText : DS.Palette.accentText)
                    .padding(.horizontal, DS.Spacing.s)
                    .padding(.vertical, 1)
                    .background(Capsule().fill(tint.opacity(0.14)))
            }

            Spacer(minLength: 0)

            Text(group.processes)
                .font(.dsBody)
                .foregroundColor(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
                .frame(minWidth: 60, maxWidth: 220, alignment: .trailing)

            Text(group.rule)
                .font(.dsMono)
                .foregroundColor(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
                .frame(minWidth: 60, maxWidth: 140, alignment: .leading)

            Text(group.chain)
                .font(.dsBodySemibold)
                .foregroundColor((group.isDirect ? Color.secondary : DS.Palette.accentText))
                .lineLimit(1)
                .truncationMode(.middle)
                .frame(minWidth: 60, maxWidth: 160, alignment: .leading)

            Text(fmtRate(Double(group.downRate))).font(.dsMono)
                .frame(width: 70, alignment: .leading)
            Text(fmtRate(Double(group.upRate))).font(.dsMono)
                .foregroundColor(.secondary)
                .frame(width: 70, alignment: .leading)

            Menu {
                Button("断开该域名全部", role: .destructive) { onDisconnectHost(group.host) }
                Button("添加/修改分流规则...") {
                    if let first = group.members.first { onPrepareRuleEdit(first) }
                }
            } label: {
                Image(systemName: "ellipsis.circle")
                    .foregroundColor(.secondary)
            }
            .menuStyle(.borderlessButton)
            .frame(width: 28)
        }
        .padding(.horizontal, DS.Spacing.m)
        .padding(.vertical, DS.Spacing.s)
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(RoundedRectangle(cornerRadius: DS.Radius.control, style: .continuous))
        .onTapGesture(perform: onToggle)
    }

    private func memberRow(_ c: Conn) -> some View {
        HStack(spacing: DS.Spacing.m) {
            Text("")
                .frame(width: 14)
            Text("\(c.dstIP):\(c.port)")
                .font(.dsMono)
                .foregroundColor(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer(minLength: 0)
            Text(c.process)
                .font(.dsBody)
                .foregroundColor(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
                .frame(minWidth: 60, maxWidth: 160, alignment: .trailing)
            Text(c.rule)
                .font(.dsMono)
                .foregroundColor(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
                .frame(minWidth: 60, maxWidth: 140, alignment: .leading)
            Text(c.chain)
                .font(.dsMono)
                .foregroundColor(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
                .frame(minWidth: 60, maxWidth: 160, alignment: .leading)
            Text(fmtRate(Double(c.downRate))).font(.dsMono)
                .frame(width: 70, alignment: .leading)
            Text(fmtRate(Double(c.upRate))).font(.dsMono)
                .foregroundColor(.secondary)
                .frame(width: 70, alignment: .leading)
            Button { onDisconnectOne(c.id) } label: {
                Image(systemName: "xmark.circle")
            }
            .buttonStyle(.borderless)
            .foregroundColor(.secondary)
            .help("断开此连接")
            .frame(width: 28)
        }
        .padding(.horizontal, DS.Spacing.m)
        .padding(.vertical, DS.Spacing.xs)
    }
}

// MARK: - Conn Detail Popup
struct ConnDetailCard: View {
    @EnvironmentObject var M: AppModel
    let conn: Conn
    let onClose: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: DS.Spacing.m) {
            HStack {
                Label("连接详情", systemImage: "info.circle.fill")
                    .font(.dsSection)
                    .foregroundColor(.primary)
                Spacer()
                Button(action: onClose) { Image(systemName: "xmark.circle.fill").foregroundColor(.secondary) }
                    .buttonStyle(.plain)
            }

            Divider().overlay(DS.Palette.separator)

            section("来源", primary: origin.title(process: conn.process),
                    secondary: origin.subtitle(sourceIP: conn.srcIP == "?" ? "" : conn.srcIP))
            section("解析", primary: dnsText, secondary: sniffText)
            section("规则", primary: conn.rule.isEmpty ? "未命中规则" : conn.rule, mono: true)
            section("出口", primary: exitText, secondary: exitNote, color: exitColor)

            Divider().overlay(DS.Palette.separator)

            VStack(alignment: .leading, spacing: DS.Spacing.xs) {
                metaRow("目标", endpointText)
                if let path = processPathText { metaRow("进程", path) }
                metaRow("网络", conn.network)
                metaRow("时间", formatStartTime(conn.start))
                metaRow("流量", "↓ \(fmtBytes(Double(conn.down))) · ↑ \(fmtBytes(Double(conn.up)))")
                metaRow("ID", conn.id)
            }
            .font(.dsCaption)
        }
        .padding(DS.Spacing.xl)
        .frame(width: 380)
        .dsOverlayChrome(radius: DS.Radius.panel)
    }

    // MARK: - 四段式辅助

    /// 本机地址读 `M.localIPs`，不自己调 `getifaddrs`。
    /// `srcIP == "?"` 表示字段缺失，必须当空串交给判定器，否则会被判成「外部」。
    private var origin: ConnOrigin {
        ConnOriginClassifier.classify(
            inboundName: conn.inboundName,
            inboundPort: conn.inboundPort,
            sourceIP: conn.srcIP == "?" ? "" : conn.srcIP,
            localIPs: M.localIPs
        )
    }

    private var dnsText: String {
        switch conn.dnsMode {
        case "fake-ip":    return "Fake-IP · 域名由内核虚拟解析"
        case "normal":     return "普通 DNS · 真实解析"
        case "redir-host": return "Redir-Host · 真实解析"
        case "":           return "内核未提供解析模式"
        default:           return conn.dnsMode
        }
    }

    private var sniffText: String {
        let s = conn.sniffHost.trimmingCharacters(in: .whitespaces)
        guard !s.isEmpty, s != conn.host else { return "" }
        return "嗅探得到真实域名 \(s)"
    }

    private var exitText: String {
        switch conn.category {
        case "direct": return "DIRECT · 直连"
        case "reject": return "REJECT · 已拒绝"
        default:
            let group = conn.group == "?" ? "未知策略" : conn.group
            return "\(group) → \(conn.node)"
        }
    }

    /// `providerChains` 在本地节点上常为空串，缺失时留白，不猜测来源。
    private var exitNote: String {
        conn.providerChain.isEmpty ? "" : "节点来自订阅 \(conn.providerChain)"
    }

    private var exitColor: Color {
        switch conn.category {
        case "direct": return .secondary
        case "reject": return DS.Palette.error
        default:       return DS.Palette.accent
        }
    }

    /// fake-ip 下域名连接的 `destinationIP` 常为空（实测 72 条中 59 条），此时用
    /// `remoteDestination` 兜底，并且必须带上端口。
    private var endpointText: String {
        let target: String
        if conn.dstIP == "?", !conn.remoteDestination.isEmpty {
            target = conn.remoteDestination
        } else {
            target = conn.dstIP
        }
        let endpoint = conn.port.isEmpty ? target : "\(target):\(conn.port)"
        return "\(conn.host) · \(endpoint)"
    }

    private var processPathText: String? {
        let p = conn.processPath.trimmingCharacters(in: .whitespaces)
        guard !p.isEmpty, p != "—" else { return nil }
        return p
    }

    private func section(_ title: String, primary: String, secondary: String = "",
                         color: Color = .primary, mono: Bool = false) -> some View {
        HStack(alignment: .top, spacing: DS.Spacing.s) {
            Text(title)
                .font(.dsCaption)
                .foregroundColor(.secondary)
                .frame(width: 32, alignment: .leading)
            VStack(alignment: .leading, spacing: DS.Spacing.xs) {
                Text(primary)
                    .font(mono ? .dsMono : .dsBodyMedium)
                    .foregroundColor(color)
                    .textSelection(.enabled)
                    .lineLimit(2)
                    .truncationMode(.middle)
                if !secondary.isEmpty {
                    Text(secondary)
                        .font(.dsCaption)
                        .foregroundColor(.secondary)
                        .textSelection(.enabled)
                        .lineLimit(2)
                        .truncationMode(.middle)
                }
            }
            Spacer(minLength: 0)
        }
    }

    private func metaRow(_ label: String, _ value: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: DS.Spacing.s) {
            Text(label)
                .foregroundColor(.secondary)
                .frame(width: 32, alignment: .leading)
            Text(value)
                .font(.dsMono)
                .foregroundColor(.secondary)
                .textSelection(.enabled)
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer(minLength: 0)
        }
    }

    private func formatStartTime(_ isoString: String) -> String {
        let formatter = Self.isoFormatter
        if let date = formatter.date(from: isoString) {
            return Self.displayFormatter.string(from: date)
        }
        return String(isoString.prefix(19)).replacingOccurrences(of: "T", with: " ")
    }

    private static let isoFormatter: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()
    private static let displayFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return f
    }()
}


@MainActor final class ConnectionsViewModel: ObservableObject {
    @Published var conns: [Conn] = []
    @Published var closedConnections: [Conn] = []

    private var wsHandle: WSHandle?
    private var fallbackTimer: Timer?
    private let api = MihomoClient.shared
    private let M = AppModel.shared

    /// Lets an identical repeated payload skip the full decode.
    private var lastPayloadFingerprint: UInt64 = 0

    private var prevConnById: [String: Conn] = [:]

    /// 上一次快照的字节基线，由 VM 自持。`M.prevConnBytes` 会被 `recordHistoryOnly` 覆盖成本次字节，
    /// 所以差值必须在调用它**之前**用这份基线算，否则速率恒为 0。
    private var vmPrevBytes: [String: (up: Int64, down: Int64)] = [:]

    func start() {
        guard api.reachable else { return }
        // reachable 可能反复翻转并再次触发 start()；重复建立会泄漏旧 Timer。
        guard wsHandle == nil else { return }

        M.isConnectionsPageActive = true

        // The 5 s fallback poll covers missed messages and mihomo not pushing after a reconnect.
        startWebSocket()
        fallbackTimer = Timer.scheduledTimer(withTimeInterval: 5.0, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in await self?.fallbackPoll() }
        }
    }

    func stop() {
        wsHandle?.cancel()
        wsHandle = nil
        fallbackTimer?.invalidate()
        fallbackTimer = nil

        M.isConnectionsPageActive = false

        conns.removeAll(keepingCapacity: false)
        closedConnections.removeAll(keepingCapacity: false)
        prevConnById.removeAll(keepingCapacity: false)
        vmPrevBytes.removeAll(keepingCapacity: false)
        lastPayloadFingerprint = 0
    }

    private func startWebSocket() {
        wsHandle?.cancel()
        wsHandle = api.streamRaw("/connections") { [weak self] data in
            Task { @MainActor [weak self] in
                self?.onConnectionsData(data)
            }
        }
    }

    private func fallbackPoll() async {
        guard api.reachable else { return }
        do {
            let s = try await api.fetchConnectionsSnapshot()
            onConnections(s)
        } catch {
        }
    }

    private func onConnectionsData(_ data: Data) {
        // Identical bytes: skip decoding and diffing.
        let fingerprint = Self.fingerprint(of: data)
        if fingerprint == lastPayloadFingerprint && !conns.isEmpty { return }
        lastPayloadFingerprint = fingerprint

        autoreleasepool {
            guard let s = try? JSONDecoder().decode(ConnectionsSnapshot.self, from: data) else { return }
            onConnections(s)
        }
    }

    private func onConnections(_ s: ConnectionsSnapshot) {
        let items = s.connections ?? []

        // 顺序不可换：必须先算速率，再调用会覆盖 M.prevConnBytes 的 recordHistoryOnly。
        var rates: [String: (up: Int64, down: Int64)] = [:]
        var nextPrev: [String: (up: Int64, down: Int64)] = [:]
        rates.reserveCapacity(items.count)
        nextPrev.reserveCapacity(items.count)
        for c in items {
            if let prev = vmPrevBytes[c.id] {
                rates[c.id] = (max(0, c.upload - prev.up), max(0, c.download - prev.down))
            }
            nextPrev[c.id] = (c.upload, c.download)
        }
        vmPrevBytes = nextPrev

        M.recordHistoryOnly(from: s)

        autoreleasepool {
            if prevConnById.isEmpty {
                for c in M.cachedConns { prevConnById[c.id] = c }
            }

            var next: [Conn] = []
            next.reserveCapacity(items.count)
            var activeIDs = Set<String>(minimumCapacity: items.count)

            for c in items {
                activeIDs.insert(c.id)
                let upRate = rates[c.id]?.up ?? 0
                let downRate = rates[c.id]?.down ?? 0

                let prevConn = prevConnById[c.id]
                let conn = Conn(
                    id: c.id,
                    host: c.metadata.host?.isEmpty == false ? c.metadata.host! : (c.metadata.destinationIP ?? "?"),
                    dstIP: c.metadata.destinationIP ?? "?",
                    srcIP: c.metadata.sourceIP ?? "?",
                    port: c.metadata.destinationPort ?? "",
                    network: c.metadata.network == "tcp" ? "TCP" : c.metadata.network.uppercased(),
                    process: c.metadata.process ?? "—",
                    processPath: c.metadata.processPath ?? "—",
                    chains: c.chains,
                    chain: prevConn?.chain ?? c.chains.reversed().joined(separator: " → "),
                    group: c.chains.last ?? "?",
                    node: c.chains.first ?? "?",
                    rule: prevConn?.rule ?? (c.rulePayload.isEmpty ? c.rule : "\(c.rule),\(c.rulePayload)"),
                    ruleType: c.rule,
                    up: c.upload, down: c.download,
                    upRate: upRate, downRate: downRate,
                    start: c.start,
                    // 热路径只取原文，归一化留给详情卡片按需进行。
                    inboundName: c.metadata.inboundName ?? "",
                    inboundPort: c.metadata.inboundPort ?? "",
                    dnsMode: c.metadata.dnsMode ?? "",
                    sniffHost: c.metadata.sniffHost ?? "",
                    remoteDestination: c.metadata.remoteDestination ?? "",
                    // providerChains 与 chains 同序，第 0 位才是叶节点所属订阅。不能改成「第一个非空」，
                    // 否则会把外层策略组的 provider 当成叶节点的来源。
                    providerChain: c.providerChains?.first ?? ""
                )
                next.append(conn)
            }

            var newClosed = [Conn]()
            for conn in M.cachedConns {
                if !activeIDs.contains(conn.id) {
                    var closedConn = conn
                    closedConn.upRate = 0
                    closedConn.downRate = 0
                    newClosed.append(closedConn)
                }
            }

            // 这两个缓存只能经 Model 写入，顺序由 `adoptConnectionSnapshot` 保证。
            M.adoptConnectionSnapshot(active: next, newClosed: newClosed)

            prevConnById.removeAll(keepingCapacity: true)
            for c in M.cachedConns { prevConnById[c.id] = c }

            conns = M.cachedConns
            closedConnections = M.cachedClosedConnections
        }

        // Do not sample App memory here: it has its own sampler, and writing it on every tick would
        // republish `live`.
    }

    /// Byte count plus a rolling hash of the first and last 256 bytes, to avoid hashing 200 KB+ of JSON.
    private static func fingerprint(of data: Data) -> UInt64 {
        var hash: UInt64 = UInt64(data.count)
        let prefix = min(256, data.count)
        for i in 0..<prefix {
            hash = hash &* 31 &+ UInt64(data[data.startIndex + i])
        }
        if data.count > 256 {
            let suffixStart = data.count - min(256, data.count - 256)
            for i in suffixStart..<data.count {
                hash = hash &* 31 &+ UInt64(data[data.startIndex + i])
            }
        }
        return hash
    }
}
