import SwiftUI

// MARK: - 网络拓扑 (topology + conflict detection)

struct LinkLine: View {
    let start: CGPoint
    let end: CGPoint
    let color: Color

    var body: some View {
        // Static stroke only: decorative `repeatForever` loops are banned by Docs/design.md.
        Path { path in
            path.move(to: start)
            let control1 = CGPoint(x: start.x + (end.x - start.x) * 0.5, y: start.y)
            let control2 = CGPoint(x: start.x + (end.x - start.x) * 0.5, y: end.y)
            path.addCurve(to: end, control1: control1, control2: control2)
        }
        .stroke(color.opacity(0.18), lineWidth: 1.5)
        .overlay(
            Path { path in
                path.move(to: start)
                let control1 = CGPoint(x: start.x + (end.x - start.x) * 0.5, y: start.y)
                let control2 = CGPoint(x: start.x + (end.x - start.x) * 0.5, y: end.y)
                path.addCurve(to: end, control1: control1, control2: control2)
            }
            .stroke(color, style: StrokeStyle(lineWidth: 1.8, lineCap: .round, lineJoin: .round, dash: [6, 6]))
        )
    }
}

struct SdwanTopologyView: View {
    @EnvironmentObject var M: AppModel
    let ifaces: [NetIface]
    let routes: [(dest: String, iface: String)]

    var body: some View {
        let activeIfaces = ifaces.filter { $0.isUp && !$0.ipv4.isEmpty }

        var rawDests = Array(Set(routes.map { $0.dest }))
        if rawDests.isEmpty {
            rawDests.append("0.0.0.0/0 (默认出口)")
        }
        let dests = Array(rawDests.sorted { a, b in
            let aIsDefault = a == "default" || a.contains("0.0.0.0")
            let bIsDefault = b == "default" || b.contains("0.0.0.0")
            if aIsDefault != bIsDefault { return aIsDefault }
            return a.localizedStandardCompare(b) == .orderedAscending
        }.prefix(8))

        let calculatedHeight = max(200, CGFloat(max(activeIfaces.count, dests.count)) * 56 + 40)

        return GeometryReader { geo in
            let w = geo.size.width
            let h = geo.size.height

            let hostPt = CGPoint(x: 55, y: h / 2)

            let ifaceCount = max(1, activeIfaces.count)
            let ifacePoints = (0..<activeIfaces.count).map { idx -> (String, CGPoint) in
                let y = h / 2 + CGFloat(idx - (ifaceCount - 1) / 2) * 54
                return (activeIfaces[idx].id, CGPoint(x: w * 0.44, y: y))
            }

            let destPoints = (0..<dests.count).map { idx -> (String, CGPoint) in
                let y = h / 2 + CGFloat(idx - (dests.count - 1) / 2) * 50
                return (dests[idx], CGPoint(x: w * 0.82, y: y))
            }

            ZStack {
                ForEach(ifacePoints, id: \.0) { ifaceId, pt in
                    let color = (activeIfaces.first(where: { $0.id == ifaceId })?.kind ?? .physical).topologyColor
                    LinkLine(start: hostPt, end: pt, color: color)
                }

                ForEach(routes.indices, id: \.self) { idx in
                    let r = routes[idx]
                    if dests.contains(r.dest),
                       let startPt = ifacePoints.first(where: { $0.0 == r.iface })?.1,
                       let endPt = destPoints.first(where: { $0.0 == r.dest })?.1 {
                        let color = (activeIfaces.first(where: { $0.id == r.iface })?.kind ?? .physical).topologyColor
                        LinkLine(start: startPt, end: endPt, color: color)
                    }
                }

                if let eth = activeIfaces.first(where: { $0.kind == .physical }),
                   let ethPt = ifacePoints.first(where: { $0.0 == eth.id })?.1,
                   let defaultDestPt = destPoints.first(where: { $0.0.contains("0.0.0.0") || $0.0 == "default" })?.1 {
                    LinkLine(start: ethPt, end: defaultDestPt, color: DS.Palette.rolePhysical)
                }

                VStack(spacing: DS.Spacing.xs) {
                    Image(systemName: "laptopcomputer").font(DS.Icon.font(DS.Icon.sm))
                    Text("本机 (Host)").font(.dsBodyBold)
                }
                .frame(width: 80, height: 48)
                .background(RoundedRectangle(cornerRadius: DS.Radius.control, style: .continuous).fill(DS.Palette.surfaceBg))
                .overlay(RoundedRectangle(cornerRadius: DS.Radius.control, style: .continuous).stroke(DS.Palette.accent, lineWidth: 1.2))
                .position(hostPt)

                ForEach(0..<activeIfaces.count, id: \.self) { idx in
                    let iface = activeIfaces[idx]
                    let pt = ifacePoints[idx].1
                    let color = iface.kind.topologyColor
                    HStack(spacing: DS.Spacing.s) {
                        Image(systemName: iface.kind.topologyIcon)
                            .foregroundColor(color)
                            .font(.dsLabel)
                            .frame(width: 16)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(iface.name).font(.dsMonoBold).lineLimit(1)
                            Text(iface.primaryIP).font(.dsMono).foregroundColor(.secondary).lineLimit(1)
                        }
                        Spacer(minLength: 0)
                    }
                    .padding(.horizontal, DS.Spacing.m - 2).padding(.vertical, DS.Spacing.s - 2)
                    .frame(width: 144, alignment: .leading)
                    .background(RoundedRectangle(cornerRadius: DS.Radius.control, style: .continuous).fill(DS.Palette.surfaceBg))
                    .overlay(RoundedRectangle(cornerRadius: DS.Radius.control, style: .continuous).stroke(color.opacity(0.7), lineWidth: 1.0))
                    .position(pt)
                }

                ForEach(0..<dests.count, id: \.self) { idx in
                    let dest = dests[idx]
                    let pt = destPoints[idx].1
                    HStack(spacing: DS.Spacing.s) {
                        Image(systemName: "arrow.up.right.circle.fill").foregroundColor(.secondary).font(.dsBody)
                        Text(dest).font(.dsMono).lineLimit(1)
                        Spacer(minLength: 0)
                    }
                    .padding(.horizontal, DS.Spacing.m - 2).padding(.vertical, DS.Spacing.s - 2)
                    .frame(width: 110, alignment: .leading)
                    .background(RoundedRectangle(cornerRadius: DS.Radius.control, style: .continuous).fill(DS.Palette.surfaceBg))
                    .overlay(RoundedRectangle(cornerRadius: DS.Radius.control, style: .continuous).stroke(DS.Palette.border, lineWidth: 1.0))
                    .position(pt)
                }
            }
        }
        .frame(height: calculatedHeight)
        .padding(DS.Spacing.m - 2)
        .clipped()
        .dsCardChrome()
        .overlay(alignment: .bottomTrailing) {
            if rawDests.count > dests.count {
                Text("仅显示前 \(dests.count) 个目标，共 \(rawDests.count) 个")
                    .font(.dsCaption)
                    .foregroundColor(.secondary)
                    .padding(.horizontal, DS.Spacing.s)
                    .padding(.vertical, DS.Spacing.xs)
                    .background(Capsule().fill(DS.Palette.overlayBg))
                    .padding(DS.Spacing.m)
            }
        }
    }
}

struct SdwanPage: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @EnvironmentObject var M: AppModel
    @State private var ifaces: [NetIface] = []
    @State private var routes: [(dest: String, iface: String)] = []
    @State private var conflicts: [RouteConflict] = []
    @State private var dnsDrift: [Coexistence.ResolverDrift] = []
    @State private var repairingDNS = false
    /// 共存 DNS 预设（`fake-ip-filter` + `nameserver-policy`）里还没写进 config.yaml 的项。
    @State private var dnsPresetMissing: [String] = []
    /// 重入守卫：这条链会改写文件并 reload，并行执行会产生互相覆盖的备份。
    @State private var applyingDNSPreset = false
    /// 重入守卫：并行执行两条修复链会互相覆盖 route-exclude-address 的归属记录。
    @State private var repairingRoutes = false
    @State private var confirmingPeerReplay = false
    @State private var replayingPeerRoutes = false
    @State private var subnetGaps: [Coexistence.PeerSubnetGap] = []
    /// Whether the local tailscaled accepts subnet routes. nil means it cannot be asked (CLI absent or
    /// daemon down); the repair button then stays hidden instead of guessing "off".
    @State private var tsAcceptsRoutes: Bool? = nil
    /// Reentry guard: tailscaled installs the routes asynchronously after the pref flips.
    @State private var repairingSubnets = false
    /// Another tunnel holding the unscoped default route. Reported, never "repaired".
    @State private var defaultRouteHolder: String? = nil

    private static let clock: DateFormatter = {
        let f = DateFormatter(); f.dateFormat = "HH:mm:ss"; return f
    }()

    private var sdwanCount: Int { ifaces.filter { $0.kind.sdwan }.count }
    /// Subnet gaps are deliberately excluded: the repair injects `route-exclude-address`, which does
    /// nothing for an absent peer route.
    private var hasConflicts: Bool { !conflicts.isEmpty || defaultRouteHolder != nil }

    /// The only safe repair is flipping tailscaled's own `--accept-routes`; installing the prefix
    /// ourselves would conflict with routes tailscaled owns.
    private var subnetRepairAction: TailscaleSubnetRouting.Action {
        // Only a missing route can be caused by `--accept-routes` being off. A prefix that points at the
        // wrong interface is a different fault.
        TailscaleSubnetRouting.action(acceptsRoutes: tsAcceptsRoutes,
                                      gaps: subnetGaps.filter(\.isMissing).count)
    }

    var body: some View {
        VStack(spacing: 0) {
            PageToolbar(title: "网络拓扑") {
                Button { rescan() } label: { Label("重新扫描", systemImage: "arrow.clockwise") }
                    .dsButton()
            }

            ScrollView {
                VStack(spacing: DS.Spacing.m) {
                    HStack(spacing: DS.Spacing.m) {
                        Image(systemName: "shield.lefthalf.filled").font(DS.Icon.font(DS.Icon.lg))
                            .foregroundColor(hasConflicts ? DS.Palette.warn : DS.Palette.accent)
                        VStack(alignment: .leading, spacing: DS.Spacing.xs / 2) {
                            Text(hasConflicts ? "检测到路由冲突" : "智能路由隔离已生效").font(.dsLabelBold)
                            if let holder = defaultRouteHolder {
                                Text("接口 \(holder) 持有全局默认路由（非作用域限定），与本机 TUN 争夺出口。"
                                     + "需在该隧道一侧处理——关闭本应用的自动路由只会让 TUN 失去全部路由。")
                                    .font(.dsBody).foregroundColor(.secondary)
                            } else if !conflicts.isEmpty {
                                let desc = conflicts.prefix(2)
                                    .map { "\($0.sdwanIface) \($0.sdwanRoute) 被 \($0.tunRoute) 遮蔽" }
                                    .joined(separator: "；")
                                Text("TUN 路由遮蔽网络拓扑网段：\(desc)。")
                                    .font(.dsBody).foregroundColor(.secondary)
                            } else if !subnetGaps.isEmpty {
                                Text("代理未抢占路由，但有 \(subnetGaps.count) 个对端网段不可达"
                                     + (subnetRepairAction == .acceptRoutes ? "，可在下方一键修复。" : "，详见下方。"))
                                    .font(.dsBody).foregroundColor(.secondary)
                            } else {
                                Text("代理仅注入精确网段，未抢占网络拓扑路由；\(sdwanCount) 个接口路由完整。")
                                    .font(.dsBody).foregroundColor(.secondary)
                            }
                        }
                        Spacer()
                        if hasConflicts {
                            // 只有默认路由冲突时修复无效：排除条目改变不了默认路由归属，所以禁用按钮并说明。
                            let repairable = !conflicts.isEmpty
                            Button(repairingRoutes ? "修复中…" : "一键修复") {
                                // 整条修复链期间禁止并行第二条，防止归属记录互相覆盖。
                                guard !repairingRoutes else { return }
                                repairingRoutes = true
                                Task {
                                    defer { repairingRoutes = false }
                                    let plan = Coexistence.plan(await Coexistence.detect())
                                    // `PATCH /configs` replaces nested objects, so the whole tun block must be restated;
                                    // sending route-exclude-address alone sets enable=false and tears TUN down.
                                    // Never disable auto-route here: TUN would then install no routes at all.
                                    var fix = M.tunPatchBody(enable: M.tunOn)
                                    var injected: [String] = []
                                    // 排除表有两个源（对端 + 直连采纳），必须走同一个合并点，
                                    // 否则用户采纳的直连网段会被静默撤回。
                                    M.refreshDirectExclusions()
                                    if let ex = M.routeExclusionBody(
                                        RouteExclusionSources(peer: plan.routeExcludes,
                                                              direct: M.directExcludeActive)) {
                                        fix["route-exclude-address"] = ex.merged
                                        injected = ex.record
                                    }
                                    // IPv6 断供排除 2000::/3 必须在多源合并**之后**追加，先写会被 ex.merged 整块覆盖。
                                    M.applyIPv6ExclusionIfNeeded(&fix)
                                    // Claim provenance only for an applied PATCH. Otherwise the user's own entries would be recorded
                                    // as ours and deleted by the next withdrawal.
                                    let ok = await M.patch(["tun": fix])
                                    if ok {
                                        Coexistence.commitProvenance(
                                            field: "route-exclude-address",
                                            injected: injected
                                        )
                                    }
                                    try? await Task.sleep(nanoseconds: 800_000_000)
                                    rescan()
                                }
                            }
                            .dsButton(.warning)
                            .disabled(!repairable || repairingRoutes)
                            .help(repairable ? "" : "全局默认路由由 \(defaultRouteHolder ?? "其他隧道") 持有，需在该隧道一侧处理，本应用无法代为修复")
                        } else {
                            VStack {
                                Text("0").font(.dsStatValue)
                                    .foregroundColor(DS.Palette.accentText)
                                Text("路由冲突").font(.dsBody).foregroundColor(.secondary)
                            }
                        }
                    }
                    .padding(DS.Spacing.l)
                    .dsCardChrome()

                    if let r = M.lastRouteRepair {
                        Card(title: "自动路由修复 · \(Self.clock.string(from: r.at))",
                             icon: "wrench.and.screwdriver.fill") {
                            VStack(alignment: .leading, spacing: DS.Spacing.xs) {
                                ForEach(r.fixed, id: \.self) { line in
                                    HStack(spacing: DS.Spacing.s) {
                                        Image(systemName: "checkmark.circle.fill")
                                            .foregroundColor(DS.Palette.accent).font(.dsBody).frame(width: 20)
                                        Text(line).font(.dsMono)
                                        Spacer()
                                        Text("已改回").font(.dsBody)
                                            .padding(.horizontal, DS.Spacing.s - 2).padding(.vertical, 2)
                                            .background(Capsule().fill(DS.Palette.accent.opacity(0.15)))
                                            .foregroundColor(DS.Palette.accentText)
                                    }
                                }
                                ForEach(r.remaining, id: \.self) { line in
                                    HStack(spacing: DS.Spacing.s) {
                                        Image(systemName: "xmark.circle.fill")
                                            .foregroundColor(DS.Palette.warn).font(.dsBody).frame(width: 20)
                                        Text(line).font(.dsBody).foregroundColor(DS.Palette.warnText)
                                        Spacer()
                                    }
                                }
                                if r.fixed.isEmpty && r.remaining.isEmpty {
                                    Text("本轮无需改动。").font(.dsBody).foregroundColor(.secondary)
                                }
                                Text("巡检发现对端网段被本机 TUN 抢占时，只重推 TUN 排除项，不改路由表；"
                                     + "无人承载时不会代装路由（那是 1.6.0 静态接管的事故根因），"
                                     + "连续两轮仍未恢复才提示手动重建。完整过程见\u{201C}日志\u{201D}页。")
                                    .font(.dsBody).foregroundColor(.secondary).padding(.top, DS.Spacing.xs)
                            }
                        }
                    }

                    // tailscaled 只在 Reconfig 时装路由，外部删除后不会自愈。
                    // 本应用不替它装路由，只提供显式的手动重建入口。
                    if M.peerRoutingNeedsReplay {
                        Card(title: "对端网段失去承载", icon: "arrow.triangle.2.circlepath") {
                            VStack(alignment: .leading, spacing: DS.Spacing.xs) {
                                Text("Tailscale 的网段路由已不在本机路由表里，而 tailscaled 不会自行重装。"
                                     + "重建会让 tailnet 短暂断开几秒，但不需要管理员权限。")
                                    .font(.dsBody).foregroundColor(.secondary)
                                HStack {
                                    Spacer()
                                    Button(replayingPeerRoutes ? "重建中…" : "重建 Tailscale 路由") {
                                        confirmingPeerReplay = true
                                    }
                                    .dsButton(.warning)
                                    .disabled(replayingPeerRoutes || M.replayingPeerRouting)
                                }
                                .padding(.top, DS.Spacing.xs)
                            }
                        }
                        .confirmationDialog("重建 Tailscale 路由？",
                                            isPresented: $confirmingPeerReplay,
                                            titleVisibility: .visible) {
                            Button("重建（tailscale down → up）", role: .destructive) {
                                replayingPeerRoutes = true
                                Task {
                                    await M.replayPeerRoutingViaTailscale()
                                    replayingPeerRoutes = false
                                    rescan()
                                }
                            }
                            Button("取消", role: .cancel) {}
                        } message: {
                            Text("会短暂断开 tailnet 内所有连接，随后由 tailscaled 重新安装网段路由。")
                        }
                    }

                    if !conflicts.isEmpty {
                        Card(title: "路由遮蔽冲突 · \(conflicts.count)", icon: "exclamationmark.triangle.fill") {
                            VStack(spacing: DS.Spacing.xs) {
                                ForEach(conflicts.indices, id: \.self) { idx in
                                    let c = conflicts[idx]
                                    HStack(spacing: DS.Spacing.s) {
                                        Image(systemName: "point.3.connected.trianglepath.dotted")
                                            .foregroundColor(DS.Palette.roleTailscale).font(.dsBody).frame(width: 20)
                                        VStack(alignment: .leading, spacing: 2) {
                                            Text("\(c.sdwanIface) → \(c.sdwanRoute)").font(.dsMono).foregroundColor(DS.Palette.roleTailscaleText)
                                            Text("被 \(c.tunIface) 的 \(c.tunRoute) 遮蔽")
                                                .font(.dsBody).foregroundColor(DS.Palette.warnText)
                                        }
                                        Spacer()
                                        Text("路由冲突").font(.dsBody)
                                            .padding(.horizontal, DS.Spacing.s - 2).padding(.vertical, 2)
                                            .background(Capsule().fill(DS.Palette.warn.opacity(0.15)))
                                            .foregroundColor(DS.Palette.warnText)
                                    }
                                    .padding(.vertical, DS.Spacing.xs)
                                    if idx < conflicts.count - 1 { Divider().overlay(DS.Palette.separator) }
                                }
                                Text("建议：点击\u{201C}一键修复\u{201D}将上述网络拓扑前缀注入 tun.route-exclude-address，防止 TUN 抢占。")
                                    .font(.dsBody).foregroundColor(.secondary).padding(.top, DS.Spacing.xs)
                            }
                        }
                    }

                    // An absent route cannot be found by scanning the route table, so gaps get their own card.
                    if !subnetGaps.isEmpty {
                        Card(title: "对端网段不可达 · \(subnetGaps.count)", icon: "exclamationmark.triangle.fill") {
                            VStack(spacing: DS.Spacing.xs) {
                                ForEach(subnetGaps) { g in
                                    HStack(spacing: DS.Spacing.s) {
                                        Image(systemName: "point.3.connected.trianglepath.dotted")
                                            .foregroundColor(DS.Palette.warn).font(.dsBody).frame(width: 20)
                                        VStack(alignment: .leading, spacing: 2) {
                                            Text("\(g.cidr)  ←  \(g.peer)").font(.dsMono)
                                                .foregroundColor(DS.Palette.warnText)
                                            Text(g.isMissing
                                                 ? "对端广播了该网段，但本机路由表没有对应路由，流量会走物理网卡"
                                                 : "该网段当前指向 \(g.routedVia ?? "?")，而非 \(g.expected)")
                                                .font(.dsBody).foregroundColor(.secondary)
                                        }
                                        Spacer()
                                    }
                                    .padding(.vertical, DS.Spacing.xs)
                                }
                                switch subnetRepairAction {
                                case .acceptRoutes:
                                    HStack(alignment: .top) {
                                        Text("这些前缀归对端隧道自己下发，本机尚未开启「接受子网路由」，"
                                             + "所以它们从未进过路由表。开启后由 tailscaled 自行安装，本页不代装。")
                                            .font(.dsBody).foregroundColor(.secondary)
                                        Spacer(minLength: DS.Spacing.s)
                                        Button(repairingSubnets ? "修复中…" : "一键修复") { repairSubnets() }
                                            .dsButton(.warning)
                                            .disabled(repairingSubnets)
                                    }
                                    .padding(.top, DS.Spacing.xs)
                                case .waitForRebroadcast:
                                    Text("已开启「接受子网路由」，但该隧道尚未下发这些路由——"
                                         + "请重启 Tailscale，或等它重连后再试。")
                                        .font(.dsBody).foregroundColor(.secondary).padding(.top, DS.Spacing.xs)
                                case .unavailable:
                                    Text("路由由对端隧道自行下发，本页只做检测不代为安装——代装会与它的路由管理相互覆盖。"
                                         + "请检查该隧道是否开启「接受子网路由」，或重连以让它重新下发。")
                                        .font(.dsBody).foregroundColor(.secondary).padding(.top, DS.Spacing.xs)
                                }
                            }
                        }
                    }

                    // Fixed by rewriting config.yaml and reloading (drops connections), never by the runtime PATCH.
                    if !dnsDrift.isEmpty {
                        Card(title: "DNS 出口绑定漂移 · \(dnsDrift.count)", icon: "arrow.triangle.branch") {
                            VStack(spacing: DS.Spacing.xs) {
                                ForEach(dnsDrift) { d in
                                    HStack(spacing: DS.Spacing.s) {
                                        Image(systemName: "questionmark.circle")
                                            .foregroundColor(DS.Palette.warn).font(.dsBody).frame(width: 20)
                                        VStack(alignment: .leading, spacing: 2) {
                                            Text("\(d.resolver)#\(d.from)").font(.dsMono).foregroundColor(DS.Palette.warnText)
                                            Text("该解析器实际位于 \(d.to)，当前绑定已失效")
                                                .font(.dsBody).foregroundColor(.secondary)
                                        }
                                        Spacer()
                                    }
                                    .padding(.vertical, DS.Spacing.xs)
                                }
                                HStack {
                                    Text("接口序号由内核按创建顺序分配，重启后会变。修复将改写 config.yaml 并重载配置（会断开当前连接）。")
                                        .font(.dsBody).foregroundColor(.secondary)
                                    Spacer()
                                    Button(repairingDNS ? "修复中…" : "修复出口绑定") {
                                        repairingDNS = true
                                        Task {
                                            await M.repairDNSInterfaceBindings()
                                            repairingDNS = false
                                            rescan()
                                        }
                                    }
                                    .dsButton(.warning)
                                    .disabled(repairingDNS)
                                }
                                .padding(.top, DS.Spacing.xs)
                            }
                        }
                    }

                    // 内核忽略运行期的 dns PATCH，只能改写 config.yaml 再 reload。重载会断开连接，
                    // 所以必须由用户显式触发。
                    if !dnsPresetMissing.isEmpty {
                        Card(title: "共存 DNS 预设 · \(dnsPresetMissing.count)", icon: "globe") {
                            VStack(spacing: DS.Spacing.xs) {
                                ForEach(dnsPresetMissing, id: \.self) { line in
                                    HStack(spacing: DS.Spacing.s) {
                                        Image(systemName: "questionmark.circle")
                                            .foregroundColor(DS.Palette.warn).font(.dsBody).frame(width: 20)
                                        Text(line).font(.dsBody).foregroundColor(.secondary)
                                        Spacer()
                                    }
                                    .padding(.vertical, DS.Spacing.xs)
                                }
                                HStack {
                                    Text("这些预设写进 config.yaml 才会生效；写入后会重载配置（会断开当前连接）。")
                                        .font(.dsBody).foregroundColor(.secondary)
                                    Spacer()
                                    Button(applyingDNSPreset ? "写入中…" : "一键应用") {
                                        applyingDNSPreset = true
                                        Task {
                                            await M.applyCoexistenceDNSPreset()
                                            applyingDNSPreset = false
                                            rescan()
                                        }
                                    }
                                    .dsButton(.warning)
                                    .disabled(applyingDNSPreset)
                                }
                                .padding(.top, DS.Spacing.xs)
                            }
                        }
                    }

                    SdwanTopologyView(ifaces: ifaces, routes: routes)

                    let ifaceGroups = aggregateByIface()
                    Card(title: "网络接口拓扑 · \(ifaces.count)", icon: "network") {
                        if ifaces.isEmpty {
                            Text("正在扫描接口…").font(.dsBody).foregroundColor(.secondary).padding()
                        } else {
                            VStack(spacing: DS.Spacing.s) {
                                ForEach(Array(ifaceGroups.enumerated()), id: \.offset) { _, g in
                                    SdwanAggregateRow(group: g) { dest in
                                        routeDestLabel(dest, kind: g.kind)
                                    }
                                }
                            }
                        }
                    }

                    let routeGroups = routeGroupsByIface()
                    Card(title: "UTUN 路由表 · \(routes.count)", icon: "list.bullet.indent") {
                        if routeGroups.isEmpty {
                            Text("无 utun 路由").font(.dsBody).foregroundColor(.secondary).padding()
                        } else {
                            VStack(spacing: DS.Spacing.s) {
                                ForEach(Array(routeGroups.enumerated()), id: \.offset) { _, g in
                                    SdwanAggregateRow(group: g) { dest in
                                        routeDestLabel(dest, kind: g.kind)
                                    }
                                }
                            }
                        }
                    }

                    Label("对端网段路由由 Tailscale 自己维护，本应用不再静态接管；仅在巡检发现被本机 TUN 抢占时重推排除项。进程级分流由内核 find-process-mode 实现（设置 → 高级设置）。",
                          systemImage: "lock.shield").font(.dsBody).foregroundColor(.secondary)
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, DS.Layout.pageContentInset)
                .padding(.top, DS.Layout.contentTopInset)
                .padding(.bottom, DS.Layout.contentBottomInset)
            }
        }
        .onAppear { rescan() }
    }

    private func rescan() {
        ifaces = NetScanner.interfaces()
        Task {
            // `tunRoutes()` 返回**全部** utun 的路由，其他隧道的路由并列展示是刻意的。
            // 判定归属要用 `NetScanner.ownMihomoTunInterface()`。
            async let r = NetScanner.tunRoutes()
            async let c = NetScanner.conflictingRoutes()
            let (routes_, conflicts_) = await (r, c)
            let drift_ = await M.dnsInterfaceDrift()
            let preset_ = await M.missingCoexistenceDNSPreset()
            let gaps_ = await M.peerSubnetGaps()
            // The CLI call forks a process, so only run it when there is a gap to explain.
            let accepts_ = gaps_.isEmpty ? nil : await Coexistence.tailscaleAcceptsRoutes()
            let holder_ = await NetScanner.foreignDefaultRouteHolder()
            await MainActor.run {
                routes = routes_
                conflicts = conflicts_
                dnsDrift = drift_
                dnsPresetMissing = preset_
                subnetGaps = gaps_
                tsAcceptsRoutes = accepts_
                defaultRouteHolder = holder_
            }
        }
    }

    /// tailscaled installs the routes itself 1–3 s after the pref flips, so the rescan is delayed;
    /// an immediate one would still report the gap.
    private func repairSubnets() {
        guard !repairingSubnets else { return }
        repairingSubnets = true
        Task {
            defer { repairingSubnets = false }
            guard await Coexistence.setTailscaleAcceptRoutes(true) else {
                M.showToast("开启「接受子网路由」失败，请确认 Tailscale 正在运行", kind: .error)
                return
            }
            M.showToast("已开启「接受子网路由」，等待 Tailscale 下发路由…", kind: .ok)
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            rescan()
        }
    }

    private func aggregateByIface() -> [SdwanRouteGroup] {
        var groups: [String: SdwanRouteGroup] = [:]
        for i in ifaces {
            groups[i.id] = SdwanRouteGroup(
                ifaceName: i.name,
                primaryIP: i.primaryIP,
                kind: i.kind,
                isUp: i.isUp,
                dests: []
            )
        }
        for r in routes {
            var g = groups[r.iface, default: SdwanRouteGroup(
                ifaceName: r.iface, primaryIP: "—", kind: .otherTun, isUp: false, dests: [])]
            g.dests.append(r.dest)
            groups[r.iface] = g
        }
        func rank(_ k: IfaceKind) -> Int {
            switch k {
            case .proxyTun: return 0
            case .tailscale: return 1
            case .zerotier: return 2
            case .oray:  return 3
            case .otherTun: return 4
            case .physical: return 5
            default: return 9
            }
        }
        return groups.values.sorted { lhs, rhs in
            let r = rank(lhs.kind) - rank(rhs.kind)
            if r != 0 { return r < 0 }
            return lhs.ifaceName.localizedStandardCompare(rhs.ifaceName) == .orderedAscending
        }
    }

    private func routeGroupsByIface() -> [SdwanRouteGroup] {
        var groups: [String: SdwanRouteGroup] = [:]
        for r in routes {
            let kind = ifaces.first(where: { $0.name == r.iface })?.kind ?? .otherTun
            if var g = groups[r.iface] {
                g.dests.append(r.dest)
                groups[r.iface] = g
            } else {
                groups[r.iface] = SdwanRouteGroup(
                    ifaceName: r.iface, primaryIP: "—", kind: kind, isUp: true, dests: [r.dest]
                )
            }
        }
        func rank(_ k: IfaceKind) -> Int {
            switch k {
            case .proxyTun: return 0
            case .tailscale: return 1
            case .zerotier: return 2
            case .oray:  return 3
            case .otherTun: return 4
            default: return 9
            }
        }
        return groups.values.sorted { lhs, rhs in
            let r = rank(lhs.kind) - rank(rhs.kind)
            if r != 0 { return r < 0 }
            return lhs.ifaceName.localizedStandardCompare(rhs.ifaceName) == .orderedAscending
        }
    }

    @ViewBuilder
    private func routeDestLabel(_ dest: String, kind: IfaceKind) -> some View {
        HStack(spacing: DS.Spacing.xs) {
            Image(systemName: "arrow.up.right.circle.fill")
                .foregroundColor(kind.topologyColor)
                .font(.dsCaption)
            Text(dest)
                .font(.dsMono)
                .foregroundColor(.primary)
            Spacer(minLength: 0)
        }
        .padding(.leading, DS.Spacing.m + 6)
        .padding(.vertical, DS.Spacing.xs)
    }
}


// MARK: - Aggregated row (utun-egress group)

struct SdwanRouteGroup: Identifiable {
    let id: String
    let ifaceName: String
    let primaryIP: String
    let kind: IfaceKind
    let isUp: Bool
    var dests: [String]

    init(ifaceName: String, primaryIP: String, kind: IfaceKind, isUp: Bool, dests: [String]) {
        self.id = ifaceName
        self.ifaceName = ifaceName
        self.primaryIP = primaryIP
        self.kind = kind
        self.isUp = isUp
        self.dests = dests
    }
}

struct SdwanAggregateRow<Dest: View>: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let group: SdwanRouteGroup
    @ViewBuilder let destLabel: (String) -> Dest

    @State private var expanded = false

    var body: some View {
        let tint = group.kind.topologyColor
        return VStack(spacing: 0) {
            if group.dests.isEmpty {
                leafHeader
            } else {
                Button {
                    if #available(macOS 14.0, *) {
                        withAnimation(DS.Motion.resolve(DS.Motion.micro, reduce: reduceMotion)) { expanded.toggle() }
                    } else {
                        expanded.toggle()
                    }
                } label: { expandableHeader }
                    .buttonStyle(.plain)

                if expanded && !group.dests.isEmpty {
                    VStack(alignment: .leading, spacing: DS.Spacing.s - 2) {
                        Rectangle().fill(tint.opacity(0.25)).frame(height: 0.6)
                        ForEach(Array(group.dests.enumerated()), id: \.offset) { _, dest in
                            destLabel(dest)
                        }
                    }
                    .padding(.vertical, DS.Spacing.xs)
                    .padding(.bottom, DS.Spacing.xs + 2)
                }
            }
        }
        .modifier(NestedControlSurface(tint: tint, dashed: group.dests.isEmpty))
    }

    private var leafHeader: some View {
        let tint = group.kind.topologyColor
        return HStack(spacing: DS.Spacing.s) {
            Color.clear.frame(width: 14)
            Image(systemName: group.kind.topologyIcon)
                .foregroundColor(tint)
                .font(.dsBody)
                .frame(width: 18)
            Text(group.ifaceName).font(.dsMonoBold)
            Spacer(minLength: 0)
            if group.primaryIP != "—" {
                Text(group.primaryIP)
                    .font(.dsMono)
                    .foregroundColor(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            Circle()
                .fill(group.isUp ? DS.Palette.ok : Color.secondary.opacity(0.4))
                .frame(width: 7, height: 7)
        }
        .padding(.horizontal, DS.Spacing.m)
        .padding(.vertical, DS.Spacing.s)
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(RoundedRectangle(cornerRadius: DS.Radius.control, style: .continuous))
    }

    private var expandableHeader: some View {
        let tint = group.kind.topologyColor
        return HStack(spacing: DS.Spacing.s) {
            Image(systemName: expanded ? "chevron.down" : "chevron.right")
                .font(.dsBody)
                .foregroundColor(.secondary)
                .frame(width: 14)
            Image(systemName: group.kind.topologyIcon)
                .foregroundColor(tint)
                .font(.dsBody)
                .frame(width: 18)
            Text(group.ifaceName).font(.dsMonoBold)
            Spacer(minLength: 0)
            if group.dests.count > 0 {
                Text("\(group.dests.count)")
                    .font(.dsMono)
                    .foregroundColor(group.kind.topologyTextColor)
                    .padding(.horizontal, DS.Spacing.s)
                    .padding(.vertical, 1)
                    .background(Capsule().fill(tint.opacity(0.14)))
            }
            if group.primaryIP != "—" {
                Text(group.primaryIP)
                    .font(.dsMono)
                    .foregroundColor(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            Circle()
                .fill(group.isUp ? DS.Palette.ok : Color.secondary.opacity(0.4))
                .frame(width: 7, height: 7)
        }
        .padding(.horizontal, DS.Spacing.m)
        .padding(.vertical, DS.Spacing.s)
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(RoundedRectangle(cornerRadius: DS.Radius.control, style: .continuous))
    }
}

struct NestedControlSurface: ViewModifier {
    let tint: Color
    let dashed: Bool

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: DS.Radius.control, style: .continuous)
        return content
            .background(shape.fill(DS.Palette.insetBg))
            .overlay(
                shape.stroke(
                    tint.opacity(dashed ? 0.28 : 0.35),
                    style: StrokeStyle(
                        lineWidth: 1,
                        dash: dashed ? [4, 3] : []
                    )
                )
            )
    }
}

// MARK: - IfaceKind → 拓扑视觉（角色色 / 图标）
// 本文件内角色色与图标的唯一来源。
private extension IfaceKind {
    var topologyColor: Color {
        switch self {
        case .physical: return DS.Palette.rolePhysical
        case .proxyTun: return DS.Palette.accent
        case .tailscale: return DS.Palette.roleTailscale
        case .zerotier: return DS.Palette.roleZerotier
        case .oray: return DS.Palette.roleOray
        case .otherTun: return DS.Palette.roleOther
        default: return .secondary
        }
    }

    /// Never use the bright role graphic colors as text.
    var topologyTextColor: Color {
        switch self {
        case .physical: return DS.Palette.rolePhysicalText
        case .proxyTun: return DS.Palette.accentText
        case .tailscale: return DS.Palette.roleTailscaleText
        case .zerotier: return DS.Palette.roleZerotierText
        case .oray: return DS.Palette.roleOrayText
        case .otherTun: return DS.Palette.badgeText
        default: return .secondary
        }
    }

    var topologyIcon: String {
        switch self {
        case .physical: return "wifi"
        case .proxyTun: return "shield.fill"
        case .tailscale: return "point.3.connected.trianglepath.dotted"
        case .zerotier: return "globe"
        case .oray: return "link"
        case .otherTun: return "network"
        default: return "questionmark.circle"
        }
    }
}
