import Foundation

// MARK: - AppModel · Proxies

extension AppModel {
    /// 组名只能由 `ProviderUsage.groupNames(in:)` 解析，规则表单的存在性校验依赖同一份口径。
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
        var n2p: [String: String] = [:]

        for (name, e) in p.proxies {
            if let all = e.all {
                gs.append(ProxyGroup(id: name, name: name, type: e.type, now: e.now ?? "", all: all))
            } else {
                let delay = e.history?.last?.delay ?? 0
                ns[name] = Node(id: name, name: name, type: e.type, delay: delay)
            }
        }

        if let providers = try? await api.fetchProviders() {
            for (provName, prov) in providers.providers {
                guard prov.vehicleType != "Compatible", let proxies = prov.proxies else { continue }
                for e in proxies {
                    let name = e.name
                    if gs.contains(where: { $0.id == name }) { continue }
                    if ["DIRECT", "REJECT", "REJECT-DROP", "PASS"].contains(name) { continue }
                    let delay = e.history?.last?.delay ?? 0
                    ns[name] = Node(id: name, name: name, type: e.type, delay: delay)
                    n2p[name] = provName
                }
            }
        }

        // Keep only the historical "last known" value for nodes the kernel now reports as 0:
        // a stale green delay must not survive a refresh after the node went down.
        for (k, v) in nodes where ns[k]?.delay == 0 {
            ns[k]?.delayState.lastKnownDelay = v.delayState.lastKnownDelay
            ns[k]?.delayState.lastTestedAt = v.delayState.lastTestedAt
        }

        // 重建后必须对 peer-only Tailscale 节点重新分类（与 test() 同一判据），否则每次
        // refresh 都会把哨兵抹回 0。无 exit node 时它们没有公网出口，URL 测试必红。
        let exitNode = ""  // 内置 Tailnet 已移除，App 侧没有出口节点配置
        for (name, node) in ns
        where !TailscaleLatency.usesPublicURLTest(nodeType: node.type, exitNode: exitNode) {
            ns[name]?.delay = TailscaleLatency.peerOnlySentinel
        }

        nodeToProvider = n2p

        let yaml = store.content(store.activeID)
        let order = parseProxyGroupsOrder(from: yaml)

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

    /// 规则目标可用的名字集合：策略组 + 节点 + 内置策略 + config.yaml 里的组。
    ///
    /// 必须包含节点名（mihomo 允许规则直接指向节点），也必须读 config.yaml：
    /// 内核 `/proxies` 只反映运行中的配置，手改新增但还没 reload 的组不在其中。
    /// 会读一次盘，只在打开规则弹窗那一刻调用并存成快照，不要放进 `body` / sheet 闭包。
    /// 返回空集合表示没有数据，调用方必须跳过校验，不能当成「所有目标都不存在」。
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
        let previous = groups.first(where: { $0.id == group })?.now
        if let i = groups.firstIndex(where: { $0.id == group }) { groups[i].now = name }
        Task {
            do {
                try await api.selectProxy(group: group, name: name)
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

    /// Never runs automatically; the user opts in from the proxies toolbar.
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

        var directNames: [String] = []
        var providerNames: [String] = []
        var providerNodeNames: [String] = []

        // Peer-only tailscale outbounds have no public egress, so a URL delay test always
        // fails. Mark them with the sentinel and keep them out of the public probe set.
        let exitNode = ""  // 内置 Tailnet 已移除，App 侧没有出口节点配置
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

        // Bounded to 16 in flight so a large subscription does not hit the kernel
        // with hundreds of simultaneous delay probes.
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
        let primary = groups.first(where: { $0.name == "默认代理" || $0.name == "GLOBAL" || $0.selectable })
        guard var cur = primary?.now else { return "—" }
        var guard0 = 0
        while let g = groups.first(where: { $0.id == cur }), guard0 < 6 { cur = g.now; guard0 += 1 }
        if cur == "DIRECT" { return "直连" }
        if cur == "REJECT" { return "拒绝" }
        return cur
    }
}
