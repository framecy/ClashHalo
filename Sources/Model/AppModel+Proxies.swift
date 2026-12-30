import Foundation

// MARK: - AppModel · Proxies
// Proxy groups, nodes, selection and latency testing.

extension AppModel {
    /// Parse the order of proxy-groups from the active profile's YAML text.
    ///
    /// 口径统一到 `ProviderUsage.groupNames(in:)`（同一套行扫描）：这里原先自带一份
    /// 正则，规则表单的存在性校验又需要同一份「组名从哪来」的理解，两份实现迟早会漂。
    /// 顺带的差异是现在会剥掉行尾注释——旧正则会把 `# 备注` 一起当成组名的一部分。
    private func parseProxyGroupsOrder(from yaml: String) -> [String] {
        ProviderUsage.groupNames(in: yaml)
    }

    func refreshProxies() async {
        guard reachable else {
            proxiesLoading = false
            proxiesError = "内核未连接"
            return
        }
        proxiesLoading = true
        defer { proxiesLoading = false }

        let p: ProxiesPayload
        do {
            p = try await api.fetchProxies()
            proxiesError = nil
        } catch {
            proxiesError = error.localizedDescription
            logKernel("代理列表刷新失败：\(error.localizedDescription)")
            return
        }

        var gs: [ProxyGroup] = []
        var ns: [String: Node] = [:]
        var n2p: [String: String] = [:]  // nodeName -> providerName

        for (name, e) in p.proxies {
            if let all = e.all {
                gs.append(ProxyGroup(id: name, name: name, type: e.type, now: e.now ?? "", all: all))
            } else {
                let delay = e.history?.last?.delay ?? 0
                ns[name] = Node(id: name, name: name, type: e.type, delay: delay)
            }
        }

        // Also merge proxy-provider nodes (these are NOT in /proxies but in /providers/proxies)
        if let providers = try? await api.fetchProviders() {
            for (provName, prov) in providers.providers {
                // Skip built-in "default" and rule providers
                guard prov.vehicleType != "Compatible", let proxies = prov.proxies else { continue }
                for e in proxies {
                    let name = e.name
                    // Skip if already registered as a proxy group or built-in
                    if gs.contains(where: { $0.id == name }) { continue }
                    if ["DIRECT", "REJECT", "REJECT-DROP", "PASS"].contains(name) { continue }
                    let delay = e.history?.last?.delay ?? 0
                    ns[name] = Node(id: name, name: name, type: e.type, delay: delay)
                    n2p[name] = provName
                }
            }
        }

        // Preserve only the historical "last known" value for nodes the kernel
        // currently reports as 0. The current state becomes untested: a stale
        // green delay must not survive a refresh after the node went down.
        for (k, v) in nodes where ns[k]?.delay == 0 {
            ns[k]?.delayState.lastKnownDelay = v.delayState.lastKnownDelay
            ns[k]?.delayState.lastTestedAt = v.delayState.lastTestedAt
        }

        // TS-3：重建后对 peer-only Tailscale 节点重新分类（与 test() 同一判据）。
        // 无 exit node 时它们没有公网出口，URL 测试必红；旧实现每次 refresh 都把
        // -2 哨兵抹回 0，界面重新显示「未测试」，下一轮测试又把它们打红。
        let exitNode = ""   // v1.6.0: 内置 Tailnet 已移除，App 侧不再有出口节点配置
        for (name, node) in ns
        where !TailscaleLatency.usesPublicURLTest(nodeType: node.type, exitNode: exitNode) {
            ns[name]?.delay = TailscaleLatency.peerOnlySentinel
        }

        // Store provider mapping for use by the test engine
        nodeToProvider = n2p

        // Retrieve order from current active profile configuration file
        let yaml = store.content(store.activeID)
        let order = parseProxyGroupsOrder(from: yaml)

        // Update only if changed to avoid unnecessary SwiftUI re-evaluations (RSS optimization)
        let sortedGroups = gs.sorted { a, b in
            let idxA = order.firstIndex(of: a.name) ?? 999
            let idxB = order.firstIndex(of: b.name) ?? 999
            if idxA != idxB {
                return idxA < idxB
            }
            if a.name == "GLOBAL" { return false }
            if b.name == "GLOBAL" { return true }
            return a.name < b.name
        }

        if sortedGroups != groups { groups = sortedGroups }
        if ns != nodes { nodes = ns }
    }

    /// 规则的「目标」在配置里真实可用的名字集合：策略组 + 节点 + 内置策略 + config.yaml 里的组。
    ///
    /// 用途：规则表单保存前的存在性校验（`ValidationService.validate(node:knownTargets:)`）。
    /// 注意目标既可以是策略组名，也可以是节点名（mihomo 允许规则直接指向节点），所以
    /// `nodes` 必须一并算进去，否则会误伤这类规则。
    ///
    /// **为什么要读 config.yaml**：内核 `/proxies` 只反映**运行中**的配置。手改配置新增了
    /// 策略组、还没 reload 时，新组不在 `/proxies` 里——只信内核的话，编辑那条刚手写的
    /// 规则会被误判成「目标已失效」。规则最终写进的就是这份 config.yaml，它的组名也算数。
    ///
    /// **代价与调用约定**：会读一次盘（当前 ~34 KB）。只在**打开规则弹窗那一刻**调用并
    /// 把结果存成快照，不要放进 `body` / sheet 闭包里反复求值。
    ///
    /// 拿不到任何一组名字（内核没起来 + 配置文件读不到）时返回空集合，调用方据此跳过校验
    /// ——绝不能把「没有数据」当成「所有目标都不存在」。
    var ruleTargetNames: Set<String> {
        var names = Set(groups.map { $0.name })
        names.formUnion(nodes.keys)
        let path = engine.configFilePath
        if !path.isEmpty, let yaml = try? String(contentsOfFile: path, encoding: .utf8) {
            names.formUnion(ProviderUsage.groupNames(in: yaml))
        }
        guard !names.isEmpty else { return [] }
        names.formUnion(["DIRECT", "REJECT", "REJECT-DROP", "PASS"])
        return names
    }

    func select(group: String, name: String) {
        // optimistic
        let previous = groups.first(where: { $0.id == group })?.now
        if let i = groups.firstIndex(where: { $0.id == group }) { groups[i].now = name }
        Task {
            do {
                try await api.selectProxy(group: group, name: name)
                // Optionally drop existing connections so live traffic re-dials through
                // the freshly selected node instead of sticking to the old one.
                if closeOnSwitch { try? await api.closeAllConnections() }
            } catch {
                if let previous, let i = groups.firstIndex(where: { $0.id == group }) {
                    groups[i].now = previous
                }
                showToast("切换节点失败：\(error.localizedDescription)", kind: .error)
                logKernel("切换节点失败 \(group) → \(name)：\(error.localizedDescription)")
            }
            await refreshProxies()
        }
    }

    func testGroup(_ group: ProxyGroup) {
        let targets = group.all.filter { nodes[$0] != nil }
        test(names: targets)
    }

    func testAll() {
        test(names: Array(nodes.keys))
    }

    func testNode(_ name: String) {
        test(names: [name])
    }

    /// Optional smart selection: pick the lowest measured delay in every
    /// selectable group. Never runs automatically; the user opts in from the
    /// proxies toolbar after a delay test.
    func selectFastestInAllGroups() {
        var changed = 0
        for group in groups where group.selectable {
            let candidates = group.all.compactMap { nodes[$0] }
                .filter { $0.delayState.isAvailable && $0.delay > 0 }
            guard let best = candidates.min(by: { $0.delay < $1.delay }),
                  best.name != group.now else { continue }
            select(group: group.id, name: best.name)
            changed += 1
        }
        if changed == 0 { showToast("没有可用的测速结果，先测速再选最快", kind: .warn) }
        else { showToast("已为 \(changed) 个策略组选择最快节点", kind: .ok) }
    }

    private func test(names: [String]) {
        guard !names.isEmpty else { return }
        testing.formUnion(names)

        // Partition: direct proxies vs proxy-provider nodes
        var directNames: [String] = []
        var providerNames: [String] = []   // unique provider names to healthcheck
        var providerNodeNames: [String] = [] // which node names belong to providers

        // Peer-only tailscale outbounds have no public egress: a URL delay test
        // fails without falling back to direct, painting the chip red forever.
        // Mark them with the peer-only sentinel and keep them out of the public
        // probe set. Exit-node tailscale still takes the regular URL test.
        let exitNode = ""   // v1.6.0: 内置 Tailnet 已移除，App 侧不再有出口节点配置
        var peerOnly: [String] = []

        for name in names {
            if let node = nodes[name],
               !TailscaleLatency.usesPublicURLTest(nodeType: node.type, exitNode: exitNode) {
                peerOnly.append(name)
                continue
            }
            if let prov = nodeToProvider[name] {
                providerNodeNames.append(name)
                if !providerNames.contains(prov) { providerNames.append(prov) }
            } else {
                directNames.append(name)
            }
        }

        for name in names where nodes[name] != nil {
            nodes[name]?.delayState.beginTest()
        }
        for name in peerOnly {
            nodes[name]?.delayState.setPeerOnly()
            testing.remove(name)
        }

        // Test direct proxies individually via /proxies/{name}/delay, bounded
        // to 16 in flight — a 200-node subscription used to fire one Task per
        // node, hammering the kernel with simultaneous delay probes.
        Task { [weak self] in
            guard let self else { return }
            await withTaskGroup(of: Void.self) { group in
                var inflight = 0
                for name in directNames {
                    if inflight >= 16 {
                        await group.next()
                        inflight -= 1
                    }
                    inflight += 1
                    group.addTask { @MainActor [weak self] in
                        guard let self else { return }
                        do {
                            let d = try await self.api.testDelay(name: name)
                            self.nodes[name]?.delayState.succeed(d)
                        } catch {
                            let failure = Self.delayFailure(from: error)
                            if self.nodes[name]?.delayState.fail(failure, allowRetry: true) == true {
                                do {
                                    let d = try await self.api.testDelay(name: name)
                                    self.nodes[name]?.delayState.succeed(d)
                                } catch {
                                    self.nodes[name]?.delayState.fail(
                                        Self.delayFailure(from: error), allowRetry: false)
                                }
                            }
                        }
                        self.testing.remove(name)
                    }
                }
            }
        }

        // Test provider nodes by triggering provider-level healthcheck,
        // then reading updated delay from the provider's proxy history.
        for provName in providerNames {
            Task {
                let startedAt = Date()
                var checkCompleted = true
                do { try await api.healthCheckProvider(provName) } catch { checkCompleted = false }
                let results = (try? await api.fetchProviders())?.providers[provName]?.proxies
                for px in results ?? [] {
                    if nodes[px.name] != nil {
                        let last = px.history?.last
                        switch ProviderDelayOutcome.resolve(
                            lastDelay: last?.delay,
                            lastTestedAt: last.flatMap { ProviderDelayOutcome.parseTime($0.time) },
                            startedAt: startedAt, checkCompleted: checkCompleted) {
                        case .measured(let ms): nodes[px.name]?.delayState.succeed(ms)
                        case .unreachable: nodes[px.name]?.delayState.fail(.timeout, allowRetry: false)
                        case .unfinished: nodes[px.name]?.delayState.fail(.error("测速未完成"), allowRetry: false)
                        }
                    }
                    testing.remove(px.name)
                }
                // 结果没取到，或节点在测速期间被订阅更新移除：不能让它一直停在「测速中」。
                let returned = Set((results ?? []).map(\.name))
                for n in providerNodeNames where nodeToProvider[n] == provName && !returned.contains(n) {
                    nodes[n]?.delayState.fail(.error("测速未完成"), allowRetry: false)
                    testing.remove(n)
                }
            }
        }
    }

    private static func delayFailure(from error: Error) -> DelayFailure {
        let ns = error as NSError
        if ns.domain == NSURLErrorDomain, ns.code == NSURLErrorTimedOut { return .timeout }
        if case MihomoError.http(let code) = error, code == 408 || code == 504 { return .timeout }
        if case MihomoError.httpMessage(let code, _) = error, code == 408 || code == 504 { return .timeout }
        return .error(error.localizedDescription)
    }

    func currentProxyName() -> String {
        // Follow GLOBAL or the primary selector chain to a leaf node
        let primary = groups.first(where: { $0.name == "默认代理" || $0.name == "GLOBAL" || $0.selectable })
        guard var cur = primary?.now else { return "—" }
        var guard0 = 0
        while let g = groups.first(where: { $0.id == cur }), guard0 < 6 { cur = g.now; guard0 += 1 }
        if cur == "DIRECT" { return "直连" }
        if cur == "REJECT" { return "拒绝" }
        return cur
    }
}
