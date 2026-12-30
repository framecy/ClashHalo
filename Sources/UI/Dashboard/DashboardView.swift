import SwiftUI

struct DashboardPage: View {
    @EnvironmentObject var M: AppModel
    enum Range { case today, month }
    @State private var range: Range = .today
    @State private var chartWindow: TimeInterval = 60

    private var rangePicker: some View {
        DSSegmentedControl(selection: $range, choices: [
            DSChoice("今日", Range.today),
            DSChoice("本月", Range.month)
        ])
        .frame(width: 120)
    }

    private var zashboardButton: some View {
        Button { M.openZashboard() } label: {
            Label("面板", systemImage: "safari")
        }
        .dsButton()
    }

    var body: some View {
        VStack(spacing: 0) {
            PageToolbar(title: greeting()) {
                zashboardButton
                rangePicker
            }
            ScrollView {
                VStack(alignment: .leading, spacing: DS.Spacing.l) {
                    // 内核不可达时要明确说出来，否则整页 0 值会被读成「今天没有流量」。历史统计来自磁盘，照常展示。
                    if !M.reachable {
                        HStack(spacing: DS.Spacing.m) {
                            Image(systemName: "exclamationmark.triangle")
                                .font(DS.Icon.font(DS.Icon.md, weight: .medium))
                                .symbolRenderingMode(.monochrome)
                                .foregroundStyle(DS.Palette.warn)
                            Text("内核未连接，实时数据不可用；以下为历史统计。")
                                .font(.dsBody)
                                .foregroundStyle(.secondary)
                            Spacer(minLength: 0)
                            Button { Task { await M.reconnect() } } label: {
                                Label("重试", systemImage: "arrow.clockwise")
                            }
                            .dsButton()
                        }
                        .padding(DS.Spacing.m)
                        .dsCardChrome()
                    }

                    if GettingStartedCard.shouldShowOnDashboard(M) {
                        GettingStartedCard()
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }

                    HStack(spacing: DS.Spacing.l) {
                        BarStat("总下载", fmtBytes(Double(M.downloadTotal)), "arrow.down.circle.fill", DS.Palette.download)
                            .frame(height: DS.Layout.statHeight)
                            .frame(maxWidth: .infinity)
                        BarStat("总上传", fmtBytes(Double(M.uploadTotal)), "arrow.up.circle.fill", DS.Palette.upload)
                            .frame(height: DS.Layout.statHeight)
                            .frame(maxWidth: .infinity)
                        BarStat("连接数", "\(M.activeConnectionsCount)", "link.circle.fill", DS.Palette.info)
                            .frame(height: DS.Layout.statHeight)
                            .frame(maxWidth: .infinity)
                        BarStat("访问目标", "\(uniqueHosts)", "scope", DS.Palette.warn)
                            .frame(height: DS.Layout.statHeight)
                            .frame(maxWidth: .infinity)
                    }

                    // The empty sizing row only defines 4 equal columns; the default row spacing would add a stray
                    // gap above the chart.
                    Grid(horizontalSpacing: DS.Spacing.l, verticalSpacing: 0) {
                        GridRow {
                            Color.clear.frame(height: 0).frame(maxWidth: .infinity)
                            Color.clear.frame(height: 0).frame(maxWidth: .infinity)
                            Color.clear.frame(height: 0).frame(maxWidth: .infinity)
                            Color.clear.frame(height: 0).frame(maxWidth: .infinity)
                        }
                        GridRow {
                            Card(title: "流量趋势", icon: "chart.xyaxis.line", actions: {
                                DSMenuPicker(selection: $chartWindow, choices: [
                                    DSChoice("1 分钟", 60.0),
                                    DSChoice("5 分钟", 300.0),
                                    DSChoice("10 分钟", 600.0)
                                ])
                                .frame(width: 92)
                                DSMenuPicker(selection: $M.trafficRefreshInterval, choices: [
                                    DSChoice("1s", 1.0),
                                    DSChoice("2s", 2.0),
                                    DSChoice("3s", 3.0),
                                    DSChoice("5s", 5.0),
                                    DSChoice("10s", 10.0)
                                ])
                                .frame(width: 72)
                            }) {
                                TrafficLiveBody(live: M.live, window: chartWindow)
                            }
                            .frame(height: DS.Layout.cardRow)
                            .gridCellColumns(3)

                            MemoryLiveColumn(live: M.live)
                                .frame(height: DS.Layout.cardRow)
                                .gridCellColumns(1)
                        }
                    }

                    HStack(spacing: DS.Spacing.l) {
                        Card(title: "流量分布", icon: "chart.pie.fill") {
                            distribution
                        }
                        .frame(height: DS.Layout.cardRow)
                        .frame(maxWidth: .infinity)

                        Card(title: "策略组排名 · 当前活跃连接", icon: "rectangle.3.group.fill") {
                            RankList(rows: policyGroupRows, accent: DS.Palette.download, mode: .bytes).equatable()
                        }
                        .frame(height: DS.Layout.cardRow)
                        .frame(maxWidth: .infinity)
                    }


                    // Hidden unless Gateway is on and has clients.
                    if M.gatewayModeOn && !M.gatewayDevices.isEmpty {
                        Card(title: "网关已接入设备 (\(M.gatewayDevices.count))",
                             icon: "desktopcomputer.network") {
                            ScrollView {
                                VStack(spacing: DS.Spacing.s) {
                                    ForEach(gatewayDevicesByRate) { dev in
                                        GatewayDeviceRow(dev: dev)
                                    }
                                }
                            }
                        }
                        .frame(height: DS.Layout.cardRow)
                    }

                    HStack(spacing: DS.Spacing.l) {
                        Card(title: "高频规则", icon: "list.number") {
                            RankList(rows: topRules, accent: DS.Palette.error, mode: .count).equatable()
                        }
                        .frame(height: DS.Layout.cardRow)
                        .frame(maxWidth: .infinity)

                        Card(title: "热门域名", icon: "globe") {
                            RankList(rows: topHosts, accent: DS.Palette.info, mode: .bytes).equatable()
                        }
                        .frame(height: DS.Layout.cardRow)
                        .frame(maxWidth: .infinity)

                        Card(title: "热门节点", icon: "server.rack") {
                            RankList(rows: topNodes, accent: DS.Palette.warn, mode: .bytes).equatable()
                        }
                        .frame(height: DS.Layout.cardRow)
                        .frame(maxWidth: .infinity)
                    }

                    HStack(spacing: DS.Spacing.l) {
                        Card(title: "热门进程", icon: "app.dashed") {
                            RankList(rows: topProcs, accent: DS.Palette.warn, mode: .bytes).equatable()
                        }
                        .frame(height: DS.Layout.cardRow)
                        .frame(maxWidth: .infinity)

                        Card(title: "节点延迟分布", icon: "speedometer", actions: {
                            Text("按当前已知节点的测速状态统计")
                                .font(.dsCaption)
                                .foregroundColor(.secondary)
                        }) {
                            LatencyHistogram(nodes: Array(M.nodes.values))
                        }
                        .frame(height: DS.Layout.cardRow)
                        .frame(maxWidth: .infinity)
                    }


            }
            .dsPageScrollInsets()
            }
        }
    }

    // MARK: aggregations (read precomputed snapshot — no per-render work)

    private var uniqueHosts: Int { M.dash.uniqueHosts }

    /// Busiest client first; the Network page orders by recency instead.
    private var gatewayDevicesByRate: [GatewayDevice] {
        M.gatewayDevices.values.sorted {
            ($0.downloadRate + $0.uploadRate, $0.lastSeen)
                > ($1.downloadRate + $1.uploadRate, $1.lastSeen)
        }
    }
    private var policyGroupRows: [Rank] { M.dash.policyGroups }
    private var topHosts: [Rank] { M.dash.hosts }
    private var topNodes: [Rank] { M.dash.nodes }
    private var topRules: [Rank] { M.dash.rules }
    private var topProcs: [Rank] { M.dash.procs }

    private var distribution: some View {
        let day = range == .today ? M.history.today : M.history.month
        return TrafficDistributionView(
            direct: day.direct,
            proxy: day.proxy,
            reject: day.reject,
            unattributed: day.unattributed,
            rejectCount: day.rejectCount ?? 0,
            proxyColor: DS.Palette.download
        ).equatable()
    }

    private func greeting() -> String {
        let h = Calendar.current.component(.hour, from: Date())
        switch h {
        case 5..<11: return "早上好，开启美好的一天 ☀️"
        case 11..<14: return "中午好，记得休息一下 🍱"
        case 14..<18: return "下午好，保持专注 ☕"
        case 18..<22: return "晚上好，放松心情 🌙"
        default: return "夜深了，注意身体 🦉"
        }
    }
}

struct TrafficDistributionView: View, Equatable {
    let direct: Double
    let proxy: Double
    let reject: Double
    let unattributed: Double
    let rejectCount: Int
    let proxyColor: Color

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.direct == rhs.direct && lhs.proxy == rhs.proxy && lhs.reject == rhs.reject
            && lhs.unattributed == rhs.unattributed && lhs.rejectCount == rhs.rejectCount
            && lhs.proxyColor == rhs.proxyColor
    }

    struct TrafficSlice: Identifiable {
        let name: String
        let value: Double
        let color: Color
        var id: String { name }
    }

    var body: some View {
        let data: [TrafficSlice] = [
            TrafficSlice(name: "直连", value: Double(direct), color: DS.Palette.info),
            TrafficSlice(name: "代理", value: Double(proxy), color: proxyColor),
            TrafficSlice(name: "拦截", value: Double(reject), color: DS.Palette.error),
            TrafficSlice(name: "未归属", value: Double(unattributed), color: DS.Palette.roleOther)
        ]
        let totalValue = direct + proxy + reject + unattributed
        func percent(_ value: Double) -> String {
            guard totalValue > 0 else { return "0%" }
            return String(format: "%.0f%%", value / totalValue * 100)
        }

        return HStack(spacing: DS.Spacing.xxxl) {
            ZStack {
                Canvas { context, size in
                    let total = direct + proxy + reject + unattributed
                    guard total > 0 else {
                        var path = Path()
                        let center = CGPoint(x: size.width / 2, y: size.height / 2)
                        let radius = min(size.width, size.height) / 2
                        let lineWidth = radius * 0.28
                        let strokeRadius = radius - lineWidth / 2
                        path.addArc(center: center, radius: strokeRadius, startAngle: .zero, endAngle: .degrees(360), clockwise: false)
                        context.stroke(path, with: .color(DS.Palette.hairline), style: StrokeStyle(lineWidth: lineWidth))
                        return
                    }
                    let center = CGPoint(x: size.width / 2, y: size.height / 2)
                    let radius = min(size.width, size.height) / 2
                    let lineWidth = radius * 0.28
                    let strokeRadius = radius - lineWidth / 2

                    var startAngle = Angle.degrees(-90)
                    for slice in data {
                        guard slice.value > 0 else { continue }
                        let angle = Angle.degrees(360 * (slice.value / total))
                        let endAngle = startAngle + angle
                        var path = Path()
                        path.addArc(center: center, radius: strokeRadius, startAngle: startAngle, endAngle: endAngle, clockwise: false)
                        context.stroke(path, with: .color(slice.color), style: StrokeStyle(lineWidth: lineWidth, lineCap: .butt))
                        startAngle = endAngle
                    }
                }
                .frame(width: 110, height: 110)

                VStack(spacing: 2) {
                    Text("总计").font(.dsBody).foregroundColor(.secondary)
                    Text(fmtBytes(direct + proxy + reject + unattributed))
                        .font(.dsLabelBold)
                        .lineLimit(1)
                        .minimumScaleFactor(0.5)
                }
                .padding(.horizontal, DS.Spacing.xxl)
            }
            .frame(width: 120, height: 120)

            VStack(spacing: DS.Spacing.l) {
                legendRow("直连", "\(percent(direct)) · \(fmtBytes(direct))", DS.Palette.info)
                legendRow("代理", "\(percent(proxy)) · \(fmtBytes(proxy))", proxyColor)
                legendRow("拦截", rejectCount > 0 ? "\(percent(reject)) · \(rejectCount) 次 · \(fmtBytes(reject))" : "\(percent(reject)) · \(fmtBytes(reject))", DS.Palette.error)
                if unattributed > 0 {
                    legendRow("未归属", "\(percent(unattributed)) · \(fmtBytes(unattributed))", DS.Palette.roleOther)
                }
            }
        }
        .padding(.vertical, DS.Spacing.s)
        .padding(.horizontal, DS.Spacing.s)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("流量分布：直连 \(percent(direct))，代理 \(percent(proxy))，拦截 \(percent(reject))" + (unattributed > 0 ? "，未归属 \(percent(unattributed))" : ""))
    }

    private func legendRow(_ l: String, _ v: String, _ c: Color) -> some View {
        HStack(spacing: DS.Spacing.m) {
            Circle().fill(c).frame(width: 8, height: 8)
            Text(l).font(.dsBodyMedium).foregroundColor(.secondary).fixedSize()
            Spacer()
            Text(v).font(.dsMonoBold).fixedSize()
        }
        .frame(maxWidth: .infinity)
    }


}

// MARK: - Dashboard visual summaries

struct LatencyHistogram: View {
    let nodes: [Node]

    private struct Bin: Identifiable {
        let label: String
        let count: Int
        var id: String { label }
    }

    private var bins: [Bin] {
        var lt50 = 0, b50 = 0, b100 = 0, b250 = 0, b500 = 0, timeout = 0, untested = 0, peer = 0
        for node in nodes {
            switch node.delayStatus {
            case .ok:
                if node.delay == TailscaleLatency.peerOnlySentinel { peer += 1 }
                else if node.delay > 0 && node.delay < 50 { lt50 += 1 }
                else if node.delay < 100 { b50 += 1 }
                else if node.delay < 250 { b100 += 1 }
                else if node.delay < 500 { b250 += 1 }
                else { b500 += 1 }
            case .timeout, .error, .stale: timeout += 1
            case .untested, .testing: untested += 1
            }
        }
        var result = [Bin(label: "<50ms", count: lt50), Bin(label: "50–99", count: b50),
                      Bin(label: "100–249", count: b100), Bin(label: "250–499", count: b250),
                      Bin(label: "≥500", count: b500), Bin(label: "超时", count: timeout),
                      Bin(label: "未测", count: untested)]
        if peer > 0 { result.append(Bin(label: "对等", count: peer)) }
        return result
    }

    var body: some View {
        let rows = bins
        let maxCount = max(rows.map(\.count).max() ?? 0, 1)
        VStack(alignment: .leading, spacing: DS.Spacing.xs) {
            ForEach(rows) { bin in
                HStack(spacing: DS.Spacing.s) {
                    Text(bin.label).font(.dsCaption).foregroundColor(.secondary).frame(width: 52, alignment: .leading)
                    GeometryReader { geo in
                        ZStack(alignment: .leading) {
                            Capsule().fill(DS.Palette.track)
                            Capsule().fill(bin.label == "超时" ? DS.Palette.error : DS.Palette.info)
                                .frame(width: max(2, geo.size.width * CGFloat(bin.count) / CGFloat(maxCount)))
                        }
                    }
                    .frame(height: 6)
                    Text("\(bin.count)").font(.dsMono).foregroundColor(.secondary).frame(width: 28, alignment: .trailing)
                }
                .frame(height: 14)
            }
        }
        .accessibilityElement()
        .accessibilityLabel("节点延迟分布")
    }
}

// MARK: - Components

struct Rank: Identifiable, Equatable {
    var id: String { name }
    let name: String
    let value: Double

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.name == rhs.name && lhs.value == rhs.value
    }
}

struct DashStats: Equatable {
    var policyGroups: [Rank] = []
    var hosts: [Rank] = []
    var nodes: [Rank] = []
    var procs: [Rank] = []
    var rules: [Rank] = []
    var uniqueHosts = 0
}

struct RankList: View, Equatable {
    enum Mode { case bytes, count }
    let rows: [Rank]
    let accent: Color
    let mode: Mode

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.rows == rhs.rows && lhs.accent == rhs.accent && lhs.mode == rhs.mode
    }

    var body: some View {
        let mx = max(rows.first?.value ?? 1, 1)
        VStack(spacing: DS.Spacing.m - 2) {
            if rows.isEmpty {
                Text("暂无活跃数据").font(.dsBody).foregroundColor(.secondary)
                    .frame(maxWidth: .infinity, minHeight: 120, alignment: .center)
            }
            ForEach(Array(rows.enumerated()), id: \.element.id) { i, r in
                VStack(spacing: DS.Spacing.xs) {
                    HStack(spacing: DS.Spacing.s) {
                        Text("\(i+1)").font(.dsMono).foregroundColor(.secondary).frame(width: 14, alignment: .leading)
                        Text(r.name).font(.dsBody).lineLimit(1).truncationMode(.middle).help(r.name)
                        Spacer()
                        Text(mode == .bytes ? fmtBytes(r.value) : "\(Int(r.value))")
                            .font(.dsMono).foregroundColor(.secondary)
                    }
                    Capsule().fill(DS.Palette.track).frame(height: 2)
                        .overlay(alignment: .leading) {
                            GeometryReader { g in
                                Capsule().fill(accent.opacity(0.6))
                                    .frame(width: max(2, g.size.width * r.value / mx), height: 2)
                            }
                        }
                }
            }
        }
    }
}

struct BarStat: View {
    let label, value, icon: String; let color: Color
    init(_ l: String, _ v: String, _ i: String, _ c: Color) { label = l; value = v; icon = i; color = c }
    var body: some View {
        HStack(spacing: DS.Spacing.m) {
            Image(systemName: icon).font(DS.Icon.font(DS.Icon.md)).foregroundColor(color)
            VStack(alignment: .leading, spacing: 2) {
                Text(label).font(.dsBody).foregroundColor(.secondary)
                Text(value).font(.dsStatValue)
            }
            Spacer()
        }
        .padding(.horizontal, DS.Spacing.l)
        .frame(height: DS.Layout.statHeight)
        .frame(maxWidth: .infinity)
        .dsCardChrome()
    }
}

struct MiniStat: View {
    let title, value: String; let sub: String?; let icon: String; let color: Color
    init(_ title: String, _ value: String, sub: String?, icon: String, color: Color) {
        self.title = title; self.value = value; self.sub = sub; self.icon = icon; self.color = color
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: DS.Spacing.s - 2) {
                Image(systemName: icon).font(.dsBody).foregroundColor(color)
                Text(title).font(.dsBodyMedium).foregroundColor(.secondary)
            }
            Spacer(minLength: 0)
            HStack(alignment: .firstTextBaseline) {
                Text(value).font(.dsStatValue)
                if let sub {
                    Spacer()
                    Text(sub).font(.dsBody).foregroundColor(.secondary)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, DS.Spacing.l).padding(.vertical, DS.Spacing.m)
        .dsCardChrome()
    }
}

// MARK: - Traffic sparkline

struct TrafficSparkline: View, Equatable {
    let samples: [TrafficSample]
    let accent: Color
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hoverX: CGFloat? = nil

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.samples == rhs.samples && lhs.accent == rhs.accent
    }

    var body: some View {
        let down = samples.map(\.down)
        let up = samples.map(\.up)
        GeometryReader { geo in
            ZStack(alignment: .topLeading) {
                Canvas { context, size in
                    let gridColor = DS.Palette.hairline
                    for i in 0...4 {
                        let y = size.height * CGFloat(i) / 4
                        var line = Path()
                        line.move(to: CGPoint(x: 0, y: y))
                        line.addLine(to: CGPoint(x: size.width, y: y))
                        context.stroke(line, with: .color(i == 4 ? DS.Palette.border : gridColor), lineWidth: 0.6)
                    }
                    for i in 1...5 {
                        let x = size.width * CGFloat(i) / 6
                        var line = Path()
                        line.move(to: CGPoint(x: x, y: 0))
                        line.addLine(to: CGPoint(x: x, y: size.height))
                        context.stroke(line, with: .color(gridColor.opacity(0.7)), lineWidth: 0.5)
                    }

                    guard down.count > 1, up.count > 1, size.width > 0, size.height > 0 else { return }
                    let maxV = max(down.max() ?? 1, up.max() ?? 1, 1)
                    let stepX = size.width / CGFloat(down.count - 1)
                    func point(_ value: Double, _ i: Int) -> CGPoint {
                        CGPoint(x: CGFloat(i) * stepX,
                                y: size.height * (1 - CGFloat(min(max(value / maxV, 0), 1))))
                    }

                    func areaPath(_ values: [Double]) -> Path {
                        var p = Path()
                        for (i, v) in values.enumerated() {
                            let pt = point(v, i)
                            if i == 0 { p.move(to: pt) } else { p.addLine(to: pt) }
                        }
                        p.addLine(to: CGPoint(x: size.width, y: size.height))
                        p.addLine(to: CGPoint(x: 0, y: size.height))
                        p.closeSubpath()
                        return p
                    }
                    func linePath(_ values: [Double]) -> Path {
                        var p = Path()
                        for (i, v) in values.enumerated() {
                            let pt = point(v, i)
                            if i == 0 { p.move(to: pt) } else { p.addLine(to: pt) }
                        }
                        return p
                    }

                    // Solid vs dashed line, so color is not the only distinction for color-blind users.
                    context.fill(areaPath(down), with: .linearGradient(
                        Gradient(colors: [DS.Palette.download.opacity(0.22), DS.Palette.download.opacity(0.02)]),
                        startPoint: .zero, endPoint: CGPoint(x: 0, y: size.height)))
                    context.fill(areaPath(up), with: .linearGradient(
                        Gradient(colors: [accent.opacity(0.18), accent.opacity(0.01)]),
                        startPoint: .zero, endPoint: CGPoint(x: 0, y: size.height)))
                    context.stroke(linePath(down), with: .color(DS.Palette.download), style: StrokeStyle(lineWidth: 1.6, lineJoin: .round))
                    context.stroke(linePath(up), with: .color(accent), style: StrokeStyle(lineWidth: 1.5, lineJoin: .round, dash: [4, 3]))

                    if let hoverX, let idx = hoverIndex(x: hoverX, width: size.width, count: down.count) {
                        let x = CGFloat(idx) * stepX
                        var cross = Path()
                        cross.move(to: CGPoint(x: x, y: 0))
                        cross.addLine(to: CGPoint(x: x, y: size.height))
                        context.stroke(cross, with: .color(DS.Palette.info.opacity(0.55)), lineWidth: 0.8)
                        for (value, color) in [(down[idx], DS.Palette.download), (up[idx], accent)] {
                            let pt = point(value, idx)
                            context.fill(Path(ellipseIn: CGRect(x: pt.x - 2.5, y: pt.y - 2.5, width: 5, height: 5)), with: .color(color))
                        }
                    }
                }
                if let hoverX, let idx = hoverIndex(x: hoverX, width: geo.size.width, count: samples.count) {
                    let sample = samples[idx]
                    VStack(alignment: .leading, spacing: 1) {
                        Text(sample.at.formatted(date: .omitted, time: .standard))
                            .foregroundColor(.secondary)
                        Text("↓ \(fmtRate(sample.down))  ↑ \(fmtRate(sample.up))")
                            .foregroundColor(.primary)
                    }
                    .font(.dsCaption)
                    .padding(.horizontal, DS.Spacing.s)
                    .padding(.vertical, DS.Spacing.xs)
                    .background(RoundedRectangle(cornerRadius: DS.Radius.chip, style: .continuous).fill(DS.Palette.overlayBg))
                    .overlay(RoundedRectangle(cornerRadius: DS.Radius.chip, style: .continuous).stroke(DS.Palette.border, lineWidth: 1))
                    .offset(x: min(max(0, hoverX - 62), max(0, geo.size.width - 130)), y: 4)
                    .allowsHitTesting(false)
                }
            }
            .contentShape(Rectangle())
            .onContinuousHover { phase in
                switch phase {
                case .active(let point): hoverX = point.x
                case .ended: hoverX = nil
                }
            }
        }
        .accessibilityElement()
        .accessibilityLabel("流量趋势，共 \(samples.count) 个采样点")
        .accessibilityValue("当前下载 \(fmtRate(samples.last?.down ?? 0))，上传 \(fmtRate(samples.last?.up ?? 0))")
    }

    private func hoverIndex(x: CGFloat, width: CGFloat, count: Int) -> Int? {
        guard count > 1, width > 0 else { return nil }
        let fraction = min(max(x / width, 0), 1)
        return Int((fraction * CGFloat(count - 1)).rounded())
    }
}

#Preview("Dashboard") {
    DashboardPage().environmentObject(AppModel.shared)
        .frame(minWidth: 1000, idealWidth: 1100, maxWidth: 1400, minHeight: 760, idealHeight: 840, maxHeight: 1100)
}

// MARK: - Live telemetry subviews
// Separate views so a traffic tick invalidates only them. They must observe `live` directly: a
// nested ObservableObject does not notify the outer object's observers, so numbers read through
// `M.live` in `DashboardPage.body` would stop updating.

struct TrafficLiveBody: View {
    @ObservedObject var live: LiveMetrics
    let window: TimeInterval
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var paused = false
    @State private var frozen: [TrafficSample] = []

    private var samples: [TrafficSample] {
        if paused { return frozen }
        let liveSamples = live.samples(in: window)
        if liveSamples.count >= 2 { return liveSamples }
        let count = max(live.downSeries.count, live.upSeries.count)
        guard count > 1 else { return liveSamples }
        let now = Date()
        let ups = live.upSeries
        let downs = live.downSeries
        let interval: TimeInterval = 2
        return (0..<count).map { (i: Int) -> TrafficSample in
            let age: TimeInterval = Double(count - 1 - i) * interval
            let up: Double = i < ups.count ? ups[i] : 0
            let down: Double = i < downs.count ? downs[i] : 0
            return TrafficSample(at: now.addingTimeInterval(-age), up: up, down: down)
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: DS.Spacing.l + 2) {
                Label(fmtRate(Double(live.curDown)), systemImage: "arrow.down")
                    .foregroundColor(DS.Palette.downloadText)
                    .font(.dsMonoBold)
                Label(fmtRate(Double(live.curUp)), systemImage: "arrow.up")
                    .foregroundColor(DS.Palette.uploadText)
                    .font(.dsMonoBold)
                Spacer()
                Button { paused.toggle(); if paused { frozen = samples } } label: {
                    Label(paused ? "继续" : "暂停", systemImage: paused ? "play.fill" : "pause.fill")
                        .font(.dsCaption)
                }
                .buttonStyle(.borderless)
                .foregroundColor(.secondary)
            }.padding(.bottom, DS.Spacing.s - 2)
            TrafficSparkline(samples: samples, accent: DS.Palette.upload)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .drawingGroup()
                .animation(DS.Motion.resolve(DS.Motion.chart, reduce: reduceMotion), value: samples)
        }
        .onChange(of: window) { _, _ in if paused { frozen = live.samples(in: window) } }
    }
}

struct MemoryLiveColumn: View {
    @ObservedObject var live: LiveMetrics

    var body: some View {
        VStack(spacing: DS.Spacing.l) {
            MiniStat("核心内存", fmtBytes(Double(live.memory)), sub: nil,
                     icon: "memorychip", color: DS.Palette.info)
                .frame(maxHeight: .infinity)
            MiniStat("应用内存", String(format: "%.0f MB", live.appMemoryMB), sub: nil,
                     icon: "app.dashed", color: DS.Palette.warn)
                .frame(maxHeight: .infinity)
        }
    }
}
