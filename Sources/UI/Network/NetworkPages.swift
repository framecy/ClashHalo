import SwiftUI

// MARK: - Network / TUN / Sniffer (read-only in stage A; editable in C/E)

private func cfgStr(_ c: [String: Any], _ k: String) -> String { c[k].map { "\($0)" } ?? "—" }

// MARK: - 端口转发（入站监听）
//
// 数据与写盘都走 `InboundListener` / `InboundListenerStore`（纯逻辑 + 回归套件），
// 这里只做表单与列表。两条安全线：
//   * 默认 `listen: 127.0.0.1`（仅本机），「允许局域网访问」必须显式勾选；
//   * 端口冲突在保存前就查清楚并指出是谁占的，不把内核的 500 抛给用户。

struct PortForwardingCard: View {
    @EnvironmentObject var M: AppModel
    /// UI-3：弹窗目标直接存 box（每次点「编辑」构造新 UUID），不在 sheet 的
    /// Binding get 里现算——那样每次 body 求值都生成新身份，弹窗会被反复重建。
    /// 新身份让 ListenerEditorSheet 的 loadOnce 闩锁自然重置，
    /// 「编辑→取消→再编辑」不再沿用上次未保存的值（2026-10-20 事故同根因）。
    @State private var editingBox: ListenerBox? = nil
    @State private var showingNew = false
    @State private var confirmingDelete: InboundListener? = nil
    /// 缓存的解析结果。`body` 里同步读 70 KB 的 config.yaml 会随每次重绘发生，
    /// 规则页也是同样的做法：只在文件路径变化或 `configContentEpoch` 自增时重读。
    @State private var listeners: [InboundListener] = []

    var body: some View {
        let list = listeners
        return Card(title: "端口转发（入站监听）", icon: "arrow.left.arrow.right",
                    actions: {
                        Button { showingNew = true } label: { Label("添加转发", systemImage: "plus") }
                            .dsButton()
                            .disabled(M.engine.isBusy)
                    }) {
            VStack(alignment: .leading, spacing: DS.Spacing.s) {
                if list.isEmpty {
                    Text("把本机端口转发到局域网里的设备（如 NAS 管理页、打印机后台）。默认只监听 127.0.0.1，不会对外开放。")
                        .font(.dsBody).foregroundColor(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                } else {
                    ForEach(list) { l in row(l) }
                }
                if !list.isEmpty {
                    Text("监听在 0.0.0.0 的转发对同网段所有设备开放；不需要时请关掉。")
                        .font(.dsCaption).foregroundColor(.secondary)
                        .padding(.top, DS.Spacing.xs)
                }
            }
        }
        .onAppear(perform: reloadListeners)
        .onChange(of: M.engine.configFilePath) { _, _ in reloadListeners() }
        .onChange(of: M.configContentEpoch) { _, _ in reloadListeners() }
        .sheet(isPresented: $showingNew) {
            ListenerEditorSheet(existing: listeners, editing: nil) { showingNew = false }
        }
        .sheet(item: $editingBox) { box in
            ListenerEditorSheet(existing: listeners, editing: box.listener) { editingBox = nil }
        }
        .confirmationDialog("删除转发「\(confirmingDelete?.name ?? "")」？",
                            isPresented: Binding(get: { confirmingDelete != nil },
                                                 set: { if !$0 { confirmingDelete = nil } }),
                            titleVisibility: .visible) {
            Button("删除", role: .destructive) {
                guard let target = confirmingDelete else { return }
                confirmingDelete = nil
                M.saveInboundListeners(listeners.filter { $0.name != target.name })
            }
        } message: {
            Text("将移除该监听端口并立即重载内核；正在使用这个转发的连接会断开。")
        }
    }

    struct ListenerBox: Identifiable {
        /// 每次展示生成新 UUID（构造时赋值）：sheet(item:) 以 id 认身份，
        /// 稳定 id（旧实现用 listener.id = 名字）会让 loadOnce 闩锁跨次残留。
        let id = UUID()
        let listener: InboundListener
    }

    private func row(_ l: InboundListener) -> some View {
        HStack(spacing: DS.Spacing.m) {
            DSCompactSwitch(isOn: l.isEnabled,
                            isEnabled: !M.engine.isBusy,
                            accessibilityText: l.name) {
                toggle(l, !l.isEnabled)
            }

            VStack(alignment: .leading, spacing: DS.Spacing.xs) {
                HStack(spacing: DS.Spacing.s) {
                    Text(l.name).font(.dsBodySemibold)
                    Text(l.type.label)
                        .font(.dsCaption)
                        .foregroundColor(.secondary)
                    Text(l.allowsLAN ? "局域网可访问" : "仅本机")
                        .font(.dsCaption)
                        .foregroundColor(l.allowsLAN ? DS.Palette.warn : .secondary)
                }
                HStack(spacing: DS.Spacing.m) {
                    Text("127.0.0.1:\(l.port)").font(.dsMono)
                    if l.type.needsTarget {
                        Text("→ \(l.target)").font(.dsMono).foregroundColor(.secondary)
                    }
                    Text(l.networkText.uppercased()).font(.dsCaption).foregroundColor(.secondary)
                }
                .font(.dsCaption)
            }
            Spacer(minLength: 0)

            Button { editingBox = ListenerBox(listener: l) } label: { Image(systemName: "pencil") }
                .buttonStyle(.borderless).help("编辑")
                .disabled(M.engine.isBusy)
            Button { confirmingDelete = l } label: { Image(systemName: "trash") }
                .buttonStyle(.borderless).foregroundColor(DS.Palette.error).help("删除")
                .disabled(M.engine.isBusy)
        }
        .padding(DS.Spacing.m)
        .background(DS.Palette.fillFaint)
        .clipShape(RoundedRectangle(cornerRadius: DS.Radius.chip, style: .continuous))
    }

    private func reloadListeners() {
        listeners = M.inboundListeners()
    }

    private func toggle(_ l: InboundListener, _ on: Bool) {
        var list = listeners
        guard let i = list.firstIndex(where: { $0.name == l.name }) else { return }
        list[i].isEnabled = on
        // 先落本地缓存（勾选立即跟手），保存失败时事务会回滚磁盘，重新读盘即回到真实状态。
        listeners = list
        M.saveInboundListeners(list) { ok in
            if !ok { reloadListeners() }
        }
    }
}

struct ListenerEditorSheet: View {
    @EnvironmentObject var M: AppModel
    @Environment(\.dismiss) private var dismiss
    let existing: [InboundListener]
    let editing: InboundListener?
    let onClose: () -> Void

    @State private var name = ""
    @State private var type: ListenerType = .tunnel
    @State private var port = ""
    @State private var target = ""
    @State private var listen = InboundListener.loopback
    @State private var tcp = true
    @State private var udp = false
    /// UI-11：nil = 无错误；错误行固定占位，出现/消失不挤动底部按钮（§6.4）。
    @State private var error: String? = nil
    @State private var loaded = false

    var body: some View {
        VStack(alignment: .leading, spacing: DS.Spacing.l) {
            Text(editing == nil ? "添加端口转发" : "编辑端口转发").font(.dsCardLabel)

            VStack(alignment: .leading, spacing: DS.Spacing.s) {
                Text("名称").font(.dsBody).foregroundColor(.secondary)
                TextField("如 fwd-nas（会显示在连接页的「来源」里）", text: $name)
                    .inputStyle().font(.dsMono)
                    .onSubmit { Task { await save() } }

                Text("类型").font(.dsBody).foregroundColor(.secondary)
                DSMenuPicker(selection: $type, choices: ListenerType.allCases.map {
                    DSChoice($0.label, $0)
                })
                .frame(width: 200)

                Text("监听端口").font(.dsBody).foregroundColor(.secondary)
                TextField("如 18080", text: $port).inputStyle().font(.dsMono)
                    .onSubmit { Task { await save() } }

                if type.needsTarget {
                    Text("目标地址（IP:端口）").font(.dsBody).foregroundColor(.secondary)
                    TextField("如 192.168.1.233:8080", text: $target).inputStyle().font(.dsMono)
                        .onSubmit { Task { await save() } }
                }

                Text("协议").font(.dsBody).foregroundColor(.secondary)
                HStack(spacing: DS.Spacing.l) {
                    Toggle("TCP", isOn: $tcp).toggleStyle(.checkbox)
                    Toggle("UDP", isOn: $udp).toggleStyle(.checkbox)
                }

                HStack {
                    Text("允许局域网访问").font(.dsBody)
                    Spacer(minLength: DS.Spacing.s)
                    DSCompactSwitch(isOn: listen == InboundListener.anyAddress,
                                    accessibilityText: "允许局域网访问") {
                        listen = (listen == InboundListener.anyAddress)
                            ? InboundListener.loopback : InboundListener.anyAddress
                    }
                }
                Text(listen == InboundListener.anyAddress
                     ? "监听 0.0.0.0：同网段的任何设备都能连这个端口。只在你确实要从别的设备访问时开启。"
                     : "监听 127.0.0.1：只有本机能连，不对外开放。")
                    .font(.dsCaption).foregroundColor(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Text(error ?? " ")
                .font(.dsBody)
                .foregroundColor(error == nil ? .clear : DS.Palette.error)
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)

            HStack {
                Button("取消") { onClose(); dismiss() }.dsButton()
                Spacer()
                Button("保存") { Task { await save() } }
                    .dsButton(.prominent)
                    .disabled(M.engine.isBusy)
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(DS.Spacing.xl)
        .frame(width: 480)
        .onAppear(perform: loadOnce)
    }

    private func loadOnce() {
        guard !loaded else { return }
        loaded = true
        guard let e = editing else { return }
        name = e.name
        type = e.type
        port = "\(e.port)"
        target = e.target
        listen = e.listen
        tcp = e.network.contains(.tcp)
        udp = e.network.contains(.udp)
    }

    private func save() async {
        error = nil
        var network: Set<ListenerNetwork> = []
        if tcp { network.insert(.tcp) }
        if udp { network.insert(.udp) }
        let candidate = InboundListener(name: name.trimmingCharacters(in: .whitespaces),
                                        type: type,
                                        port: Int(port.trimmingCharacters(in: .whitespaces)) ?? 0,
                                        listen: listen,
                                        target: target.trimmingCharacters(in: .whitespaces),
                                        network: network,
                                        isEnabled: editing?.isEnabled ?? true)
        // 编辑时先把自己从「已存在」里去掉，否则一定报重名。
        let others = existing.filter { $0.name != editing?.name }
        if let reason = InboundListenerStore.validate(candidate, existing: others,
                                                      reservedPorts: M.reservedInboundPorts()) {
            error = reason
            return
        }
        // 端口被其它进程占着：`mihomo -t` 查不出来（它不探测端口），必须自己问系统。
        if let owner = await Task.detached(priority: .userInitiated, operation: {
            AppModel.portOwnerDescription(candidate.port)
        }).value {
            error = "端口 \(candidate.port) 已被「\(owner)」占用，请换一个端口"
            return
        }

        var list = existing
        if let e = editing, let i = list.firstIndex(where: { $0.name == e.name }) {
            list[i] = candidate
        } else {
            list.append(candidate)
        }
        M.saveInboundListeners(list) { ok in
            if ok { onClose(); dismiss() }
        }
    }
}

struct NetworkPage: View {
    @EnvironmentObject var M: AppModel
    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(spacing: DS.Spacing.l) {
                    Card(title: "入站端口", icon: "arrow.down.right.circle") {
                        VStack(spacing: 2) {
                            NumRow("HTTP 端口", key: "port", persistent: true)
                            NumRow("SOCKS 端口", key: "socks-port", persistent: true)
                            NumRow("混合端口", key: "mixed-port", persistent: true)
                            NumRow("Redir 端口", key: "redir-port", persistent: true)
                            NumRow("TProxy 端口", key: "tproxy-port", persistent: true)
                        }
                        Text("端口设为 0 即禁用。建议绝大多数应用使用混合端口（兼容 HTTP 与 SOCKS5）。系统代理仅接管遵守系统代理设置的应用流量（UDP/QUIC 与绕过列表不经过内核），需要完整接管请开启 TUN。")
                            .font(.dsBody).foregroundColor(.secondary).padding(.top, DS.Spacing.s)
                    }
                    PortForwardingCard()

                    Card(title: "全局网络", icon: "globe") {
                        VStack(spacing: 2) {
                            ToggleRow("IPv6 支持", key: "ipv6", persistent: true)
                            ToggleRow("多路径 TCP (MPTCP)", key: "inbound-mptcp", persistent: true)
                            ToggleRow("TCP 并发连接", key: "tcp-concurrent", persistent: true)
                        }
                    }
                    EgressCheckCard()
                    ChainProxyCard()
                    Card(title: "访问控制", icon: "lock.shield") {
                        VStack(spacing: 2) {
                            ToggleRow("允许局域网连接", key: "allow-lan", persistent: true)
                            TextRow("绑定地址", key: "bind-address", placeholder: "*", persistent: true)
                            StringListRow("允许的 IP", key: "lan-allowed-ips", placeholder: "0.0.0.0/0", persistent: true)
                            StringListRow("拒绝的 IP", key: "lan-disallowed-ips", placeholder: "192.168.0.3/32", persistent: true)
                            StringListRow("代理认证", key: "authentication", placeholder: "user:pass", persistent: true)
                            StringListRow("免认证网段", key: "skip-auth-prefixes", placeholder: "127.0.0.1/8", persistent: true)
                        }
                        Text("开启“允许局域网”可将代理共享给同 Wi-Fi 下的其他设备；可用 IP 网段与认证做严格审查。")
                            .font(.dsBody).foregroundColor(.secondary).padding(.top, DS.Spacing.s)
                    }
                    Card(title: "局域网网关 (旁路由)", icon: "network.badge.shield.half.filled") {
                        VStack(spacing: 2) {
                            HStack {
                                Text("作为网关中枢").font(.dsBody); Spacer()
                                if M.engine.isBusy {
                                    ProgressView().controlSize(.mini).scaleEffect(DS.Progress.miniScale)
                                }
                                DSCompactSwitch(isOn: M.gatewayModeOn,
                                                isEnabled: !M.engine.isBusy,
                                                accessibilityText: "作为网关中枢") {
                                    M.toggleGatewayMode()
                                }
                            }.padding(.vertical, DS.Spacing.s)
                        }
                        Text("开启后将自动配置 IP 转发并接管局域网内其他所有设备的流量（需配合 TUN）。其他设备需将网关和 DNS 指向本机的局域网 IP。")
                            .font(.dsBody).foregroundColor(.secondary).padding(.top, DS.Spacing.s)
                    }
                    if M.gatewayModeOn {
                        GatewayDevicesView()
                    }
                    Spacer(minLength: 0)
                }.padding(DS.Spacing.xl)
            }
        }
    }
}

/// Manual exit-IP / region probe. Uses the system network path so in TUN or
/// system-proxy mode it reports the actual egress, not a direct bypass.
struct EgressCheckCard: View {
    @State private var loading = false
    @State private var result: String? = nil
    @State private var error: String? = nil

    var body: some View {
        Card(title: "出口 IP / 地区检测", icon: "location.circle") {
            VStack(alignment: .leading, spacing: DS.Spacing.s) {
                Text("检测当前系统网络路径的出口 IP、地区与运营商；未开启代理 / TUN 时会显示本机直连出口。")
                    .font(.dsBody).foregroundColor(.secondary)
                HStack(spacing: DS.Spacing.s) {
                    Button { check() } label: {
                        if loading { ProgressView().controlSize(.small) } else { Label("检测出口", systemImage: "location") }
                    }
                    .dsButton(.prominent)
                    .disabled(loading)
                    if let result { Text(result).font(.dsMono).textSelection(.enabled) }
                    if let error { Text(error).font(.dsBody).foregroundColor(DS.Palette.errorText) }
                }
            }
        }
    }

    private func check() {
        loading = true; error = nil; result = nil
        guard let url = URL(string: "https://ipinfo.io/json") else { loading = false; return }
        var req = URLRequest(url: url)
        req.timeoutInterval = 10
        Task {
            defer { Task { @MainActor in loading = false } }
            do {
                let (data, resp) = try await URLSession.shared.data(for: req)
                if let h = resp as? HTTPURLResponse, !(200..<300).contains(h.statusCode) {
                    throw URLError(.badServerResponse)
                }
                let obj = (try? JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
                let ip = obj["ip"] as? String ?? "—"
                let country = obj["country"] as? String ?? "—"
                let org = obj["org"] as? String ?? "—"
                await MainActor.run { result = "\(ip) · \(country) · \(org)" }
            } catch {
                await MainActor.run { self.error = "检测失败：\(error.localizedDescription)" }
            }
        }
    }
}

/// Chain-proxy editor: sets `dialer-proxy` on a block-style proxy entry. The
/// write goes through the same backup → validate → reload → rollback chain as
/// rule edits, and cycles are rejected before any file is touched.
struct ChainProxyCard: View {
    @EnvironmentObject var M: AppModel
    @State private var entries: [ProxyChainEntry] = []
    @State private var loadError: String? = nil
    @State private var pending: PendingChain? = nil

    struct PendingChain: Identifiable {
        let id = UUID()
        let target: String
        let front: String
    }

    var body: some View {
        Card(title: "链式代理", icon: "link") {
            VStack(alignment: .leading, spacing: DS.Spacing.s) {
                Text("为代理设置前置代理（dialer-proxy）。链式代理会增加一次拨号延迟并降低吞吐，仅在必要时启用；配置会经过备份、校验、重载与失败回滚。")
                    .font(.dsBody).foregroundColor(.secondary)
                if let loadError {
                    Text(loadError).font(.dsBody).foregroundColor(DS.Palette.warnText)
                } else if entries.isEmpty {
                    Text("当前配置没有可编辑的块状 proxies。").font(.dsBody).foregroundColor(.secondary)
                } else {
                    ScrollView {
                        LazyVStack(spacing: DS.Spacing.xs) {
                            ForEach(entries, id: \.name) { entry in
                                HStack(spacing: DS.Spacing.s) {
                                    Text(entry.name).font(.dsMono).lineLimit(1)
                                        .frame(minWidth: 100, alignment: .leading)
                                    Image(systemName: "arrow.left").font(.dsCaption).foregroundColor(.secondary)
                                    DSMenuPicker(selection: Binding(
                                        get: { entry.dialerProxy ?? "" },
                                        set: { value in select(target: entry.name, front: value) }
                                    ), choices: chainChoices(for: entry))
                                    .frame(maxWidth: 260)
                                }
                                .padding(.vertical, 2)
                            }
                        }
                    }
                    .frame(maxHeight: 240)
                }
            }
        }
        .onAppear { reload() }
        .onChange(of: M.engine.configFilePath) { _, _ in reload() }
        .onChange(of: M.configContentEpoch) { _, _ in reload() }
        .confirmationDialog("启用链式代理？", isPresented: Binding(
            get: { pending != nil },
            set: { if !$0 { pending = nil } }
        ), titleVisibility: .visible) {
            Button("启用链式代理") {
                if let p = pending { apply(target: p.target, front: p.front) }
                pending = nil
            }
            Button("取消", role: .cancel) { pending = nil }
        } message: {
            if let p = pending {
                Text("流量会先经过「\(p.front)」，再经「\(p.target)」出网；会增加延迟并降低吞吐。")
            }
        }
    }

    private func chainChoices(for entry: ProxyChainEntry) -> [DSChoice<String>] {
        let others = entries.map(\.name).filter { $0 != entry.name }.map { DSChoice($0, $0) }
        return [DSChoice("无前置代理", "")] + others
    }

    private func select(target: String, front: String) {
        let trimmed = front.trimmingCharacters(in: .whitespaces)
        if trimmed.isEmpty {
            apply(target: target, front: nil)
        } else {
            pending = PendingChain(target: target, front: trimmed)
        }
    }

    private func reload() {
        let path = M.engine.configFilePath
        guard !path.isEmpty, let text = try? String(contentsOfFile: path, encoding: .utf8) else {
            entries = []
            loadError = "无法读取当前配置"
            return
        }
        do {
            entries = try ProxyChainConfig.parse(text)
            loadError = nil
        } catch {
            entries = []
            loadError = error.localizedDescription
        }
    }

    private func apply(target: String, front: String?) {
        let path = M.engine.configFilePath
        guard !path.isEmpty, let original = try? String(contentsOfFile: path, encoding: .utf8) else {
            M.showToast("无法读取当前配置", kind: .error)
            return
        }
        let next: String
        do {
            next = try ProxyChainConfig.setDialerProxy(target: target, front: front, in: original)
        } catch {
            M.showToast(error.localizedDescription, kind: .error)
            return
        }
        M.applyConfigSave(save: {
            do {
                try next.write(toFile: path, atomically: true, encoding: .utf8)
                try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: path)
                return true
            } catch { return false }
        }, successToast: front == nil ? "已移除链式代理" : "已启用链式代理",
           saveFailureToast: "链式代理保存失败",
           diskOnlyToast: "链式代理已保存到磁盘（内核未运行，启动后生效）",
           reloadFailurePrefix: "链式代理重载") { _ in
            reload()
        }
    }
}

struct GatewayDevicesView: View {
    @EnvironmentObject var M: AppModel

    var body: some View {
        Card(title: "已接入设备 (\(M.gatewayDevices.count))", icon: "desktopcomputer.network") {
            if M.gatewayDevices.isEmpty {
                Text("暂无设备接入，请确保其他设备网关和DNS已指向本机")
                    .font(.dsBody)
                    .foregroundColor(.secondary)
                    .frame(maxWidth: .infinity, alignment: .center)
                    .padding(.vertical, DS.Spacing.m)
            } else {
                VStack(spacing: DS.Spacing.s) {
                    let devices = Array(M.gatewayDevices.values).sorted(by: { $0.lastSeen > $1.lastSeen })
                    ForEach(devices) { dev in
                        GatewayDeviceRow(dev: dev)
                    }
                }
            }
        }
    }
}

struct GatewayDeviceRow: View {
    let dev: GatewayDevice
    var body: some View {
        HStack {
            VStack(alignment: .leading, spacing: DS.Spacing.xs) {
                HStack(spacing: DS.Spacing.s) {
                    Text(dev.ip)
                        .font(.dsMonoBold)
                    // 身份一行：厂商 · 类型（推测）。拿不到就如实说「未知」——
                    // ARP 只覆盖同网段最近通信过的设备，跨 VLAN 时本来就没有。
                    Text(dev.identitySummary.isEmpty ? "身份未知" : dev.identitySummary)
                        .font(.dsCaption)
                        .foregroundColor(dev.identitySummary.isEmpty ? .secondary : .primary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
                HStack(spacing: DS.Spacing.m) {
                    Label("\(dev.activeConnections) 连接", systemImage: "point.3.connected.trianglepath.dotted")
                    Label("\(dev.durationString)", systemImage: "clock")
                    if !dev.mac.isEmpty {
                        Text(dev.mac).font(.dsMono).foregroundColor(.secondary)
                    }
                }
                .font(.dsCaption)
                .foregroundColor(.secondary)
            }
            Spacer(minLength: 0)
            VStack(alignment: .trailing, spacing: DS.Spacing.xs) {
                HStack(spacing: DS.Spacing.xs) {
                    Image(systemName: "arrow.up")
                    Text(fmtRate(Double(dev.uploadRate)))
                        .frame(width: 72, alignment: .trailing)
                    Text(fmtBytes(Double(dev.totalUpload)))
                        .frame(width: 72, alignment: .trailing)
                }
                .foregroundColor(DS.Palette.okText)
                HStack(spacing: DS.Spacing.xs) {
                    Image(systemName: "arrow.down")
                    Text(fmtRate(Double(dev.downloadRate)))
                        .frame(width: 72, alignment: .trailing)
                    Text(fmtBytes(Double(dev.totalDownload)))
                        .frame(width: 72, alignment: .trailing)
                }
                .foregroundColor(DS.Palette.infoText)
            }
            .font(.dsCaption)
        }
        .padding(DS.Spacing.m)
        .background(DS.Palette.fillFaint)
        .clipShape(RoundedRectangle(cornerRadius: DS.Radius.chip, style: .continuous))
        .contextMenu {
            Button("复制 IP") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(dev.ip, forType: .string)
            }
            Button("复制 MAC") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(dev.mac, forType: .string)
            }
            .disabled(dev.mac.isEmpty)
        }
    }
}

struct TunPage: View {
    @EnvironmentObject var M: AppModel
    @State private var directPlan = DirectExclusionPlan()
    @State private var directSelection: Set<String> = []
    @State private var scanned = false

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(spacing: DS.Spacing.l) {
                    Card(title: "TUN 虚拟网卡", icon: "shield.lefthalf.filled") {
                    VStack(spacing: 2) {
                        HStack {
                            Text("启用 TUN").font(.dsBody); Spacer()
                            if M.engine.isBusy {
                                ProgressView().controlSize(.mini).scaleEffect(DS.Progress.miniScale)
                            }
                            DSCompactSwitch(isOn: M.tunOn,
                                            isEnabled: !M.engine.isBusy,
                                            accessibilityText: "TUN 模式") {
                                M.toggleTUN()
                            }
                                .disabled(M.engine.isBusy)
                                .opacity(M.engine.isBusy ? 0.55 : 1)
                        }.padding(.vertical, DS.Spacing.s)
                        NPicker("协议栈", "tun", "stack", [("gvisor","gVisor"),("system","System"),("mixed","Mixed"),("mips","Mips")])
                        NToggle("自动路由", "tun", "auto-route")
                        NToggle("自动检测网卡", "tun", "auto-detect-interface")
                        NList("DNS 劫持", "tun", "dns-hijack", placeholder: "any:53")
                        // TS-2：路由排除表走唯一合并入口（C1），用户增删作为
                        // 一个源并入 RouteExclusionMerge，不再整块 patchPersistent。
                        NList("路由排除网段", "tun", "route-exclude-address", placeholder: "192.168.0.0/16",
                              commitOverride: { desired in await M.commitUserRouteExclusions(desired) })
                    }
                    Text("用户态 UTUN (AF_SYSTEM)，不占 VPN 插槽。在「网络拓扑」中排除虚拟网段，可避免抢占其路由。")
                        .font(.dsBody).foregroundColor(.secondary).padding(.top, DS.Spacing.s)
                }
                }
                directExclusionCard
                Spacer(minLength: 0)
            }.padding(DS.Spacing.xl)
        }
    }
}

extension TunPage {
    /// 直连网段排除：把「规则判 DIRECT 的 IP 段」排除出 TUN。
    ///
    /// 为什么值得做：每条新建连接经 TUN 比 native 多付 1 个目标 RTT（代理拨号）
    /// ＋ 5~8 ms（用户态栈）。国内站点 20~30 ms 的 RTT 意味着 25~35 ms 的真实成本。
    ///
    /// 为什么必须由用户逐条采纳：`route-exclude-address` 强于所有规则——某网段一旦
    /// 被排除，域名/进程/端口规则对它全部失效。自动注入会在用户改规则后悄悄改变
    /// 代理行为，这是系统级写入最不该有的样子。
    @ViewBuilder
    var directExclusionCard: some View {
        Card(title: "直连网段排除", icon: "arrow.triangle.branch") {
            VStack(spacing: 2) {
                HStack {
                    Text("已采纳 \(M.directExcludeAccepted.count) 条 · 本轮生效 \(M.directExcludeActive.count) 条")
                        .font(.dsBody)
                    Spacer()
                    Button(scanned ? "重新扫描" : "扫描建议") {
                        directPlan = M.directExclusionPlan()
                        directSelection = Set(M.directExcludeAccepted)
                        scanned = true
                    }
                    .buttonStyle(.borderless)
                    .controlSize(.small)
                }
                .padding(.vertical, DS.Spacing.s)

                if scanned {
                    if directPlan.proposals.isEmpty {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("当前规则里没有可安全排除的 IP 型 DIRECT 网段。")
                                .font(.dsCaption).foregroundColor(.secondary)
                            Text("常见原因：国内直连走的是 ipcidr 型 rule-set（如 china_ip），其网段在 provider 文件里、不在规则行上，无法静态展开；这里的候选只可能来自显式写的 IP-CIDR / IP-CIDR6 规则。")
                                .font(.dsCaption).foregroundColor(.secondary)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    } else {
                        ForEach(directPlan.proposals, id: \.cidr) { p in
                            HStack(spacing: DS.Spacing.s) {
                                Toggle("", isOn: Binding(
                                    get: { directSelection.contains(p.cidr) },
                                    set: { on in
                                        if on { directSelection.insert(p.cidr) }
                                        else { directSelection.remove(p.cidr) }
                                    }))
                                    .labelsHidden()
                                    .toggleStyle(.checkbox)
                                Text(p.cidr).font(.dsMono).frame(width: 170, alignment: .leading)
                                Text(p.rule).font(.dsCaption).foregroundColor(.secondary)
                                Spacer()
                            }
                            .padding(.vertical, 1)
                        }
                        HStack {
                            Text("排除后这些网段不再受域名/进程/端口规则约束（共 \(directPlan.blastRadius) 条非 DIRECT 规则）")
                                .font(.dsCaption).foregroundColor(.secondary)
                            Spacer()
                            Button("采纳所选") {
                                M.applyDirectExclusions(Array(directSelection))
                            }
                            .buttonStyle(.borderless).controlSize(.small)
                            Button("全部撤回") {
                                directSelection = []
                                M.applyDirectExclusions([])
                            }
                            .buttonStyle(.borderless).controlSize(.small)
                        }
                        .padding(.top, DS.Spacing.s)
                    }
                    if !directPlan.rejections.isEmpty {
                        DisclosureGroup("被安全闸门拦下 \(directPlan.rejections.count) 条") {
                            VStack(alignment: .leading, spacing: 1) {
                                ForEach(directPlan.rejections, id: \.cidr) { r in
                                    Text("\(r.cidr) — \(reasonText(r.reason))（\(r.rule)）")
                                        .font(.dsCaption).foregroundColor(.secondary)
                                }
                            }
                        }
                        .font(.dsCaption)
                        .padding(.top, DS.Spacing.s)
                    }
                }
            }
            Text("被排除的网段直接走物理网卡：省掉 1 个 RTT（代理拨号）与用户态栈开销。规则改动后，已不再成立的条目会自动失效。")
                .font(.dsBody).foregroundColor(.secondary).padding(.top, DS.Spacing.s)
            Text("注意：只对「按真实 IP 连接」的流量有效。fake-ip 模式下，浏览器访问域名时连的是 198.18.x 假地址，包一定进 TUN——这类流量不会因为排除网段而变快。")
                .font(.dsBody).foregroundColor(.secondary).padding(.top, 2)
        }
    }

    func reasonText(_ r: DirectExclusionRejection.Reason) -> String {
        switch r {
        case .notDirect: return "目标不是 DIRECT"
        case .defaultRoute: return "整段默认路由"
        case .fakeIPRange: return "与 fake-ip 段重叠"
        case .linkOnly: return "链路专用前缀"
        case .localSubnet: return "本机直连网段"
        case .shadowed: return "被更早的非 DIRECT 规则覆盖"
        case .unparsable: return "地址无法解析"
        case .overCap: return "超过条目上限"
        }
    }
}

struct SnifferPage: View {
    @EnvironmentObject var M: AppModel
    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(spacing: DS.Spacing.l) {
                    Card(title: "协议嗅探 Sniffer", icon: "scope") {
                    VStack(spacing: 2) {
                        // 缺省值统一走 KernelDefaults（内核对「没写这个键」的语义）：
                        // 只有「启用嗅探」缺省关，其余三项缺省开。订阅里最常见的最小配置
                        // 只写 enable，其余三项不落盘。
                        NToggle("启用嗅探", "sniffer", "enable")
                        NToggle("覆盖目标地址", "sniffer", "override-destination")
                        NToggle("强制 DNS 映射", "sniffer", "force-dns-mapping")
                        NToggle("解析纯 IP", "sniffer", "parse-pure-ip")
                    }
                    Text("从 TLS / QUIC / HTTP 握手中提取真实域名用于分流，对走 IP 的连接尤为重要。默认嗅探协议：TLS(443,8443), HTTP(80,8080-8880), QUIC(443,8443)。保存后立即生效，不需要重启内核：配置走热重载，嗅探器当场换掉，已建立的连接不会被掐断。")
                        .font(.dsBody).foregroundColor(.secondary).padding(.top, DS.Spacing.s)
                }
                }
                Spacer(minLength: 0)
            }.padding(DS.Spacing.xl)
        }
    }
}

private func kvRow(_ l: String, _ v: String) -> some View {
    HStack { Text(l).font(.dsBody); Spacer(); Text(v).font(.dsMono).foregroundColor(.secondary) }
}

// MARK: - Network hub (tabs: 入站 / TUN / DNS / 嗅探 / 内核)
//
// Consolidates the previously separate sidebar items into one page. DNS and
// Sniffer were implemented but unrouted (orphan) before this; kernel management
// lives here (single home, removed from Settings → 高级 to de-duplicate).

struct NetworkHubPage: View {
    @EnvironmentObject var M: AppModel
    @State private var tab = "network"
    // outline only (design.md §6.8) — no .fill variants
    private let tabs: [(String, String, String)] = [
        ("入站", "network", "arrow.down.right.circle"),
        ("TUN", "tun", "shield"),
        ("DNS", "dns", "network"),
        ("嗅探", "sniffer", "scope"),
        ("内核", "kernel", "cpu")
    ]

    var body: some View {
        VStack(spacing: 0) {
            // 顶栏交给共享 PageToolbar（P2-3）：与设置页/日志页/规则页同一条契约
            PageToolbar(leading: {
                DSSegmentedControl(selection: $tab, choices: tabs.map {
                    DSChoice($0.0, $0.1, systemImage: $0.2)
                })
            }, actions: { EmptyView() })

            // Tab 下方的上下文操作行：仅当当前 tab 提供页面级操作时显示
            // 放在分割线下方，避免顶栏高度因 DNS 动作行抖动、与侧栏分割线错位
            if tab == "dns" {
                HStack(spacing: DS.Spacing.s) {
                    Spacer(minLength: 0)
                    Button { M.flushDnsCache() } label: { Label("刷新缓存", systemImage: "arrow.clockwise") }
                        .dsButton()
                    Button { M.clearAllCache() } label: { Label("清空", systemImage: "trash") }
                        .dsButton()
                }
                .padding(.horizontal, DS.Layout.pageContentInset)
                .padding(.vertical, DS.Spacing.m)
            }
            Group {
                switch tab {
                case "tun": TunPage()
                case "dns": DnsPage()
                case "sniffer": SnifferPage()
                case "kernel": KernelMgmtPage()
                default: NetworkPage()
                }
            }
        }
    }


}

// MARK: - Reusable config form rows (read M.configs, write via M.patch)

/// Number field bound to a top-level config key.
struct NumRow: View {
    @EnvironmentObject var M: AppModel
    @Environment(\.settingsSearchQuery) private var settingsQuery
    @Environment(\.settingsSearchCardTitle) private var settingsCardTitle
    let label: String; let key: String; let persistent: Bool
    init(_ label: String, key: String, persistent: Bool = false) { self.label = label; self.key = key; self.persistent = persistent }
    @State private var text = ""
    @State private var hasChanges = false
    @FocusState private var isFocused: Bool
    private var inputValid: Bool {
        let t = text.trimmingCharacters(in: .whitespaces)
        return Int(t) != nil
    }

    private var isVisible: Bool {
        SettingsSearch.isRowVisible(query: settingsQuery, cardTitle: settingsCardTitle, label: label, key: key)
    }
    private var currentInt: Int? {
        if let i = M.configs[key] as? Int { return i }
        if let d = M.configs[key] as? Double { return Int(d) }
        return nil
    }
    private var isModified: Bool {
        guard let d = SettingsDefaults.int(for: key), let c = currentInt else { return false }
        return c != d
    }

    var body: some View {
        if isVisible {
        HStack {
            HStack(spacing: DS.Spacing.xs) {
                Text(label).font(.dsBody).lineLimit(1)
                SettingsModifiedIndicator(label: label, isEnabled: !M.engine.isBusy, isModified: isModified) { resetToDefault() }
            }
            Spacer(minLength: DS.Spacing.s)
            HStack(spacing: DS.Spacing.s) {
                TextField("0", text: $text)
                    .inputStyle()
                    .font(.dsMono)
                    .multilineTextAlignment(.trailing)
                    .frame(width: 90)
                    .focused($isFocused)
                    .onSubmit { commit() }
                    .onChange(of: text) { _, _ in
                        hasChanges = text != intStr(M.configs[key])
                    }
                    .onChange(of: isFocused) { _, focused in
                        if !focused && hasChanges { commit() }
                    }
                if !inputValid && hasChanges {
                    Text("请输入整数").font(.dsCaption).foregroundColor(DS.Palette.errorText)
                }

                if hasChanges {
                    Button("应用") { commit() }
                        .dsButton(.prominent)
                        .disabled(!inputValid)

                }
            }
            .frame(width: DS.Layout.fieldTrailing, alignment: .trailing)
        }
        .padding(.vertical, DS.Spacing.s)
        .onAppear { text = intStr(M.configs[key]) }
        .onChange(of: configValue) { _, _ in text = intStr(M.configs[key]); hasChanges = false }
        }
    }
    private var configValue: String { intStr(M.configs[key]) }
    private func intStr(_ v: Any?) -> String { if let i = v as? Int { return "\(i)" }; if let d = v as? Double { return "\(Int(d))" }; return "0" }
    private func commit() {
        // These rows carry ports: non-numeric input ("789o", a cleared field)
        // must not silently commit as 0 — that would land in config.yaml and
        // reload. Leave the edit on screen (hasChanges stays true) instead.
        guard let n = Int(text) else { return }
        hasChanges = false
        Task {
            let ok = persistent ? await M.patchPersistent([key: n]) : await M.patch([key: n])
            // 写入被拒（校验失败 / 内核忙 / 事务回滚）：把输入框弹回内核真值，
            // 别让一个没落地的数字留在界面上冒充“已生效”。
            if !ok { text = configValue }
        }
    }
    private func resetToDefault() {
        guard let d = SettingsDefaults.int(for: key) else { return }
        Task {
            let ok = persistent ? await M.patchPersistent([key: d]) : await M.patch([key: d])
            if ok { text = "\(d)"; hasChanges = false }
        }
    }
}

/// Toggle bound to a top-level boolean config key.
///
/// 与 `NToggle` 同一套缺省语义：没写这个键时显示内核实际采用的值
/// （`KernelDefaults`，如 `ipv6` 缺省开）。
struct ToggleRow: View {
    @EnvironmentObject var M: AppModel
    @Environment(\.settingsSearchQuery) private var settingsQuery
    @Environment(\.settingsSearchCardTitle) private var settingsCardTitle
    let label: String; let key: String; let persistent: Bool
    init(_ label: String, key: String, persistent: Bool = false) { self.label = label; self.key = key; self.persistent = persistent }
    private var isVisible: Bool {
        SettingsSearch.isRowVisible(query: settingsQuery, cardTitle: settingsCardTitle, label: label, key: key)
    }
    private var defaultValue: Bool? { SettingsDefaults.bool(for: key) }
    private var current: Bool {
        NestedBoolSetting.effectiveValue(in: M.configs, key: key, defaultValue: defaultValue ?? false)
    }
    private var isModified: Bool {
        guard let d = defaultValue, let raw = M.configs[key] as? Bool else { return false }
        return raw != d
    }
    var body: some View {
        if isVisible {
        HStack {
            HStack(spacing: DS.Spacing.xs) {
                Text(label).font(.dsBody).lineLimit(1)
                SettingsModifiedIndicator(label: label, isEnabled: !M.engine.isBusy, isModified: isModified) { resetToDefault() }
            }
            Spacer(minLength: DS.Spacing.s)
            // 统一用紧凑开关（design.md §6.7）：系统 NSSwitch 在当前 macOS 上是
            // 54×24pt 固定尺寸，比这一行的 12pt 文字大得多。
            DSCompactSwitch(isOn: current,
                            isEnabled: !M.engine.isBusy,
                            accessibilityText: label) {
                let v = !current
                Task {
                    // 没有本地 @State：开关的值直接读 M.configs。写入被拒时
                    // patchPersistent/patch 已弹出原因并从内核真值重同步，开关
                    // 自己就回到原位，因此这里的返回值没有可回弹的状态。
                    if persistent { _ = await M.patchPersistent([key: v]) } else { _ = await M.patch([key: v]) }
                }
            }
            .frame(width: DS.Layout.fieldTrailing, alignment: .trailing)
        }
        .padding(.vertical, DS.Spacing.s)
        }
    }
    private func resetToDefault() {
        guard let d = defaultValue else { return }
        Task {
            if persistent { _ = await M.patchPersistent([key: d]) } else { _ = await M.patch([key: d]) }
        }
    }
}

/// Single-string field bound to a top-level config key.
struct TextRow: View {
    @EnvironmentObject var M: AppModel
    @Environment(\.settingsSearchQuery) private var settingsQuery
    @Environment(\.settingsSearchCardTitle) private var settingsCardTitle
    let label: String; let key: String; let placeholder: String; let persistent: Bool
    init(_ label: String, key: String, placeholder: String = "", persistent: Bool = false) { self.label = label; self.key = key; self.placeholder = placeholder; self.persistent = persistent }
    @State private var text = ""
    @State private var hasChanges = false
    @FocusState private var isFocused: Bool
    private var isVisible: Bool {
        SettingsSearch.isRowVisible(query: settingsQuery, cardTitle: settingsCardTitle, label: label, key: key)
    }
    private var defaultValue: String? { SettingsDefaults.string(for: key) }
    private var isModified: Bool {
        guard let d = defaultValue, let raw = M.configs[key] as? String else { return false }
        return raw != d
    }

    var body: some View {
        if isVisible {
        HStack {
            HStack(spacing: DS.Spacing.xs) {
                Text(label).font(.dsBody).lineLimit(1)
                SettingsModifiedIndicator(label: label, isEnabled: !M.engine.isBusy, isModified: isModified) { resetToDefault() }
            }
            Spacer(minLength: DS.Spacing.s)
            HStack(spacing: DS.Spacing.s) {
                TextField(placeholder, text: $text)
                    .inputStyle()
                    .font(.dsMono)
                    .multilineTextAlignment(.trailing)
                    .focused($isFocused)
                    .onSubmit { commit() }
                    .onChange(of: text) { _, _ in
                        hasChanges = text != ((M.configs[key] as? String) ?? "")
                    }
                    .onChange(of: isFocused) { _, focused in
                        if !focused && hasChanges { commit() }
                    }

                if hasChanges {
                    Button("应用") { commit() }
                        .dsButton(.prominent)

                }
            }
            .frame(width: DS.Layout.fieldTrailing, alignment: .trailing)
        }
        .padding(.vertical, DS.Spacing.s)
        .onAppear { text = (M.configs[key] as? String) ?? "" }
        .onChange(of: M.configs[key] as? String) { _, _ in text = (M.configs[key] as? String) ?? ""; hasChanges = false }
        }
    }
    private func commit() {
        hasChanges = false
        Task {
            let ok = persistent ? await M.patchPersistent([key: text]) : await M.patch([key: text])
            // 失败回弹：输入框里的草稿不能比磁盘更“新”。
            if !ok { text = (M.configs[key] as? String) ?? "" }
        }
    }
    private func resetToDefault() {
        guard let d = defaultValue else { return }
        Task {
            let ok = persistent ? await M.patchPersistent([key: d]) : await M.patch([key: d])
            if ok { text = d; hasChanges = false }
        }
    }
}

/// API 密钥专用行（P3 / 旧审计 §9.1）：SecureField 掩码输入。
/// 禁止用 TextRow / NText 渲染密钥——它们明文显示（NText 契约见其注释）。
/// 交互与 TextRow 完全同构：失焦或回车提交、失败回弹到内核真值。
struct SecretRow: View {
    @EnvironmentObject var M: AppModel
    @Environment(\.settingsSearchQuery) private var settingsQuery
    @Environment(\.settingsSearchCardTitle) private var settingsCardTitle
    let label: String; let key: String; let placeholder: String
    @State private var text = ""
    @State private var hasChanges = false
    @FocusState private var isFocused: Bool

    var body: some View {
        if isVisible {
            HStack {
                Text(label).font(.dsBody)
                Spacer()
                HStack(spacing: DS.Spacing.s) {
                    SecureField(placeholder, text: $text)
                    .inputStyle()
                    .font(.dsMono)
                    .focused($isFocused)
                    .onSubmit { commit() }
                    .onChange(of: text) { _, _ in
                        hasChanges = text != ((M.configs[key] as? String) ?? "")
                    }
                    .onChange(of: isFocused) { _, focused in
                        if !focused && hasChanges { commit() }
                    }

                if hasChanges {
                    Button("应用") { commit() }
                        .dsButton(.prominent)
                }
            }
            .frame(width: DS.Layout.fieldTrailing, alignment: .trailing)
        }
        .padding(.vertical, DS.Spacing.s)
        .onAppear { text = (M.configs[key] as? String) ?? "" }
        .onChange(of: M.configs[key] as? String) { _, _ in text = (M.configs[key] as? String) ?? ""; hasChanges = false }
        }
    }
    private func commit() {
        hasChanges = false
        Task {
            let ok = await M.patchPersistent([key: text])
            // 失败回弹：输入框里的草稿不能比磁盘更“新”。
            if !ok { text = (M.configs[key] as? String) ?? "" }
        }
    }
    private var isVisible: Bool {
        SettingsSearch.isRowVisible(query: settingsQuery, cardTitle: settingsCardTitle, label: label, key: key)
    }
}

/// Picker bound to a top-level string config key.
///
/// 取值语义与 `NToggle` / `NPicker` 一致：写了就用写的，**没写用内核缺省**
/// （`KernelDefaults.string`），不能回落 `options.first`——`find-process-mode`
/// 的界面顺序是 always 在前，而内核缺省是 strict。
struct PickerRow: View {
    @EnvironmentObject var M: AppModel
    @Environment(\.settingsSearchQuery) private var settingsQuery
    @Environment(\.settingsSearchCardTitle) private var settingsCardTitle
    let label: String; let key: String; let options: [(String, String)]; let persistent: Bool
    init(_ label: String, key: String, options: [(String, String)], persistent: Bool = false) { self.label = label; self.key = key; self.options = options; self.persistent = persistent }
    private var isVisible: Bool {
        SettingsSearch.isRowVisible(query: settingsQuery, cardTitle: settingsCardTitle, label: label, key: key)
    }
    private var defaultValue: String? { SettingsDefaults.string(for: key) }
    private var isModified: Bool {
        guard let d = defaultValue, let raw = M.configs[key] as? String else { return false }
        return raw.lowercased() != d.lowercased()
    }
    var body: some View {
        if isVisible {
        HStack {
            HStack(spacing: DS.Spacing.xs) {
                Text(label).font(.dsBody).lineLimit(1)
                SettingsModifiedIndicator(label: label, isEnabled: !M.engine.isBusy, isModified: isModified) { resetToDefault() }
            }
            Spacer(minLength: DS.Spacing.s)
            DSMenuPicker(selection: Binding<String>(
                get: {
                    let raw = (M.configs[key] as? String) ?? KernelDefaults.string(parent: "", key: key) ?? ""
                    let val = raw.lowercased()
                    return options.contains(where: { $0.0.lowercased() == val }) ? val : (options.first?.0 ?? "")
                },
                set: { v in Task { if persistent { _ = await M.patchPersistent([key: v]) } else { _ = await M.patch([key: v]) } } }
            ), choices: options.map { DSChoice($0.1, $0.0) })
            .frame(width: DS.Layout.fieldTrailing, alignment: .trailing)
        }
        .padding(.vertical, DS.Spacing.s)
        }
    }
    private func resetToDefault() {
        guard let d = defaultValue else { return }
        Task {
            if persistent { _ = await M.patchPersistent([key: d]) } else { _ = await M.patch([key: d]) }
        }
    }
}

/// Editable string-list bound to a top-level array config key.
/// Automatically validates input format based on placeholder hints (CIDR, URL, etc.).
struct StringListRow: View {
    @EnvironmentObject var M: AppModel
    let label: String; let key: String; let placeholder: String; let persistent: Bool
    init(_ label: String, key: String, placeholder: String = "", persistent: Bool = false) { self.label = label; self.key = key; self.placeholder = placeholder; self.persistent = persistent }
    @State private var items: [String] = []
    @State private var draft = ""
    private var draftValid: Bool { draft.isEmpty || validateInput(draft) }
    var body: some View {
        VStack(alignment: .leading, spacing: DS.Spacing.s) {
            Text(label).font(.dsBodyMedium)
            // Existing entries — each a chip on a subtle fill so the list reads as
            // distinct rows, clearly separated from the add field below.
            // 身份用下标而不是元素：新增不查重（append 无 contains 检查），config
            // 数组本身也可能带重复串（如 nameserver 写两条同值）；换 `id: \.self`
            // 会让重复行身份撞车。下标身份保证每行唯一，删除按行号精确对应。
            if !items.isEmpty {
                VStack(spacing: DS.Spacing.xs) {
                    ForEach(items.indices, id: \.self) { i in
                        HStack {
                            Text(items[i]).font(.dsMono).foregroundColor(.secondary)
                            Spacer()
                            Button { items.remove(at: i); commit() } label: { Image(systemName: "minus.circle").font(.dsBody) }
                                .buttonStyle(.borderless)
                        }
                        .padding(.horizontal, DS.Spacing.s).padding(.vertical, DS.Spacing.xs)
                        .background(RoundedRectangle(cornerRadius: DS.Radius.control, style: .continuous).fill(DS.Palette.hairline))
                    }
                }
            }
            // Add row — visually the input affordance, set apart from the list above.
            HStack(spacing: DS.Spacing.s) {
                TextField(placeholder, text: $draft)
                    .inputStyle()
                    .font(.dsMono)
                    .overlay(RoundedRectangle(cornerRadius: DS.Radius.control, style: .continuous).stroke(!draftValid ? DS.Palette.error.opacity(0.7) : Color.clear, lineWidth: 1))
                Button { if !draft.isEmpty && draftValid { items.append(draft); draft = ""; commit() } } label: { Image(systemName: "plus.circle.fill") }
                    .buttonStyle(.borderless).disabled(!draftValid || draft.isEmpty)
            }
            Text(draftValid ? " " : "格式无效 — 请检查输入（如 IP/CIDR: 10.0.0.0/8, URL: https://...）")
                .font(.dsCaption).foregroundColor(draftValid ? .clear : DS.Palette.errorText)
        }
        .padding(.vertical, DS.Spacing.s)
        .onAppear { items = (M.configs[key] as? [Any])?.map { "\($0)" } ?? [] }
        .onChange(of: configItems) { _, _ in items = configItems }
    }
    private var configItems: [String] { (M.configs[key] as? [Any])?.map { "\($0)" } ?? [] }
    private func commit() {
        Task {
            let ok = persistent ? await M.patchPersistent([key: items]) : await M.patch([key: items])
            // 失败回弹到磁盘/内核里的真实列表，别留一条从没落地的条目。
            if !ok { items = (M.configs[key] as? [Any])?.map { "\($0)" } ?? [] }
        }
    }

    /// Infer expected format from placeholder and validate accordingly.
    private func validateInput(_ s: String) -> Bool {
        let p = placeholder.lowercased()
        if p.contains("/") && (p.contains(".") || p.contains(":")) {
            // CIDR: e.g. 10.0.0.0/8 or 192.168.0.0/16 or fd00::/8
            return s.range(of: #"^[\da-fA-F.:]+/\d{1,3}$"#, options: .regularExpression) != nil
        }
        if p.hasPrefix("http") {
            // URL
            return s.range(of: #"^https?://\S+"#, options: .regularExpression) != nil
        }
        if p.contains(":") && !p.contains("/") {
            // host:port or user:pass
            return s.contains(":")
        }
        return true // no specific validation for this placeholder
    }
}

struct GeoURLRow: View {
    @EnvironmentObject var M: AppModel
    @Environment(\.settingsSearchQuery) private var settingsQuery
    @Environment(\.settingsSearchCardTitle) private var settingsCardTitle
    let label: String; let sub: String; let defaultURL: String
    init(_ label: String, sub: String, defaultURL: String) { self.label = label; self.sub = sub; self.defaultURL = defaultURL }
    @State private var text = ""
    private var isVisible: Bool {
        SettingsSearch.isRowVisible(query: settingsQuery, cardTitle: settingsCardTitle, label: label, key: "geox-url.\(sub)")
    }
    private var currentURL: String {
        let geo = M.configs["geox-url"] as? [String: Any] ?? [:]
        return (geo[sub] as? String) ?? defaultURL
    }
    private var isModified: Bool { currentURL != defaultURL }
    var body: some View {
        if isVisible {
        HStack {
            HStack(spacing: DS.Spacing.xs) {
                Text(label).font(.dsBody)
                SettingsModifiedIndicator(label: label, isEnabled: !M.engine.isBusy, isModified: isModified) { resetToDefault() }
            }
            .frame(width: 120, alignment: .leading)
            TextField("https://…", text: $text)
                .inputStyle()
                .font(.dsMono)
                .onSubmit {
                    let geo = (M.configs["geox-url"] as? [String: Any] ?? [:])
                        .merging([sub: text]) { _, new in new }
                    Task {
                        if await M.patchPersistent(["geox-url": geo]) == false {
                            // 失败回弹到真实值，避免界面显示一个没写进配置的下载源。
                            let current = M.configs["geox-url"] as? [String: Any] ?? [:]
                            text = (current[sub] as? String) ?? defaultURL
                        }
                    }
                }
        }
        .padding(.vertical, DS.Spacing.s)
        .onAppear {
            let geo = M.configs["geox-url"] as? [String: Any] ?? [:]
            text = (geo[sub] as? String) ?? defaultURL
        }
        .onChange(of: currentURL) { _, new in if text != new { text = new } }
        }
    }
    private func resetToDefault() {
        let current = M.configs["geox-url"] as? [String: Any] ?? [:]
        var next = current
        next[sub] = defaultURL
        Task {
            let ok = await M.patchPersistent(["geox-url": next])
            if ok { text = defaultURL }
        }
    }
}

// MARK: - Nested config form rows (parent.sub keys: dns / tun / sniffer)

@MainActor private func nestedDict(_ M: AppModel, _ parent: String) -> [String: Any] {
    M.configs[parent] as? [String: Any] ?? [:]
}

/// 嵌套布尔开关（`parent.sub`）。
///
/// 取值是「写了就用写的，没写用内核缺省」，缺省值唯一来源是 `KernelDefaults`
/// （内核 `DefaultRawConfig()` 的语义）。把「没写」显示成「关」会让用户点一次开关、
/// 写入 true、却发现行为毫无变化，像开关失灵（2026-11-27 嗅探页实测）。
///
/// 新增一行开关前先确认该键已在 `KernelDefaults` 登记：`Scripts/run-tests.sh`
/// 的 `kernel-defaults` 预检会扫这里的调用点，未登记的键直接判 FAIL。
struct NToggle: View {
    @EnvironmentObject var M: AppModel
    let parent: String; let sub: String; let label: String; let persistent: Bool
    init(_ label: String, _ parent: String, _ sub: String, persistent: Bool = true) {
        self.label = label; self.parent = parent; self.sub = sub
        self.persistent = persistent
    }
    var body: some View {
        HStack {
            Text(label).font(.dsBody); Spacer()
            let current = NestedBoolSetting.effectiveValue(in: nestedDict(M, parent),
                                                           key: sub,
                                                           defaultValue: KernelDefaults.bool(parent: parent, key: sub))
            DSCompactSwitch(isOn: current,
                            isEnabled: !M.engine.isBusy,
                            accessibilityText: label) {
                let previous = current
                let v = !current
                // Optimistic UI update to prevent toggle flickering/rollback
                var currentParent = M.configs[parent] as? [String: Any] ?? [:]
                currentParent[sub] = v
                M.configs[parent] = currentParent

                Task {
                    let ok = persistent ? await M.patchPersistent([parent: [sub: v]]) : await M.patch([parent: [sub: v]])
                    if !ok {
                        // 内核/磁盘拒绝了这笔写入：把乐观渲染的开关弹回真值。
                        // 不回弹就是“绿灯开着 + 红色错误 toast”并存的假象。
                        var revert = M.configs[parent] as? [String: Any] ?? [:]
                        revert[sub] = previous
                        M.configs[parent] = revert
                    }
                }
            }
            .frame(width: DS.Layout.fieldTrailing, alignment: .trailing)
        }.padding(.vertical, DS.Spacing.s)
    }
}

struct NPicker: View {
    @EnvironmentObject var M: AppModel
    /// 取值是「写了就用写的，没写用内核缺省」（`KernelDefaults.string`），语义与
    /// `NToggle` 一致——否则枚举键会被显示成第一个选项。
    let parent: String; let sub: String; let label: String; let options: [(String, String)]; let persistent: Bool
    init(_ label: String, _ parent: String, _ sub: String, _ options: [(String, String)], persistent: Bool = true) {
        self.label = label; self.parent = parent; self.sub = sub; self.options = options; self.persistent = persistent
    }
    var body: some View {
        HStack {
            Text(label).font(.dsBody); Spacer()
            DSMenuPicker(selection: Binding<String>(
                get: {
                    // 「没写这个键」要显示内核实际在用的值，不能回落第一个选项：
                    // `tun.stack` 缺省是 Mips，回落 gVisor 会让用户以为自己在跑 gVisor。
                    let raw = (nestedDict(M, parent)[sub] as? String)
                        ?? KernelDefaults.string(parent: parent, key: sub)
                        ?? ""
                    let val = raw.lowercased()
                    return options.first(where: { $0.0.lowercased() == val })?.0 ?? (options.first?.0 ?? "")
                },
                set: { v in
                    Task {
                        if persistent {
                            _ = await M.patchPersistent([parent: [sub: v]])
                        } else {
                            _ = await M.patch([parent: [sub: v]])
                        }
                    }
                }
            ), choices: options.map { DSChoice($0.1, $0.0) })
            .frame(width: DS.Layout.fieldTrailing, alignment: .trailing)
        }.padding(.vertical, DS.Spacing.s)
    }
}

/// 可持久化的嵌套配置输入框（`parent.sub`）。
///
/// P2-1（类型契约，别再踩）：`persistent` 默认 **true** —— 用它渲染的字段会立刻写进
/// `config.yaml` 并触发内核重载，不是"只改运行时"。因此这两类东西禁止用它渲染：
///   1. **密钥 / 令牌**：它没有掩码能力，会明文显示在屏幕上、明文落在 0600 的
///      config.yaml 里。API secret 这类字段必须走专门的密码输入控件；
///   2. 只想临时生效的调试值（写盘后 reload 会连带按文件重读其他 load-time 设置）。
/// 当前两个调用点（DnsPage 的 `fake-ip-range` / `listen`）都是非敏感字段。
struct NText: View {
    @EnvironmentObject var M: AppModel
    let parent: String; let sub: String; let label: String; let placeholder: String; let persistent: Bool
    init(_ label: String, _ parent: String, _ sub: String, placeholder: String = "", persistent: Bool = true) {
        self.label = label; self.parent = parent; self.sub = sub; self.placeholder = placeholder; self.persistent = persistent
    }
    @State private var text = ""
    @FocusState private var isFocused: Bool
    private var configValue: String { (nestedDict(M, parent)[sub] as? String) ?? "" }
    var body: some View {
        HStack {
            Text(label).font(.dsBody); Spacer()
            TextField(placeholder, text: $text)
                .inputStyle()
                .font(.dsMono)
                .multilineTextAlignment(.trailing)
                .focused($isFocused)
                .onSubmit { commit() }
                // N14: commit on blur too — same mental model as NumRow/TextRow;
                // a value typed then abandoned by clicking elsewhere is now kept
                // instead of silently dropped.
                .onChange(of: isFocused) { _, focused in
                    if !focused && text != configValue { commit() }
                }
                // Resync when the config changes under us (other entry point,
                // slow refresh) so a stale draft doesn't get committed later.
                .onChange(of: configValue) { _, newValue in text = newValue }
                .frame(width: DS.Layout.fieldTrailing, alignment: .trailing)
        }.padding(.vertical, DS.Spacing.s)
        .onAppear { text = configValue }
    }
    private func commit() {
        Task {
            let ok = persistent ? await M.patchPersistent([parent: [sub: text]]) : await M.patch([parent: [sub: text]])
            // 失败回弹：界面上的值必须等于真正生效的值。
            if !ok { text = configValue }
        }
    }
}

struct NList: View {
    @EnvironmentObject var M: AppModel
    let parent: String; let sub: String; let label: String; let placeholder: String; let persistent: Bool
    /// TS-2：可选的写路径覆盖。`tun.route-exclude-address` 的唯一写入入口是
    /// RouteExclusionMerge（多源合并 + 归属记录），不能走默认的 patchPersistent
    /// 整块写盘——那会把自动注入条目升格成「用户手写」、撤回时磁盘复活。
    /// nil = 默认路径，其他 NList 行为不变。
    let commitOverride: (([String]) async -> Bool)?
    init(_ label: String, _ parent: String, _ sub: String, placeholder: String = "", persistent: Bool = true,
         commitOverride: (([String]) async -> Bool)? = nil) {
        self.label = label; self.parent = parent; self.sub = sub; self.placeholder = placeholder; self.persistent = persistent
        self.commitOverride = commitOverride
    }
    @State private var items: [String] = []
    @State private var draft = ""
    var body: some View {
        VStack(alignment: .leading, spacing: DS.Spacing.s) {
            Text(label).font(.dsBodyMedium)
            if !items.isEmpty {
                // 身份用下标而不是元素：新增不查重（append 无 contains 检查），
                // 本地 items 快照在 commit 前可能含重复串（route-exclude-address
                // 的多源去重发生在写入端 RouteExclusionMerge，此处不保证唯一）；
                // 换 `id: \.self` 会让重复行身份撞车。下标身份保证每行唯一，
                // 删除按行号精确对应。
                VStack(spacing: DS.Spacing.xs) {
                    ForEach(items.indices, id: \.self) { i in
                        HStack {
                            Text(items[i]).font(.dsMono).foregroundColor(.secondary); Spacer()
                            Button { items.remove(at: i); commit() } label: { Image(systemName: "minus.circle").font(.dsBody) }.buttonStyle(.borderless)
                        }
                        .padding(.horizontal, DS.Spacing.s).padding(.vertical, DS.Spacing.xs)
                        .background(RoundedRectangle(cornerRadius: DS.Radius.control, style: .continuous).fill(DS.Palette.hairline))
                    }
                }
            }
            HStack(spacing: DS.Spacing.s) {
                TextField(placeholder, text: $draft)
                    .inputStyle()
                    .font(.dsMono)
                Button { if !draft.isEmpty { items.append(draft); draft = ""; commit() } } label: { Image(systemName: "plus.circle.fill") }.buttonStyle(.borderless)
            }
        }.padding(.vertical, DS.Spacing.s)
        .onAppear { items = (nestedDict(M, parent)[sub] as? [Any])?.map { "\($0)" } ?? [] }
        // N12: resync from config when it changes under us (profile switch,
        // subscription update) — the items snapshot is otherwise stale, and the
        // next add/remove would commit the whole stale list over the new config.
        .onChange(of: configItems) { _, newValue in items = newValue }
    }
    private var configItems: [String] {
        (nestedDict(M, parent)[sub] as? [Any])?.map { "\($0)" } ?? []
    }
    private func commit() {
        Task {
            let ok: Bool
            if let commitOverride {
                ok = await commitOverride(items)
            } else {
                ok = persistent ? await M.patchPersistent([parent: [sub: items]]) : await M.patch([parent: [sub: items]])
            }
            // 失败回弹到真实列表，避免界面比配置多/少一条。
            if !ok { items = configItems }
        }
    }
}

// MARK: - Kernel Management Page

struct KernelMgmtPage: View {
    @EnvironmentObject var M: AppModel
    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(spacing: DS.Spacing.l) {
                    KernelCard()

                    Card(title: "API 控制 (外部面板)", icon: "server.rack") {
                        VStack(spacing: 2) {
                            TextRow("API 监听地址", key: "external-controller", placeholder: "127.0.0.1:9090", persistent: true)
                            SecretRow(label: "API 密钥 (Secret)", key: "secret", placeholder: "留空即无密码")
                            TextRow("本地面板目录", key: "external-ui", placeholder: "zashboard", persistent: true)
                            TextRow("面板解压目录名", key: "external-ui-name", placeholder: "zashboard", persistent: true)
                            TextRow("面板下载地址", key: "external-ui-url", placeholder: "https://github.com/Zephyruso/zashboard/releases/latest/download/dist-no-fonts.zip", persistent: true)
                        }
                        Text("内核内置面板 (如 Zashboard)。配置下载地址后，内核启动时会自动下载并解压到指定目录，您可通过 http://<API地址>/ui 访问。")
                            .font(.dsBody).foregroundColor(.secondary).padding(.top, DS.Spacing.s)
                    }

                    Card(title: "启动日志", icon: "terminal") {
                        VStack(alignment: .leading, spacing: DS.Spacing.xs) {
                            if M.kernelLogs.isEmpty {
                                Text("暂无启动日志").font(.dsBody).foregroundColor(.secondary)
                            } else {
                                ForEach(M.kernelLogs.indices, id: \.self) { i in
                                    Text(M.kernelLogs[i])
                                        .font(.dsMono)
                                        .foregroundColor(M.kernelLogs[i].contains("错误") ? DS.Palette.error : .primary)
                                }
                            }
                        }
                    }
                }
                Spacer(minLength: 0)
            }.padding(DS.Spacing.xl)
        }
    }
}

// MARK: - Kernel management card (version / channel / upgrade / restart)

struct KernelCard: View {
    @EnvironmentObject var M: AppModel
    @StateObject private var km = KernelManager.shared
    /// 关闭内核会连带退出系统代理 / TUN，先确认再拆，避免误点断网。
    @State private var showStopConfirm = false
    /// 网络下载失败时的兜底：本地内核文件导入面板。
    @State private var showFileImporter = false
    var body: some View {
        Card(title: "内核管理", icon: "cpu") {
            VStack(spacing: DS.Spacing.m) {
                HStack(spacing: DS.Spacing.s) {
                    let connecting = M.engine.isBusy && !M.reachable
                    Circle()
                        .fill(M.reachable ? DS.Palette.ok : (connecting ? DS.Palette.warn : DS.Palette.error))
                        .frame(width: 8, height: 8)
                    Text(M.reachable ? "运行中 · mihomo \(M.version)"
                                     : (connecting ? "启动中…" : "未运行 · 点「启动内核」或开启代理 / TUN"))
                        .font(.dsBody).foregroundColor(.secondary)
                    Spacer(minLength: DS.Spacing.s)
                    if M.reachable {
                        // toggleEngine() 是现成的手动开关入口：走 withEngineBusy，
                        // 关闭分支调 stopEngine() 连带关系统代理 / TUN、恢复 DNS、
                        // 清静态路由与 TUN 残留，不会留下指向死端口的代理。
                        Button("关闭内核", systemImage: "stop.circle") { showStopConfirm = true }
                            .dsButton(.destructive)
                            .disabled(M.engine.isBusy)
                            .help("停止内核并同时关闭系统代理 / TUN，恢复直连")
                        Button("重启内核", systemImage: "arrow.triangle.2.circlepath") {
                            M.withEngineBusy {
                                let wasTUN = M.tunOn
                                let wasProxy = M.systemProxyOn
                                let port = M.proxyPort
                                // Temporarily clear system proxy so a dead kernel
                                // can't black-hole the Mac during restart.
                                if wasProxy {
                                    _ = await M.engine.setSystemProxy(enabled: false, port: port)
                                    M.systemProxyOn = false
                                }
                                // Only take root back if the current mode actually
                                // needs it — a proxy-only session stays user-mode.
                                await M.engine.restart(preferRoot: wasTUN || M.gatewayModeOn)
                                let ready = await M.waitForKernelReady(maxAttempts: 10)
                                await M.reconnect()
                                if ready {
                                    await M.reapplyTUN(wasOn: wasTUN, reason: "重启内核")
                                    if wasProxy {
                                        // Unified restore: port-liveness gate +
                                        // verified write — never an optimistic
                                        // `systemProxyOn = true`.
                                        _ = await M.restoreSystemProxy(reason: "内核重启")
                                    }
                                    M.showToast("内核已重启", kind: .ok)
                                } else {
                                    M.showToast("内核重启超时，系统代理未恢复", kind: .warn)
                                }
                            }
                        }
                        .dsButton(.warning)
                        .disabled(M.engine.isBusy)
                    } else {
                        Button("启动内核", systemImage: "play.circle") { M.toggleEngine() }
                            .dsButton(.prominent)
                            .disabled(M.engine.isBusy)
                            .help("以当前配置启动 mihomo")
                    }
                }
                Divider()
                HStack {
                    Text("更新通道").font(.dsBody)
                    Spacer()
                    DSSegmentedControl(selection: $km.channel, choices: [
                        DSChoice("正式版", "stable"),
                        DSChoice("Alpha", "alpha")
                    ])
                    .frame(width: DS.Layout.fieldTrailing, alignment: .trailing)
                }
                HStack {
                    if km.checking { ProgressView().controlSize(.small) }
                    else if !km.latestTag.isEmpty {
                        Text("最新：\(km.latestTag)").font(.dsMono).foregroundColor(.secondary)
                    } else {
                        Text("点击检查可用内核版本").font(.dsBody).foregroundColor(.secondary)
                    }
                    Spacer()
                    HStack(spacing: DS.Spacing.s) {
                        Button("检查更新") {
                            Task { await km.check() }
                        }
                            .dsButton()
                            .disabled(km.checking || km.downloading)
                        // C9：下载+校验+暂存不持锁，内核继续服务流量。
                        // 保持两步交互：下载成功后由下方「启用」显式切换。
                        if !km.assetURL.isEmpty || !km.customDownloadURL.isEmpty {
                            Button {
                                Task {
                                    guard await km.download() != nil else {
                                        await M.reconnect()
                                        M.showToast(km.note.isEmpty ? "内核下载失败" : km.note, kind: .error)
                                        return
                                    }
                                    await M.reconnect()
                                    M.showToast(km.note.isEmpty ? "已下载，点下方「启用」切换" : km.note, kind: .ok)
                                }
                            } label: {
                                if km.downloading {
                                    HStack(spacing: DS.Spacing.xs) {
                                        ProgressView().controlSize(.small)
                                        Text(km.progress > 0 ? String(format: "%.0f%%", km.progress * 100) : "…")
                                            .font(.dsMono)
                                    }
                                } else {
                                    Text("下载内核")
                                }
                            }
                            .dsButton(.prominent)
                            .disabled(km.downloading || km.checking)
                        }
                    }
                    .frame(width: DS.Layout.fieldTrailing, alignment: .trailing)
                }
                // 下载源兜底：GitHub 直连失败时可填镜像 / 直链，或本地导入。
                HStack {
                    Text("自定义下载源").font(.dsBody)
                    Spacer()
                    TextField("留空用 GitHub 官方源，自定义源必须为 https://", text: $km.customDownloadURL)
                        .inputStyle()
                        .font(.dsMono)
                        .frame(width: DS.Layout.fieldTrailing)
                }
                HStack {
                    Spacer()
                    Button("从文件导入内核") { showFileImporter = true }
                        .dsButton(.secondary)
                        .disabled(km.downloading || km.checking)
                        .help("选择本地 .gz 或 mihomo 二进制，校验后暂存，完全绕开网络")
                }
                Divider()
                HStack { Text("内核版本").font(.dsBody); Spacer() }
                // 内置内核(随 app 分发, 始终可切回)
                if km.hasBuiltin {
                    kernelRow(tag: "内置",
                              label: "内置内核" + (km.builtinVersion.isEmpty ? "" : " \(km.builtinVersion)"),
                              icon: "shippingbox.fill", km: km)
                }
                // 已下载的外部内核
                ForEach(km.installedTags, id: \.self) { tag in
                    kernelRow(tag: tag, label: tag, icon: "shippingbox", km: km)
                }
                HStack(spacing: DS.Spacing.s) {
                    Text("运行中 \(km.runningVersion.isEmpty ? "—" : km.runningVersion)")
                    if !km.installedStableTag.isEmpty { Text("· 已暂存 \(km.installedStableTag)") }
                    if !km.builtinVersion.isEmpty { Text("· 内置 \(km.builtinVersion)") }
                }
                .font(.dsBody).foregroundColor(.secondary).frame(maxWidth: .infinity, alignment: .leading)
                if !km.note.isEmpty { Text(km.note).font(.dsBody).foregroundColor(.secondary).frame(maxWidth: .infinity, alignment: .leading) }
                if !km.lastIntegrityStatus.isEmpty || !km.lastKernelSource.isEmpty {
                    HStack(spacing: DS.Spacing.s) {
                        if !km.lastIntegrityStatus.isEmpty {
                            Label(km.lastIntegrityStatus, systemImage: km.lastIntegrityStatus.contains("官方") ? "checkmark.shield" : "exclamationmark.shield")
                                .font(.dsBody)
                                .foregroundColor(km.lastIntegrityStatus.contains("官方") ? DS.Palette.ok : DS.Palette.warn)
                        }
                        if !km.lastKernelSource.isEmpty {
                            Text("来源：\(km.lastKernelSource)")
                                .font(.dsBody).foregroundColor(.secondary).lineLimit(1)
                        }
                        Spacer()
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                Text("下载源 MetaCubeX/mihomo releases；下载失败可填自定义源或从文件导入。启用外部内核后引擎以监管进程模式运行；随时可切回内置内核。")
                    .font(.dsBody).foregroundColor(.secondary).frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .onAppear {
            km.scanInstalled()
            km.detectBuiltin()
            Task { await km.refreshRunningVersion() }
        }
        .alert("信任自定义内核？", isPresented: Binding(
            get: { km.pendingCustomTrust != nil },
            set: { if !$0 { km.pendingCustomTrust = nil } }
        )) {
            Button("确认信任并允许启用", role: .destructive) {
                Task {
                    let ok = await km.confirmPendingCustomKernelTrust()
                    M.showToast(ok ? "已确认信任自定义内核" : km.note, kind: ok ? .ok : .error)
                }
            }
            Button("取消", role: .cancel) { km.pendingCustomTrust = nil }
        } message: {
            if let pending = km.pendingCustomTrust {
                Text("该内核不在官方 SHA-256 清单中（版本 \(pending.version)，来源 \(pending.source)）。确认后 Helper 才会允许它以 root 启动；请只信任你自行核验过的二进制。")
            }
        }
        .confirmationDialog("关闭内核？", isPresented: $showStopConfirm, titleVisibility: .visible) {
            Button("关闭内核", role: .destructive) { M.toggleEngine() }
            Button("取消", role: .cancel) { }
        } message: {
            Text("将停止 mihomo，并同时关闭系统代理 / TUN、恢复系统 DNS 与直连。需要恢复时点「启动内核」，或重新开启代理 / TUN。")
        }
        .fileImporter(isPresented: $showFileImporter, allowedContentTypes: [.item]) { result in
            switch result {
            case .success(let url):
                Task {
                    guard await km.importLocalKernel(from: url) != nil else {
                        await M.reconnect()
                        M.showToast(km.note.isEmpty ? "内核导入失败" : km.note, kind: .error)
                        return
                    }
                    await M.reconnect()
                    M.showToast(km.note.isEmpty ? "已导入，点下方「启用」切换" : km.note, kind: .ok)
                }
            case .failure(let error):
                M.showToast("无法读取文件：\(error.localizedDescription)", kind: .error)
            }
        }
    }

    /// One kernel row (built-in or downloaded) with activate / in-use state.
    @ViewBuilder
    private func kernelRow(tag: String, label: String, icon: String, km: KernelManager) -> some View {
        // "使用中" only when activeTag matches AND bin version matches the slot
        // (isSlotInUse). Otherwise show 启用 — covers "downloaded but not activated".
        let inUse = km.isSlotInUse(tag)
        let showReactivate = !inUse && tag == "正式版" && km.stableNeedsActivate
        return HStack {
            Image(systemName: icon).font(.dsBody).foregroundColor(tag == "内置" ? DS.Palette.accent : .secondary)
            VStack(alignment: .leading, spacing: 2) {
                Text(label).font(.dsMono)
                if showReactivate, !km.installedStableTag.isEmpty, !km.runningVersion.isEmpty {
                    Text("已下载 \(km.installedStableTag) · 运行中 \(km.runningVersion)")
                        .font(.dsBody)
                        .foregroundColor(.secondary)
                }
            }
            Spacer()
            if inUse {
                Label("使用中", systemImage: "checkmark.circle.fill")
                    .font(.dsBody).foregroundColor(DS.Palette.accent).frame(width: DS.Layout.fieldTrailing, alignment: .trailing)
            } else {
                Button(showReactivate ? "启用已下载" : "启用") {
                    Task {
                        // awaitEngineIdle 会等待内核空闲后持锁执行；超时返回 nil，
                        // 不再像 withEngineBusy 那样静默丢弃 body 让用户点了没反应。
                        let result = await M.awaitEngineIdle("切换内核") { () async -> Bool in
                            let wasTUN = M.tunOn
                            let ok = await km.activate(tag)
                            await M.reconnect()
                            if ok {
                                await M.reapplyTUN(wasOn: wasTUN, reason: "启用内核")
                            }
                            return ok
                        }
                        guard let ok = result else {
                            M.showToast("切换超时：内核正忙，请稍后再试", kind: .warn)
                            return
                        }
                        M.showToast(ok ? (km.note.isEmpty ? "已启用 \(tag)" : km.note)
                                         : (km.note.isEmpty ? "启用 \(tag) 失败" : km.note),
                                    kind: ok ? .ok : .error)
                    }
                }
                    .dsButton(showReactivate ? .prominent : .secondary)
                    .disabled(M.engine.isBusy)
                    .frame(width: DS.Layout.fieldTrailing, alignment: .trailing)
            }
        }
        .padding(.vertical, 2)
    }
}

#Preview("Network 入站") {
    NetworkPage().environmentObject(AppModel.shared)
        .frame(width: 900, height: 720)
}
