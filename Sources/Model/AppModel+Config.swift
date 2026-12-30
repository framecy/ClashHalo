import Foundation

// MARK: - AppModel · Config, switches & profiles

extension AppModel {
    /// Gateway mode configuration overrides.
    ///
    /// `bind-address` is required next to `allow-lan`: a profile that pins it to
    /// `127.0.0.1` keeps every inbound on loopback, and `allow-lan: true` alone
    /// does not override that.
    static let gatewayOverrides: [String: Any] = [
        "allow-lan": true,
        "bind-address": "*",
        "dns": [
            "enable": true,
            "listen": "0.0.0.0:53",
            "enhanced-mode": "fake-ip"
        ]
    ]

    /// 内核 DNS 监听地址的唯一来源。
    ///
    /// 系统代理的防污染重定向要求 mihomo 监听在 `127.0.0.1:53`（系统解析器只会
    /// 问 53 端口）；`1053` 是 mihomo 默认值，重定向不成立时应写回它。
    static let systemProxyDNSListen = "127.0.0.1:53"
    static let defaultDNSListen = "127.0.0.1:1053"

    /// 内核 `log-level` 选项的唯一来源，设置页与日志页共用。
    /// `silent` 必须保留：它是 mihomo 唯一能彻底停掉日志推送的值。
    static let logLevelOptions: [(value: String, label: String)] = [
        ("silent", "SILENT"),
        ("error", "ERROR"),
        ("warning", "WARN"),
        ("info", "INFO"),
        ("debug", "DEBUG")
    ]

    // MARK: - 访问控制 × 局域网网关
    // Gateway is `allow-lan` + a DNS listener on `0.0.0.0:53` + IP forwarding, and
    // mihomo enforces every 访问控制 key on the inbounds gateway clients arrive on.
    // `allow-lan` / `bind-address` are therefore refused while Gateway runs;
    // `authentication` is repaired by widening `skip-auth-prefixes`, because
    // forwarded traffic can never supply credentials; the IP filters only warn.

    /// Private ranges a gateway client can come from. Matching on RFC1918 rather
    /// than guessing a prefix length keeps this correct on /16 and /22 networks.
    static let lanAuthPrefixes = ["127.0.0.1/8", "10.0.0.0/8", "172.16.0.0/12", "192.168.0.0/16"]

    /// Reconcile an access-control write against a running Gateway. Returns the
    /// patch to actually apply plus the messages to surface. No-op when Gateway is off.
    func reconcileAccessControlWithGateway(
        _ overrides: [String: Any]
    ) -> (patch: [String: Any], blocked: [String], warnings: [String]) {
        guard gatewayModeOn || gatewayApplyInFlight else { return (overrides, [], []) }
        var patch = overrides
        var blocked: [String] = []
        var warnings: [String] = []

        if let allow = patch["allow-lan"] as? Bool, !allow {
            patch.removeValue(forKey: "allow-lan")
            blocked.append("「允许局域网连接」")
        }
        if let bind = patch["bind-address"] as? String, !Self.isWildcardBindAddress(bind) {
            patch.removeValue(forKey: "bind-address")
            blocked.append("「绑定地址 \(bind)」")
        }

        // Auth would lock out every forwarded client, so widen the skip list to the
        // private ranges they arrive from.
        let auth = (patch["authentication"] as? [Any]) ?? (configs["authentication"] as? [Any]) ?? []
        // `gatewayApplyInFlight` covers the reverse order: auth configured first,
        // Gateway switched on afterwards.
        let touchesAuth = patch["authentication"] != nil
            || patch["skip-auth-prefixes"] != nil
            || gatewayApplyInFlight
        if !auth.isEmpty, touchesAuth {
            let existing = (patch["skip-auth-prefixes"] as? [Any])
                ?? (configs["skip-auth-prefixes"] as? [Any]) ?? []
            var skip = existing.map { "\($0)" }
            let missing = Self.lanAuthPrefixes.filter { p in
                !skip.contains { NetScanner.cidrsOverlap($0, p) }
            }
            if !missing.isEmpty {
                skip.append(contentsOf: missing)
                patch["skip-auth-prefixes"] = skip
                warnings.append("已为网关客户端补充免认证网段 \(missing.joined(separator: "、"))")
            }
        }

        // IP filters stay the user's decision, so warn rather than override.
        if let allowed = patch["lan-allowed-ips"] as? [Any], !allowed.isEmpty {
            let list = allowed.map { "\($0)" }
            let localIPs = NetScanner.interfaces()
                .filter { $0.kind == .physical && $0.isUp }
                .flatMap { $0.ipv4 }
            let covered = localIPs.contains { ip in list.contains { NetScanner.cidrsOverlap($0, ip + "/32") } }
            if !localIPs.isEmpty && !covered {
                warnings.append("「允许的 IP」未包含本机所在网段，网关客户端将被拒绝")
            }
        }
        if let denied = patch["lan-disallowed-ips"] as? [Any], !denied.isEmpty {
            let list = denied.map { "\($0)" }
            if list.contains(where: { NetScanner.parseCIDR($0).map { $0.1 <= 16 } ?? false }) {
                warnings.append("「拒绝的 IP」覆盖了整段私有网络，网关客户端可能被拒绝")
            }
        }

        return (patch, blocked, warnings)
    }

    static func isWildcardBindAddress(_ raw: String) -> Bool {
        let v = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return v.isEmpty || v == "*" || v == "0.0.0.0" || v == "::" || v == "[::]"
    }

    /// Top-level keys where the on-disk config disagrees with `profile`.
    /// The logic lives in `ConfigWriteAudit.drift` so it can be tested without SwiftUI.
    static func configDrift(before: String, profile: String) -> [String] {
        ConfigWriteAudit.drift(before: before, profile: profile)
    }

    /// 把运行配置回写成活动 profile 的内容。
    ///
    /// 设置页/规则页/DNS 页的改动只写运行配置；不回写的话，下一次「切换配置」会把
    /// 它们整片覆盖。回写后必须立刻 markApplied：saveContent 会把 profile 标成
    /// 「待应用」，而此刻两份内容已经一致。
    @discardableResult
    func saveRunningConfigIntoProfile() -> Bool {
        guard let p = store.profiles.first(where: { $0.id == store.activeID }) else { return false }
        guard let running = try? String(contentsOfFile: engine.configFilePath, encoding: .utf8),
              !running.isEmpty else { return false }
        guard store.saveContent(p.id, running) else { return false }
        store.markApplied(p.id, hash: Sha1.hex(running))
        logKernel("运行配置已回写进配置「\(p.name)」（\(running.components(separatedBy: .newlines).count) 行）")
        return true
    }

    func configDriftAgainstActiveProfile() -> [String] {
        guard let p = store.profiles.first(where: { $0.id == store.activeID }) else { return [] }
        let profile = store.content(p.id)
        guard !profile.isEmpty else { return [] }
        let running = (try? String(contentsOfFile: engine.configFilePath, encoding: .utf8)) ?? ""
        guard !running.isEmpty else { return [] }
        return Self.configDrift(before: running, profile: profile)
    }

    /// Promote a profile to the running kernel: persist → reload → mark applied.
    /// Re-applying unchanged content skips the reload unless the running config drifted.
    func selectForApply(_ id: String) {
        Task { @MainActor in _ = await performSelectForApply(id) }
    }

    @discardableResult
    func performSelectForApply(_ id: String) async -> Bool {
        guard !engine.isBusy else { showToast("内核操作进行中，请稍候…", kind: .warn); return false }
        let oldActiveID = store.activeID
        let backupContent = (try? String(contentsOfFile: engine.configFilePath, encoding: .utf8)) ?? ""
        
        // `commit` 会立即覆盖 config.yaml，运行中隧道的设备名与出网口必须在此之前取出。
        let tunDevice = engine.tunDevicePin() ?? pinnedTunDevice
        let tunEgress = engine.readConfigFile()?["interface-name"] as? String ?? ""

        guard let content = store.commit(id) else { showToast("配置为空", kind: .error); return false }
        let name = store.profiles.first { $0.id == id }?.name ?? ""
        let wasTunOn = tunOn
        // 快照描述的是上一份配置，网关未开启时不得带到新配置上。
        if !gatewayModeOn { GatewaySnapshot.clear() }
        // Skip the reload if the content matches the last applied hash, but not when
        // the running config has drifted: settings pages write straight into
        // config.yaml, while `appliedHash` only covers the profile. `commit` has
        // already overwritten config.yaml, so compare against the pre-commit snapshot.
        let drifted = Self.configDrift(before: backupContent, profile: content)
        if let last = store.profiles.first(where: { $0.id == id })?.appliedHash,
           last == Sha1.hex(content), drifted.isEmpty {
            // commit 刚把 profile 原文写进 config.yaml，而运行期加固的 secret 不在 profile 里。
            // 短路返回前必须补一次加固，否则磁盘无 secret、内核仍持旧 secret，
            // 下次 reconnect 会全量 401 且无法自愈。
            engine.hardenControllerConfig()
            if wasTunOn {
                engine.persistTunState(enabled: true, device: tunDevice)
                if !tunEgress.isEmpty { engine.setTopLevelScalars(["interface-name": tunEgress]) }
            }
            store.markApplied(id, hash: last)
            if oldActiveID != id {
                api.applyController(fromConfigAt: engine.configFilePath)
                await reconnect()
            }
            showToast("已切换配置「\(name)」", kind: .ok)
            return true
        }
        let oldPort = proxyPort
        pendingApplyID = id
        engine.isBusy = true
        defer {
            pendingApplyID = nil
            engine.isBusy = false
        }
        var (ok, err) = await engine.setConfig(content, tunDevice: tunDevice, tunEgress: tunEgress)
        // `setConfig` hot-reloads a running kernel, so it necessarily fails when there
        // is none. The file it wrote is still the wanted one: start the kernel on it
        // instead of reporting a config error and rolling back.
        if !ok && !reachable {
            logKernel("内核未运行，改为以新配置启动内核…")
            engine.isRoot = await XPCManager.shared.verifyConnectivity()
            await engine.ensureRunningAsync(preferRoot: engine.isRoot)
            ok = await waitForKernelReady(maxAttempts: 10)
            err = ok ? nil : "内核启动失败"
            if ok { await reconnect() }
        }
        if ok {
            store.markApplied(id, hash: Sha1.hex(content))
            noteConfigContentChanged()
            TunEgressRecord.update(YamlConfigBlocks.parse(content)["interface-name"] as? String ?? "")
            showToast("已切换配置「\(name)」", kind: .ok)
            await reconnect()
            await reapplyTUN(wasOn: wasTunOn, reason: "切换配置")

            // If the new profile changes mixed-port while the system proxy is on, re-set
            // the proxy so traffic doesn't go to the old, now dead port.
            let newPort = proxyPort
            if systemProxyOn && newPort != oldPort {
                let ok = await engine.setSystemProxy(enabled: true, port: newPort)
                if ok { showToast("系统代理已更新至端口 \(newPort)", kind: .ok) }
            }

            // The new profile may have overwritten allow-lan / dns.listen, so re-apply the
            // Gateway overrides through the same transaction the settings page uses
            // (备份→写盘→mihomo -t 校验→重载→失败回滚).
            if gatewayModeOn {
                let gatewayOK = await reapplyGatewayOverrides(newProfile: true)
                if !gatewayOK {
                    // 事务内部已弹出具体失败原因并回滚了文件，这里只补日志，不叠加 toast 盖掉它。
                    logKernel("网关级联：网关配置未能重新应用（已按事务回滚），请检查「网络」页网关状态")
                }
            }

            await refreshProxies()
            return true
        } else {
            let diagnosis = ImportDiagnostics.translateKernel(err ?? "")
            showToast(diagnosis.headline, kind: .error)
            AppModel.appendAppLog("[Config] 应用配置失败：\(diagnosis.rawMessage ?? err ?? "")；建议：\(diagnosis.suggestion)")
            if !oldActiveID.isEmpty {
                store.activeID = oldActiveID
                if oldActiveID == id {
                    if !backupContent.isEmpty {
                        // 只还原运行配置，**不写 profile 文件**：backupContent 是运行配置快照，
                        // 写回 profile 会静默覆盖用户刚编辑的内容。
                        await restoreConfigSnapshot(backupContent, at: engine.configFilePath)
                        if let oldHash = store.profiles.first(where: { $0.id == id })?.appliedHash {
                            store.markApplied(id, hash: oldHash)
                        } else {
                            store.markApplied(id, hash: Sha1.hex(backupContent))
                        }
                    }
                } else {
                    if !backupContent.isEmpty {
                        await restoreConfigSnapshot(backupContent, at: engine.configFilePath)
                        if let oldHash = store.profiles.first(where: { $0.id == oldActiveID })?.appliedHash {
                            store.markApplied(oldActiveID, hash: oldHash)
                        }
                    }
                }
            }
            if !backupContent.isEmpty {
                // Do not call engine.setConfig here: it rewrites `secret` before the reload,
                // and a mihomo hot reload never rotates its running secret, so disk and kernel
                // would diverge into a 401 loop. Restore the exact backup bytes instead.
                await restoreConfigSnapshot(backupContent, at: engine.configFilePath)
                // 备份里的 tun.enable 通常是 false，直接重载会把运行中的隧道一起拆掉。
                if wasTunOn { engine.persistTunState(enabled: true, device: tunDevice) }
                if reachable {
                    do {
                        try await reloadConfigExpectingTUNWindow(engine.configFilePath)
                    } catch {
                        // Kernel rejected backup too or needs full restart (port changed):
                        await engine.restart(preferRoot: engine.isRoot)
                        _ = await waitForKernelReady(maxAttempts: 8)
                    }
                } else {
                    await engine.restart(preferRoot: engine.isRoot)
                    _ = await waitForKernelReady(maxAttempts: 8)
                }
                api.applyController(fromConfigAt: engine.configFilePath)
                await reconnect()
                if wasTunOn {
                    await refreshConfigs()
                    if !tunOn { await reapplyTUN(wasOn: true, reason: "切换配置失败回滚") }
                    showToast(tunOn ? diagnosis.headline : "\(diagnosis.headline)；TUN 未能恢复，已关闭",
                              kind: .error)
                }
            }
            store.save()
            return false
            }
    }

    func activateProfile(_ id: String) {
        selectForApply(id)
    }

    /// Coalesces concurrent callers onto a single in-flight run. Parallel runs would
    /// race each other's side effects (static routes, DNS), so a caller arriving
    /// mid-run awaits the in-flight refresh.
    func refreshConfigs() async {
        await configRefresh.run { await self.refreshConfigsBody() }
    }

    private func refreshConfigsBody() async {
        // 这里**不能**静默 return：TUN 对账、静态路由注入、按属主的 DNS 对账都依赖
        // 本函数跑到尾，静默失败会让所有自愈停摆且日志里没有痕迹。
        let fetched: [String: Any]?
        let fetchError: Error?
        do {
            fetched = try await api.fetchConfigs()
            fetchError = nil
        } catch {
            fetched = nil
            fetchError = error
        }
        guard let fetched else {
            await noteConfigFetchFailure(fetchError)
            return
        }
        var c = fetched

        var geo: [String: String] = [:]
        if let rawGeo = c["geox-url"] as? [String: Any] {
            for (k, v) in rawGeo { geo[k] = "\(v)" }
        }

        let defaults = [
            "mmdb": "https://cdn.jsdelivr.net/gh/MetaCubeX/meta-rules-dat@release/geoip.metadb",
            "asn": "https://github.com/P3TERX/GeoLite.mmdb/raw/download/GeoLite2-ASN.mmdb",
            "geosite": "https://cdn.jsdelivr.net/gh/Loyalsoldier/v2ray-rules-dat@release/geosite.dat",
            "geoip": "https://cdn.jsdelivr.net/gh/Loyalsoldier/v2ray-rules-dat@release/geoip.dat"
        ]
        var changed = false
        for (k, v) in defaults {
            let current = geo[k] ?? ""
            if (current.isEmpty || current.contains("geodata.kelee.one") || current.contains("Loyalsoldier/v2ray-rules-dat@release/country.mmdb")) && current != v {
                geo[k] = v
                changed = true
            }
        }

        if changed {
            _ = try? await api.patchConfig(["geox-url": geo])
            c["geox-url"] = geo
        }

        // The mihomo API does not return sniffer or dns config, so read them from config.yaml.
        var diskEnhancedMode = "fake-ip"
        if let fileConfig = engine.readConfigFile() {
            if let sniffer = fileConfig["sniffer"] as? [String: Any] {
                c["sniffer"] = sniffer
            }
            if let dns = fileConfig["dns"] as? [String: Any] {
                c["dns"] = dns
                if let mode = dns["enhanced-mode"] as? String, !mode.isEmpty { diskEnhancedMode = mode }
            }
        }

        if !(c as NSDictionary).isEqual(configs) {
            configs = c
        }

        if let m = c["mode"] as? String, m != mode { mode = m }
        // A user-mode kernel cannot create the utun device, so tun.enable=true alone
        // does not mean TUN is active. Also require a utun with the fake-ip range
        // (198.18.x.x): the kernel may lose its TUN while other VPN utuns survive.
        if let tun = c["tun"] as? [String: Any] {
            let configEnabled = (tun["enable"] as? Bool) == true
            let interfacePresent = await NetScanner.mihomoTunInterface(maxAge: 0.5) != nil
            let lossVerdict = tunLossWindow.observe(missing: !interfacePresent, at: Date())
            // 重载窗口里的缺失（`.pending`）仍算「在」：`shouldBeOn` 由它派生，
            // 在这里就认丢失会立刻触发整条 OFF 级联（回滚 DNS、翻掉开关）。
            let hasInterface = lossVerdict.interfaceUsable
            // reachable is required: a stale in-flight /configs response after stopKernel
            // must not re-arm the TUN switch when the core is already dead. runningAsRoot
            // alone is insufficient because a residual utun can still exist.
            let shouldBeOn = reachable && configEnabled && engine.runningAsRoot && hasInterface

            // Auto-disable TUN when the interface is gone. Hold `engine.isBusy` manually
            // with a defer: `withEngineBusy` is fire-and-forget, so the in-flight guard
            // would clear before the teardown finishes and race a user toggle.
            // 结案之前先确认内核还活着：内核退出时「接口没了」是结果而不是故障，
            // 由 reconnect() 负责；在这里关 TUN 会把可恢复的进程退出变成配置破坏。
            if !hasInterface, tunOn, reachable {
                await api.probe()
                if !api.reachable {
                    tunLossWindow.reset()
                    logKernel("TUN 接口缺失且内核 API 不可达（\(api.lastProbeError ?? "无响应")）——按内核退场处置（回滚 DNS），不关闭 TUN 配置")
                    await reconnect()
                    return
                }
            }
            if reachable && configEnabled && engine.runningAsRoot && !hasInterface && tunOn,
               !engine.isBusy, !tunAutoTeardownInFlight,
               Date() >= tunStateSettleUntil {
                tunAutoTeardownInFlight = true
                engine.isBusy = true
                logKernel("TUN 接口已连续缺失 \(Int(lossVerdict.confirmedSeconds ?? 0))s（可能与其他 utun 服务冲突），正在自动关闭...")
                noteTunInterfaceTeardown()
                RefreshCoalescer.detachedFromRefresh {
                    defer {
                        self.engine.isBusy = false
                        self.tunAutoTeardownInFlight = false
                    }
                    await self.applyTUNState(false, reason: "刷新巡检：接口丢失自动关闭")
                    // If a downed mihomo utun (198.18 address) remains after the logical teardown,
                    // ask the Helper to remove it, otherwise its supplemental DNS resolver keeps
                    // pinning 198.18.0.1. The check spares other VPNs sharing the 198.18.x range.
                    if NetScanner.hasDownedMihomoTun() {
                        self.logKernel("检测到僵尸 TUN 残留，请求特权服务物理清理...")
                        let ok = await XPCManager.shared.callCleanupTUNResidual()
                        if ok != true {
                            self.logKernel("僵尸 TUN 物理清理: 特权服务未完成或不可达")
                        }
                    }
                }
            }
            if tunOn != shouldBeOn {
                if tunOn && !shouldBeOn && Date() < tunStateSettleUntil {
                    // Bring-up settle window: a transiently false signal must not run the OFF
                    // cascade (route cleanup + DNS restore). Explicit teardowns bypass this by
                    // writing tunOn directly or clearing the window first.
                    logKernel("TUN 稳定期内忽略瞬时状态抖动（reachable=\(reachable) enable=\(configEnabled) root=\(engine.runningAsRoot) iface=\(hasInterface)）")
                } else {
                    let wasOn = tunOn
                    tunOn = shouldBeOn
                    // TUN went on→off: restore system DNS immediately. The fake-ip gateway only
                    // answers while the tunnel is up, so a downed utun black-holes all DNS.
                    // Doing it here, where tunOn is derived, covers every path.
                    if wasOn && !shouldBeOn {
                        // pending 记录（写入已发起未确认）同样算在账，所以用 record(for:) 而不是 isActive()。
                        if TunnelDNSLedger.record(for: .tun) != nil {
                            await restoreTunnelDNS()
                        }
                    }
                }
            }
        }
        // Gateway is user intent only. Never infer it from config.yaml: a residual
        // `allow-lan + dns.listen=0.0.0.0:53` would turn it on at startup and could
        // black-hole the network. Only applyGatewayMode turns Gateway on.
        // `gatewayApplyInFlight` marks an enable that has written its overrides but not
        // yet set `gatewayModeOn`; without it, the refreshConfigs() call inside
        // applyGatewayMode would revert its own work.
        if !gatewayModeOn && !gatewayApplyInFlight {
            let dnsListen = (c["dns"] as? [String: Any])?["listen"] as? String
            if dnsListen == kGatewayDNSListen || GatewaySnapshot.load() != nil
                || (GatewaySnapshot.isClosePending() && throttleAllows("gateway.close.retry", interval: 30)) {
                logKernel("检测到未收尾的网关配置，正在还原…")
                await closeGatewayConfig(insideRefresh: true)
                // A residual Gateway signature usually means IP forwarding was left on too.
                if engine.isRoot {
                    _ = await engine.setGatewayMode(enabled: false)
                }
            }
        }
        // Keep system DNS in sync with the real TUN state, **per owner**: `tunOn` true
        // means `.tun` must be on the ledger, false means it must be cleared (pending
        // records included: the write may have started before the process was killed).
        // `.proxy` is reclaimed here only once its precondition is gone (proxy off, or
        // no longer redir-host); otherwise 127.0.0.1 stays behind and black-holes DNS.
        // 必须排在下面 `.tun` 分支**之前**：该分支会重建代理的重定向，反过来会拆掉刚建好的账目。
        if TunnelDNSLedger.record(for: .proxy) != nil,
           !systemProxyOn || diskEnhancedMode != "redir-host" {
            let why = !systemProxyOn ? "系统代理已关闭" : "增强模式为 \(diskEnhancedMode)"
            logKernel("[DNSLedger] .proxy 属主失去成立前提（\(why)），还原系统 DNS…")
            let restored = await TunnelDNSLedger.restore(owner: .proxy, log: { self.logKernel($0) })
            if !restored, throttleAllows("proxyDNS.restore", interval: 120) {
                showToast("系统 DNS 未能还原（127.0.0.1 可能残留），请检查网络设置", kind: .warn)
            }
        }
        let tunRedirect = TunnelDNSLedger.record(for: .tun)
        if tunOn && tunRedirect == nil {
            await enableTunnelDNS()
        } else if !tunOn && tunRedirect != nil {
            await restoreTunnelDNS()
            // TUN 开启时会**继承并清除** `.proxy` 属主的账，所以关闭后要在系统代理仍开着时
            // 补一次重建。restore 成功后账本即清，不会每拍重入；`ensureProxyDNS` 自带全部
            // 前提守卫，fake-ip 模式下不会写入。
            if systemProxyOn {
                await ensureProxyDNS()
            }
        }
        // Never trust the ledger alone: a crash racing the write can leave the fake-ip
        // address on a service with no record, and then both branches above never fire.
        // Sweep on observed system state instead.
        await sweepOrphanedTunnelDNS()

        // 本机不再把对端网段装成静态路由：那会把接口地址钉死，节点换 IP 后整段 100.x
        // 进黑洞。这里只撤掉旧版本装过的（Helper 逐条重验接口归属再删）。
        await withdrawLegacyStaticRoutesIfNeeded()
    }

    /// `/configs` 取失败时的统一处置。
    ///
    /// 单次失败不等于内核已死（6 s 超时可能正撞上内核重载），所以这里**不自己**
    /// 写 `reachable`：提前置假会让 `reconnect()` 里「内核刚死」的 DNS / 系统代理
    /// 回退永远不进。本函数只负责限频记录原因，处置交给 `reconnect()`。
    private func noteConfigFetchFailure(_ error: Error?) async {
        let reason = error?.localizedDescription ?? "未知原因"
        if throttleAllows("refreshConfigs.fetch", interval: 30) {
            logKernel("配置刷新失败：无法获取 /configs（\(reason)），本轮跳过 TUN/路由/DNS 对账")
        }
        guard reachable else { return }   // 已断线：重连链路在跑，别重复触发
        await reconnect()
    }

    /// 同一类事件在窗口内只放行一次（日志/toast 限频），按 key 隔离。
    func throttleAllows(_ key: String, interval: TimeInterval) -> Bool {
        let now = Date()
        if let last = throttleStamps[key], now.timeIntervalSince(last) < interval { return false }
        throttleStamps[key] = now
        return true
    }

    // MARK: Master switches

    /// Guard + set + defer-reset wrapper for `engine.isBusy`, for user-triggered
    /// kernel lifecycle operations. Fire-and-forget: returns `false`, shows a toast
    /// and drops the body if the engine is already busy.
    @discardableResult
    func withEngineBusy(_ label: String = "操作", _ body: @escaping () async -> Void) -> Bool {
        guard !engine.isBusy else { showToast("内核操作进行中，请稍候…", kind: .warn); return false }
        engine.isBusy = true
        engine.busyStep = label
        Task {
            defer { engine.isBusy = false }
            await body()
        }
        return true
    }

    /// Awaitable counterpart of `withEngineBusy` for paths that must finish before
    /// the caller continues (startup reload, mutual-exclusion rollback), where a
    /// dropped body would leave the kernel out of step with the recorded state.
    ///
    /// Waits up to `timeout` for the lock, then holds `engine.isBusy` itself.
    /// Returns nil (and logs) if the wait timed out.
    func awaitEngineIdle<T>(_ label: String = "操作", timeout: TimeInterval = 60,
                            _ body: () async -> T) async -> T? {
        let deadline = Date().addingTimeInterval(timeout)
        while engine.isBusy {
            if Task.isCancelled {
                logKernel("\(label)：等待内核空闲时任务被取消，操作未执行")
                return nil
            }
            if Date() >= deadline {
                logKernel("\(label)：等待内核空闲超时（\(Int(timeout)) s），操作未执行")
                return nil
            }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        engine.isBusy = true
        engine.busyStep = label
        defer { engine.isBusy = false }
        return await body()
    }

    /// Run a kernel restart (or any window where the mixed-port stops listening)
    /// with the system proxy suspended.
    ///
    /// macOS does not fall back to direct when the proxy port stops answering, so a
    /// restart with the proxy on is a full blackout. Restoring is gated on
    /// `reachable`: a proxy in front of a dead port would re-create that blackout.
    func withSystemProxySuspended<T>(_ reason: String, _ body: () async -> T) async -> T {
        guard systemProxyOn else { return await body() }
        let port = proxyPort
        logKernel("\(reason)：临时关闭系统代理以防断网")
        _ = await engine.setSystemProxy(enabled: false, port: port)
        systemProxyOn = false

        let result = await body()

        guard reachable else {
            logKernel("\(reason)：内核未就绪，系统代理保持关闭")
            showToast("内核未就绪，系统代理未恢复（避免断网）", kind: .warn)
            return result
        }
        let restorePort = proxyPort
        if await restoreSystemProxy(reason: reason, port: restorePort) {
            return result
        }
        showToast("系统代理恢复失败，请重新开启", kind: .error)
        return result
    }

    /// Single restore entry point for lifecycle interruptions (wake, network
    /// recovery, kernel restart / version switch). The mixed-port must be listening
    /// first, because macOS has no direct fallback for a configured proxy; partial
    /// service coverage is reported; and the state is re-read from SCDynamicStore.
    ///
    /// Returns true only when the system proxy is verified on afterwards.
    @discardableResult
    func restoreSystemProxy(reason: String, port overridePort: Int? = nil) async -> Bool {
        let port = overridePort ?? proxyPort
        guard await EngineControl.isLocalPortListening(port) else {
            logKernel("\(reason)：mixed-port \(port) 未监听，系统代理保持关闭（避免断网）")
            syncSystemProxyState()
            return false
        }
        let ok = await engine.setSystemProxy(enabled: true, port: port)
        // Verify the actual system state: partial service coverage must not leave the
        // toggle optimistic.
        syncSystemProxyState()
        if systemProxyOn {
            logKernel("\(reason)：已恢复系统代理 (port \(port))\(ok ? "" : "，部分服务未确认写入")")
            if !ok {
                systemProxyStatus.mode = .partial
                showToast("系统代理恢复不完整，请重新开启", kind: .warn)
            }
            return true
        }
        logKernel("\(reason)：系统代理恢复失败 (write=\(ok))")
        return false
    }

    /// Delete every profile and leave the machine in a clean, inert state.
    ///
    /// Order matters: all running state comes down first, while `config.yaml` still
    /// exists for the teardown paths that edit it. Deleting files first would leave
    /// the system proxy and TUN pointing at a dead kernel, a full network outage.
    /// TUN goes down before `stopEngine()` so the coexistence exclusions are withdrawn.
    func deleteAllProfiles() {
        guard !store.profiles.isEmpty else { return }
        _ = withEngineBusy("正在清空全部配置…") {
            if self.tunOn {
                self.showToast("正在关闭 TUN…")
                await self.applyTUNState(false, allowRestartFallback: false, reason: "清空全部配置")
            }
            await self.stopEngine()

            let failed = self.store.removeAll()
            self.pendingApplyID = nil
            // The injected exclusions are gone with the config that held them; a stale
            // record would make the next TUN session withdraw entries it never wrote.
            Coexistence.commitProvenance(field: "route-exclude-address", injected: [])
            self.lastCoexistenceFingerprint = ""

            self.logKernel("已清空全部配置文件，系统代理与 TUN 已关闭，内核已停止")
            if failed.isEmpty {
                self.showToast("已清空全部配置。导入新配置后需重新开启系统代理 / TUN", kind: .ok)
            } else {
                let list = failed.joined(separator: "、")
                self.logKernel("以下缓存归 root 所有，用户态无法删除，已保留：\(list)")
                self.showToast("配置已清空；缓存 \(list) 需管理员权限，已保留", kind: .warn)
            }
        }
    }

    func toggleSystemProxy() {
        // With no profile there is no config.yaml to start a kernel from; say so
        // instead of letting the start time out.
        guard systemProxyOn || !store.profiles.isEmpty else {
            showToast("请先导入配置后再开启系统代理", kind: .warn); return
        }
        let on = !systemProxyOn
        proxyAutoRestore.userDecided()
        if !on { sleepIntent.userTurnedOff(\.systemProxy) }
        var port = proxyPort
        // Hold isBusy for the full path so TUN / engine / rule reload cannot interleave.
        withEngineBusy(on ? "正在开启系统代理…" : "正在关闭系统代理…") {
            // `reachable` can be stale (kernel died after the last successful probe) and
            // must not skip the start block. Port dead → re-probe the controller and let a
            // failed probe clear `reachable`. The acceptance gate below reuses this probe.
            var portProbe: Bool? = nil
            if on && self.reachable {
                portProbe = await EngineControl.isLocalPortListening(port)
                if portProbe == false {
                    await self.api.probe(timeout: 2.0)
                    self.reachable = self.api.reachable
                    if !self.reachable {
                        self.logKernel("系统代理开启：内核实际未运行（状态过期），正在重新启动…")
                    }
                }
            }
            if on && !self.reachable {
                self.showToast("正在启动核心以开启系统代理…")
                // Start as root when the helper is available so the kernel keeps a single
                // identity, but never restart a running user-mode kernel just to gain root:
                // the system proxy only needs a listening mixed-port.
                self.engine.isRoot = await XPCManager.shared.verifyConnectivity()
                await self.engine.ensureRunningAsync(preferRoot: self.engine.isRoot,
                                                     allowRootUpgradeRestart: false)
                guard await self.waitForKernelReady(maxAttempts: 8) else {
                    self.showToast("内核启动超时，无法开启系统代理", kind: .error)
                    return
                }
                await self.reconnect()
                // The port above was read from config.yaml while the core was down. Take the
                // port the kernel actually bound: the two can differ, and pointing macOS at the
                // wrong one is a silent blackout.
                await self.refreshConfigs()
                port = self.proxyPort
                // A fresh kernel may bind a different mixed-port, so the earlier probe no longer applies.
                portProbe = nil
            }

            // Acceptance gate: macOS has no direct fallback for a configured proxy, so
            // verify the listener before writing anything.
            if on {
                let listening: Bool
                if let probed = portProbe {
                    listening = probed
                } else {
                    listening = await EngineControl.isLocalPortListening(port)
                }
                guard listening else {
                    self.logKernel("系统代理开启中止：mixed-port \(port) 未监听")
                    self.showToast("混合端口 \(port) 未监听，已取消开启系统代理（避免断网）", kind: .error)
                    return
                }
            }

            let ok = await self.engine.setSystemProxy(enabled: on, port: port)
            if ok {
                // Verify against SCDynamicStore: the Bool covers the write path, not whether
                // HTTP, HTTPS and SOCKS all landed.
                self.syncSystemProxyState()
                if on {
                    if self.systemProxyOn {
                        // Fast path: the helper reported a full write and SCDynamicStore agrees. The
                        // per-service readback (~0.5–1 s) is only a diagnostic that names stragglers,
                        // so it runs below when these two checks disagree.
                        self.systemProxyStatus = SystemProxyStatus(mode: .active)
                        self.showToast("系统代理已开启", kind: .ok)
                    } else {
                        // Full write but the merged view disagrees: name the services that stayed direct.
                        let coverage = await EngineControl.verifySystemProxyCoverage(port: port)
                        self.systemProxyStatus = SystemProxyStatus(
                            mode: .partial,
                            targetServices: coverage.targets,
                            failedServices: coverage.missing)
                        let detail = coverage.missing.isEmpty
                            ? "" : "（未配置：\(coverage.missing.joined(separator: "、"))）"
                        self.logKernel("系统代理开启但状态复核不完整，部分服务可能未配置成功\(detail)")
                        self.showToast("系统代理开启不完整，建议重新开启", kind: .warn)
                    }
                } else {
                    self.systemProxyOn = false
                    self.systemProxyStatus = SystemProxyStatus()
                    if !self.tunOn && self.reachable {
                        self.showToast("系统代理已关闭（内核仍在运行，可在侧栏停止）", kind: .ok)
                    } else {
                        self.showToast("系统代理已关闭", kind: .ok)
                    }
                }
                self.logKernel(on ? "系统代理已开启 (port \(port))" : "系统代理已关闭")

                // Without TUN's dns-hijack the system resolves through its own, possibly
                // polluted DNS, so route DNS through mihomo. Runs after the proxy is live so it
                // doesn't delay the visible toggle result.
                if on {
                    await self.ensureProxyDNS()
                } else {
                    // Restore the DNS from before proxy mode took over: 127.0.0.1:53 only answers
                    // while mihomo runs, so a later kernel stop would black-hole all DNS.
                    await self.restoreProxyDNS()
                    // Release the connections still pinned to the kernel so traffic re-dials direct.
                    await self.dropAllConnectionsWhenIdle()
                }
            } else {
                self.syncSystemProxyState()
                if on && self.systemProxyOn {
                    // Partial coverage: the primary service landed while others failed. Name the
                    // stragglers instead of reporting plain success or failure.
                    let coverage = await EngineControl.verifySystemProxyCoverage(port: port)
                    self.systemProxyStatus = SystemProxyStatus(
                        mode: .partial,
                        targetServices: coverage.targets,
                        failedServices: coverage.missing)
                    let list = coverage.missing.isEmpty ? "未知服务" : coverage.missing.joined(separator: "、")
                    self.logKernel("系统代理部分服务配置失败：\(list) (port=\(port))")
                    self.showToast("系统代理开启不完整：\(list)", kind: .warn)
                    // The primary service carries proxied traffic, so the DNS redirect is needed
                    // here as well.
                    await self.ensureProxyDNS()
                } else {
                    self.logKernel("系统代理设置失败 (want=\(on), port=\(port))")
                    await self.api.probe()
                    if self.api.reachable {
                        self.showToast("系统代理设置失败", kind: .error)
                    } else {
                        self.showToast("系统代理设置失败（内核未运行）", kind: .error)
                    }
                }
            }
        }
    }

    // 开系统代理不得自动开启 `allow-lan`，那会把无密码的代理暴露给整个局域网。
    // 局域网共享只由「允许局域网连接」或网关模式触发。

    /// Point system DNS at mihomo's listener (127.0.0.1:53) so proxied domains are
    /// not resolved by a polluted router / ISP DNS.
    ///
    /// Only runs when TUN is OFF: TUN already hijacks DNS, and 127.0.0.1 here would
    /// conflict with its fake-ip gateway redirect. Idempotent.
    func ensureProxyDNS() async {
        let tunOnBefore = tunOn
        logKernel("ensureProxyDNS: tunOn=\(tunOnBefore) reachable=\(reachable)")
        guard !tunOnBefore else { return }

        // The redirect is only safe when the resolver answers with REAL IPs. In fake-ip
        // mode every answer is an unroutable 198.18.x.x address: without TUN, apps that
        // ignore the system proxy connect to it directly and black-hole completely.
        // Proxied apps are already covered by mihomo's sniffer (parse-pure-ip).
        let mode = (engine.readConfigFile()?["dns"] as? [String: Any])?["enhanced-mode"] as? String
            ?? "fake-ip"
        if mode != "redir-host" {
            logKernel("ensureProxyDNS: enhanced-mode=\(mode)，跳过系统 DNS 重定向（fake-ip 应答会让不走代理的应用断网；域名防污染由 sniffer 承担）")
            // Self-heal: no redirect of **any owner** may survive in fake-ip proxy-only
            // mode, because fake-ip answers black-hole direct apps. restoreAll also covers
            // pending records, and the ledger clears an entry only after its write succeeds.
            if TunnelDNSLedger.isAnyActive() {
                let owners = TunnelDNSLedger.activeOwners().map(\.label).joined(separator: "、")
                logKernel("ensureProxyDNS: 检测到残留的 DNS 重定向（在账属主：\(owners)），正在回退…")
                await TunnelDNSLedger.restoreAll(log: { self.logKernel($0) })
            }
            return
        }

        // The system resolver only asks port 53, so mihomo must listen there. Commit the
        // system DNS override only once the listener is configured on 127.0.0.1:53 and
        // verified to answer: pointing the system at a dead listener black-holes every
        // lookup on the Mac. On any failure the original DNS stays untouched.
        guard await ensureMihomoDNSPort53() else {
            logKernel("ensureProxyDNS: mihomo DNS 监听 127.0.0.1:53 未确认（重载失败或缺 dns.listen），跳过系统 DNS 重定向，保持原 DNS")
            return
        }

        // The reload inside ensureMihomoDNSPort53 may have changed tunOn. Skip the
        // redirect if TUN came back up: its dns-hijack already handles DNS.
        if tunOn {
            logKernel("ensureProxyDNS: TUN 在 reload 后变为开启，跳过系统 DNS 设置")
            return
        }

        guard await probeLocalDNS53() else {
            logKernel("ensureProxyDNS: 127.0.0.1:53 探测无应答，保持系统 DNS 不变（避免解析黑洞）")
            showToast("DNS 经内核转发未验证，系统 DNS 保持不变", kind: .warn)
            return
        }

        logKernel("ensureProxyDNS: 正在设置系统 DNS 为 127.0.0.1")
        // `.proxy` 与 `.tun` 各持独立的 service pin 和快照：共用记录会让 127.0.0.1 留在
        // 没人回收的服务上，内核一停即黑洞。同一服务发生接管时由 Ledger 继承原快照。
        // 读取原 DNS 失败（nil）时 Ledger 放弃本轮重定向，不会把它当 "Empty" 存下来。
        let ok = await TunnelDNSLedger.redirect(owner: .proxy,
                                                servers: ["127.0.0.1"],
                                                log: { self.logKernel($0) })
        if ok {
            logKernel("系统代理 DNS 已设为 127.0.0.1（经 mihomo DoH 解析，防 GFW 污染）")
        } else {
            logKernel("系统代理 DNS 重定向未完成（读取原 DNS 失败或写入失败），域名可能被 GFW 污染")
            if throttleAllows("proxyDNS.redirect", interval: 120) {
                showToast("系统 DNS 重定向未完成，域名可能被污染", kind: .warn)
            }
        }
    }

    /// Ensure mihomo's DNS listener is on 127.0.0.1:53, patching dns.listen and
    /// reloading if needed. Returns false when the listener cannot be confirmed,
    /// which callers must treat as "do not touch system DNS".
    @discardableResult
    private func ensureMihomoDNSPort53() async -> Bool {
        guard let disk = engine.readConfigFile(),
              let dns = disk["dns"] as? [String: Any],
              let listen = dns["listen"] as? String else { return false }
        if listen == Self.systemProxyDNSListen { return true }

        logKernel("系统代理需要 DNS 监听 53 端口，当前为 \(listen)，正在修改并重载内核…")
        // Force tun.enable=false along with the listen change: the user turned TUN off,
        // and a reload that reads tun.enable=true from the file would bring it back up.
        engine.setTopLevelScalars([
            "dns": ["listen": Self.systemProxyDNSListen],
            "tun": ["enable": false]
        ])
        noteConfigContentChanged()
        let cfgPath = engine.configFilePath
        do {
            try await reloadConfigExpectingTUNWindow(cfgPath)
            logKernel("内核配置已重载（DNS 监听端口切换）")
        } catch {
            logKernel("内核重载失败：\(error.localizedDescription)")
            return false
        }
        await refreshConfigs()
        logKernel("mihomo DNS 已切换到 \(Self.systemProxyDNSListen)")
        return true
    }

    /// One-shot UDP DNS round-trip to 127.0.0.1:53. Silence means the reload never
    /// bound the port, and the system DNS must not be redirected.
    ///
    /// Retried rather than lengthened: mihomo rebinds the DNS listener after the
    /// reload reply, and a datagram sent before the bind is dropped, so a longer
    /// wait cannot recover it. Worst case is ~6 s.
    private func probeLocalDNS53() async -> Bool {
        for attempt in 1...3 {
            if await probeLocalDNS53Once() {
                if attempt > 1 {
                    logKernel("ensureProxyDNS: 127.0.0.1:53 第 \(attempt) 次探测才应答（重载后监听重建较慢）")
                }
                return true
            }
            if attempt < 3 {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
            }
        }
        return false
    }

    private func probeLocalDNS53Once() async -> Bool {
        await Task.detached(priority: .utility) { () -> Bool in
            let probe = DNSProbe(txID: UInt16.random(in: 0x0101...0xfffe))
            let query = probe.query(host: "probe.proxy.local")
            var addr = sockaddr_in()
            addr.sin_family = sa_family_t(AF_INET)
            addr.sin_port = in_port_t(53).bigEndian
            addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
            let fd = socket(AF_INET, SOCK_DGRAM, 0)
            guard fd >= 0 else { return false }
            defer { close(fd) }
            var tv = timeval(tv_sec: 1, tv_usec: 500_000)
            setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
            let sent = query.withUnsafeBytes { raw -> Int in
                withUnsafePointer(to: &addr) { aptr -> Int in
                    aptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                        sendto(fd, raw.baseAddress, query.count, 0, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
                    }
                }
            }
            guard sent == query.count else { return false }
            var buf = [UInt8](repeating: 0, count: 512)
            let n = withUnsafeMutablePointer(to: &addr) { aptr -> Int in
                aptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                    var len = socklen_t(MemoryLayout<sockaddr_in>.size)
                    return recvfrom(fd, &buf, buf.count, 0, sa, &len)
                }
            }
            guard n >= 12 else { return false }
            return probe.validate(response: Data(buf[0..<n])) == .valid
        }.value
    }

    /// Restore the system DNS saved before proxy mode took over. Idempotent. Only
    /// the `.proxy` owner's snapshot is restored; while TUN is on nothing happens,
    /// because `restoreTunnelDNS()` owns that redirect.
    func restoreProxyDNS() async {
        guard !tunOn else { return }
        await TunnelDNSLedger.restore(owner: .proxy, log: { self.logKernel($0) })
    }

        /// Drop every connection the kernel still holds once no forwarding face is
        /// active. Turning TUN / the system proxy off only affects new traffic, so
        /// established long-lived connections would keep using the old route.
        ///
        /// Gated on Gateway being off too, because LAN clients still use this kernel.
        /// 返回是否真的断开了；失败提示在这里统一做且限流，调用点不必再弹。
    @discardableResult
    func dropAllConnectionsWhenIdle() async -> Bool {
        guard reachable, !tunOn, !systemProxyOn, !gatewayModeOn else { return true }
        do {
            try await api.closeAllConnections()
            logKernel("TUN 与系统代理均已关闭，已断开全部既有连接以恢复直连")
            return true
        } catch {
            logKernel("断开既有连接失败：\(error.localizedDescription)")
            if throttleAllows("dropAll.fail", interval: 120) {
                showToast("未能断开既有连接，部分长连接可能仍在走内核", kind: .warn)
            }
            return false
        }
    }

    func toggleTUN() {
        // Without a config the kernel has nothing to load, and the failure would surface
        // as a misleading privilege/route conflict.
        guard tunOn || !store.profiles.isEmpty else {
            showToast("请先导入配置后再开启 TUN", kind: .warn); return
        }
        let want = !tunOn
        // An explicit toggle is a fresh decision, not a retry, so it gets its own full
        // flap window.
        resetTunFlapBreaker()
        if !want { sleepIntent.userTurnedOff(\.tun) }
        withEngineBusy(want ? "正在开启 TUN 模式…" : "正在关闭 TUN 模式…") {
            await self.applyTUNState(want, reason: "用户开关 TUN")
        }
    }

    /// Re-apply Gateway after a TUN teardown took it down with the tunnel.
    ///
    /// Only runs when TUN is genuinely up: Gateway without a tunnel black-holes
    /// clients. The pending flag is consumed even on failure, so a failed restore is
    /// not replayed on every enable.
    func restoreGatewayAfterTUNIfPending() async {
        guard gatewayPendingTunRestore else { return }
        gatewayPendingTunRestore = false
        guard tunOn, reachable else { return }
        logKernel("TUN 已恢复，正在同步恢复网关中枢…")
        showToast("正在恢复网关中枢…")
        await applyGatewayMode(true)
        if !gatewayModeOn {
            logKernel("网关中枢自动恢复失败，请在「网络」页手动重新开启")
        }
    }

    func toggleGatewayMode() {
        let want = !gatewayModeOn
        // An explicit switch-off must stick: drop any pending "restore Gateway with TUN"
        // intent so a later TUN enable doesn't turn it back on.
        if !want {
            gatewayPendingTunRestore = false
            sleepIntent.userTurnedOff(\.gateway)
        }
        // Only a hand-thrown switch re-arms the health checks; cascaded changes to
        // `gatewayModeOn` deliberately do not.
        resetGatewayRepairBreakers()

        if want && !tunOn {
            showToast("正准备环境：网关中枢需要 TUN 模式…")
            withEngineBusy {
                await self.applyTUNState(true, reason: "开启网关需要 TUN")
                if self.tunOn {
                    await self.applyGatewayMode(true)
                } else {
                    self.showToast("TUN 启动失败，无法开启网关中枢", kind: .error)
                }
            }
            return
        }

        withEngineBusy("系统配置") { await self.applyGatewayMode(want) }
    }

    private func applyGatewayMode(_ want: Bool) async {
        if want {
            // Held for the whole enable, including every early `return` below: an abandoned
            // transaction must re-arm the residue detector so a half-applied Gateway is cleaned up.
            gatewayApplyInFlight = true
            defer { gatewayApplyInFlight = false }
            if !engine.isRoot {
                showToast("开启网关中枢需要管理员授权…")
                let ok = await engine.installPrivileged()
                guard ok else { showToast("授权失败，未开启网关", kind: .error); return }
            }
            // Verify XPC even when a helper plist exists: a stale or unloaded LaunchDaemon
            // cannot enable forwarding.
            guard await XPCManager.shared.verifyConnectivity() else {
                showToast("特权服务无法连接，未开启网关", kind: .error)
                engine.isRoot = false
                return
            }
            engine.isRoot = true

            // Gateway traffic must enter a root-owned TUN, so restart a user-mode kernel
            // through the helper.
            if !engine.runningAsRoot {
                showToast("正在以 Root 权限重启核心…")
                // The restart takes the mixed-port away; see `withSystemProxySuspended`.
                let restarted = await withSystemProxySuspended("网关 Root 切换") { () -> Bool in
                    await engine.restart()
                    guard await waitForKernelReady(maxAttempts: 8) else { return false }
                    await reconnect()
                    return true
                }
                guard restarted else {
                    showToast("Root 内核启动超时，未开启网关", kind: .error)
                    return
                }
            }

            let oldTun = tunOn

            let cfgPath = engine.configFilePath
            guard let original = try? String(contentsOfFile: cfgPath, encoding: .utf8) else {
                showToast("无法读取当前配置，未开启网关", kind: .error)
                return
            }
            let previousSnapshot = GatewaySnapshot.load()

            func rollback(_ message: String) async {
                if let previousSnapshot { previousSnapshot.save() } else { GatewaySnapshot.clear() }
                await restoreConfigSnapshot(original, at: cfgPath)
                engine.persistTunState(enabled: tunOn || oldTun, device: pinnedTunDevice)
                do { try await reloadConfigExpectingTUNWindow(cfgPath) }
                catch {
                    logKernel("网关中枢：回滚后重载失败（\(error.localizedDescription)），稍后重试")
                    GatewaySnapshot.setClosePending(true)
                }
                await refreshConfigs()
                gatewayModeOn = false
                gatewayDevices.removeAll(keepingCapacity: false)
                showToast(message, kind: .error)
            }

            var overrides = Self.gatewayOverrides
            // An existing `authentication` list would reject every forwarded client, so
            // widen `skip-auth-prefixes` exactly as an edit made during Gateway would.
            let (reconciled, _, notes) = reconcileAccessControlWithGateway(overrides)
            overrides = reconciled
            for n in notes { logKernel("网关中枢：\(n)") }

            let applied = YamlScalar.applyingScalars(overrides, to: original)
            captureGatewaySnapshot(original: original, applied: applied)
            GatewaySnapshot.setClosePending(false)
            guard engine.writeConfigFile(applied, writer: "applyGatewayMode") else {
                await rollback("网关配置写入失败，未开启网关")
                return
            }
            engine.persistTunState(enabled: oldTun, device: pinnedTunDevice)
            showToast("正在应用网关配置…")
            do {
                try await reloadConfigExpectingTUNWindow(cfgPath)
                await refreshConfigs()
            } catch {
                await rollback("网关配置应用失败，请检查 53 端口是否被占用")
                return
            }

            // A force reload can drop runtime TUN, so re-run the normal enable flow if needed.
            if oldTun && !tunOn {
                await reapplyTUN(wasOn: true, reason: "应用网关配置")
                guard tunOn else {
                    await rollback("TUN 恢复失败，未开启网关中枢")
                    return
                }
            }

            let ok = await engine.setGatewayMode(enabled: true)
            if ok {
                gatewayModeOn = true
                noteConfigContentChanged()
                showToast("网关中枢（旁路由）已成功开启", kind: .ok)
            } else {
                // 配置已对局域网开放，转发没开成就必须一并收回。
                await rollback("底层 IP 转发开启失败，已还原配置")
            }
        } else {
            let forwardingOff = await engine.setGatewayMode(enabled: false)
            gatewayApplyInFlight = true
            defer { gatewayApplyInFlight = false }
            gatewayModeOn = false
            gatewayDevices.removeAll(keepingCapacity: false)
            // 即使转发没关成，也要先收回局域网访问。
            let closed = await closeGatewayConfig()
            if closed && forwardingOff {
                showToast("网关中枢已关闭", kind: .ok)
            } else if closed {
                showToast("网关已关闭，但 IP 转发未能关闭，请检查特权服务", kind: .warn)
            }
        }
    }

    // MARK: - 网关配置的记录与收回

    /// 已处于网关配置上时保留原快照，否则会把网关自己写的值当成用户原值。
    private func captureGatewaySnapshot(original: String, applied: String, force: Bool = false) {
        if !force, GatewaySnapshot.load() != nil, GatewaySnapshot.declaresGateway(original) { return }
        GatewaySnapshot(original: original, applied: applied).save()
    }

    /// 重载 / 切换配置后重新写入网关声明。`newProfile` 表示磁盘上已是另一份配置的原始内容。
    func reapplyGatewayOverrides(newProfile: Bool = false) async -> Bool {
        if newProfile || GatewaySnapshot.load() == nil,
           let original = try? String(contentsOfFile: engine.configFilePath, encoding: .utf8) {
            captureGatewaySnapshot(original: original,
                                   applied: YamlScalar.applyingScalars(Self.gatewayOverrides, to: original),
                                   force: newProfile)
        }
        return await patchPersistentTransactional(Self.gatewayOverrides)
    }

    /// 收回网关对局域网开放的配置，**所有**关闭路径都必须经过这里：
    /// 只改文件不重载，运行中的内核会继续对局域网开放代理端口与 DNS。
    /// - Parameter insideRefresh: 由 `refreshConfigsBody` 调用时为 true，此时不得再等待 `refreshConfigs`。
    @discardableResult
    func closeGatewayConfig(insideRefresh: Bool = false) async -> Bool {
        let path = engine.configFilePath
        guard let text = try? String(contentsOfFile: path, encoding: .utf8) else {
            return !FileManager.default.fileExists(atPath: path)
        }
        let retrying = GatewaySnapshot.isClosePending()
        let restored: String
        if let snapshot = GatewaySnapshot.load() {
            restored = snapshot.restoring(text)
        } else if retrying {
            // 磁盘上次已还原，之后可能又有用户的修改，以磁盘为准。
            restored = text
        } else if insideRefresh {
            // 无快照时无法区分残留与用户自己的设置，只收回 LAN DNS 监听。
            restored = YamlScalar.applyingScalars(["dns": ["listen": Self.defaultDNSListen]], to: text)
        } else {
            restored = GatewaySnapshot.closingWithoutSnapshot(text, defaultListen: Self.defaultDNSListen)
        }
        if restored == text, insideRefresh, !retrying {
            GatewaySnapshot.clear()
            return true
        }
        if restored != text {
            guard engine.writeConfigFile(restored, writer: "closeGatewayConfig") else {
                showToast("网关配置还原失败，局域网可能仍可访问，请重试", kind: .error)
                return false
            }
            noteConfigContentChanged()
        }
        GatewaySnapshot.clear()
        guard reachable else { return true }

        let wanted = YamlConfigBlocks.parse(restored)
        let allowLan = wanted["allow-lan"] as? Bool ?? false
        persistTunStateForReload()
        var reloaded = true
        do {
            try await reloadConfigExpectingTUNWindow(path)
        } catch {
            reloaded = false
            logKernel("网关收回：重载失败（\(error.localizedDescription)），先单独收回局域网监听")
            _ = await engine.patchConfig(["allow-lan": allowLan,
                                          "bind-address": wanted["bind-address"] as? String ?? "*"])
        }
        let confirmed = GatewaySnapshot.closeConfirmed(restored: restored, reloaded: reloaded,
                                                       live: try? await api.fetchConfigs())
        if insideRefresh {
            configs["allow-lan"] = allowLan
            configs["dns"] = wanted["dns"]
        } else {
            await refreshConfigs()
        }
        // 放在 refreshConfigs 之后写入，否则那次刷新会立刻重复重试。
        GatewaySnapshot.setClosePending(!confirmed)
        guard confirmed else {
            logKernel("网关收回：无法确认内核已关闭局域网访问或 DNS 监听，稍后重试")
            if throttleAllows("gateway.close.fail", interval: 120) {
                showToast("网关可能仍对局域网开放，正在自动重试；也可以重启内核", kind: .error, duration: 8)
            }
            return false
        }
        if retrying {
            logKernel("网关收回：重试成功，局域网访问与 DNS 监听已收回")
            showToast("网关的局域网访问已收回", kind: .ok)
        }
        return true
    }

    // MARK: - TUN coexistence with other tunnels

    /// The `tun` block as the running kernel sees it, merged over the one in
    /// config.yaml. `configs` is empty on a cold start or right after a restart, and
    /// reading it alone would yield hardcoded defaults instead of the user's settings.
    ///
    /// Read as a whole block: `readConfigFile` line-scans all ~32 KB on every call.
    func liveTunBlock() -> [String: Any] {
        let live = (configs["tun"] as? [String: Any]) ?? [:]
        guard live.isEmpty else { return live }
        return (engine.readConfigFile()?["tun"] as? [String: Any]) ?? [:]
    }

    /// A complete `tun` PATCH body. `PATCH /configs` **replaces** nested objects: a
    /// partial `tun` comes back with `enable: false`, and any omitted field
    /// (`dns-hijack`, `route-exclude-address`, …) is silently dropped.
    /// Fields come from the kernel first, config.yaml second. `recvmsgx` is the
    /// exception: `/configs` hides it when disabled, and a reported `true` may be the
    /// kernel default, so the disk value wins.
    func tunPatchBody(enable: Bool, extra: [String: Any] = [:]) -> [String: Any] {
        let live = liveTunBlock()
        let disk = (engine.readConfigFile()?["tun"] as? [String: Any]) ?? [:]
        var body: [String: Any] = [
            "enable": enable,
            "stack": live["stack"] ?? disk["stack"] ?? "system",
            "auto-route": live["auto-route"] ?? disk["auto-route"] ?? true,
            "auto-detect-interface": live["auto-detect-interface"] ?? disk["auto-detect-interface"] ?? true
        ]
        // Restate the user-owned fields, only when actually present.
        //
        // 不要把 `processors-per-channel` 加进这张表：`GET /configs` 会回显它，但原样写回
        // `PATCH /configs` 会得到 400 "Body invalid"。
        for key in ["dns-hijack", "route-exclude-address", "mtu", "strict-route",
                    "endpoint-independent-nat", "include-package", "exclude-package",
                    "gso-max-size", "rx-queue-size", "tx-queue-size"] {
            if let v = live[key] ?? disk[key] { body[key] = v }
        }
        if let v = disk["recvmsgx"] ?? live["recvmsgx"] { body["recvmsgx"] = v }

        // `inet4-address` is deliberately not written: mihomo v1.19.29 (darwin arm64)
        // accepts the key and ignores it, through PATCH, a fresh bring-up and a file
        // reload alike. Sending it would hide that the kernel keeps `198.18.0.0/30`.
        //
        // Ask for our own device name rather than the next free index. Only on enable:
        // a disable PATCH has no device to name.
        if enable, let dev = pinnedTunDevice { body["device"] = dev }
        for (k, v) in extra { body[k] = v }
        // v6 断供排除必须放在 extra 覆盖**之后**追加：extra 携带的 route-exclude-address
        // 是整块替换，先追加会被静默覆盖，而 refreshTUNIPv6Gate 只在状态翻转时 PATCH，
        // 丢掉的 2000::/3 不会补回。
        applyIPv6ExclusionIfNeeded(&body)
        return body
    }

    /// 把 IPv6 断供排除追加进一份 tun PATCH body。
    ///
    /// `2000::/3` 归 IPv6 健康闸门所有，不进 `RouteExclusionMerge` 的归属账本。
    /// 任何对 `route-exclude-address` 的整块覆盖之后都必须重跑本函数，否则排除项
    /// 被静默丢掉。重复调用幂等；disable 的 PATCH 没有路由可排除。
    func applyIPv6ExclusionIfNeeded(_ body: inout [String: Any]) {
        guard (body["enable"] as? Bool) == true, tunIPv6Gate.dead else { return }
        var excludes = (body["route-exclude-address"] as? [Any]) ?? []
        if !excludes.contains(where: { "\($0)" == TUNIPv6Health.ipv6GlobalUnicastExclude }) {
            excludes.append(TUNIPv6Health.ipv6GlobalUnicastExclude)
        }
        body["route-exclude-address"] = excludes
    }

    // MARK: - TUN IPv6 接管闸门（采样与推进）

    /// 采样并推进 IPv6 健康闸门；状态翻转且 TUN 在开时重新下发 tun PATCH，
    /// 按当前 dead 标志增删 `2000::/3` 排除项。有 fork 开销，路径风暴期间不要调用。
    func refreshTUNIPv6Gate(applyPatch: Bool = true) async {
        let snapshot = await Self.collectIPv6HealthSnapshot()
        var gate = tunIPv6Gate
        let transition = gate.observe(healthy: TUNIPv6Health.isHealthy(snapshot))
        tunIPv6Gate = gate
        switch transition {
        case .none:
            guard tunIPv6PatchPending else { return }
        case .wentAlive:
            tunIPv6PatchPending = true
            logKernel("IPv6 上行恢复（物理路由 + 全球地址 + 主动探测均健康），解除 2000::/3 排除，v6 分流交还规则表")
        case .wentDead:
            tunIPv6PatchPending = true
            logKernel("IPv6 上行断供（RA 停发/路由缺失/探测不可达），v6 排除出 TUN auto-route：v6 失败发生在内核层，应用毫秒级回退 IPv4")
        }
        guard applyPatch, tunOn, reachable, !engine.isBusy else {
            // 随后的开启流程会带上最新状态；其余情况保留待办，下一轮巡检补发。
            if !applyPatch { tunIPv6PatchPending = false }
            return
        }
        engine.isBusy = true
        defer { engine.isBusy = false }
        let ok = await engine.patchConfig(["tun": tunPatchBody(enable: true)])
        if ok {
            tunIPv6PatchPending = false
            logKernel("TUN 路由表已按 IPv6 健康状态重新下发")
        }
    }

    static func collectIPv6HealthSnapshot() async -> TUNIPv6Health.Snapshot {
        async let probe = probeIPv6UDP()
        let (hasRoute, iface) = await physicalV6DefaultRoute()
        var hasAddr = false
        if let iface {
            hasAddr = await ifaceHasFreshGlobalV6(iface)
        }
        return TUNIPv6Health.Snapshot(
            hasV6DefaultRouteOnPhysical: hasRoute,
            hasFreshGlobalV6Address: hasAddr,
            probeReachable: await probe
        )
    }

    private static func physicalV6DefaultRoute() async -> (Bool, String?) {
        await Task.detached(priority: .utility) {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/sbin/netstat")
            p.arguments = ["-rn", "-f", "inet6"]
            let pipe = Pipe(); p.standardOutput = pipe; p.standardError = Pipe()
            do { try p.run() } catch { return (false, nil) }
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            p.waitUntilExit()
            guard let out = String(data: data, encoding: .utf8) else { return (false, nil) }
            for line in out.split(separator: "\n") {
                let cols = line.split(whereSeparator: { $0 == " " || $0 == "\t" })
                guard cols.count >= 4, cols[0] == "default" else { continue }
                // 按列名取 Netif，不能取 cols.last：RA 下发的 v6 默认路由带 Expire 数值列，取末列
                // 会把秒数当接口名，永久误判断供。取前 3 列之后最后一个含字母且不含 ':'/'#' 的
                // token，与 RouteTable.interfaceColumn 规则一致。
                guard let iface = cols.dropFirst(3).last(where: { token in
                    token.rangeOfCharacter(from: .letters) != nil
                        && !token.contains(":") && !token.contains("#")
                }).map(String.init) else { continue }
                if !iface.hasPrefix("utun") && iface != "lo0" {
                    return (true, iface)
                }
            }
            return (false, nil)
        }.value
    }

    private static func ifaceHasFreshGlobalV6(_ iface: String) async -> Bool {
        await Task.detached(priority: .utility) {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/sbin/ifconfig")
            p.arguments = [iface]
            let pipe = Pipe(); p.standardOutput = pipe; p.standardError = Pipe()
            do { try p.run() } catch { return false }
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            p.waitUntilExit()
            guard let out = String(data: data, encoding: .utf8) else { return false }
            for line in out.split(separator: "\n") {
                let t = line.trimmingCharacters(in: .whitespaces)
                guard t.hasPrefix("inet6 ") else { continue }
                let addr = t.split(separator: " ").dropFirst().first.map(String.init) ?? ""
                guard let first = addr.first else { continue }
                guard first == "2" || first == "3" else { continue }
                if !t.contains("deprecated") && !t.contains("tentative") { return true }
            }
            return false
        }.value
    }

    /// 主动探测：对公共 v6 DNS 做 UDP connect，只校验路由可用性，不发包、不阻塞；
    /// 两个上游全不可达才算死。nil = 探测本身不可用，降级为只信被动判定。
    private static func probeIPv6UDP() async -> Bool? {
        await Task.detached(priority: .utility) {
            for host in ["2400:3200::1", "2606:4700:4700::1111"] {
                var addr = sockaddr_in6()
                addr.sin6_family = sa_family_t(AF_INET6)
                addr.sin6_port = UInt16(53).bigEndian
                guard inet_pton(AF_INET6, host, &addr.sin6_addr) == 1 else { continue }
                let fd = socket(AF_INET6, SOCK_DGRAM, 0)
                guard fd >= 0 else { return nil }
                let r = withUnsafePointer(to: &addr) {
                    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                        connect(fd, sa, socklen_t(MemoryLayout<sockaddr_in6>.size))
                    }
                }
                close(fd)
                if r == 0 { return true }
                switch errno {
                case ENETUNREACH, EHOSTUNREACH, EADDRNOTAVAIL, ENETDOWN:
                    continue   // 该上游不可达，试下一个
                default:
                    return nil
                }
            }
            return false
        }.value
    }

    /// The utun name to request, or nil once this kernel has proven it will not
    /// honour one.
    ///
    /// The pin makes our interface identifiable (198.18 is shared with other proxy
    /// apps) and stable across reboots. A rejected pin means no TUN at all, so
    /// `applyTUNState` watches for that and falls back to a kernel-assigned name.
    var pinnedTunDevice: String? {
        UserDefaults.standard.bool(forKey: Self.kTunPinUnsupportedKey) ? nil : kPinnedTunDevice
    }

    static let kTunPinUnsupportedKey = "tun.device.pinUnsupported"

    /// Persist the current runtime TUN state (enable + pinned device) so a reload or
    /// restart that re-reads `config.yaml` brings back the same tunnel on the same
    /// interface name. Call this before every `reloadConfig` / `restart`.
    ///
    /// 写失败必须被看见：设备名没写进文件时，内核重启后会自己挑一个 utun 名，而巡检
    /// 按 pin 的旧名字判「接口丢失」，会把整条隧道拆掉。
    @discardableResult
    func persistTunStateForReload() -> Bool {
        let ok = engine.persistTunStateReporting(tunOn, device: pinnedTunDevice, writer: "persistTunStateForReload")
        if !ok, throttleAllows("tunDevice.persist", interval: 120) {
            logKernel("TUN 设备名写入 config.yaml 失败：重载后内核可能换用别的 utun 名")
            showToast("TUN 设备名未能写入配置，重载后隧道名可能变化", kind: .warn)
        }
        return ok
    }

    // MARK: TUN flap circuit breaker

    /// Record one interface-missing auto-teardown. Both teardown sites call this
    /// *before* tearing TUN down: the teardown is always correct, what must stop is
    /// the automatic re-enable after it.
    ///
    /// Returns true only at the moment the breaker latches, so the caller reports once.
    @discardableResult
    func noteTunInterfaceTeardown() -> Bool {
        let now = Date()
        if now.timeIntervalSince(tunFlapWindowStart) > Self.kTunFlapWindow {
            tunFlapWindowStart = now
            tunFlapTeardownCount = 0
        }
        tunFlapTeardownCount += 1
        tunFlapLastTeardown = now
        guard !tunFlapAbandoned, tunFlapTeardownCount >= Self.kTunFlapMaxTeardowns else {
            return false
        }
        tunFlapAbandoned = true
        logKernel("TUN 在 \(Int(Self.kTunFlapWindow / 60)) 分钟内第 \(tunFlapTeardownCount) 次因接口丢失被自动关闭，"
                + "已停止自动重开 —— 继续反复开关会持续中断全部连接。"
                + "通常是另一个 utun 服务（Shadowrocket / Tailscale / 公司 VPN）正在占用路由，"
                + "请退出冲突的客户端后手动重新开启 TUN。")
        showToast("TUN 反复掉线，已停止自动重试。请关闭其他 VPN / 代理客户端后手动重开。",
                  kind: .error, duration: 10)
        return true
    }

    /// Clear the breaker, on an explicit user toggle or once TUN has been healthy
    /// long enough that the previous run is no longer evidence.
    func resetTunFlapBreaker() {
        tunFlapTeardownCount = 0
        tunFlapWindowStart = .distantPast
        tunFlapLastTeardown = .distantPast
        tunFlapAbandoned = false
    }

    func disableTunDevicePin() {
        // `cleanupTUNResidual` 的 UP 形态判定与僵尸巡检都以 pinnedDeviceActive 为前提，
        // 放弃 pin 必须留日志。AppModel.start() 每次启动会重置该标志并重试一次。
        logKernel("放弃 TUN 固定设备名 \(kPinnedTunDevice)：内核不接受 pin，改用动态 utun 名（已持久化 tun.device.pinUnsupported=true，本次会话内不再重试，下次启动将重置并重试；身份化清理与僵尸巡检判据随之降级）")
        UserDefaults.standard.set(true, forKey: Self.kTunPinUnsupportedKey)
        NetScanner.pinnedDeviceActive = false
        engine.setTunDevice(nil)
    }

    /// The merged `route-exclude-address` list for a tun PATCH, plus the entries this
    /// app may claim. They differ when the plan agrees with something the user already
    /// wrote, so never commit the whole plan as provenance, and commit only after the
    /// kernel accepted the change.
    ///
    /// Routes only: mihomo answers a runtime DNS PATCH with 204 and ignores it.
    func routeExclusionBody(_ sources: RouteExclusionSources) -> (merged: [String], injected: [String], record: [String])? {
        guard !sources.isEmpty else { return nil }
        let existing = liveTunBlock()["route-exclude-address"] as? [String] ?? []
        return RouteExclusionMerge.merge(sources: sources, existing: existing)
    }

    /// 排除计划的指纹。**必须同时覆盖两个源**：只哈希对端计划的话，用户采纳/撤回
    /// 直连网段时指纹不变，reconcile 会跳过，改动静默失效。
    static func exclusionFingerprint(_ plan: CoexistencePlan, direct: [String]) -> String {
        Coexistence.fingerprint(plan) + "|direct:" + direct.sorted().joined(separator: ",")
    }

    // MARK: - 直连网段排除（IP 型 DIRECT 规则）

    /// 当前规则下的直连网段建议。会读一次 config.yaml（约 30 KB 行扫描），不要放进 body。
    func directExclusionPlan() -> DirectExclusionPlan {
        guard let text = try? String(contentsOfFile: engine.configFilePath, encoding: .utf8) else {
            return DirectExclusionPlan()
        }
        let rules = YamlRuleASTEngine.extractRules(from: text)
        let ipSets = DirectExclusionPlanner.ipRuleSetNames(inYAML: text)
        let localSubnets = Array(PeerRouteGuard.localSubnetOwners().keys)
        return DirectExclusionPlanner.plan(rules: rules,
                                           localSubnets: localSubnets,
                                           ipRuleSetNames: ipSets)
    }

    /// 用当前规则校验采纳集合，得到本轮真正可以下发的网段；规则改动后旧决定自动失效。
    func refreshDirectExclusions() {
        let plan = directExclusionPlan()
        let effective = DirectExclusionPlanner.effective(accepted: directExcludeAccepted, plan: plan)
        if effective != directExcludeActive {
            directExcludeActive = effective
            logKernel("直连网段：本轮生效 \(effective.count) 条（采纳 \(directExcludeAccepted.count) 条，规则已变或已遮蔽的不再下发）")
        }
    }

    /// 采纳/取消采纳。只改用户意图并重算生效集合，是否重新下发 PATCH 由调用方决定。
    func setDirectExclusions(_ cidrs: [String]) {
        let normalized = Array(Set(cidrs.map { $0.trimmingCharacters(in: .whitespaces) })).sorted()
        directExcludeAccepted = normalized
        UserDefaults.standard.set(normalized, forKey: kDirectExcludeAcceptedKey)
        refreshDirectExclusions()
    }

    /// UI 入口：改采纳集，并在 TUN 已开时立刻让内核跟上。
    /// 不直接拼 PATCH：排除表只能有一条写入路径，否则归属记录会互相覆盖。
    func applyDirectExclusions(_ cidrs: [String]) {
        setDirectExclusions(cidrs)
        guard tunOn else {
            showToast("已保存，下次开启 TUN 时生效", kind: .ok)
            return
        }
        Task { await reconcileCoexistenceIfChanged() }
    }

    /// TunPage「路由排除网段」清单的唯一写盘入口。
    ///
    /// 磁盘只留**用户条目**：自动条目由共存/直连源随时重推，写进磁盘会在撤回后复活，
    /// 并因归属记录已清而变成「用户手写」，再也撤不回。因此先剥掉已认领的条目再写盘
    /// （用户试图删除时提示并保留），重载后强制重跑共存合并，把自动条目重新 PATCH
    /// 进运行态。
    @discardableResult
    func commitUserRouteExclusions(_ desired: [String]) async -> Bool {
        let field = "route-exclude-address"
        let claimed = Set(CoexistenceProvenance.injectedRecord(field))
        let normalized = Array(Set(desired.map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty })).sorted()
        let userDesired = normalized.filter { !claimed.contains($0) }
        // 只比对当前清单里真实存在的认领条目，避免陈旧记录造成误报。
        let live = (liveTunBlock()["route-exclude-address"] as? [String]) ?? []
        let removedAuto = Set(live).intersection(claimed).subtracting(Set(normalized))
        if !removedAuto.isEmpty {
            showToast("自动条目由共存/直连管理，不能在此删除：\(removedAuto.sorted().joined(separator: "、"))", kind: .warn)
        }
        guard await patchPersistentTransactional(["tun": [field: userDesired]]) else {
            return false   // 事务内部已弹具体失败原因并回滚，不叠加 toast
        }
        if tunOn {
            // 先清指纹再 force：若 force 被守卫弹回，巡检的常规 reconcile 也会因指纹失配
            // 重推，自动条目不会永久缺席。
            lastCoexistenceFingerprint = ""
            await reconcileCoexistenceIfChanged(force: true)
        }
        showToast("路由排除网段已保存", kind: .ok)
        return true
    }

    /// Re-apply route coexistence when the set of peer tunnels changes while TUN is up.
    /// Gated on the plan fingerprint: mihomo ACKs a PATCH before deciding whether it can
    /// apply it, so re-pushing an unchanged plan risks losing a real change.
    /// - Parameter force: 绕过指纹门强制重推，其余守卫照旧。
    /// - Parameter holdingEngine: 调用方已持有 `engine.isBusy` 且隧道已验收；
    ///   不传就在持锁状态下调用会被静默跳过。
    func reconcileCoexistenceIfChanged(force: Bool = false, holdingEngine: Bool = false) async {
        guard tunOn, reachable, holdingEngine || !engine.isBusy, !sleeping else { return }
        guard holdingEngine || Date() >= tunStateSettleUntil else { return }
        guard !coexistenceReconcileInFlight else { return }
        coexistenceReconcileInFlight = true
        defer { coexistenceReconcileInFlight = false }
        // 先校验采纳集合再算指纹：反过来会多推一次整块 tun PATCH。
        refreshDirectExclusions()
        let peers = await Coexistence.detect()
        // detect() 是百毫秒级 fork，窗口内用户可能刚关掉 TUN，或有自动 teardown 持锁。
        // PATCH enable:true 之前必须复查，否则会把刚关的 TUN 静默重新打开。
        guard tunOn, reachable, holdingEngine || !engine.isBusy, !sleeping, !tunAutoTeardownInFlight else { return }
        let plan = Coexistence.plan(peers)
        let fp = Self.exclusionFingerprint(plan, direct: directExcludeActive)
        guard force || fp != lastCoexistenceFingerprint else { return }
        guard let ex = routeExclusionBody(RouteExclusionSources(peer: plan.routeExcludes,
                                                                direct: directExcludeActive)) else { return }

        logKernel("TUN 共存：检测到网络拓扑变化，正在同步排除规则…")
        let ok = await engine.patchConfig([
            "tun": tunPatchBody(enable: true, extra: ["route-exclude-address": ex.merged])
        ])
        // Only now is the change real. Recording provenance/fingerprint on a failed PATCH
        // would skip the retry and mis-attribute the entries as ours.
        guard ok else {
            logKernel("TUN 共存：同步失败，保留原有排除规则")
            return
        }
        Coexistence.commitProvenance(field: "route-exclude-address", injected: ex.record)

        // 不推静态路由，只把旧版本装过的撤掉一次。
        await withdrawLegacyStaticRoutesIfNeeded()
        lastCoexistenceFingerprint = fp
    }

    /// Periodic route-table audit.
    ///
    /// 本机不为对端网段装静态路由：那会把接口地址钉死，对端换地址后所有连接
    /// `EADDRNOTAVAIL`。路由由对端隧道自己维护，本机只让 mihomo 别抢
    /// （`tun.route-exclude-address`）。对端接口地址变了、或本机 TUN 抢了对端网段，
    /// 都只重推排除项；网段没有任何接口承载时只记录，不动手。
    func auditAndRepairPeerRoutes() async {
        guard tunOn, reachable, !engine.isBusy, !sleeping else { return }
        guard Date() >= tunStateSettleUntil else { return }

        let peers = await Coexistence.detect()
        // detect() 的 fork 窗口内用户可能已关 TUN 或自动 teardown 已持锁，推 PATCH 前复查。
        guard tunOn, reachable, !engine.isBusy, !sleeping, !tunAutoTeardownInFlight else { return }

        let snapshot = Coexistence.peerAddressSnapshot(peers)
        let addressChanges = snapshot.changes(from: lastPeerAddressSnapshot)
        lastPeerAddressSnapshot = snapshot
        for line in addressChanges { logKernel("对端接口地址变化：\(line)") }
        let addressNeedsRepush = RouteAuditPolicy.addressChangeRequiresRepush(addressChanges)

        let expected = Coexistence.excludeRouteMap(peers)
        var drift = expected.isEmpty ? [] : Coexistence.auditRoutes(expected: expected)

        guard !drift.isEmpty || addressNeedsRepush else {
            // 只在确实全部恢复时清，不能因为一轮没采样到就撤销用户还没处理的提示。
            peerMissingRounds.removeAll()
            peerRoutingNeedsReplay = false
            if Date() >= routeAuditHeartbeatDue {
                routeAuditHeartbeatDue = Date().addingTimeInterval(600)
                let where_ = expected.isEmpty ? "未检测到需排除的对端网段" : "\(expected.count) 个对端网段归属正常"
                logKernel("路由巡检：\(where_)，本机不接管对端路由")
            }
            return
        }

        if !drift.isEmpty {
            logKernel("路由巡检：发现 \(drift.count) 条对端网段异常")
            for d in drift { logKernel("　· \(d.describe)") }
        }

        let action = RouteAuditPolicy.auditAction(for: drift.map(\.inner))
        var repaired: [String] = []
        if action == .repushExclusions || addressNeedsRepush {
            // 不碰路由表：mihomo 把 `tun.route-exclude-address` 里的前缀从 auto-route 里
            // 摘掉后，对端隧道自己的路由就重新生效了。
            logKernel("路由巡检：正在重推 TUN 排除项（不接管路由表）…")
            lastCoexistenceFingerprint = ""
            await reconcileCoexistenceIfChanged(force: true)

            // 以路由表复核，不能凭「已下发」就宣布修好。
            let after = expected.isEmpty ? [] : Coexistence.auditRoutes(expected: expected)
            let stillBroken = Set(after.map(\.cidr))
            repaired = drift.filter { !stillBroken.contains($0.cidr) }.map { "\($0.cidr) → \($0.expected)" }
            drift = after
            for d in after { logKernel("　✗ \(d.describe) —— 重推排除项后仍未生效") }
            if !repaired.isEmpty {
                for r in repaired { logKernel("　✓ \(r) 已恢复由对端承载") }
            }
        } else if action == .reportOnly {
            // 只留痕，不替对端装路由：真正的修复者是 tailscaled / wireguard-go 等。
            let escalated = RouteAuditPolicy.escalateMissing(drift.map(\.cidr), streak: &peerMissingRounds)
            if escalated.isEmpty {
                logKernel("路由巡检：以上网段当前没有任何接口承载，等待对端隧道自行恢复（本轮第 1 次，先观察）")
            } else {
                peerRoutingNeedsReplay = true
                logKernel("路由巡检：\(escalated.joined(separator: "、")) 连续 \(RouteAuditPolicy.missingEscalationRounds) 轮无人承载，"
                          + "对端不会自行恢复；已在网络拓扑页提供「重建 Tailscale 路由」")
            }
        }

        if drift.isEmpty {
            peerMissingRounds.removeAll()
            peerRoutingNeedsReplay = false
        }
        lastRouteRepair = RouteRepairReport(
            at: Date(),
            fixed: repaired,
            remaining: drift.map(\.describe),
            addressChanges: addressChanges
        )
        logKernel("路由巡检：恢复 \(repaired.count) 条，仍异常 \(drift.count) 条，地址变化 \(addressChanges.count) 处")
    }

    /// 撤回旧版本留下的静态绕行路由。
    ///
    /// 旧版本装的路由记在 Helper 的 `added-routes.plist` 里，重启 App 或电脑都不会
    /// 消失，可能指向旧节点地址，让 100.x 全部 `EADDRNOTAVAIL`。Helper 会逐条重验
    /// 接口归属再删。
    func withdrawLegacyStaticRoutesIfNeeded() async {
        guard !legacyRouteWithdrawalDone else { return }
        guard Date() >= legacyRouteWithdrawalNextAttempt else { return }

        // 撤回前后各拍一次路由表：记账只能证明这条路由是本应用 add 的，不能证明对端
        // 不需要它。tailscaled 不会自己补回被删的路由，不复核会把清理变成断网。
        let expected = Coexistence.excludeRouteMap(await Coexistence.detect())
        let before = expected.isEmpty ? [] : (RouteTable.currentOrNil() ?? [])
        let ok = await XPCManager.shared.callCleanupAllExcludeRoutes()
        switch ok {
        case true?:
            // 成功只代表表里已没有属于我们的绕行路由，不代表删过什么，所以还要复核。
            legacyRouteWithdrawalDone = true
            logKernel("已撤回旧版本遗留的静态绕行路由（本版本不再接管对端网段）")
            let after = expected.isEmpty ? [] : (RouteTable.currentOrNil() ?? [])
            let losses = PeerRouteWithdrawal.losses(expected: expected, before: before, after: after)
            if losses.isEmpty {
                logKernel("撤回后复核：对端网段承载完整（\(expected.count) 条）")
            } else {
                peerRoutingNeedsReplay = true
                logKernel("撤回后复核：\(losses.count) 个对端网段失去承载（tailscaled 只在 Reconfig 时装路由，不会自愈）")
                for loss in losses { logKernel("　· \(loss.describe)") }
                lastRouteRepair = RouteRepairReport(
                    at: Date(),
                    fixed: [],
                    remaining: losses.map(\.describe),
                    addressChanges: []
                )
                showToast("撤回旧静态路由后 Tailscale 网段失去承载，请在「网络拓扑」点「重建 Tailscale 路由」", kind: .warn, duration: 10)
            }
        case false?:
            legacyRouteWithdrawalNextAttempt = Date().addingTimeInterval(300)
            if throttleAllows("routes.legacyWithdraw", interval: 300) {
                logKernel("撤回旧版本静态绕行路由：Helper 拒绝执行，5 分钟后再试")
            }
        case nil:
            legacyRouteWithdrawalNextAttempt = Date().addingTimeInterval(60)
            if throttleAllows("routes.legacyWithdraw", interval: 300) {
                logKernel("撤回旧版本静态绕行路由：特权服务不可达，60 秒后再试")
            }
        }
    }

    /// 让 tailscaled 重新安装对端路由（`down` → `up`，无需管理员权限）。
    ///
    /// tailscaled 只在自己的 Reconfig 时装路由，被外部删掉后不会自愈。本应用不替对端
    /// 装路由，所以把这一步做成用户显式触发的操作。
    @discardableResult
    func replayPeerRoutingViaTailscale() async -> Bool {
        guard !replayingPeerRouting else { return false }
        replayingPeerRouting = true
        defer { replayingPeerRouting = false }

        let candidates = [
            "/usr/local/bin/tailscale",
            "/opt/homebrew/bin/tailscale",
            "/Applications/Tailscale.app/Contents/MacOS/Tailscale",
        ]
        guard let bin = candidates.first(where: { FileManager.default.isExecutableFile(atPath: $0) }) else {
            logKernel("重建 Tailscale 路由：找不到 tailscale 命令")
            showToast("找不到 tailscale 命令，请在终端执行：tailscale down && tailscale up", kind: .warn, duration: 10)
            return false
        }

        logKernel("重建 Tailscale 路由：\(bin) down → up（只重启隧道自身，不改本机路由表）")
        guard await runTailscale(bin, ["down"]) == 0 else {
            showToast("tailscale down 失败，未继续；请检查 Tailscale 状态", kind: .error)
            return false
        }
        // tailscaled 处理 down 后需要一拍才接受 up；立即 up 偶发被折叠成一次 no-op。
        try? await Task.sleep(nanoseconds: 800_000_000)
        guard await runTailscale(bin, ["up"]) == 0 else {
            showToast("tailscale up 失败，请在终端手动执行 tailscale up", kind: .error)
            return false
        }

        // 等 tailscaled 装好路由，再以**路由表**判定。不走 `auditAndRepairPeerRoutes`：
        // 它要求 TUN 开着，而撤回旧路由时 TUN 可能是关着的，会把「已恢复」判成失败。
        try? await Task.sleep(nanoseconds: 3_000_000_000)
        let expected = Coexistence.excludeRouteMap(await Coexistence.detect())
        let missing = expected.isEmpty ? [] : Coexistence.auditRoutes(expected: expected)
            .filter { $0.inner.kind == .missing }
        let recovered = missing.isEmpty
        if recovered {
            peerRoutingNeedsReplay = false
            peerMissingRounds.removeAll()
            logKernel("重建 Tailscale 路由：\(expected.count) 个对端网段已恢复承载")
        } else {
            peerRoutingNeedsReplay = true
            logKernel("重建 Tailscale 路由后仍有 \(missing.count) 个网段无承载："
                      + missing.map(\.cidr).joined(separator: "、"))
            lastRouteRepair = RouteRepairReport(at: Date(), fixed: [],
                                                remaining: missing.map(\.describe), addressChanges: [])
        }
        showToast(recovered ? "已重建 Tailscale 路由，对端网段恢复" : "Tailscale 已重启，但仍有网段未恢复；请检查 tailscale status",
                  kind: recovered ? .ok : .warn, duration: 8)
        return recovered
    }

    private func runTailscale(_ bin: String, _ args: [String]) async -> Int32? {
        await withCheckedContinuation { cont in
            DispatchQueue.global(qos: .userInitiated).async {
                let p = Process()
                p.executableURL = URL(fileURLWithPath: bin)
                p.arguments = args
                let out = Pipe()
                p.standardOutput = out
                p.standardError = out
                do { try p.run() } catch {
                    cont.resume(returning: nil)
                    return
                }
                _ = out.fileHandleForReading.readDataToEndOfFile()
                p.waitUntilExit()
                cont.resume(returning: p.terminationStatus)
            }
        }
    }

    /// `api.reloadConfig` 的包装：整份重载会拆掉再建 utun，1–3 秒里接口不在。
    /// 不给窗口的话，3 秒一次的 `refreshConfigs` 会把它判成「接口丢失」并关掉 TUN。
    /// 窗口只延长不缩短。
    func reloadConfigExpectingTUNWindow(_ path: String) async throws {
        tunLossWindow.expectDisruption(for: 30, at: Date())
        try await api.reloadConfig(path: path)
    }

    /// Peer subnets the tailnet advertises that the local route table does not carry.
    /// Read-only.
    func peerSubnetGaps() async -> [Coexistence.PeerSubnetGap] {
        await Coexistence.tailscaleSubnetGaps(interfaces: NetScanner.interfaces(),
                                              routes: NetScanner.allRoutes())
    }

    /// Resolver pins (`<address>#<utunN>`) in config.yaml that no longer name the
    /// interface their peer is actually on. Read-only.
    func dnsInterfaceDrift() async -> [Coexistence.ResolverDrift] {
        let desired = Coexistence.resolverInterfaces(Coexistence.plan(await Coexistence.detect()))
        guard !desired.isEmpty else { return [] }
        return Coexistence.resolverDrift(configured: engine.dnsResolverBindings(), desired: desired)
    }

    /// Repoint drifted resolver pins at the right interfaces, then reload.
    ///
    /// User-triggered only: it rewrites the user's file, and the reload restarts DNS
    /// and drops in-flight connections. Backed up, validated, and rolled back on any
    /// failure, because a bad edit here breaks name resolution outright.
    @discardableResult
    func repairDNSInterfaceBindings() async -> Bool {
        let drift = await dnsInterfaceDrift()
        guard !drift.isEmpty else {
            showToast("DNS 出口绑定无需修复", kind: .ok)
            return true
        }
        let path = engine.configFilePath
        let backup = try? String(contentsOfFile: path, encoding: .utf8)
        let map = Dictionary(uniqueKeysWithValues: drift.map { ($0.resolver, $0.to) })
        let n = engine.rebindDNSResolvers(map)
        guard n > 0 else { return false }
        persistTunStateForReload()       // a reload re-reads the file; keep TUN as-is

        // 走统一快照还原，config.yaml 权限保持 0600。
        func rollback(_ reason: String) async {
            if let b = backup { await restoreConfigSnapshot(b, at: path) }
            showToast("DNS 出口修复失败，已回滚：\(reason)", kind: .error)
        }
        // 只有「内容确实写坏了」才回滚；离线导致校验做不完，不该撤销用户的 DNS 修复。
        switch await engine.validateConfig() {
        case .invalid(let err):
            await rollback(err)
            return false
        case .unavailable(let why):
            logKernel("DNS 出口修复：配置校验无法完成（\(why)），继续由内核重载判定")
        case .valid:
            break
        }
        do {
            try await reloadConfigExpectingTUNWindow(path)
        } catch {
            await rollback(error.localizedDescription)
            return false
        }
        await refreshConfigs()
        noteConfigContentChanged()
        for d in drift { logKernel("DNS 出口绑定修复：\(d.resolver)#\(d.from) → #\(d.to)") }
        showToast("已修复 \(n) 处 DNS 出口绑定", kind: .ok)
        return true
    }

    /// 共存 DNS 预设里还没落地的项，供 UI 展示（只读，不写盘）。
    /// 预设只能靠改写 config.yaml 生效（`PATCH /configs` 对 dns 是空操作），需要用户点击。
    func missingCoexistenceDNSPreset() async -> [String] {
        let plan = Coexistence.plan(await Coexistence.detect())
        guard !plan.fakeIPFilters.isEmpty || !plan.nameserverPolicy.isEmpty else { return [] }
        guard let text = try? String(contentsOfFile: engine.configFilePath, encoding: .utf8) else { return [] }
        let (_, change) = YamlDNSBlock.applying(fakeIPFilters: plan.fakeIPFilters,
                                               nameserverPolicy: plan.nameserverPolicy,
                                               to: text)
        var missing: [String] = []
        for f in change.fakeIPFiltersAdded {
            missing.append("dns.fake-ip-filter 缺少 \(f)（该域名的解析会被分配 fake-ip）")
        }
        for d in change.nameserverPoliciesSet {
            let resolvers = plan.nameserverPolicy[d]?.joined(separator: "、") ?? ""
            missing.append("dns.nameserver-policy 缺少 \(d) → \(resolvers)")
        }
        for d in change.nameserverPoliciesReplaced {
            let resolvers = plan.nameserverPolicy[d]?.joined(separator: "、") ?? ""
            missing.append("dns.nameserver-policy 的 \(d) 指向需要改成 \(resolvers)")
        }
        // 单值以外的解析器列表本写入器不碰，因此不进「待应用」清单。
        if !change.skippedMultiResolver.isEmpty,
           throttleAllows("dns.preset.multiResolver", interval: 600) {
            logKernel("共存 DNS 预设：\(change.skippedMultiResolver.joined(separator: "、")) 有多个解析器，未自动写入")
        }
        return missing
    }

    /// 一键把共存 DNS 预设写进 config.yaml 并重载。
    ///
    /// 只在用户明确点击时发生：重载会重启 DNS 并断开现有连接。写入前先校验候选内容，
    /// 落盘后重载失败则整份回滚。
    @discardableResult
    func applyCoexistenceDNSPreset() async -> Bool {
        // 写盘 + reload 必须和其他内核操作互斥，否则巡检或另一笔写入会插进来。
        // 手动持锁 + defer 复位：`withEngineBusy` 在 busy 时会直接丢掉 body。
        guard !engine.isBusy else {
            showToast("内核正忙，请稍后再试", kind: .warn)
            return false
        }
        engine.isBusy = true
        defer { engine.isBusy = false }

        let plan = Coexistence.plan(await Coexistence.detect())
        guard !plan.fakeIPFilters.isEmpty || !plan.nameserverPolicy.isEmpty else {
            showToast("当前没有需要写入的共存 DNS 预设", kind: .ok)
            return true
        }
        let path = engine.configFilePath
        guard let original = try? String(contentsOfFile: path, encoding: .utf8) else {
            showToast("读取 config.yaml 失败，未写入任何内容", kind: .error)
            return false
        }
        let (candidate, change) = YamlDNSBlock.applying(fakeIPFilters: plan.fakeIPFilters,
                                                        nameserverPolicy: plan.nameserverPolicy,
                                                        to: original)
        // 多解析器域不进任何自动写入，只提醒。
        if !change.skippedMultiResolver.isEmpty {
            let names = change.skippedMultiResolver.joined(separator: "、")
            logKernel("共存 DNS 预设：\(names) 有多个解析器，需手动写入")
            if change.isNoOp {
                showToast("多解析器的预设需手动写入：\(names)", kind: .warn, duration: 8)
                return false
            }
        }
        guard !change.isNoOp else {
            for line in plan.dnsAdvice { logKernel("TUN 共存（已就位）：\(line)") }
            showToast("共存 DNS 预设已是最新，无需写入", kind: .ok)
            return true
        }

        switch await engine.validateConfig(candidate: candidate) {
        case .invalid(let err):
            logKernel("共存 DNS 预设未写入：候选配置校验不通过（\(err)）")
            showToast("配置无效，未写入：\(err)", kind: .error, duration: 8)
            return false
        case .unavailable(let why):
            logKernel("共存 DNS 预设：配置校验无法完成（\(why)），按原样写入并由重载判定")
        case .valid:
            break
        }

        guard engine.writeConfigFile(candidate, writer: "applyCoexistenceDNSPreset") else {
            showToast("写入 config.yaml 失败，配置未改动", kind: .error)
            return false
        }
        persistTunStateForReload()      // a reload re-reads the file; keep TUN as-is
        do {
            try await reloadConfigExpectingTUNWindow(path)
        } catch {
            await restoreConfigSnapshot(original, at: path)
            showToast("共存 DNS 预设重载失败，已回滚：\(error.localizedDescription)",
                      kind: .error, duration: 8)
            return false
        }
        await refreshConfigs()
        noteConfigContentChanged()
        for f in change.fakeIPFiltersAdded {
            logKernel("共存 DNS 预设：dns.fake-ip-filter 已加入 \(f)")
        }
        for d in change.nameserverPoliciesSet {
            let r = plan.nameserverPolicy[d]?.joined(separator: "、") ?? ""
            logKernel("共存 DNS 预设：dns.nameserver-policy 已写入 \(d) → \(r)")
        }
        for d in change.nameserverPoliciesReplaced {
            let r = plan.nameserverPolicy[d]?.joined(separator: "、") ?? ""
            logKernel("共存 DNS 预设：dns.nameserver-policy 的 \(d) 已改指 \(r)")
        }
        let n = change.fakeIPFiltersAdded.count + change.nameserverPoliciesSet.count
            + change.nameserverPoliciesReplaced.count
        showToast("已写入共存 DNS 预设 \(n) 项，配置已重载", kind: .ok)
        return true
    }

    /// Re-establish the user's TUN state after a kernel (re)start: a restart re-reads
    /// config.yaml and may come up user-mode, so an active TUN silently dies. Callers
    /// must capture `tunOn` *before* the restart, because reconnect resets it.
    func reapplyTUN(wasOn: Bool, reason: String = "内核重启后恢复") async {
        guard wasOn else { return }
        await applyTUNState(true, reason: reason)
    }

    /// Core TUN enable/disable; reconciles `tunOn` from the kernel's *actual* state.
    /// Caller owns `engine.isBusy`.
    /// - Parameter allowRestartFallback: when the PATCH produces no utun, retry once via a
    ///   restart. Recursive retries pass false so a broken TUN cannot loop restarts.
    /// - Parameter reason: 谁发起的这次切换。只用于日志与幂等闸门，每个调用点都必须写清。
    func applyTUNState(_ want: Bool, allowRestartFallback: Bool = true, reason: String = "未标注") async {
        logKernel("TUN 请求：\(want ? "开启" : "关闭")（来源：\(reason)）")
        // Lift the settle window on an explicit disable so the OFF derivation is never
        // blocked, and cancel any pending probe / recovery so a late result cannot re-open TUN.
        if !want {
            tunStateSettleUntil = .distantPast
            cancelTUNDataPlaneProbe(resetHealth: true)
        }
        // 幂等闸门：TUN 刚通过真实公网验收时，重复的开启请求只会重建隧道并丢掉全部在途
        // 连接。utun 建好后的 configd 重挂风暴会反复触发路径变化，settle 窗盖不住尾巴。
        // 验收未通过不会更新 lastTunEnableAcceptedAt，真故障仍能走完整流程自愈。
        let now = Date()
        if TUNEnableGate.shouldSkipDuplicateEnable(
            want: want,
            tunOn: tunOn,
            acceptedAt: lastTunEnableAcceptedAt,
            now: now,
            window: Self.kTunRebuildSuppressionWindow
        ), let acceptedAt = lastTunEnableAcceptedAt {
            logKernel("忽略重复开启请求（来源：\(reason)，\(TUNEnableGate.skipNote(acceptedAt: acceptedAt, now: now))）")
            return
        }
        // 仅影响最终提示文案，不参与任何时序判断。
        var usedRestartPath = false

        if want && !reachable {
            showToast("正在启动核心以启用 TUN…")
            // TUN needs root. Verify the helper first: with a stale isRoot=true, starting the
            // kernel can silently do nothing.
            var helperOK = await XPCManager.shared.verifyConnectivity()
            if !helperOK {
                showToast("启用 TUN 需要管理员授权以安装特权服务…")
                let installed = await engine.installPrivileged()
                guard installed else { showToast("授权失败，TUN 未启用", kind: .error); return }
                helperOK = await XPCManager.shared.verifyConnectivity()
                guard helperOK else {
                    showToast("特权服务安装后无法连接，请重启应用或检查 system 日志", kind: .error)
                    engine.isRoot = false
                    return
                }
            }
            engine.isRoot = true
            await engine.ensureRunningAsync()
            guard await waitForKernelReady(maxAttempts: 10) else {
                showToast("内核启动超时，TUN 无法启用", kind: .error)
                return
            }
            // refreshConfigs gates tunOn on `reachable`; without reconnect it stays false and
            // the enable is reported as failed even when root and utun are fine.
            await reconnect()
        }

        // 构造 PATCH 前采样 IPv6 健康闸门；本函数随后必然 PATCH tun，这里只推进状态。
        if want {
            await refreshTUNIPv6Gate(applyPatch: false)
        }

        var tunOverrideMap = tunPatchBody(enable: want)

        // Exclude every other tunnel's routes before TUN takes over. DNS cannot ride
        // along: mihomo ignores a runtime DNS PATCH.
        var pendingRouteProvenance: [String]?
        // Staged here and written only after the kernel accepted the change. Writing it
        // up-front would make a dropped PATCH look successful, and
        // `reconcileCoexistenceIfChanged` would then skip it. `nil` = leave the latch alone.
        var pendingCoexistenceFingerprint: String? = nil
        if want {
            let plan = Coexistence.plan(await Coexistence.detect())
            refreshDirectExclusions()
            if let ex = routeExclusionBody(RouteExclusionSources(peer: plan.routeExcludes,
                                                                 direct: directExcludeActive)) {
                tunOverrideMap["route-exclude-address"] = ex.merged
                // ex.merged 整块覆盖了 tunPatchBody 里的 2000::/3，必须重新追加，
                // 否则 v6 断供排除静默丢失。
                applyIPv6ExclusionIfNeeded(&tunOverrideMap)
                // 记录的是「至今认领且仍想要」的集合，不是本轮的 newlyAdded——
                // 后者在第二次下发时恒为空，会把上一轮的认领抹掉。
                pendingRouteProvenance = ex.record
                logKernel("TUN 排除：对端 \(plan.routeExcludes.count) 段 + 直连 \(directExcludeActive.count) 段"
                          + "（本次新增 \(ex.injected.count) 条 · \(plan.peerSummary)）")
            }
            // No `else` needed: `tunPatchBody` already restated the config's own exclusions.
            // DNS advice is reported, not applied: mihomo ignores a runtime DNS PATCH, and
            // rewriting config.yaml + reload is too disruptive to do unasked.
            for line in plan.dnsAdvice {
                logKernel("TUN 共存（需手动配置）：\(line)")
            }
            pendingCoexistenceFingerprint = Self.exclusionFingerprint(plan, direct: directExcludeActive)
        } else {
            // Strip what we injected. Withdrawal must remove the entries, not merely forget
            // them: forgotten entries become user-owned and survive forever. Read them from
            // `liveTunBlock`, because an empty/stale `configs` would make this a no-op.
            let existing = liveTunBlock()["route-exclude-address"] as? [String] ?? []
            let kept = RouteExclusionMerge.withdraw(existing: existing)
            if kept.count != existing.count { tunOverrideMap["route-exclude-address"] = kept }
            pendingRouteProvenance = []
            pendingCoexistenceFingerprint = ""
        }

        var overrides: [String: Any] = ["tun": tunOverrideMap]
        // 先确定并持久化物理出网口，再允许任何启动/重载路径创建 TUN。mihomo 可能先装
        // auto-route 再处理出网口绑定，这段窗口里内核自己的节点/DoH 连接会重新进入 TUN，
        // 形成自循环。落盘是为了 root 重建和 PUT /configs 也持有同一个物理口。
        var tunEgressInterface: String?
        // 开启中途失败时，临时写入的出网口和对应记录都不得留下。
        defer { if want && !tunOn { restoreUserEgressInterface() } }
        if want {
            guard let iface = await EngineControl.defaultInterface() else {
                showToast("无法确认物理出网网卡，TUN 未启用", kind: .error)
                logKernel("TUN 中止：无法确认物理出网网卡，不猜测 en0，不创建隧道")
                return
            }
            tunEgressInterface = iface
            TunEgressRecord.begin(current: engine.readConfigFile()?["interface-name"] as? String ?? "")
            engine.setTopLevelScalars(["interface-name": iface], writer: "applyTUNState(enable)")
            guard engine.readConfigFile()?["interface-name"] as? String == iface else {
                showToast("出网网卡配置写入失败，TUN 未启用", kind: .error)
                logKernel("TUN 中止：interface-name 未能写入 config.yaml")
                return
            }
        } else {
            overrides["interface-name"] = userEgressInterface
        }

        // TUN requires root, but the core may be up in user mode.
        if want && !engine.runningAsRoot {
            if !engine.isRoot {
                showToast("启用 TUN 需要管理员授权以安装特权服务…")
                let ok = await engine.installPrivileged()
                guard ok else { showToast("授权失败，TUN 未启用", kind: .error); return }
                let connected = await XPCManager.shared.verifyConnectivity()
                guard connected else {
                    showToast("特权服务安装后无法连接，请重启应用或检查 system 日志", kind: .error)
                    engine.isRoot = false
                    return
                }
            } else {
                // Re-verify even when isRoot is true: the flag can lag a dead LaunchDaemon, and
                // restart would then no-op.
                let connected = await XPCManager.shared.verifyConnectivity()
                if !connected {
                    showToast("特权服务无法连接，TUN 未启用", kind: .error)
                    engine.isRoot = false
                    return
                }
                if engine.helperVersion != EngineControl.kExpectedHelperVersion,
                   engine.helperVersion != "?" {
                    // App startup normally upgrades the helper, so a version mismatch here is rare.
                    showToast("特权服务需要更新，正在自动升级…")
                    let upgraded = await engine.checkAndUpgradeHelperIfNeeded()
                    guard upgraded else {
                        showToast("Helper 升级失败，TUN 未启用", kind: .error)
                        return
                    }
                }
            }

            // 这条路径会重启内核，现有连接会全部断开，文案必须先说明。
            usedRestartPath = true
            showToast("正在以 Root 权限重启内核并重建隧道（约数秒），现有连接会中断…")
            // Bring TUN up during the kernel's own initialization instead of PATCHing it in
            // afterwards: mihomo answers PATCH with 200 before it applies the change, and a
            // freshly started kernel can drop it silently. The restart reads the file, so the
            // device name must be there too. `forceTUNDisabled()` at the next launch keeps a
            // stale `true` from auto-enabling TUN.
            engine.persistTunState(enabled: true, device: pinnedTunDevice)
            let tRestart = Date()
            // The user→root swap takes the mixed-port away for seconds. Suspend the system
            // proxy across restart, readiness wait and reconnect to avoid a blackout.
            let restarted = await withSystemProxySuspended("TUN 切换") { () -> Bool in
                await engine.restart()
                logKernel("TUN 阶段：root 重启完成 +\(String(format: "%.2f", Date().timeIntervalSince(tRestart)))s")
                // A cold root spawn must parse the profile and load geodata before the controller
                // answers: 18 attempts ≈ 13 s, while 8 (≈ 3.2 s) is too short for a real profile.
                let tReady = Date()
                guard await waitForKernelReady(maxAttempts: 18) else {
                    logKernel("TUN 阶段：内核就绪等待超时 +\(String(format: "%.2f", Date().timeIntervalSince(tReady)))s")
                    return false
                }
                logKernel("TUN 阶段：内核就绪 +\(String(format: "%.2f", Date().timeIntervalSince(tReady)))s")
                await self.reconnect()
                return true
            }
            guard restarted else {
                showToast("Root 内核启动超时，TUN 未启用", kind: .error)
                return
            }
            if !engine.runningAsRoot {
                await engine.syncRunningAsRootIfNeeded()
            }
            if !engine.runningAsRoot {
                showToast("Root 内核未就绪，TUN 未启用", kind: .error)
                logKernel("TUN 中止：restart 后 runningAsRoot 仍为 false")
                return
            }
        }

        // Turning TUN off with no kernel to PATCH is not a failure. Do the local half of
        // the teardown, otherwise the switch stays stuck on while the core is stopped.
        if !want && !reachable {
            engine.forceTUNDisabled(writer: "applyTUNState(disable/unreachable)")
            restoreUserEgressInterface()
            tunOn = false
            Coexistence.commitProvenance(field: "route-exclude-address", injected: [])
            lastCoexistenceFingerprint = ""
            if gatewayModeOn {
                _ = await engine.setGatewayMode(enabled: false)
                gatewayModeOn = false
                // 与可达分支同一语义：用户没要求关网关，是 TUN 带走的。记下意图，
                // 下次成功开启 TUN 时随隧道一起恢复。
                gatewayPendingTunRestore = true
                await closeGatewayConfig()
                logKernel("网关中枢随 TUN 一同关闭（内核不可达），已记录状态，TUN 重新开启后会自动恢复")
                gatewayDevices.removeAll(keepingCapacity: false)
            }
            // 先清路由、后恢复 DNS：反过来的话，解析器已切回真实 DNS，而残留路由/utun 还
            // 指着死隧道，会出现秒级「解析成功但连不通」。
            await withdrawLegacyStaticRoutesIfNeeded()
            if NetScanner.hasDownedMihomoTun() {
                logKernel("关闭 TUN 时检测到残留 utun，请求特权服务物理清理…")
                _ = await XPCManager.shared.callCleanupTUNResidual()
            }
            await restoreTunnelDNS()
            logKernel("内核未运行，TUN 已就地关闭（配置落盘 tun.enable=false）")
            showToast("TUN 模式已关闭", kind: .ok)
            return
        }

        // 必须分阶段：先 PATCH 并回读出网口，再 PATCH tun.enable。仅写盘不够，热切换不会
        // 重读文件；仅发一次 PATCH 也不够，控制面 200 不保证应用顺序。
        if let iface = tunEgressInterface {
            guard await confirmTUNEgressInterface(iface) else {
                logKernel("TUN 中止：interface-name 未能回读确认为 \(iface)，关闭隧道回退")
                await applyTUNState(false, allowRestartFallback: false,
                                    reason: "\(reason)/出网口绑定未生效回退")
                showToast("出网网卡绑定未生效，已回退 TUN", kind: .error)
                return
            }
        }

        let tPatch = Date()
        var ok = await engine.patchConfig(overrides)
        logKernel("TUN 阶段：PATCH(enable=\(want)) \(ok ? "接受" : "拒绝") +\(String(format: "%.2f", Date().timeIntervalSince(tPatch)))s")
        // HTTP 200 is not proof of application: read the value back and re-PATCH while
        // it disagrees.
        if ok {
            ok = await confirmTunFlagApplied(want: want, overrides: overrides)
        }
        if ok {
            // Claim the coexistence entries only now that the kernel took the payload;
            // recording earlier would mis-attribute them if the PATCH had been dropped.
            if let injected = pendingRouteProvenance {
                Coexistence.commitProvenance(field: "route-exclude-address", injected: injected)
            }
            // Arm the settle window immediately: the path-update storm begins the moment the
            // kernel creates the utun.
            if want { tunStateSettleUntil = Date().addingTimeInterval(Self.kTunBringUpSettleWindow) }
            // Do not set tunOn=want: a user-mode kernel accepts the PATCH (HTTP 200) but cannot
            // create the utun and silently reverts enable to false. PATCH also returns before
            // the utun is up, so wait for the interface (or a short deadline) before the toast.
            if want {
                showToast("正在等待 TUN 虚拟网卡就绪…")
                let tIface = Date()
                let up = await waitForTUNInterface()
                let elapsed = String(format: "%.2f", Date().timeIntervalSince(tIface))
                if up {
                    logKernel("TUN 阶段：utun 就绪 +\(elapsed)s")
                } else {
                    logKernel("TUN 阶段：等待 utun 超时 +\(elapsed)s，仍按实际状态核对…")
                }
            }
            // The interface lookup caches `nil` like any other result, so without this the
            // re-check would just re-read the cached negative.
            if want { NetScanner.invalidateTunCache() }
            await refreshConfigs()
            if want && !tunOn {
                for delay in [400_000_000, 1_200_000_000] as [UInt64] {
                    try? await Task.sleep(nanoseconds: delay)
                    NetScanner.invalidateTunCache()
                    await refreshConfigs()
                    if tunOn { break }
                }
            }
            if want && !tunOn, pinnedTunDevice != nil {
                // A kernel may refuse or ignore the requested utun name, and with the pin active
                // that looks identical to "no TUN". Give the name up and retry once. A transient
                // failure also ends the pin; that trade is deliberate, the pin is never required.
                logKernel("TUN 未出现在固定设备名 \(kPinnedTunDevice) 上，放弃固定名后重试…")
                disableTunDevicePin()
                await applyTUNState(want, allowRestartFallback: allowRestartFallback,
                                    reason: "\(reason)/放弃固定设备名重试")
                return
            }
            if want && !tunOn {
                // The kernel can read `enable: true` back while no utun exists: it ACKs the PATCH
                // before deciding whether it can apply it, and a still-settling kernel drops it.
                // Persist the flag and restart once so TUN comes up during kernel init.
                if allowRestartFallback {
                    logKernel("TUN 首次 PATCH 未生成 utun，回退到持久化+重启路径重试…")
                    usedRestartPath = true
                    showToast("热切换未生成隧道，正在重启内核重建（约数秒），现有连接会中断…")
                    engine.persistTunState(enabled: true, device: pinnedTunDevice)
                    tunLossWindow.expectDisruption(for: 30, at: Date())
                    await withSystemProxySuspended("TUN 重启重试") {
                        await engine.restart()
                        if await waitForKernelReady(maxAttempts: 18) {
                            await reconnect()
                            if !engine.runningAsRoot { await engine.syncRunningAsRootIfNeeded() }
                            _ = await waitForTUNInterface()
                            NetScanner.invalidateTunCache()
                            await refreshConfigs()
                        } else {
                            logKernel("TUN 回退重试：内核就绪等待超时")
                        }
                    }
                    if tunOn {
                        // The restart brought a utun up, which moves the default interface. Arm the settle
                        // window, or the NWPathMonitor storm would rebuild the tunnel a second time and
                        // drop every live connection.
                        tunStateSettleUntil = Date().addingTimeInterval(Self.kTunBringUpSettleWindow)
                        lastTunEnableAcceptedAt = Date()
                        // The restart path bypasses the PATCH success latch below, so commit the staged
                        // fingerprint here.
                        if let fp = pendingCoexistenceFingerprint {
                            lastCoexistenceFingerprint = fp
                        }
                    } else {
                        // Still no utun after a clean init: tear the kernel's TUN back down and undo the
                        // persist above so the next plain start does not retry it outside this flow.
                        // `lastCoexistenceFingerprint` stays untouched so reconcile can still retry later.
                        await applyTUNState(false, allowRestartFallback: false,
                                            reason: "\(reason)/重启后仍无 utun 回滚")
                        engine.setTunEnabled(false)
                        showToast("TUN 开启失败：可能无管理员权限或路由被其他 VPN 占用冲突", kind: .error)
                        logKernel("TUN 开启失败（含重启重试）：runningAsRoot=\(engine.runningAsRoot) reachable=\(reachable) hasIface=\(await NetScanner.mihomoTunInterface(maxAge: 0) != nil)")
                    }
                    return
                }
                // Roll the *running* kernel back too, not just the file, or it keeps TUN enabled
                // while the UI says off, and no reconcile path closes that gap. Send the full
                // block: PATCH replaces nested objects.
                _ = await engine.patchConfig(["tun": tunPatchBody(enable: false)])
                engine.setTunEnabled(false)
                showToast("TUN 开启失败：可能无管理员权限或路由被其他 VPN 占用冲突", kind: .error)
                logKernel("TUN 开启失败：runningAsRoot=\(engine.runningAsRoot) reachable=\(reachable) hasIface=\(await NetScanner.mihomoTunInterface(maxAge: 0) != nil)")
            } else {
                // Only here is the coexistence latch safe to advance: after a confirmed PATCH,
                // never before.
                if let fp = pendingCoexistenceFingerprint {
                    lastCoexistenceFingerprint = fp
                }
                // Gateway mode requires TUN, so turning TUN off tears Gateway down as well.
                let closesGateway = !want && gatewayModeOn
                if closesGateway {
                    gatewayApplyInFlight = true
                    _ = await engine.setGatewayMode(enabled: false)
                    gatewayModeOn = false
                    // The user never asked for Gateway to stop. Remember it so the next successful
                    // enable brings it back instead of stranding downstream clients.
                    gatewayPendingTunRestore = true
                    logKernel("网关中枢随 TUN 一同关闭，已记录状态，TUN 重新开启后会自动恢复")
                    gatewayDevices.removeAll(keepingCapacity: false)
                }
                // No auto-stopEngine when both proxy faces are off: a warm core makes re-enabling
                // TUN a PATCH instead of a full root restart.
                if want {
                    // utun 存在与 fake-ip 本地应答都不是公网可用证据。真实出口验收失败就立即走既有
                    // 关闭链，避免把全局断网留给用户。
                    guard await verifyTUNPublicEgress() else {
                        logKernel("TUN 开启验收未通过，自动关闭并恢复直连")
                        await applyTUNState(false, allowRestartFallback: false,
                                            reason: "\(reason)/验收未通过回退")
                        showToast("TUN 出网异常，已自动回退并恢复直连", kind: .error, duration: 8)
                        return
                    }
                    // 真实公网出口已通：武装幂等闸门，挡住路径变化风暴尾巴上的重复开启。
                    lastTunEnableAcceptedAt = Date()
                    showToast(usedRestartPath ? "TUN 模式已开启（经重启内核重建隧道）"
                                              : "TUN 模式已开启（热切换，未断流）", kind: .ok)
                    // 刚做过真实出口验收：5 分钟内的数据面巡检不再重抽公网 HTTPS。
                    tunPublicEgressProbeDue = Date().addingTimeInterval(300)
                    await restoreGatewayAfterTUNIfPending()
                    // Delayed acceptance: after the settle window closes, prove the data plane answers.
                    // A utun whose fd is already stale would otherwise look healthy.
                    scheduleTUNDataPlaneProbe(reason: "开启验收", delay: 2.0)
                } else if !systemProxyOn && reachable {
                    showToast("TUN 模式已关闭（内核仍在运行，可在侧栏停止）", kind: .ok)
                } else {
                    showToast("TUN 模式已关闭", kind: .ok)
                }
                if !want {
                    restoreUserEgressInterface()
                    // Restore system DNS here too, in case refreshConfigs short-circuits: the fake-ip
                    // gateway only answers while the tunnel is up.
                    // 只收 `.tun` 属主的账：`.proxy` 属主在系统代理仍开着时必须留着。
                    // record(for:) 含 pending，写入已发起但未确认的崩溃窗口同样要还原。
                    if TunnelDNSLedger.record(for: .tun) != nil {
                        await restoreTunnelDNS()
                    }
                    if closesGateway {
                        await closeGatewayConfig()
                        gatewayApplyInFlight = false
                    }
                    // The kernel stays warm, so release connections still pinned to the tunnel.
                    await dropAllConnectionsWhenIdle()
                }
            }
        } else {
            let patchReason = engine.lastPatchError
            await api.probe()
            if api.reachable {
                // 失败要么是内核不接受这块配置，要么是接受了但回读未生效，必须把原因说出来。
                let detail = patchReason.map { "：\($0)" } ?? "（写入被接受但回读未生效）"
                logKernel("TUN 阶段：\(want ? "开启" : "关闭")未生效\(detail)")
                tunLossWindow.reset()
                if allowRestartFallback {
                    // `tun.*` 不是可靠的运行期热改字段：PATCH 返回 204、回读也为 true，utun 仍可能
                    // 不存在。可靠的做法是写进 config.yaml 再重启内核；这会断流，文案必须先说明。
                    logKernel("TUN 阶段：内核不接受运行期热改 tun，改走「写入配置 + 重启内核」路径")
                    showToast(want ? "热切换未生效，正在重启内核重建隧道（约数秒），现有连接会中断…"
                                   : "关闭未生效，正在重启内核撤下隧道（约数秒），现有连接会中断…")
                    let rebuilt = await rebuildTunnelByRestart(want: want,
                                                               reason: "\(reason)/PATCH 未被采纳")
                    if rebuilt {
                        if !want { restoreUserEgressInterface() }
                        if !want, gatewayModeOn {
                            gatewayApplyInFlight = true
                            _ = await engine.setGatewayMode(enabled: false)
                            gatewayModeOn = false
                            gatewayPendingTunRestore = true
                            gatewayDevices.removeAll(keepingCapacity: false)
                            await closeGatewayConfig()
                            gatewayApplyInFlight = false
                        }
                        if want, let fp = pendingCoexistenceFingerprint {
                            lastCoexistenceFingerprint = fp
                        }
                        showToast(want ? "TUN 模式已开启（经重启内核重建隧道）" : "TUN 模式已关闭",
                                  kind: .ok)
                    } else {
                        showToast("TUN 模式\(want ? "开启" : "关闭")失败：重启内核后仍未采纳\(detail)",
                                  kind: .error, duration: 8)
                    }
                    return
                }
                showToast("TUN 模式\(want ? "开启" : "关闭")失败\(detail)",
                          kind: .error, duration: want ? 8 : 6)
            } else {
                // 内核在 PATCH 途中退出时，系统 DNS 仍指着随内核消失的 198.18 网关。交给
                // reconnect() 回滚 DNS/系统代理并按真实状态收敛开关。
                logKernel("TUN 阶段：PATCH 失败且内核 API 不可达（\(api.lastProbeError ?? "无响应")），按内核退场处置（回滚 DNS）")
                tunLossWindow.reset()
                await reconnect()
                return
            }
        }
    }

    /// 走「写盘 + 重启内核」重建 TUN；返回目标状态是否达成。
    ///
    /// 内核重启会断开全部在途连接，所以只有用户在等的那条交互路径才允许走到这里
    /// （`allowRestartFallback`）。
    private func rebuildTunnelByRestart(want: Bool, reason: String) async -> Bool {
        engine.persistTunState(enabled: want, device: want ? pinnedTunDevice : nil)
        await withSystemProxySuspended("TUN 重启重建") {
            await engine.restart()
            guard await waitForKernelReady(maxAttempts: 18) else {
                logKernel("TUN 重启重建：内核就绪等待超时（来源：\(reason)）")
                return
            }
            await reconnect()
            if !engine.runningAsRoot { await engine.syncRunningAsRootIfNeeded() }
            if want { _ = await waitForTUNInterface() }
            NetScanner.invalidateTunCache()
        }
        await refreshConfigs()
        tunLossWindow.reset()
        if want, tunOn {
            tunStateSettleUntil = Date().addingTimeInterval(Self.kTunBringUpSettleWindow)
            lastTunEnableAcceptedAt = Date()
        }
        if !want, !tunOn, TunnelDNSLedger.record(for: .tun) != nil {
            await restoreTunnelDNS()
        }
        logKernel("TUN 重启重建：目标 \(want ? "开启" : "关闭")，实际 tunOn=\(tunOn)（来源：\(reason)）")
        return tunOn == want
    }

    /// 用户自己的「绑定网卡」设置；TUN 未改写时就是磁盘上的值。
    private var userEgressInterface: String {
        TunEgressRecord.userValue() ?? engine.readConfigFile()?["interface-name"] as? String ?? ""
    }

    func restoreUserEgressInterface() {
        let current = engine.readConfigFile()?["interface-name"] as? String ?? ""
        guard let value = TunEgressRecord.valueToRestore(onDisk: current) else { return }
        if engine.setTopLevelScalars(["interface-name": value], writer: "restoreUserEgressInterface") {
            TunEgressRecord.end()
        }
    }

    /// 启用 TUN 前确认运行态出网口。失败必须阻止 enable，否则 auto-route 会先接管
    /// 全局流量。
    private func confirmTUNEgressInterface(_ expected: String) async -> Bool {
        guard await engine.patchConfig(["interface-name": expected]) else { return false }
        for delay in [0, 150_000_000, 400_000_000] as [UInt64] {
            if delay > 0 { try? await Task.sleep(nanoseconds: delay) }
            if let current = try? await api.fetchConfigs(),
               current["interface-name"] as? String == expected {
                logKernel("TUN 出网口已确认：\(expected)，下一步才允许启用隧道")
                return true
            }
        }
        return false
    }

    /// 真实出口验收：**端到端 HTTPS 是唯一判据**。
    ///
    /// fake-ip 模式下 `/dns/query` 对普通域名返回 198.18.x 是设计行为，不能当失败，
    /// 否则 TUN 永远开不起来。DNS 只做分类诊断；给 2 次机会容忍节点拨号与策略组
    /// 选路的预热期。
    private func verifyTUNPublicEgress() async -> Bool {
        var dnsVerdictLogged = false
        // 最多两次，总预算 ≈10s：首次给节点拨号留足 4s，失败再补一次。
        for attempt in 1...2 {
            if await engine.probeTUNPublicHTTPS(port: proxyPort) {
                logKernel("TUN 公网验收通过：真实 HTTPS 可达（第 \(attempt) 次）")
                return true
            }
            if !dnsVerdictLogged {
                dnsVerdictLogged = true
                let verdict = await classifyTUNDNSForDiagnosis()
                switch verdict {
                case .realAnswers:
                    logKernel("TUN 公网验收：上游 DNS 正常（真实 A 记录），HTTPS 未通，继续重试")
                case .fakeIPAnswers:
                    logKernel("TUN 公网验收：DNS 返回 fake-ip（fake-ip 模式的正常行为，不作为失败依据）")
                case .broken:
                    logKernel("TUN 公网验收：上游 DNS 无有效应答（诊断信息，最终仍以 HTTPS 为准）")
                }
            }
            if attempt < 2 { try? await Task.sleep(nanoseconds: 1_200_000_000) }
        }
        // 系统解析器状态只进日志（提示与后续自愈排查），不参与成败判定。
        let resolverOK = await EngineControl.systemResolverHealthy()
        logKernel("TUN 公网验收失败：真实 HTTPS 2 次均不可达（系统解析器\(resolverOK ? "正常，嫌疑在节点/代理链路" : "异常——隧道回退后请关注系统 DNS 是否被残留重定向")）")
        return false
    }

    /// 只供日志区分「DNS 坏」还是「出网坏」，绝不参与成败判定。
    private func classifyTUNDNSForDiagnosis() async -> TUNPublicEgressGate.DNSVerdict {
        switch await api.dnsQuery(name: "example.com", type: "A") {
        case .success(let answers):
            let payload: [String: Any] = [
                "Status": 0,
                "Answer": answers.map { ["A": $0.data] }
            ]
            return TUNPublicEgressGate.classify(payload)
        case .noRecords, .unauthorized, .timeout, .error:
            return .broken
        }
    }

    /// Verify the kernel really adopted `tun.enable == want`, re-PATCHing while it has
    /// not. Returns false after the budget is spent.
    ///
    /// `PATCH /configs` returns 200 before mihomo decides whether it can apply it, and
    /// a kernel that is still initializing silently drops a tun update.
    private func confirmTunFlagApplied(want: Bool, overrides: [String: Any]) async -> Bool {
        let delays: [UInt64] = [150_000_000, 400_000_000, 800_000_000, 1_500_000_000]
        for (i, delay) in delays.enumerated() {
            if let c = try? await api.fetchConfigs(),
               let tun = c["tun"] as? [String: Any],
               (tun["enable"] as? Bool) == want {
                if i > 0 { logKernel("TUN 阶段：tun.enable 在第 \(i + 1) 次尝试后生效") }
                return true
            }
            logKernel("TUN 阶段：内核未采纳 tun.enable=\(want)（PATCH 返回 200 但被丢弃），重试…")
            try? await Task.sleep(nanoseconds: delay)
            _ = await engine.patchConfig(overrides)
        }
        if let c = try? await api.fetchConfigs(),
           let tun = c["tun"] as? [String: Any],
           (tun["enable"] as? Bool) == want {
            return true
        }
        logKernel("TUN 阶段：内核始终未采纳 tun.enable=\(want)")
        return false
    }

    // MARK: - TUN data-plane probe & recovery
    //
    // Interface and route tables are not enough: macOS can re-mount `utun100` under
    // mihomo and leave a stale TUN fd that still looks UP. The probe round-trips a DNS
    // query to the fake-ip gateway; recovery is a full process restart, because PATCH
    // cannot re-open the fd. Third-party routes stay untouched.

    func cancelTUNDataPlaneProbe(resetHealth: Bool = false) {
        tunDataPlaneProbeTask?.cancel()
        tunDataPlaneProbeTask = nil
        tunProbeScheduledFireDate = nil
        if resetHealth { tunDataPlaneHealth.reset() }
    }

    /// Schedule a data-plane probe. Only a failed probe cycle may escalate to recovery.
    ///
    /// 合并调度，禁止改成 cancel+重建：高频路径事件会让探针被无限顺延、永不执行。
    /// - 已有轮在跑：并入该轮；
    /// - 已有在排任务：触发时刻取 min(既有, now+delay)，只能拉早、不会推晚；
    /// - 距上次实际开跑超过 2×delay：强制立即排一次。
    func scheduleTUNDataPlaneProbe(reason: String, delay: TimeInterval = 0) {
        guard tunOn, reachable, !sleeping else { return }
        guard !tunDataPlaneRecoveryInFlight else { return }
        guard !tunAutoTeardownInFlight else { return }
        guard Date() >= tunDataPlaneRecoveryCooldownUntil else { return }

        let now = Date()
        let settleRemaining = tunStateSettleUntil.timeIntervalSince(now)
        guard let delay = TUNProbeSchedule.delay(requested: delay, settleRemaining: settleRemaining,
                                                 busy: engine.isBusy) else { return }
        // 饿死保底：距上次实际开跑超过 2×delay。delay==0 本身就是立即排程，
        // lastRunDate==nil（从未跑过）由合并逻辑保证不会被推晚，两者都不算饿死。
        let starved = settleRemaining <= 0 && delay > 0
            && tunProbeLastRunDate.map { now.timeIntervalSince($0) > delay * 2 } == true

        // 已有轮在跑就并入该轮：取消重排会打断取证并继续顺延。
        if tunProbeRunning {
            logProbeScheduleMerge("已有探测轮执行中，事件并入该轮（原因：\(reason)）", now: now)
            return
        }

        if let existing = tunDataPlaneProbeTask, !existing.isCancelled,
           let existingFire = tunProbeScheduledFireDate {
            let target = starved ? now : min(existingFire, now.addingTimeInterval(delay))
            if !starved, target >= existingFire {
                logProbeScheduleMerge("合并调度：保留既有触发时刻（原因：\(reason)）", now: now)
                return
            }
            if starved { logProbeScheduleStarved(now: now, delay: delay, reason: reason) }
            existing.cancel()
            startTUNDataPlaneProbeTask(fireAfter: max(0, target.timeIntervalSince(now)), reason: reason)
            return
        }

        if starved { logProbeScheduleStarved(now: now, delay: delay, reason: reason) }
        startTUNDataPlaneProbeTask(fireAfter: starved ? 0 : delay, reason: reason)
    }

    /// 「预定时刻 → 执行中」的交接在 MainActor 的同一同步段内完成（置 nil 与置
    /// running 之间无挂起点），不给并行调度留缝隙。
    private func startTUNDataPlaneProbeTask(fireAfter: TimeInterval, reason: String) {
        tunProbeScheduledFireDate = Date().addingTimeInterval(fireAfter)
        tunDataPlaneProbeTask = Task { @MainActor [weak self] in
            guard let self else { return }
            if fireAfter > 0 {
                try? await Task.sleep(nanoseconds: UInt64(fireAfter * 1_000_000_000))
            }
            // 排程之后稳定窗可能又被延长，到点仍在窗内就再等一次，而不是丢掉这轮探测。
            let settle = self.tunStateSettleUntil.timeIntervalSinceNow
            if settle > 0 { try? await Task.sleep(nanoseconds: UInt64((settle + 0.5) * 1_000_000_000)) }
            guard !Task.isCancelled else { return }
            self.tunProbeScheduledFireDate = nil
            self.tunProbeRunning = true
            await self.runTUNDataPlaneProbe(reason: reason)
            self.tunProbeRunning = false
        }
    }

    /// 合并日志每 10s 至多一条，避免事件风暴刷爆 app.log。
    private func logProbeScheduleMerge(_ msg: String, now: Date) {
        guard now.timeIntervalSince(tunProbeMergeLogAt) >= 10 else { return }
        tunProbeMergeLogAt = now
        logKernel("TUN 数据面探针\(msg)")
    }

    private func logProbeScheduleStarved(now: Date, delay: TimeInterval, reason: String) {
        let since = tunProbeLastRunDate.map { Int(now.timeIntervalSince($0)) } ?? -1
        logKernel("TUN 数据面探针饿死保底触发：距上次实际执行 \(since)s（>2×delay=\(Int(delay * 2))s），强制立即排程（原因：\(reason)）")
    }

    /// Kernel log-storm watchdog. A read loop pinned to a dead fd can burn over a core and
    /// spam `bad file descriptor` at ~18MB/s while the control API, fake-ip DNS and routes
    /// all stay healthy, so log growth is the only signal that shows it.
    /// Escalation: in-place device rebuild, then full-process rebuild, then stop acting, so
    /// a remedy that does not land never becomes a restart loop.
    func observeKernelLogStorm() async {
        guard kernelLogStormTrips < 3, !tunDataPlaneRecoveryInFlight,
              !engine.isBusy, !tunAutoTeardownInFlight else { return }
        let bytes = engine.kernelLogBytes()
        let now = Date()
        defer { kernelLogBytesLastSample = bytes; kernelLogSampleAt = now }
        guard let last = kernelLogSampleAt, kernelLogBytesLastSample >= 0 else { return }
        let elapsed = now.timeIntervalSince(last)
        guard elapsed >= 10 else { return }
        let rate = Double(bytes - kernelLogBytesLastSample) / elapsed
        // 300KB/s sustained is far above normal operation (busy info-level: KB/min) and
        // far below a storm. Negative deltas from log truncation do not trip.
        guard rate > 300_000 else { return }
        kernelLogStormTrips += 1
        let human = "\(Int(rate / 1024))KB/s"
        switch kernelLogStormTrips {
        case 1:
            logKernel("检测到内核日志风暴（\(human)）：批量读 fd 已半死（数据面探测不可见），原地翻转 tun enable 重建设备")
            showToast("检测到内核异常空转，正在自动重建 TUN 设备…", kind: .warn)
            await rebuildTUNDeviceInPlace()
        case 2:
            logKernel("设备重建后日志风暴仍复现（\(human)）：升级为整进程重建")
            showToast("内核异常仍在，正在整进程重建…", kind: .warn)
            await performTUNDataPlaneRecovery(gateway: tunnelDNSAddress())
        default:
            logKernel("内核日志风暴连续第 \(kernelLogStormTrips) 次（\(human)）——已停止自动处置，请检查 /Library/Logs/ClashHalo/mihomo-root.log")
            showToast("内核持续写入错误日志，请查看内核日志", kind: .error)
        }
    }

    /// In-place TUN device rebuild: disable then re-enable the running kernel's tun
    /// block, so mihomo recreates the utun and restarts its read loops.
    ///
    /// While the utun is gone, the interface-missing auto-teardown would read it as a
    /// loss. Hold `engine.isBusy` manually (`withEngineBusy` is fire-and-forget and
    /// would release too early) and open a settle window.
    private func rebuildTUNDeviceInPlace() async {
        engine.isBusy = true
        // 60s = settle 最长档：就地重建要走 disable→1.5s→enable 两段 PATCH，
        // 再等 configd 重挂设备。
        tunStateSettleUntil = Date().addingTimeInterval(60)
        defer { engine.isBusy = false }
        _ = await engine.patchConfig(["tun": tunPatchBody(enable: false)])
        try? await Task.sleep(nanoseconds: 1_500_000_000)
        // A cancelled task fails every URLSession await below. A dropped re-enable leaves
        // the kernel at tun OFF while system DNS still points at the fake-ip gateway, a
        // whole-machine blackhole this watchdog cannot see. So an unconfirmed enable must
        // escalate to the full-process rebuild on the spot.
        var revived = false
        if !Task.isCancelled {
            revived = await engine.patchConfig(["tun": tunPatchBody(enable: true)])
        }
        if revived {
            NetScanner.invalidateTunCache()
            return
        }
        logKernel("TUN 原地重建：重新启用未确认，立即升级整进程重建（不得停在半关状态）")
        tunStateSettleUntil = .distantPast
        engine.isBusy = false
        // Recovery's entry guard demands an idle engine. Release and entry share one
        // MainActor segment, so no user toggle can claim the lock in between.
        await performTUNDataPlaneRecovery(gateway: tunnelDNSAddress())
    }

    // MARK: - Config-OFF zombie TUN & self-loop recovery
    //
    // With `tun.enable: false`, `utun100` can still be UP and hold auto-route splits.
    // Packets mihomo sends "DIRECT" then re-enter the tunnel and loop, with no bytes on
    // the physical NIC. Every other TUN guard is gated on `tunOn` and misses this shape.

    /// Zombie sweep, only while TUN is logically OFF; the complement of
    /// `verifyTUNConfig`. Detection is strict (pinned device name + UP + owning routes)
    /// because the remedy restarts the kernel, and two consecutive strikes are required
    /// so a settle-window blip does not cost a restart.
    func sweepZombieTUN() async {
        // tunOn=true 时僵尸形态归配置管理路径处置，这里只在内核不可达时记日志。
        // 判据必须带 !reachable：upDetachedMihomoTun 对健康 TUN 同样返回 utun100，
        // 裸判会每轮巡检误报。
        if tunOn {
            if !reachable, await NetScanner.upDetachedMihomoTun() != nil {
                logKernel("僵尸 TUN 巡检盲区记录：tunOn=true 但内核不可达且 \(kPinnedTunDevice) 仍 UP 持路由——按设计本巡检不介入，等待配置管理路径/数据面探针处置")
            }
            return
        }
        // 不要求 reachable：内核被杀后 reconnect 会先置 tunOn=false，残留 utun 持路由的
        // 稳态正是 !tunOn && !reachable。判据是纯接口/路由扫描，不依赖内核 API。
        guard !sleeping else { return }
        guard !engine.isBusy, !tunAutoTeardownInFlight, !tunDataPlaneRecoveryInFlight,
              !zombieTunRepairInFlight, !tunLoopTripInFlight else { return }
        guard Date() >= tunStateSettleUntil, Date() >= zombieTunCooldownUntil else { return }

        guard await NetScanner.upDetachedMihomoTun() != nil else {
            if zombieTunStrikes != 0 { zombieTunStrikes = 0 }
            return
        }
        zombieTunStrikes += 1
        let reachNote = reachable ? "" : "，内核不可达"
        guard zombieTunStrikes >= 2 else {
            logKernel("疑似僵尸 TUN：配置已关但 \(kPinnedTunDevice) 仍 UP 且承载路由\(reachNote)（第 1 击，待复查确认）")
            return
        }
        logKernel("确认僵尸 TUN：配置已关但 \(kPinnedTunDevice) 仍 UP 且承载路由\(reachNote)（第 \(zombieTunStrikes) 击）")
        // Claim the repair slot *before* the next suspension point. Otherwise two sweeps
        // can both pass the guard at the top and restart the kernel twice for one zombie.
        // `healDetachedTUN` releases it in its own defer.
        zombieTunRepairInFlight = true
        await healDetachedTUN(reason: reachable ? "巡检" : "巡检·内核不可达")
    }

    /// The remedy is a process restart: killing mihomo releases its utun fd, and the
    /// device and its routes die with it. `cleanupTUNResidual` is a post-restart
    /// fallback ONLY, because it sweeps *every* 198.18.x utun and would tear down a
    /// co-resident VPN's tunnel. The system proxy is cleared during the restart and
    /// restored only when the kernel is back.
    private func healDetachedTUN(reason: String) async {
        // 修理槽位在任何 early-return 之前认领、由 defer 统一释放：sweepZombieTUN 在调用前
        // 也置该旗标，漏释放会把巡检永久挡在门外。冷却取 max，熔断档 1800s 不能被常规档
        // 120s 覆盖。
        zombieTunRepairInFlight = true
        defer {
            zombieTunRepairInFlight = false
            zombieTunStrikes = 0
            // 两次僵尸自愈的最小间隔 120s：重启自身会产生 path 风暴。
            zombieTunCooldownUntil = max(zombieTunCooldownUntil, Date().addingTimeInterval(120))
        }
        // 调用方的 !isBusy 检查都在各自的 await 之前，必须在置锁点复查，否则会并发重启，
        // 且本函数的 defer 会提前释放他人持有的锁。本守卫与下方 engine.isBusy = true
        // 之间不得有 await。
        guard !engine.isBusy else {
            logKernel("僵尸 TUN 自愈跳过：内核操作进行中（isBusy），待下一拍巡检重试")
            return
        }
        guard zombieTunRestarts < 3 else {
            logKernel("僵尸 TUN 已重启内核 \(zombieTunRestarts) 次仍未清除，停止自动重建（请检查共存 VPN 或在网络页手动重启内核）")
            showToast("僵尸 TUN 无法自动清除，请在「网络」页手动重启内核", kind: .error)
            zombieTunStrikes = 0
            // 熔断冷却 1800s：连续 3 次补救无效后长停，防止变成无限重启循环。
            zombieTunCooldownUntil = Date().addingTimeInterval(1800)
            return
        }
        zombieTunRestarts += 1
        logKernel("僵尸 TUN 自愈：重建内核清除隧道残留（\(reason)，第 \(zombieTunRestarts) 次）")
        showToast("检测到已关闭的 TUN 仍在劫持路由，正在自动重启内核清除…", kind: .warn)
        engine.isBusy = true
        // 45s 覆盖 restart + waitForKernelReady 全程。
        tunStateSettleUntil = Date().addingTimeInterval(45)
        defer { engine.isBusy = false }
        let wasProxy = systemProxyOn
        let port = proxyPort
        if wasProxy {
            _ = await engine.setSystemProxy(enabled: false, port: port)
            systemProxyOn = false
        }
        await engine.restart(preferRoot: engine.runningAsRoot)
        let ready = await waitForKernelReady(maxAttempts: 12)
        await reconnect()
        guard ready else {
            if wasProxy { _ = await restoreSystemProxy(reason: "僵尸 TUN 自愈（内核未就绪）") }
            showToast("内核重启超时，请在「网络」页检查内核状态", kind: .warn)
            return
        }
        // Pinned-name residue that survived its holder's death can only be held by configd,
        // so the broad physical sweep is justified here.
        NetScanner.invalidateTunCache()
        if await NetScanner.upDetachedMihomoTun() != nil {
            logKernel("内核重启后 \(kPinnedTunDevice) 仍 UP，请求特权服务物理清理残留")
            let ok = await XPCManager.shared.callCleanupTUNResidual()
            logKernel("僵尸 TUN 残留清理: \(ok == true ? "完成" : "特权服务不可达/失败")")
        }
        if wasProxy {
            _ = await restoreSystemProxy(reason: "僵尸 TUN 自愈")
        }
        showToast("僵尸 TUN 已清除，内核重建完成", kind: .ok)
    }

    /// Confirms a sentinel trip through route forensics before healing: the counter
    /// shape alone cannot tell a self-loop from a genuinely push-heavy download. Only a
    /// route resolving to *our* tunnel makes it certain.
    func handleTUNLoopTrip(_ trip: TUNLoopTrip) async {
        guard !tunLoopTripInFlight else { return }
        tunLoopTripInFlight = true
        defer {
            tunLoopTripInFlight = false
            tunLoopSentinel.reset()
        }
        guard !trip.destinationIP.isEmpty else {
            logKernel("疑似 TUN 自循环（\(trip.host)）无目的地 IP，无法路由取证，跳过")
            return
        }
        let tunName = await NetScanner.mihomoTunInterface(maxAge: 0)
        let target = await NetScanner.routeTargetInterface(trip.destinationIP)
        guard let tunName, target == tunName else {
            logKernel("TUN 自循环指纹命中但路由取证排除：\(trip.destinationIP) → \(target ?? "?")（隧道：\(tunName ?? "无")）")
            return
        }
        let phantomGB = String(format: "%.1f", Double(trip.phantomBytes) / 1e9)
        logKernel("确认 TUN 自循环：\(trip.host) (\(trip.destinationIP)) DIRECT 回注隧道 \(tunName)，"
                  + "上行归零下连续 \(trip.ticks) 拍下行膨胀 \(phantomGB) GB")
        if tunOn {
            // User intent is ON: full data-plane recovery keeps TUN desired.
            await performTUNDataPlaneRecovery(gateway: tunnelDNSAddress())
        } else {
            // Config OFF: a route-confirmed trip is stronger evidence than one sweep strike,
            // so act on it directly.
            zombieTunStrikes = 2
            await healDetachedTUN(reason: "自循环取证")
        }
    }

    private func runTUNDataPlaneProbe(reason: String) async {
        // 在下面的 guard 之前记录：饿死保底要抓的是「任务永远排不上」，不是 guard 弹回。
        tunProbeLastRunDate = Date()
        guard tunOn, reachable, !sleeping else { return }
        guard !tunDataPlaneRecoveryInFlight else { return }
        guard !engine.isBusy, !tunAutoTeardownInFlight else { return }
        guard Date() >= tunStateSettleUntil else { return }
        guard Date() >= tunDataPlaneRecoveryCooldownUntil else { return }

        // If the interface is gone, the verifyTUNConfig teardown path owns the response.
        //
        // Its name is also the probe's identity predicate: the socket is bound to this
        // device. Without that, mihomo's `any:53` hijack answer over the default route
        // would report a dead tunnel as healthy.
        guard let tunDevice = await NetScanner.mihomoTunInterface(maxAge: 0) else { return }

        let gateway = tunnelDNSAddress()
        logKernel("TUN 数据面探测开始（\(reason)）→ \(gateway):53 @\(tunDevice)")
        let outcomes = await engine.runTUNDataPlaneProbeCycle(gateway: gateway,
                                                              interface: tunDevice)
        // 再做一次真实出口检查，失败只作为本轮失败进入滑动窗口。必须节流：30s 一轮都打
        // 真实 HTTPS，会把节点抖动放大成反复重建内核。
        let publicEgressOK: Bool
        if outcomes.contains(true) {
            if Date() < tunPublicEgressProbeDue {
                // 节流期内沿用最近一次验收结论：若跳过时记失败，会打满滑动窗口误触自愈。
                publicEgressOK = true
            } else {
                publicEgressOK = await verifyTUNPublicEgress()
                tunPublicEgressProbeDue = Date().addingTimeInterval(publicEgressOK ? 300 : 60)
            }
        } else {
            publicEgressOK = false
        }
        // Feed every attempt into the sliding window on this actor; never pass
        // actor-isolated state as `inout` into an async helper. A success does NOT reset the
        // window: a half-dead fd can still round-trip an occasional probe.
        var trip = false
        for (i, ok) in outcomes.enumerated() {
            logKernel(ok ? "TUN 数据面探测 \(i + 1)/\(outcomes.count): DNS gateway \(gateway) 应答"
                         : "TUN 数据面探测 \(i + 1)/\(outcomes.count) 失败: DNS gateway \(gateway) timeout")
            if tunDataPlaneHealth.record(success: ok && publicEgressOK) {
                trip = true
            }
        }
        if !publicEgressOK {
            logKernel("TUN 公网出口巡检失败：真实 DNS/HTTPS 未通过（fake-ip 绿灯不单独算健康）")
        }
        // 只在满窗口全成功（allHealthy）后 reset()，不能以「本轮无失败」为条件：探测在首试
        // 即答时短路返回单元素结果，该条件恒真，会反复抹掉半死 fd 的坏证据。
        if !trip, tunDataPlaneHealth.allHealthy {
            tunDataPlaneHealth.reset()
        }
        guard trip else { return }

        logKernel("TUN 数据面窗口失败 \(tunDataPlaneHealth.consecutiveFailures)/\(tunDataPlaneHealth.threshold)：准备重建 mihomo")
        await performTUNDataPlaneRecovery(gateway: gateway)
    }

    /// Full process rebuild after a confirmed data-plane fault. At most one recovery per
    /// anomaly; if the second probe still fails, TUN is closed and the system returns to
    /// direct connectivity.
    private func performTUNDataPlaneRecovery(gateway: String) async {
        // A lagging probe cycle can arrive while the watchdog's flip holds isBusy, and the
        // flip's defer would release recovery's lock mid-restart. So bounce foreign holders;
        // the next window re-derives the need.
        guard !engine.isBusy else { return }
        guard !tunDataPlaneRecoveryInFlight else { return }
        tunDataPlaneRecoveryInFlight = true
        engine.isBusy = true
        let t0 = Date()
        defer {
            engine.isBusy = false
            tunDataPlaneRecoveryInFlight = false
            // 30s 冷却，失败路径同样适用。它与 settle 窗用途不同：settle 门「状态推导」，本冷却
            // 门「补救重演」。自愈重启会产生新的路径风暴，此时窗口里的失败计数还没滑出，
            // 没有它会立刻触发下一次自愈。
            tunDataPlaneRecoveryCooldownUntil = Date().addingTimeInterval(30)
            tunDataPlaneHealth.reset()
        }

        logKernel("TUN 自愈阶段: 停止内核")
        showToast("检测到 TUN 数据面异常，正在自动重建…", kind: .warn)

        // Best-effort, so the kernel releases its TUN fd before the process is killed.
        // Failure is fine: stopKernel is the authority.
        _ = await engine.patchConfig(["tun": tunPatchBody(enable: false)])
        engine.setTunEnabled(false)

        await engine.stopKernel()
        reachable = false
        // Do not flip tunOn=false here: user intent is still ON, and refreshConfigs
        // re-derives it after the rebuild.

        // Only our residual: the hasDowned gate keeps a co-resident 198.18 VPN untouched.
        logKernel("TUN 自愈阶段: 清理残留")
        // Do not put `await` on the RHS of `||`: Swift autoclosures don't support it.
        var residualVisible = NetScanner.hasDownedMihomoTun()
        if !residualVisible {
            residualVisible = await NetScanner.mihomoTunInterface(maxAge: 0) != nil
        }
        if residualVisible {
            let ok = await XPCManager.shared.callCleanupTUNResidual()
            logKernel("TUN 自愈阶段: 清理残留完成（\(ok == true ? "成功" : "跳过/失败")）")
        } else {
            logKernel("TUN 自愈阶段: 无残留可清理")
        }

        // Rebuild as root, which TUN requires. Persist enable + device so the cold start
        // brings the tunnel up during init.
        logKernel("TUN 自愈阶段: 启动内核")
        engine.persistTunState(enabled: true, device: pinnedTunDevice)
        await engine.ensureRunningAsync(preferRoot: true, allowRootUpgradeRestart: true)
        let ready = await waitForKernelReady(maxAttempts: 18)
        let readyElapsed = String(format: "%.1f", Date().timeIntervalSince(t0))
        guard ready else {
            logKernel("TUN 自愈失败: 内核就绪超时 +\(readyElapsed)s")
            await fallbackCloseTUNAfterFailedRecovery(reason: "内核重启后未就绪")
            return
        }
        logKernel("TUN 自愈阶段: 内核就绪 +\(readyElapsed)s")
        await reconnect()
        if !engine.runningAsRoot { await engine.syncRunningAsRootIfNeeded() }

        // The cold start usually brings TUN up already; use the full apply path only if the
        // interface is still missing.
        NetScanner.invalidateTunCache()
        var up = await waitForTUNInterface(maxAttempts: 20)
        if !up {
            logKernel("TUN 自愈阶段: utun 未出现，走 applyTUNState 重建")
            await applyTUNState(true, allowRestartFallback: true, reason: "TUN 自愈重建")
            let ifacePresent = await NetScanner.mihomoTunInterface(maxAge: 0) != nil
            up = tunOn && ifacePresent
        } else {
            // The stop may have left coexistence routes stale, so re-sync them without a second
            // full TUN rebuild.
            tunOn = true
            tunStateSettleUntil = Date().addingTimeInterval(Self.kTunBringUpSettleWindow)
            await enableTunnelDNS()
            await reconcileCoexistenceIfChanged(force: true, holdingEngine: true)
        }
        let ifaceElapsed = String(format: "%.1f", Date().timeIntervalSince(t0))
        logKernel("TUN 自愈阶段: utun\(up ? "就绪" : "仍缺失") +\(ifaceElapsed)s")

        guard up, tunOn else {
            await fallbackCloseTUNAfterFailedRecovery(reason: "重建后 utun 未出现")
            return
        }

        // Secondary acceptance: any success passes, all failures close TUN. Bind the probe to
        // the device, so an `any:53` hijack answer over the default route is not accepted as
        // proof that the new fd works.
        guard let acceptanceDevice = await NetScanner.mihomoTunInterface(maxAge: 0) else {
            logKernel("TUN 自愈验收无法进行：无法确定隧道设备名")
            await fallbackCloseTUNAfterFailedRecovery(reason: "重建后无法确认隧道设备")
            return
        }
        var accepted = false
        for attempt in 1...3 {
            if await engine.probeTUNDataPlane(gateway: gateway,
                                              interface: acceptanceDevice,
                                              timeout: 0.8) {
                accepted = true
                break
            }
            logKernel("TUN 自愈验收失败 \(attempt)/3: DNS gateway \(gateway)@\(acceptanceDevice) 无响应")
            if attempt < 3 {
                try? await Task.sleep(nanoseconds: UInt64(attempt) * 1_000_000_000)
            }
        }

        // 本地验收通过后还必须证明公网出口恢复：节点回注时 fake-ip 照样能应答。
        if accepted {
            accepted = await verifyTUNPublicEgress()
            if accepted {
                tunPublicEgressProbeDue = Date().addingTimeInterval(300)
            }
        }

        let total = String(format: "%.1f", Date().timeIntervalSince(t0))
        if accepted {
            logKernel("TUN 自愈成功: 本地 DNS 与真实公网出口均恢复，总耗时 \(total)s")
            showToast("TUN 数据面已自动恢复", kind: .ok)
            return
        }

        logKernel("TUN 自愈失败: 重建后数据面仍不可用，总耗时 \(total)s — 关闭 TUN 并恢复直连")
        await fallbackCloseTUNAfterFailedRecovery(reason: "重建后 DNS 数据面仍失败")
    }

    /// Terminal failure path of recovery: close TUN, clear residual and restore direct
    /// connectivity. The system proxy is intentionally left alone.
    private func fallbackCloseTUNAfterFailedRecovery(reason: String) async {
        logKernel("TUN 自愈回退: \(reason)")
        await applyTUNState(false, allowRestartFallback: false,
                            reason: "自愈失败关闭（\(reason)）")
        engine.setTunEnabled(false)
        if NetScanner.hasDownedMihomoTun() {
            _ = await XPCManager.shared.callCleanupTUNResidual()
        }
        showToast("TUN 数据面异常，自动重建后仍未恢复。已关闭 TUN 并恢复直连，请稍后重试。", kind: .error, duration: 8)
    }

    // MARK: TUN DNS redirection
    //
    // With TUN + fake-ip, macOS keeps sending DNS to the LAN gateway, which
    // `route-exclude-address` keeps out of the tunnel. DNS then bypasses mihomo and
    // domain rules never match. So while TUN is up, point the system DNS at the TUN
    // gateway, and restore the original on disable/stop or at next launch after a crash.

    // 系统 DNS 重定向的记账 key 以 `DNSRedirectOwner` 为唯一来源，这里只是别名。
    // 读写一律走 `TunnelDNSLedger` 的 API，不要直接碰这些 key。
    static let kDNSOverriddenKey = DNSRedirectOwner.tun.overriddenKey
    static let kDNSSavedKey = DNSRedirectOwner.tun.savedKey
    /// The network service the redirect was written to, so restore targets the same
    /// service even if the system default changed in between.
    static let kDNSServiceKey = DNSRedirectOwner.tun.serviceKey

    /// The TUN gateway to use as the system resolver: the address the interface holds,
    /// else the first host of the config prefix, else mihomo's default fake-ip gateway.
    func tunnelDNSAddress() -> String {
        let addrs = (configs["tun"] as? [String: Any])?["inet4-address"] as? [String] ?? []
        // mihomo ignores `tun.inet4-address`, so the config prefix and the interface's real
        // address can diverge. Prefer the observed address.
        let observed = NetScanner.mihomoTunInterfaceSync()
            .flatMap { name in NetScanner.interfaces().first(where: { $0.id == name })?.ipv4 } ?? []
        return TUNDNSAddress.gateway(observed: observed, fromInet4Addresses: addrs)
    }

    /// Redirect system DNS into the tunnel (idempotent).
    ///
    /// 本函数只负责写入前提的守卫，全部通过后才把记账与写入交给 `TunnelDNSLedger`
    /// （`.tun` 属主）。
    func enableTunnelDNS() async {
        // Assert this AT THE WRITE POINT, not just at callers: the fake-ip gateway only
        // answers while the tunnel interface exists, and upstream gates can race. A redirect
        // written without the interface is a whole-system DNS blackhole.
        guard await NetScanner.mihomoTunInterface() != nil else {
            logKernel("TUN DNS 重定向跳过：fake-ip 网关接口不存在（此时写入 198.18.0.1 即全网解析黑洞），待接口就绪后由对账重试")
            return
        }
        let gateway = tunnelDNSAddress()
        guard TUNDNSAddress.firstHostAddress(inPrefix: gateway) != nil else {
            logKernel("TUN DNS 重定向跳过：网关地址 \(gateway) 不是合法主机地址，拒绝写入")
            return
        }
        // mihomo must actually be serving DNS: with `dns.enable: false` every lookup into the
        // tunnel returns SERVFAIL, which is worse than leaving the user's resolver in place.
        // Read config.yaml, not `/configs`, because the API does not return the dns block.
        let dnsBlock = (engine.readConfigFile()?["dns"] as? [String: Any]) ?? [:]
        let dnsEnabled = (dnsBlock["enable"] as? Bool) ?? false
        // The address must be routed into our tunnel. What separates a working redirect from
        // a blackhole is the route, not the host bits: with TUN up both .0 and .1 answer.
        let tunnelName = NetScanner.mihomoTunInterfaceSync()
        let routed = NetScanner.routedInterface(for: gateway)
        guard TUNDNSAddress.shouldRedirectSystemDNS(dnsEnabled: dnsEnabled,
                                                    interfacePresent: true,
                                                    gateway: gateway,
                                                    routedInterface: routed,
                                                    tunnel: tunnelName) else {
            logKernel("TUN DNS 重定向跳过：config.yaml 的 dns.enable=\(dnsEnabled ? "true" : "false")、"
                      + "网关 \(gateway) 实际出口 \(routed ?? "无路由")/隧道 \(tunnelName ?? "未找到")；"
                      + "此时写入会让全部解析进入无法应答的隧道，保持系统原 DNS 不变，待条件满足后由对账重试")
            return
        }
        // 数据面探针已判定不健康时不写重定向：路由正确不代表 fd 还能收发包。
        // 必须与 `sweepOrphanedTunnelDNS` 看同一份证据，否则一边清掉一边写回，每拍互相拆台。
        // 不用 `!allHealthy`：窗口为空（刚启动/刚 reset）时它也为真，会误拦健康的开启流程。
        if tunDataPlaneHealth.consecutiveFailures >= tunDataPlaneHealth.threshold {
            logKernel("TUN DNS 重定向跳过：数据面探针判定不健康（窗口失败 "
                      + "\(tunDataPlaneHealth.consecutiveFailures)/\(tunDataPlaneHealth.threshold)），"
                      + "此时写入 198.18.x 等于把全系统解析指进不应答的隧道；待探针恢复后由对账补写")
            return
        }
        // Ledger 先落 pending 记录（服务 + 原 DNS 快照），再写系统 DNS，成功才转 committed，
        // 失败立即删账。pending 必须在写入**之前**落盘，进程中途被杀时下次启动才能还原。
        // 要 pin 住写入时的网络服务：默认服务会在 enable/restore 之间漂移。
        let service = await EngineControl.defaultNetworkService()
        let ok = await TunnelDNSLedger.redirect(owner: .tun,
                                                servers: [gateway],
                                                service: service,
                                                log: { self.logKernel($0) })
        if !ok {
            logKernel("TUN DNS 重定向未完成（读取原 DNS 失败或写入失败），保持原状态待下次巡检重试")
        }
    }

    /// Restore the system DNS saved before TUN took over (no-op if never overridden).
    /// Idempotent. 按 pin 的服务还原快照，**只在写成功后清账**，失败保留记录待重试。
    func restoreTunnelDNS() async {
        await TunnelDNSLedger.restore(owner: .tun, log: { self.logKernel($0) })
    }

    private static var lastOrphanSweepAt: Date = .distantPast
    private static let orphanSweepMinInterval: TimeInterval = 30
    /// Sticky across passes: set when a sweep finds a fake-ip resolver it could
    /// not clear, so the throttle cannot silence a live blackhole.
    private static var dnsRepairNeeded = false

    /// Withdraw a TUN fake-ip resolver still in the system DNS while no healthy tunnel is
    /// up, **even without a ledger record**: a crash racing the write can leave the address
    /// with no bookkeeping, so the decision rests on observed system state.
    /// The scan is throttled because each pass forks `networksetup` per service.
    /// 共存隧道 UP 不自动豁免残留，必须证明该地址确实路由进对方隧道。
    /// 只清 `.tun` 属主的账，不动 `.proxy` 属主。
    func sweepOrphanedTunnelDNS() async {
        // 「接口在」不等于「数据面活着」：configd 重挂 utun100 后，接口表与路由表都正常，
        // mihomo 却握着失效 fd，指向 198.18.x 的系统 DNS 就是黑洞。
        // 不用 `!allHealthy`：窗口为空（刚启动/刚 reset）时它也为真，会误清健康的重定向。
        let dataPlaneUnhealthy = tunDataPlaneHealth.consecutiveFailures >= tunDataPlaneHealth.threshold
        // With the tunnel up the redirect is live and correct，除非数据面已判定不健康。
        guard !tunOn || dataPlaneUnhealthy else { return }
        // Identity-strict on purpose: a co-resident proxy's healthy 198.18 tunnel must not
        // suppress the sweep, because the resolver we wrote is still a blackhole when our own
        // tunnel is gone. 与 `enableTunnelDNS` 的数据面守卫看同一份证据，避免清掉又写回。
        let ownTunnel = await NetScanner.ownMihomoTunInterface()
        guard ownTunnel == nil || dataPlaneUnhealthy else { return }
        if ownTunnel != nil, dataPlaneUnhealthy {
            logKernel("TUN DNS 残留清理：自家隧道 \(ownTunnel ?? "?") 接口在但数据面探针判定不健康"
                      + "（窗口失败 \(tunDataPlaneHealth.consecutiveFailures)/\(tunDataPlaneHealth.threshold)），"
                      + "此时 198.18.x 解析器只是黑洞，一并清扫")
        }

        // A co-resident proxy may legitimately own the fake-ip range for its own resolver.
        // 记接口名而不是布尔：豁免必须逐地址取证，否则没有路由进对方隧道的残留会一直留着，
        // 用户把默认服务切过去的那一刻全网解析中断。
        let otherLiveTunnels = NetScanner.interfaces()
            .filter { $0.kind == .proxyTun && $0.isUp && $0.id != ownTunnel }
            .map(\.id)
        let otherTunnelIsUp = !otherLiveTunnels.isEmpty

        // fake-ip 残留只可能来自 `.tun` 属主；`.proxy` 写的是 127.0.0.1，不该被这里清账。
        let tunRecord = TunnelDNSLedger.record(for: .tun)
        let pinnedService = tunRecord?.service ?? ""
        let flagged = tunRecord != nil
        let pinned = !pinnedService.isEmpty

        // Throttle the scan, but never the fix: `dnsRepairNeeded` keeps the throttle open
        // until the residue is gone, so a failing write keeps retrying.
        let now = Date()
        guard flagged || Self.dnsRepairNeeded
                || now.timeIntervalSince(Self.lastOrphanSweepAt) >= Self.orphanSweepMinInterval else {
            return
        }
        Self.lastOrphanSweepAt = now

        // Sweep *every* service: a redirect written while Wi-Fi was primary outlives a switch
        // to Ethernet, so the pinned and default services are not enough.
        var services: [String] = []
        if pinned, !pinnedService.isEmpty { services.append(pinnedService) }
        let current = await EngineControl.defaultNetworkService()
        for name in await EngineControl.allNetworkServices() {
            if name == current { continue }
            if !services.contains(name) { services.append(name) }
        }
        if let current, !services.contains(current) { services.append(current) }
        guard !services.isEmpty else { return }

        // Decided once after the loop: an early success must not erase a later failure.
        var residueRemains = false

        for service in services {
            // nil = 读取失败：既不能当「无残留」（黑洞会留在系统里），也不能当「有残留」
            // （会在未知状态下改写 DNS）。跳过该服务，下一拍重试。
            guard let servers = await EngineControl.currentSystemDNS(service: service) else {
                logKernel("TUN DNS 残留清理：服务 \(service) 的 DNS 读取失败，本轮跳过（不当作干净，下拍重试）")
                continue
            }
            guard let stale = servers.first(where: { TUNDNSAddress.isFakeIPResolver($0) }) else { continue }
            // An address inside the fake-ip range is residue whoever wrote it: no user types
            // `198.18.x.x` by hand, and with no tunnel to serve it, it is a blackhole.
            let isDefaultService = (service == current)
            let hasProvenance = flagged || pinned
            // 只有残留**此刻确实被路由进某条活着的共存隧道**，才可能是对方内核的解析器；
            // 否则它就是个死地址，照清不误。
            let routedIface = otherTunnelIsUp ? NetScanner.routedInterface(for: stale) : nil
            let residueRoutedIntoOtherTunnel = otherTunnelIsUp
                && otherLiveTunnels.contains { TUNDNSAddress.routedInto(routedIface, tunnel: $0) }
            guard TUNDNSAddress.shouldSweepResidueOn(hasProvenance: hasProvenance,
                                                     isDefaultService: isDefaultService,
                                                     otherTunnelIsUp: otherTunnelIsUp,
                                                     residueRoutedIntoOtherTunnel: residueRoutedIntoOtherTunnel) else {
                logKernel("TUN DNS 残留清理：服务 \(service) 上的 \(stale) 确实被路由进共存隧道 "
                          + "\(routedIface ?? "?")，疑似其他内核所有，跳过")
                continue
            }

            residueRemains = true

            // Prefer the saved snapshot, else fall back to DHCP resolvers. 解码必须走 Ledger 的
            // codec：它会剔除快照里被污染的 fake-ip 地址，剔完为空则回到 "Empty"（DHCP）。
            let target = DNSLedgerCodec.sanitizedRestoreTarget(fromSnapshot: tunRecord?.snapshot ?? "")

            // The snapshot belongs to the service we pinned; applying it to another would copy one
            // interface's DNS onto a different one.
            let useSnapshot = pinned && service == pinnedService
            let ok = await EngineControl.applySystemDNS(useSnapshot ? target : ["Empty"], service: service)
            guard ok else {
                // `residueRemains` stays set, so a later success cannot mask this failure.
                logKernel("TUN DNS 残留清理写入失败：服务 \(service)（下次巡检重试）")
                continue
            }
            logKernel("TUN DNS 残留清理：服务 \(service) 上的 \(stale) 已回退（"
                      + (ownTunnel == nil ? "TUN 未开启" : "TUN 数据面不健康")
                      + "，该地址此刻必然黑洞）")
        }

        // The throttle stays exempt only while some service still carries residue.
        Self.dnsRepairNeeded = residueRemains

        // Clear the record only once the sweep has finished the job: after a failed write it
        // is the one clue to where the residue lives.
        // 只清 `.tun` 属主的账，清错属主会让代理模式的重定向变成无主状态。
        if flagged && !Self.dnsRepairNeeded {
            TunnelDNSLedger.clear(owner: .tun)
        }
    }

    /// Deep-merge config overrides into the running config via the engine (validate +
    /// rollback).
    ///
    /// Returns whether the kernel accepted the change. Callers that record side effects
    /// (coexistence provenance, fingerprints) must gate them on it.
    @discardableResult
    func patch(_ overrides: [String: Any]) async -> Bool {
        guard reachable else {
            showToast("内核未连接，无法修改配置", kind: .error)
            return false
        }

        let ok = await engine.patchConfig(overrides)
        if ok {
            await refreshConfigs()
            showToast("配置已更新", kind: .ok)
            return true
        } else {
            await api.probe(timeout: 0.5)
            if api.reachable {
                showToast("内核拒绝了该配置修改", kind: .error)
                // The UI already rendered the value the kernel refused, so resync from runtime truth.
                await refreshConfigs()
            } else {
                reachable = false
                showToast("内核已断开，配置写入失败", kind: .error)
            }
            return false
        }
    }

    /// Apply load-time-only settings that mihomo ignores on a runtime PATCH (geodata-*,
    /// unified-delay, keep-alive…): write them to config.yaml and reload as one
    /// transaction, see `patchPersistentTransactional`.
    ///
    /// Returns whether the disk file **and** the running kernel both took the change.
    /// Callers holding local edit state must revert it on `false`.
    @discardableResult
    func patchPersistent(_ rawOverrides: [String: Any]) async -> Bool {
        guard reachable else { showToast("内核未连接，无法修改配置", kind: .error); return false }

        // 访问控制 and 局域网网关 write the same fields.
        let (overrides, blocked, warnings) = reconcileAccessControlWithGateway(rawOverrides)
        for w in warnings { logKernel("访问控制：\(w)"); showToast(w, kind: .warn) }
        if !blocked.isEmpty {
            let what = blocked.joined(separator: "、")
            logKernel("访问控制：网关中枢运行中，拒绝写入 \(what)")
            showToast("网关中枢运行中，\(what) 不可更改；请先关闭网关", kind: .warn)
            // The row already rendered the write it never got, so resync to the kernel's values.
            await refreshConfigs()
            if overrides.isEmpty { return false }
        }

        let ok = await patchPersistentTransactional(overrides)
        // 成功提示只在这一层弹：级联调用方各有自己的收尾文案。
        if ok { showToast("配置已更新", kind: .ok) }
        return ok
    }

    /// 持久化事务的专用串行队列，**独立于 engine.isBusy**。
    ///
    /// 不能用 withEngineBusy 包事务：selectForApply 的网关级联在已持 isBusy 的 Task 内
    /// 调用本事务，会自拒。事务跨多个 await，交错时一笔的失败回滚会抹掉另一笔已成功的
    /// 写入。非结构化 Task 不继承取消，调用方被取消时事务仍会跑完。
    private static let configTransactions = ProviderOperationQueue()

    @discardableResult
    func patchPersistentTransactional(_ overrides: [String: Any]) async -> Bool {
        guard !overrides.isEmpty else { return true }
        return (try? await Self.configTransactions.run {
            await self.patchPersistentTransactionalBody(overrides)
        }) ?? false
    }

    /// Transactional core behind every persistent (config.yaml) write.
    ///
    /// 顺序是硬约束：先备份（读不到就**不写**，没有备份就没有回滚），重载或重启失败则
    /// 还原备份并返回 false。`secret` / `external-controller` 只能在进程启动时绑定，
    /// 需要重启内核。失败一律在这里弹错误 toast，调用方不要叠加第二条。
    /// 只由 `patchPersistentTransactional` 在串行队列内调用。
    @discardableResult
    private func patchPersistentTransactionalBody(_ overrides: [String: Any]) async -> Bool {
        guard !overrides.isEmpty else { return true }
        var overrides = overrides
        let newEgress = overrides["interface-name"] as? String
        if newEgress?.isEmpty == true, TunEgressRecord.userValue() != nil {
            // 「自动」要等 TUN 关闭后生效：隧道运行时没有固定出网口会形成回环。
            overrides["interface-name"] = engine.readConfigFile()?["interface-name"] as? String ?? ""
        }
        let path = engine.configFilePath
        guard let backup = try? String(contentsOfFile: path, encoding: .utf8) else {
            // 读不到就没有回滚能力。宁可拒绝写入，也不能把一份没法还原的文件改坏。
            logKernel("持久化写入取消：无法读取 \(path) 作为回滚备份")
            showToast("无法读取当前配置，已取消修改", kind: .error)
            return false
        }

        // 先在内存里合成候选，校验通过才落盘；校验与落盘必须共用同一个字符串。
        // 只有 `.invalid`（内容确实写坏了）才拒绝。`.unavailable`（离线 / geo 数据缺失）只记
        // 警告并照常写入：那是网络的错，拒绝会静默丢掉用户的修改。
        guard let candidate = engine.composedConfig(applying: overrides,
                                                    tunEnabled: tunOn,
                                                    tunDevice: pinnedTunDevice) else {
            logKernel("持久化写入取消：无法合成候选配置内容（读不到 \(path)）")
            showToast("无法读取当前配置，已取消修改", kind: .error)
            return false
        }

        switch await engine.validateConfig(candidate: candidate) {
        case .invalid(let err):
            logKernel("持久化写入取消：候选配置校验不通过（\(err)），磁盘未改动")
            showToast("配置无效，未写入：\(err)", kind: .error)
            await refreshConfigs()
            return false
        case .unavailable(let why):
            logKernel("候选配置校验无法完成（\(why)），按原样写入，重载时由内核再判定")
            if throttleAllows("config.validate.unavailable", interval: 300) {
                showToast("当前无法校验配置（离线或 geo 数据缺失），已按原样写入", kind: .warn)
            }
        case .valid:
            break
        }

        guard engine.writeConfigFile(candidate, writer: "patchPersistentTransactionalBody") else {
            logKernel("持久化写入失败：config.yaml 未写入成功，磁盘保持原样")
            showToast("配置写入失败，已保持原配置不变", kind: .error)
            return false
        }

        // The control-plane secret and listen address are bound once when the REST server
        // starts. A config reload never touches them, so a change needs a process restart.
        if overrides.keys.contains("external-controller") || overrides.keys.contains("secret") {
            await engine.restart(preferRoot: engine.isRoot)
            _ = await waitForKernelReady(maxAttempts: 8)
            await reconnect()
            guard reachable else {
                // 内核没起来就还原文件，让下一次启动还能用改动前的配置；不自动重试，避免循环。
                await restoreConfigSnapshot(backup, at: path)
                logKernel("持久化写入回滚：内核重启后未响应，已还原改动前的配置")
                showToast("内核重启后未响应，已回滚原配置", kind: .error)
                return false
            }
            // reconnect() 只重建流与控制器端点，不刷新 `configs`，所以重启后必须重读运行态。
            await refreshConfigs()
            noteConfigContentChanged()
            if let newEgress { TunEgressRecord.update(newEgress) }
            return true
        }

        do {
            try await reloadConfigExpectingTUNWindow(path)
            await refreshConfigs()
            noteConfigContentChanged()
            if let newEgress { TunEgressRecord.update(newEgress) }
            return true
        } catch {
            // 内核明确拒绝了这份配置，必须还原，否则下次启动读到的正是被拒绝的内容。
            await restoreConfigSnapshot(backup, at: path)
            logKernel("持久化写入回滚：内核拒绝重载（\(error.localizedDescription)）")
            showToast("更新失败，已回滚：\(error.localizedDescription)", kind: .error)
            // 运行态仍是旧配置，UI 按真值重同步。
            await refreshConfigs()
            return false
        }
    }

    /// Put a backed-up config.yaml back on disk (keeping its 0600 mode) and record the
    /// rollback in ConfigWriteAudit.
    func restoreConfigSnapshot(_ text: String, at path: String, writer: String = #function) async {
        if path == engine.configFilePath {
            if !engine.writeConfigFile(text, writer: "rollback:\(writer)") {
                logKernel("配置回滚写入失败：\(path)")
            }
            return
        }
        do {
            try text.write(toFile: path, atomically: true, encoding: .utf8)
            // atomic write 会重建文件并使用默认权限，必须补回 0600。
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: path)
        } catch {
            logKernel("配置回滚写入失败：\(error.localizedDescription)")
        }
    }

    /// 所有订阅写入/下载共用 busy + 配置事务队列；等待期间固定 profile 与内容快照。
    /// 不调用 selectForApply，避免把旧 profile 的 TUN/DNS/规则覆盖到运行配置。
    private func performProviderOperation(_ label: String,
        body: @escaping (_ profileID: String, _ runtime: String) async throws -> Void) async -> Bool {
        let expectedID = store.activeID
        guard !expectedID.isEmpty else { showToast("没有激活的配置", kind: .warn); return false }
        return await withCheckedContinuation { continuation in
            let started = withEngineBusy(label) {
                self.store.providerMutationInFlight = true
                defer { self.store.providerMutationInFlight = false }
                do {
                    try await Self.configTransactions.run {
                        guard self.store.activeID == expectedID,
                              let runtime = try? String(contentsOfFile: self.engine.configFilePath, encoding: .utf8) else {
                            throw ProviderOperationError.message("配置已切换或无法读取，请重新操作")
                        }
                        try await body(expectedID, runtime)
                    }
                    continuation.resume(returning: true)
                } catch {
                    // 不透传底层 URLSession/内核响应，错误里可能携带订阅凭据。
                    let text = (error as? ProviderOperationError)?.localizedDescription
                        ?? "订阅操作未完成，原配置已保留；请检查格式和网络后重试"
                    self.showToast(text, kind: .error)
                    continuation.resume(returning: false)
                }
            }
            if !started { continuation.resume(returning: false) }
        }
    }

    private func requireProviderSnapshot(_ id: String, runtime: String) throws {
        guard store.activeID == id,
              (try? String(contentsOfFile: engine.configFilePath, encoding: .utf8)) == runtime else {
            throw ProviderOperationError.message("操作期间配置已变化，已取消提交，请重试")
        }
    }

    /// 仅提交订阅与分组到 profile；原子回滚涉及的文件，并等待内核应用确认。
    /// extraWrite 用于本地节点/源索引，只有预检通过后才写；rollbackExtra 恢复它们。
    private func commitProviderConfiguration(_ next: String, previous: String, profileID: String,
        extraWrite: () throws -> Void = {}, rollbackExtra: () throws -> Void = {}) async throws {
        try requireProviderSnapshot(profileID, runtime: previous)
        let oldProfile = store.content(profileID)
        guard !oldProfile.isEmpty else { throw ProviderOperationError.message("无法读取所属配置，已取消修改") }
        let nextProfile = try ProviderDocument.synchronize(runtime: next, into: oldProfile)
        let oldMetadata = store.profiles.first { $0.id == profileID }
        let kernelWasReachable = reachable
        var attemptedRuntime = false
        var attemptedProfile = false
        var attemptedExtra = false
        var attemptedReload = false
        var expectedWritten = next
        try await ProviderCommit.run(write: {
            try requireProviderSnapshot(profileID, runtime: previous)
            guard store.content(profileID) == oldProfile else {
                throw ProviderOperationError.message("所属配置已被编辑，已取消提交")
            }
            attemptedExtra = true
            try extraWrite()
            attemptedRuntime = true
            guard engine.persistProviderConfiguration(next) else {
                throw ProviderOperationError.message("运行配置写入失败")
            }
            // 重载会重读文件，所以要写回 TUN 的 enable/device。此补丁绝不同步进 profile，
            // 并计入本事务回滚快照。
            let tunPersisted = persistTunStateForReload()
            expectedWritten = (try? String(contentsOfFile: engine.configFilePath, encoding: .utf8)) ?? next
            guard tunPersisted else { throw ProviderOperationError.message("无法保留运行中隧道状态，已取消重载") }
            attemptedProfile = true
            try store.writeProviderProfile(profileID, text: nextProfile)
        }, validate: {
            // 只拒绝确证的配置错误：离线/geo 数据缺失时 `-t` 也会失败，不能因此回滚用户的修改。
            let verdict = await engine.validateConfig()
            if let err = verdict.message {
                if verdict.isEnvironmentFailure {
                    logKernel("订阅写入：配置校验无法完成（\(err)），由内核重载判定")
                } else {
                    throw ProviderOperationError.message("订阅修改后的配置校验失败：\(err)，已回滚")
                }
            }
            try requireProviderSnapshot(profileID, runtime: expectedWritten)
        }, apply: {
            if kernelWasReachable {
                attemptedReload = true
                try await reloadConfigExpectingTUNWindow(engine.configFilePath)
            }
            guard store.finishProviderProfile(profileID, text: nextProfile, applied: kernelWasReachable) else {
                throw ProviderOperationError.message("订阅配置索引保存失败")
            }
        }, rollback: {
            var rollbackFailed = false
            var runtimeRestored = true
            if attemptedRuntime {
                // 写入后的权限/读回失败也算“已尝试”，不能漏掉半成功写盘。
                let live = try? String(contentsOfFile: engine.configFilePath, encoding: .utf8)
                if live == expectedWritten {
                    runtimeRestored = engine.persistProviderConfiguration(previous)
                } else if live != previous { runtimeRestored = false }
                rollbackFailed = !runtimeRestored
            }
            if attemptedProfile {
                let live = store.content(profileID)
                if live == nextProfile {
                    do { try store.writeProviderProfile(profileID, text: oldProfile) }
                    catch { rollbackFailed = true }
                } else if live != oldProfile { rollbackFailed = true }
            }
            if attemptedExtra {
                do { try rollbackExtra() }
                catch { rollbackFailed = true; runtimeRestored = false }
            }
            // 同期导入的其他 profile 不属于本事务，绝不能用旧数组抹掉。
            if let oldMetadata, let i = store.profiles.firstIndex(where: { $0.id == profileID }) {
                store.profiles[i] = oldMetadata
            }
            if !store.save() { rollbackFailed = true }
            // 元数据恢复失败不能阻止内核回到已还原的运行配置/节点。
            if attemptedReload && runtimeRestored {
                do { try await reloadConfigExpectingTUNWindow(engine.configFilePath) }
                catch { rollbackFailed = true }
            }
            noteConfigContentChanged()
            if rollbackFailed { throw ProviderOperationError.message("回滚未完成") }
        })
        store.noteProviderSourcesChanged()
        noteConfigContentChanged()
        if kernelWasReachable { await refreshProxies() }
    }

    @discardableResult
    func saveProxyProviders(_ providers: [(name: String, url: String)],
                            memberships: [String: Set<String>] = [:],
                            renamed: [String: String] = [:]) async -> Bool {
        let expectedRuntime = try? String(contentsOfFile: engine.configFilePath, encoding: .utf8)
        let ok = await performProviderOperation("正在保存订阅…") { id, runtime in
            guard expectedRuntime == runtime else {
                throw ProviderOperationError.message("等待期间配置已变化，请重新打开订阅编辑")
            }
            let next = try ProviderDocument.rewrite(runtime, providers: providers,
                                                    memberships: memberships, renamed: renamed)
            let retained = Set(providers.map(\.name))
            let removed = self.store.providerSourceStore.records.filter {
                $0.profileID == id && !retained.contains($0.name)
            }
            let snapshots = try removed.map { try self.store.providerSourceStore.snapshot(profileID: id, name: $0.name) }
            try await self.commitProviderConfiguration(next, previous: runtime, profileID: id,
                extraWrite: {
                    for record in removed { try self.store.providerSourceStore.remove(profileID: id, name: record.name) }
                }, rollbackExtra: {
                    for snapshot in snapshots { try self.store.providerSourceStore.restore(snapshot: snapshot) }
                })
        }
        if ok { showToast(reachable ? "订阅已保存并应用" : "订阅已保存，内核启动后生效", kind: .ok) }
        return ok
    }

    // MARK: - 端口转发（入站 listeners）

    /// 读当前配置里的 `listeners:` 块；解析口径全在 `InboundListenerStore`。
    func inboundListeners() -> [InboundListener] {
        guard let text = try? String(contentsOfFile: engine.configFilePath, encoding: .utf8) else { return [] }
        return InboundListenerStore.parse(from: text)
    }

    /// 每个 proxy-provider（订阅）被多少个策略组的 `use:` 引用；解析口径在 `ProviderUsage`。
    func providerUsageCounts() -> [String: Int] {
        guard let text = try? String(contentsOfFile: engine.configFilePath, encoding: .utf8) else { return [:] }
        return ProviderUsage.groupReferences(in: text)
    }

    /// 已被其它功能占用的端口 → 可读原因。`mihomo -t` 查不出端口冲突，它只校验配置语义。
    func reservedInboundPorts() -> [Int: String] {
        var map: [Int: String] = [:]
        let cfg = engine.readConfigFile() ?? [:]
        func add(_ key: String, _ label: String) {
            if let n = cfg[key] as? Int ?? (cfg[key] as? String).flatMap({ Int($0) }), n > 0 {
                map[n] = label
            }
        }
        add("mixed-port", "混合端口")
        add("socks-port", "SOCKS 端口")
        add("port", "HTTP 端口")
        add("redir-port", "Redir 端口")
        add("tproxy-port", "TProxy 端口")
        if let ctrl = cfg["external-controller"] as? String,
           let port = Int(ctrl.split(separator: ":").last ?? ""), port > 0 {
            map[port] = "内核控制端口"
        }
        return map
    }

    /// 端口被哪个进程监听。查不到返回 nil。
    nonisolated static func portOwnerDescription(_ port: Int) -> String? {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/sbin/lsof")
        proc.arguments = ["-nP", "-iTCP:\(port)", "-sTCP:LISTEN", "-F", "cn"]
        let pipe = Pipe()
        proc.standardOutput = pipe
        proc.standardError = FileHandle.nullDevice
        do { try proc.run() } catch { return nil }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        proc.waitUntilExit()
        let text = String(data: data, encoding: .utf8) ?? ""
        let command = text.split(separator: "\n")
            .first { $0.hasPrefix("c") }
            .map { String($0.dropFirst()) }
        return command
    }

    /// 写 `listeners:` 块并热重载；任一步失败回滚。这个块决定哪些端口对网络开放，
    /// 写坏了是安全问题。
    ///
    /// 用完成回调而不是 async 返回值：`withEngineBusy` 是 fire-and-forget，拿不到 body 的
    /// 返回值。抢锁失败时补一次 `onFinished(false)`，避免界面停在「保存中」。
    func saveInboundListeners(_ listeners: [InboundListener], onFinished: ((Bool) -> Void)? = nil) {
        let path = engine.configFilePath
        guard let current = try? String(contentsOfFile: path, encoding: .utf8) else {
            showToast("读取配置失败，未保存", kind: .error)
            onFinished?(false)
            return
        }
        guard let next = InboundListenerStore.replaceBlock(in: current, with: listeners) else {
            showToast("配置里的 listeners 写法无法安全修改（内联数组或重复块），请先在 YAML 里改成块状写法", kind: .error)
            onFinished?(false)
            return
        }
        guard next != current else { onFinished?(true); return }   // 无变化：不写盘、不重载

        let started = withEngineBusy("正在应用端口转发…") {
            let ok = await self.commitInboundListeners(next, backup: current, path: path,
                                                       isEmpty: listeners.isEmpty)
            onFinished?(ok)
        }
        if !started { onFinished?(false) }
    }

    private func commitInboundListeners(_ next: String, backup: String, path: String,
                                        isEmpty: Bool) async -> Bool {
        // 只能走 EngineControl 写盘：atomic + 0600 + ConfigWriteAudit 留痕。
        guard engine.writeConfigFile(next, writer: "commitInboundListeners") else {
            showToast("保存失败：无法写入配置文件", kind: .error)
            return false
        }

        persistTunStateForReload()
        switch await engine.validateConfig() {
        case .invalid(let err):
            await restoreConfigSnapshot(backup, at: path)
            noteConfigContentChanged()
            showToast("转发配置无效，已回滚：\(err)", kind: .error)
            return false
        case .unavailable(let why):
            logKernel("端口转发：配置校验无法完成（\(why)），继续由内核重载判定")
        case .valid:
            break
        }
        do {
            try await reloadConfigExpectingTUNWindow(path)
            await refreshConfigs()
            noteConfigContentChanged()
            showToast(isEmpty ? "端口转发已清空" : "端口转发已保存并重载", kind: .ok)
            return true
        } catch {
            await restoreConfigSnapshot(backup, at: path)
            noteConfigContentChanged()
            showToast("重载失败，已回滚：\(error.localizedDescription)", kind: .error)
            return false
        }
    }

    func stopEngine() async {
        logKernel("正在停止核心...")
        proxyAutoRestore.userDecided()
        cancelTUNDataPlaneProbe(resetHealth: true)
        // Snapshot residual state before stopKernel clears ownership flags. Reloads may have
        // written tun.enable=true to disk, so force it off, or the next ensureRunning could
        // bring TUN up by itself.
        let hadTun = tunOn
        await engine.stopKernel()
        reachable = false
        tunOn = false
        engine.forceTUNDisabled()
        // 系统级 IP 转发（sysctl）不随内核退出，必须主动清理。
        if gatewayModeOn {
            _ = await engine.setGatewayMode(enabled: false)
            await closeGatewayConfig()
        }
        gatewayModeOn = false
        // An explicit stop: a later TUN enable must not silently resurrect Gateway.
        gatewayPendingTunRestore = false
        gatewayDevices.removeAll(keepingCapacity: false)
        await restoreTunnelDNS()
        if systemProxyOn {
            let port = proxyPort
            _ = await engine.setSystemProxy(enabled: false, port: port)
            systemProxyOn = false
        }
        // stopKernel 不碰 Helper 的路由状态，不撤的话旧版本留下的静态路由会指着已经
        // 消失的 utun。
        await withdrawLegacyStaticRoutesIfNeeded()
        // killall may leave a downed 198.18 utun whose supplemental DNS resolver still pins the
        // fake-ip gateway. Do not put `await` on the RHS of `||`: Swift autoclosures don't
        // support it.
        var residualVisible = NetScanner.hasDownedMihomoTun()
        if !residualVisible && hadTun {
            residualVisible = await NetScanner.mihomoTunInterface() != nil
        }
        if residualVisible {
            logKernel("停核后检测到 TUN 残留，请求特权服务物理清理...")
            let ok = await XPCManager.shared.callCleanupTUNResidual()
            if ok != true {
                logKernel("停核后 TUN 物理清理: 特权服务未完成或不可达")
            }
        }
        logKernel("核心已停止")
        showToast("核心已停止", kind: .ok)
    }

    func toggleEngine() {
        let want = !reachable
        withEngineBusy {
            if want {
                self.logKernel("正在请求启动核心...")
                self.showToast("正在启动核心...")
                await self.engine.ensureRunningAsync()

                if await self.waitForKernelReady(maxAttempts: 6) {
                    self.logKernel("核心启动成功")
                    await self.reconnect()
                    return
                }

                // Not reachable after retries: surface the real reason.
                let verdict = await self.engine.validateConfig()
                if let cfgErr = verdict.message, verdict.isEnvironmentFailure {
                    // 离线/geo 数据缺失也会让 `-t` 失败，这时不能报「配置错误」。
                    self.logKernel("配置校验无法完成（\(cfgErr)）——核心未响应与配置内容无关，请检查内核/权限/网络")
                    self.showToast("核心启动失败：无法校验配置（\(cfgErr)）", kind: .error)
                } else if let cfgErr = verdict.message {
                    self.logKernel("配置错误，核心无法启动：\(cfgErr)")
                    self.showToast("配置错误：\(cfgErr)", kind: .error)
                } else {
                    self.logKernel("错误：核心未响应（启动超时或权限不足）")
                    self.showToast("核心启动失败，请检查内核与权限", kind: .error)
                }
            } else {
                await self.stopEngine()
            }
        }
    }

    func setMode(_ m: String) {
        let previous = mode
        mode = m
        Task {
            do {
                try await api.patchConfig(["mode": m])
            } catch {
                // 仅当 mode 仍是本次写入值时回滚，避免覆盖期间更新的状态。
                if mode == m { mode = previous }
                logKernel("模式切换失败：\(error.localizedDescription)")
                showToast("模式切换失败：\(error.localizedDescription)", kind: .error)
                return
            }
            // Existing connections keep the old route, so close them to re-dial through the new one.
            if closeOnSwitch {
                try? await api.closeAllConnections()
            }
            await refreshProxies()
            showToast("已切换至\(modeLabel(m))模式", kind: .ok)
        }
    }

    // Read-only: mihomo does NOT expose rules in /configs nor accept rule edits via PATCH.
    // They come from /rules, and editing goes through the profile YAML.
    func refreshRules() async {
        if let r = try? await api.fetchRules(), rules != r.rules { rules = r.rules }
    }

    // MARK: - 隔离的本地订阅转换与刷新

    /// 使用当前运行配置中的源（不是旧 profile）；全部预检在下载/写节点之前完成。
    @discardableResult
    func convertProviderToLocalFile(name: String, sourceURL: String? = nil) async -> Bool {
        let ok = await performProviderOperation("正在转换本地订阅…") { id, runtime in
            guard ProviderRewrite.canConvertToFile(runtime, name: name) else {
                throw ProviderOperationError.message("该订阅使用无法安全改写的模板/内联定义，请先在配置编辑器展开；未下载或写入节点")
            }
            let sources = self.store.providerSourceStore
            let url = sourceURL ?? ProviderRewrite.httpURL(runtime, name: name)
                ?? sources.source(profileID: id, name: name)?.url
            guard let url, let parsed = URL(string: url),
                  ["https", "http"].contains(parsed.scheme?.lowercased() ?? ""), parsed.host != nil else {
                throw ProviderOperationError.message("缺少可用的订阅源，请先重新绑定远程地址")
            }
            let path = sources.relativePath(profileID: id, name: name)
            guard let next = ProviderRewrite.convertToFile(runtime, name: name, filePath: path)?.yaml else {
                throw ProviderOperationError.message("订阅无法安全转换，未修改配置")
            }
            // 连 profile 同步能力也预检，避免下载完才发现不支持。
            _ = try ProviderDocument.synchronize(runtime: next, into: self.store.content(id))
            let payload: RawPayload
            switch await self.store.fetchPayload(url) {
            case .success(let value):
                payload = value
            case .failure(let failure):
                throw ProviderOperationError.message(
                    ImportDiagnostics.fetchFailure(failure).headline + "，未修改原节点"
                )
            }
            let sniff = SubscriptionSniff.detect(payload.text)
            guard sniff.kind == .shareLinks else {
                throw ProviderOperationError.message(
                    Self.conversionRefusal(for: sniff) + "，未修改原节点"
                )
            }
            let rendered = NodeSubscription.renderProviderFile(payload.text)
            guard let nodes = rendered.yaml, rendered.nodeCount > 0 else {
                throw ProviderOperationError.message("订阅未解析出可用节点，未修改原节点")
            }
            try self.requireProviderSnapshot(id, runtime: runtime)
            let snapshot = try sources.snapshot(profileID: id, name: name)
            try await self.commitProviderConfiguration(next, previous: runtime, profileID: id,
                extraWrite: { try sources.save(profileID: id, name: name, url: url, nodes: nodes) },
                rollbackExtra: { try sources.restore(snapshot: snapshot) })
        }
        if ok { showToast(reachable ? "本地订阅已转换并应用" : "本地订阅已保存，内核启动后生效", kind: .ok) }
        return ok
    }

    /// 「转为本地订阅」被拒时的中文原因。
    private static func conversionRefusal(for sniff: SubscriptionSniff.Result) -> String {
        switch sniff.kind {
        case .mihomoYAML:
            return "这是标准 YAML 订阅，内核可直接刷新，无需转换"
        case .htmlPage:
            return "订阅地址返回的是网页（可能需要 token 或已登录），不是节点列表"
        case .singboxJSON:
            return "这是 sing-box 配置，请到机场后台切换到 Clash / mihomo 格式"
        case .surgeLike:
            return "这是 Surge / Quantumult X 格式，请到机场后台切换到 Clash / mihomo 格式"
        case .shareLinks:
            return "节点链接列表无法解析出可用节点"
        case .unknownText, .empty:
            return "订阅内容无法识别（\(sniff.reason)）"
        }
    }

    /// 单条与全部刷新共享入口。只更新节点，不调用结构保存、不重写策略组。
    /// 失败原因写进 `providerIssues` 并出现在 toast 里。
    @discardableResult
    func refreshProviderNodes(names requested: [String]? = nil, localOnly: Bool = false) async -> Bool {
        var success = 0, failed = 0, pending = 0
        providerIssues = [:]
        let ok = await performProviderOperation("正在刷新订阅节点…") { id, runtime in
            let entries = ProviderConfiguration.entries(in: runtime)
            let names = requested ?? entries.filter { !localOnly || $0.type.lowercased() == "file" }.map(\.name)
            guard !names.isEmpty else { throw ProviderOperationError.message("当前配置没有可刷新的订阅") }
            for name in names {
                try self.requireProviderSnapshot(id, runtime: runtime)
                guard let entry = entries.first(where: { $0.name == name }) else {
                    failed += 1
                    self.providerIssues[name] = "配置里找不到这条订阅（可能已被删除）"
                    continue
                }
                if entry.type.lowercased() == "file" {
                    let sources = self.store.providerSourceStore
                    // 只允许更新本配置拥有的路径；旧 global 源/用户自己的 file 不自动认领。
                    guard let record = sources.source(profileID: id, name: name),
                          record.path == entry.path else {
                        failed += 1
                        self.providerIssues[name] = "本地订阅文件不属于本配置，未自动认领"
                        continue
                    }
                    let payload: RawPayload
                    switch await self.store.fetchPayload(record.url) {
                    case .success(let value):
                        payload = value
                    case .failure(let failure):
                        failed += 1
                        self.providerIssues[name] = ImportDiagnostics.fetchFailure(failure).headline
                        continue
                    }
                    let sniff = SubscriptionSniff.detect(payload.text)
                    guard sniff.kind == .shareLinks else {
                        failed += 1
                        self.providerIssues[name] = "内容不是节点链接列表（\(sniff.reason)）"
                        continue
                    }
                    let rendered = NodeSubscription.renderProviderFile(payload.text)
                    guard let nodes = rendered.yaml, rendered.nodeCount > 0 else {
                        failed += 1
                        let detail = rendered.skipped.first.map { "：\($0)" } ?? ""
                        self.providerIssues[name] = "没有解析出可用节点\(detail)"
                        continue
                    }
                    try self.requireProviderSnapshot(id, runtime: runtime)
                    let snapshot = try sources.snapshot(profileID: id, name: name)
                    do {
                        try sources.updateNodes(profileID: id, name: name, nodes: nodes)
                        if self.reachable {
                            try await self.api.updateProvider(name)
                            success += 1
                        } else { pending += 1 }
                    } catch {
                        self.providerIssues[name] = ImportDiagnostics.translateKernel(error.localizedDescription).headline
                        do {
                            try sources.restore(snapshot: snapshot)
                            if self.reachable { try await self.api.updateProvider(name) }
                        } catch {
                            throw ProviderOperationError.message("节点刷新失败，回滚未获得完整确认，请检查后重试")
                        }
                        failed += 1
                    }
                } else if entry.type.lowercased() == "http" {
                    guard self.reachable else {
                        failed += 1
                        self.providerIssues[name] = "内核未运行，无法刷新远程订阅"
                        continue
                    }
                    do {
                        try await self.api.updateProvider(name)
                        success += 1
                    } catch {
                        failed += 1
                        self.providerIssues[name] = ImportDiagnostics.translateKernel(error.localizedDescription).headline
                    }
                } else {
                    failed += 1
                    self.providerIssues[name] = "不支持的订阅类型「\(entry.type)」"
                }
            }
            self.store.noteProviderSourcesChanged()
            self.noteConfigContentChanged()
            if self.reachable { await self.refreshProxies() }
        }
        if ok {
            var text = "刷新完成：成功 \(success)，待内核加载 \(pending)，失败 \(failed)"
            if failed > 0, let reason = providerIssues.values.first {
                text += "（\(reason.prefix(60))）"
            }
            showToast(text, kind: failed > 0 || pending > 0 ? .warn : .ok)
        }
        return ok && failed == 0
    }

    func refreshLocalProviders(name: String? = nil) async {
        _ = await refreshProviderNodes(names: name.map { [$0] }, localOnly: true)
    }
}


// MARK: - MCP privileged wrappers (P2)
//
// MCP tools live in AppModel+MCP.swift; these wrappers expose the file-private
// TUN/gateway self-heal implementations above to them.
extension AppModel {
    func mcpApplyGatewayMode(_ want: Bool) async { await applyGatewayMode(want) }
    func mcpHealDetachedTUN(reason: String) async { await healDetachedTUN(reason: reason) }
    func mcpRecoverTUNDataPlane(gateway: String) async { await performTUNDataPlaneRecovery(gateway: gateway) }
    func mcpVerifyTUNPublicEgress() async -> Bool { await verifyTUNPublicEgress() }
}
