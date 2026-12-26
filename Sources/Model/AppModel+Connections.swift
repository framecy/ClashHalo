import Foundation

// MARK: - AppModel · Connections & Traffic
// Live traffic ticks, connection snapshots, single-pass dashboard aggregation,
// and connection / DNS cache management.

extension AppModel {
    func onTraffic(_ t: TrafficTick) {
        if t.up != live.curUp { live.curUp = t.up }
        if t.down != live.curDown { live.curDown = t.down }

        let now = Date()
        // Sample continuously so opening the dashboard after it was hidden
        // still shows the recent 1/5/10-minute window.
        live.recordTraffic(up: Double(t.up), down: Double(t.down), at: now,
                           minInterval: max(1, trafficRefreshInterval))

        // Sparkline series only matters on the dashboard (or menu bar mini view).
        // Appending on every other route still publishes @Published arrays and
        // forces the whole EnvironmentObject tree to re-evaluate.
        guard isMenuBarVisible || (isMainWindowVisible && route == "dashboard") else { return }

        if now.timeIntervalSince(lastUIUpdate) >= trafficRefreshInterval {
            lastUIUpdate = now
            live.downSeries.append(Double(t.down))
            if live.downSeries.count > 120 { live.downSeries.removeFirst() }
            live.upSeries.append(Double(t.up))
            if live.upSeries.count > 120 { live.upSeries.removeFirst() }
        }
    }

    func recordHistoryOnly(from s: ConnectionsSnapshot) {
        // Authoritative total-ledger baseline. On the first snapshot after launch
        // (or a kernel restart where counters reset), establish the baseline
        // without charging the kernel's entire prior lifetime to today.
        let totalUpDelta: Int64
        let totalDownDelta: Int64
        if !hasTrafficBaseline || s.uploadTotal < lastUpTotal || s.downloadTotal < lastDownTotal {
            hasTrafficBaseline = true
            totalUpDelta = 0
            totalDownDelta = 0
        } else {
            totalUpDelta = max(0, s.uploadTotal - lastUpTotal)
            totalDownDelta = max(0, s.downloadTotal - lastDownTotal)
        }
        if uploadTotal != s.uploadTotal { uploadTotal = s.uploadTotal }
        if downloadTotal != s.downloadTotal { downloadTotal = s.downloadTotal }
        // `s.memory` is deliberately unread now. It is Go heap inuse rather
        // than residency, and the guard that acted on it at 512 MB neither
        // fired on the way to 426 MB of real RSS nor would have freed a byte
        // had it done — the memory was in dead sockets, not in the caches it
        // flushed. Kernel memory is now sampled as RSS (`sampleKernelMemory`)
        // and reclaimed by closing the sockets that hold it
        // (`reapStaleConnections`).
        sampleKernelMemory()

        enforceAppMemoryGuard()

        let items = s.connections ?? []
        let hour = Calendar.current.component(.hour, from: Date())

        // Memory Optimization: Skip expensive single-connection diffing and classification
        // unless the user is actually looking at the dashboard or connections page.
        // history.record() calls within this loop are the main culprit for background CPU/memory churn.
        let needDetailedStats = isMainWindowVisible || isMenuBarVisible

        // Everything below allocates per connection — the byte dictionary, the id
        // set, and `computeDashRaw`'s five scratch dictionaries. Without an
        // explicit pool those temporaries sit in the main run loop's autorelease
        // pool until the next `await`, so at a 3 s cadence several ticks' worth of
        // garbage stays live at once. Draining per tick is what keeps the
        // footprint flat instead of sawtoothing upward.
        // Drained after the pool closes (route forensics forks `route -n
        // get`) — at most one trip per snapshot tick, see `handleTUNLoopTrip`.
        var loopTrip: TUNLoopTrip?
        let watchNow = Date()
        autoreleasepool {
        // Silence tracking AND the self-loop sentinel run ahead of the visibility
        // branch on purpose: the background branch is exactly where a closed lid
        // accumulates corpses and a zombie TUN loops undetected, so a
        // foreground-only feed would be blind to both failure modes. (TUN-2: the
        // sentinel used to sit inside the detailed branch while this comment
        // claimed otherwise — window hidden + menu bar closed was a config-ON
        // blind spot.)
        // CONN-3: the local address set is refreshed here too, unconditionally —
        // the connections page「来源」列 needs it with the gateway OFF as well.
        // One getifaddrs pass per tick (no fork); the equal-value short-circuit
        // keeps the @Published write from invalidating the view tree every tick.
        let localIPsThisTick = Set(NetScanner.interfaces().flatMap { $0.ipv4 })
        if localIPs != localIPsThisTick { localIPs = localIPsThisTick }

        var liveIDs = Set<String>(minimumCapacity: items.count)
        // P1-1: classify every tick, including background ticks. The loop
        // already visits each row for the stale-connection and loop sentinels;
        // adding one exact leaf-name switch keeps the ledger continuous without
        // allocating per-connection strings.
        var tickDirect = 0.0, tickProxy = 0.0, tickReject = 0.0, tickDown = 0.0
        var tickRejectCount = 0
        // C6: when the snapshot exceeds the 2000-entry cap, remember each row's
        // tick rate so the trim below keeps the *busiest* rows instead of an
        // arbitrary hash-order slice. Only populated in the oversized case.
        let overCap = items.count > 2000
        var tickRates: [String: Int64] = [:]
        if overCap { tickRates.reserveCapacity(items.count) }
        for c in items {
            liveIDs.insert(c.id)
            staleConnWatch.observe(id: c.id, bytes: c.upload + c.download,
                                   tcp: c.metadata.network == "tcp", now: watchNow)
            // TUN self-loop sentinel, fed on EVERY tick including fully hidden
            // ones. Cheap pre-gate: only rows with a previous sample and a fat
            // downlink delta touch the watch dictionary at all; the sentinel
            // re-checks the full fingerprint internally. See `TUNLoopSentinel`
            // for why this shape is impossible in real traffic.
            if let prev = prevConnBytes[c.id] {
                let upRate = max(0, c.upload - prev.up)
                let downRate = max(0, c.download - prev.down)
                let delta = Double(upRate + downRate)
                if delta > 0 {
                    switch TrafficClassifier.category(chains: c.chains) {
                    case .direct: tickDirect += delta
                    case .proxy: tickProxy += delta
                    case .reject: tickReject += delta; tickRejectCount += 1
                    }
                    tickDown += Double(downRate)
                }
                if overCap { tickRates[c.id] = max(0, c.upload - prev.up) + downRate }
                if loopTrip == nil, downRate >= tunLoopSentinel.minTickDownBytes {
                    loopTrip = tunLoopSentinel.observe(
                        id: c.id, chains: c.chains,
                        host: c.metadata.host ?? "", destinationIP: c.metadata.destinationIP ?? "",
                        tickDownBytes: downRate, totalUploadBytes: c.upload)
                }
            } else if overCap {
                tickRates[c.id] = 0
            }
        }
        staleConnWatch.reap(excluding: liveIDs)
        // Watches for connections that vanished from the snapshot must go too —
        // a loop that dies between ticks has nothing left to watch.
        tunLoopSentinel.reap(excluding: liveIDs)

        // Total ledger is authoritative; short connections that disappeared
        // between snapshots land in `unattributed` instead of being lost.
        let totalDelta = Double(totalUpDelta + totalDownDelta)
        let totals = TrafficLedger.reconcile(
            totalDelta: totalDelta, direct: tickDirect, proxy: tickProxy, reject: tickReject,
            down: tickDown, rejectCount: tickRejectCount)
        history.recordBatch(
            direct: totals.direct, proxy: totals.proxy, reject: totals.reject,
            unattributed: totals.unattributed, down: totals.down, hour: hour,
            rejectCount: totals.rejectCount)

        if needDetailedStats {
            var activeIDs = Set<String>(minimumCapacity: items.count)

            for c in items {
                activeIDs.insert(c.id)
                if !activeConnsSet.contains(c.id) { totalConnsCount += 1 }
            }

            // Must run before prevConnBytes is overwritten so per-tick rates stay correct.
            if gatewayModeOn {
                updateGatewayDevices(from: items)
            }

            activeConnsSet = activeIDs
            // Equal-value @Published writes still publish and invalidate the
            // whole view tree every snapshot tick; gate the hot counters.
            if activeConnectionsCount != activeIDs.count {
                activeConnectionsCount = activeIDs.count
            }

            if route == "dashboard" || route == "connections" {
                let next = Self.computeDashRaw(items)
                if next != dash { dash = next }
            }
        } else {
            // Background idle: only sync basic count + gateway devices (cheap).
            // Gateway aggregation stays on so the Network page isn't empty after
            // the window was backgrounded and reopened.
            if activeConnectionsCount != items.count {
                activeConnectionsCount = items.count
            }
            if gatewayModeOn {
                updateGatewayDevices(from: items)
            }
            if !activeConnsSet.isEmpty {
                // CONN-2：清 activeConnsSet 前先扣减基线——否则下一拍 detailed 快照
                // 会把全部在账连接当「新连接」重新计数，「已关闭」计数跳增。
                totalConnsCount = max(0, totalConnsCount - activeConnsSet.count)
                activeConnsSet.removeAll(keepingCapacity: false)
            }
        }

        // prevConnBytes is the sentinel's delta baseline, so it is maintained on
        // EVERY tick now (TUN-2) — the old background branch dropped it whenever
        // the gateway was off, which silently starved the hidden-state sentinel.
        // Memory pressure is still handled by `enforceAppMemoryGuard`'s hard tier.
        var bytes: [String: (up: Int64, down: Int64)] = [:]
        bytes.reserveCapacity(items.count)
        for c in items { bytes[c.id] = (c.upload, c.download) }
        prevConnBytes = bytes
        // C6: cap at 2000 entries keeping the busiest rows by tick rate (the old
        // `prefix(2000)` kept an arbitrary hash-order slice). Ties break on id so
        // the trim is deterministic.
        if prevConnBytes.count > 2000 {
            let keep = Set(prevConnBytes.keys.sorted { a, b in
                let ra = tickRates[a] ?? 0, rb = tickRates[b] ?? 0
                return ra != rb ? ra > rb : a < b
            }.prefix(2000))
            prevConnBytes = prevConnBytes.filter { keep.contains($0.key) }
            logKernel("连接追踪字典过大，已按速率保留最忙 2000 条")
        }
        }

        let closed = max(0, totalConnsCount - activeConnectionsCount)
        if closedConns != closed { closedConns = closed }
        history.flushIfNeeded()
        lastUpTotal = s.uploadTotal
        lastDownTotal = s.downloadTotal
        // Outside the autoreleasepool: route forensics forks `/sbin/route`.
        // The handler is self-guarded (`tunLoopTripInFlight`) and at most one
        // trip can be in flight, so this hop cannot stack up.
        if let trip = loopTrip {
            Task { @MainActor in await self.handleTUNLoopTrip(trip) }
        }
        // 网关设备身份：ARP 要 fork 进程，只能在网关模式下、按 20 s 限频刷新；
        // 设备列表本身每拍都从缓存读，不受影响。
        refreshDeviceIdentitiesIfNeeded(now: watchNow)
        // Opportunistic, and rate-limited inside: a wake or an offline→online
        // flip arms the watch, and the corpses that exposes should go back to
        // the kernel without first waiting for RSS to cross the guard's tier.
        reapStaleConnections(now: watchNow)
        // App memory is sampled by its own timer (`startAppMemorySampling()`),
        // not here: tying it to a connections snapshot meant it only refreshed
        // on pages that request detailed stats, leaving the dashboard stale.
        // Kernel memory deliberately *is* sampled here (top of this function):
        // the app timer that carries the app reading stops when no UI is on
        // screen, and the kernel's growth happens behind a closed lid — exactly
        // the hours that timer never runs. The snapshot loop is the only thing
        // that keeps ticking through them.
    }

    // MARK: - App memory guard

    /// Thresholds and tiering live in `AppMemoryGuardPolicy` so they can be
    /// tested without a kernel or a window — see `Tests/AppMemoryGuard`.
    static let appMemoryGuardPolicy = AppMemoryGuardPolicy()

    /// Trim local connection caches when this process' memory footprint gets high.
    ///
    /// Called from **every** snapshot consumer — `recordHistoryOnly`, the
    /// Connections page view model, and the foreground poll loop. It previously
    /// lived only inside `recordHistoryOnly`, which the Connections page (the
    /// most allocation-heavy path in the app, polling at 1.5 s) bypasses
    /// entirely; that page read the footprint purely to display it and never
    /// acted on it.
    ///
    /// Two tiers, because a blanket `removeAll` while the user is looking at the
    /// connections table blanks the table for a tick:
    ///
    ///  * **soft** — shed the closed-connection history and truncate the live
    ///    rows to a small working set. The table stays populated.
    ///  * **hard**, or UI not visible — release everything, including the
    ///    diffing bookkeeping, since nothing on screen can go blank.
    ///
    /// Rate-limited internally, so hot callers can invoke it every tick, and
    /// **self-suspending**: if the caches it can shed are not where the memory
    /// actually is, repeating the same work every 15 s forever helps nobody, so
    /// the policy gives up after a few ineffective attempts and only re-arms on
    /// genuine new growth. Logging follows transitions, not actions — a 2-hour
    /// capture of the previous build produced 463 identical lines.
    @discardableResult
    func enforceAppMemoryGuard() -> Bool {
        // Startup grace window: the launch burst transiently crosses the soft
        // tier and decays on its own — trimming during it is futile work and
        // noise (observed 383 MB at +15 s → 197 MB steady).
        if Date().timeIntervalSince(launchedAt) < 30 { return false }
        let now = Date()
        let rss = Self.residentMemoryBytes()
        let decision = Self.appMemoryGuardPolicy.decide(
            rss: rss,
            uiVisible: isMainWindowVisible || isMenuBarVisible,
            now: now,
            state: &appMemoryGuardState
        )

        let mb = rss / 1_000_000
        switch decision.transition {
        case .none:
            break
        case .engaged:
            logKernel("App 内存偏高 (RSS \(mb)MB)，开始缩减连接缓存")
        case let .suspended(afterActions):
            logKernel("App 内存缩减无效：连续 \(afterActions) 次清理后 RSS 仍为 \(mb)MB，已暂停自动缩减（不再清空缓存）."
                + " 占用再增长 \(Self.appMemoryGuardPolicy.reArmGrowth / 1_000_000)MB 时会自动恢复缩减。")
        case .reArmed:
            logKernel("App 内存较暂停时显著增长 (RSS \(mb)MB)，恢复缩减连接缓存")
        case .recovered:
            logKernel("App RSS 已回落至 \(mb)MB，恢复正常")
        }

        switch decision.action {
        case .skip:
            return false

        case let .hard(includingBookkeeping):
            cachedConns.removeAll(keepingCapacity: false)
            cachedClosedConnections.removeAll(keepingCapacity: false)
            if includingBookkeeping {
                prevConnBytes.removeAll(keepingCapacity: false)
                // CONN-2：清 activeConnsSet 前先扣减基线（与 AppModel.swift 两处同模式），
                // 否则下一拍 detailed 快照把在账连接全部重新计数，「已关闭」跳增。
                totalConnsCount = max(0, totalConnsCount - activeConnsSet.count)
                activeConnsSet.removeAll(keepingCapacity: false)
            }
            return true

        case let .soft(keepRows):
            // `cachedConns` is already sorted by rate by its producer, so a
            // prefix keeps the busiest slice — which is what the user is looking
            // at — and drops the idle tail.
            cachedClosedConnections.removeAll(keepingCapacity: false)
            if cachedConns.count > keepRows {
                cachedConns = Array(cachedConns.prefix(keepRows))
            }
            return true
        }
    }

    // MARK: - Kernel memory guard

    /// Thresholds and tiering live in `KernelMemoryGuardPolicy` so they can be
    /// exercised without a kernel or a connection stream — see
    /// `Tests/KernelMemoryGuard`.
    static let kernelMemoryGuardPolicy = KernelMemoryGuardPolicy()

    /// Minimum spacing between two reap rounds that nobody forced.
    static let staleReapInterval: TimeInterval = 600
    /// Ceiling on connections closed per round. The 2026-09-28 capture had 1039
    /// candidates; a round that wide would be a visible cliff on the connections
    /// page, and there is no reason to take the whole stack at once.
    static let staleReapMaxPerRun = 400
    /// Per-id `DELETE`s before the round pauses, so a mass reclaim cannot look
    /// like a request storm to the kernel's own API server.
    static let staleReapBatch = 50

    /// Act on the kernel's **resident size**.
    ///
    /// Replaces the guard that read mihomo's Go heap figure against a 512 MB
    /// threshold and flushed caches. Both halves were inert against the failure
    /// it was meant to prevent: heap inuse is not residency (it held 363 MB
    /// while `ps` measured 148 MB resident), and the bytes were in dead sockets,
    /// which no cache flush touches.
    ///
    /// Tier one closes stale connections, which is the only action that reaches
    /// those bytes. Tier two adds the cache flush — kept because it is what the
    /// old guard did, and fake-ip/DNS tables do grow over weeks. There is no
    /// tier three: an automatic kernel restart is the reliable fix and the one
    /// thing the user would feel, so when both tiers fail the guard suspends and
    /// says so instead of looping.
    func enforceKernelMemoryGuard(rss: UInt64, now: Date) {
        let decision = Self.kernelMemoryGuardPolicy.decide(rss: rss, now: now,
                                                           state: &kernelGuardState)
        let mb = rss / 1_000_000

        switch decision.transition {
        case .none:
            break
        case .engaged:
            // Deliberately silent. The reap round that follows already logs
            // when it actually closes something, and logging here would fire on
            // every boot that happens to sit above the tier — which is exactly
            // the noise the v1.1.16 App guard produced (463 lines in two hours).
            break
        case let .suspended(afterActions):
            logKernel("内核内存回收无效：连续 \(afterActions) 次处置后 RSS 仍为 \(mb)MB，已暂停自动回收。"
                + " 内存可能不在可回收的连接上；如需彻底释放，请在「网络」页重启内核。")
        case .reArmed:
            logKernel("内核内存较暂停时显著增长 (RSS \(mb)MB)，恢复回收")
        case .recovered:
            logKernel("内核 RSS 已回落至 \(mb)MB，恢复正常")
        }

        switch decision.action {
        case .skip:
            return
        case .reap:
            reapStaleConnections(now: now, force: true)
        case .reapAndFlush:
            reapStaleConnections(now: now, force: true)
            guard now.timeIntervalSince(lastCacheFlush) > 1800 else { return }
            lastCacheFlush = now
            clearAllCache()
            logKernel("内核 RSS \(mb)MB 超阈，已清空 DNS 与 Fake‑IP 缓存")
        }
    }

    /// Close the connections `StaleConnectionWatch` has condemned.
    ///
    /// Selective by construction: `DELETE /connections` (close everything) is
    /// one line shorter and would also drop every live session the user is
    /// relying on — an idle-but-alive SSH shell, a resuming download, an IM push
    /// socket. Only per-id closes, and only ids the watch proved silent.
    ///
    /// `forget`s an id only **after** its DELETE succeeded (C6): a failed close
    /// keeps its watch row and its silence clock, so the next round retries the
    /// same corpse. Forgetting up front let a failed DELETE re-enter the watch
    /// as a brand-new row on the next snapshot — silence clock reset to zero,
    /// which made exactly the connections this exists for immortal.
    func reapStaleConnections(now: Date, force: Bool = false) {
        guard !kernelReapInFlight else { return }
        guard force || now.timeIntervalSince(lastStaleReap) >= Self.staleReapInterval
        else { return }
        let doomed = staleConnWatch.candidates(now: now)
        guard !doomed.isEmpty else { return }
        lastStaleReap = now

        let batch = Array(doomed.prefix(Self.staleReapMaxPerRun))
        // No up-front forget: `kernelReapInFlight` already prevents overlapping
        // rounds, and rows must survive a failed DELETE (see above).
        kernelReapInFlight = true
        Task { [weak self] in
            guard let self else { return }
            defer { self.kernelReapInFlight = false }
            var sent = 0
            var index = batch.startIndex
            while index < batch.endIndex {
                let end = Swift.min(index + Self.staleReapBatch, batch.endIndex)
                for id in batch[index..<end] {
                    // 计数口径只能到「请求成功送达」：实测 mihomo 对一个不存在
                    // 的 id 也回 204，所以 2xx 不能证明真关掉了什么。真正消失
                    // 与否交给下一拍的 `reap(excluding:)` 收敛，这里不虚报。
                    if (try? await self.api.closeConnection(id: id)) != nil {
                        sent += 1
                        self.staleConnWatch.forget([id])
                    }
                }
                index = end
                if index < batch.endIndex {
                    try? await Task.sleep(nanoseconds: 200_000_000)
                }
            }
            let remaining = doomed.count - batch.count
            logKernel("已对 \(sent)/\(batch.count) 条静默连接发出关闭（候选 \(doomed.count)\(remaining > 0 ? "，本轮上限 \(Self.staleReapMaxPerRun)，剩余 \(remaining) 条下轮处理" : "")）")
        }
    }

    /// Clamp `cachedConns` / `cachedClosedConnections` to their ceilings.
    ///
    /// `Array(_:prefix:)` allocates a right-sized buffer, which also lets go of
    /// capacity over-provisioned during a connection spike — assigning a
    /// 5000-element array and later a 200-element one otherwise keeps the 5000
    /// slots alive for the lifetime of the process.
    func clampConnectionCaches() {
        if cachedConns.count > Self.maxCachedConns {
            cachedConns = Array(cachedConns.prefix(Self.maxCachedConns))
        }
        if cachedClosedConnections.count > Self.maxClosedConns {
            cachedClosedConnections = Array(cachedClosedConnections.prefix(Self.maxClosedConns))
        }
    }

    /// 连接页每拍快照的落地写点（此前散在 ConnectionsPage 的 VM 里直改这两个
    /// 缓存，UI 持有写盘顺序；现在收归 Model 单点，语义逐条保留）。
    ///
    /// 顺序由 AGENTS.md 连接热路径约定钉死：newClosed 插入关闭历史**头部** →
    /// 活跃列表按速率排序整体替换 → `activeConnectionsCount` 先于截断落定
    /// （计数不受 clamp 影响）→ clamp。同一拍里 `recordHistoryOnly` 已在更早处
    /// 把计数写准，这里的等值短路是兜底（与上方热路径计数同款写法），正常情况
    /// 不产生额外发布。
    func adoptConnectionSnapshot(active: [Conn], newClosed: [Conn]) {
        if !newClosed.isEmpty {
            cachedClosedConnections.insert(contentsOf: newClosed, at: 0)
        }
        // Sorted by rate — clamp 截断时按现有约定保留最忙的头部切片。
        cachedConns = active.sorted { $0.downRate + $0.upRate > $1.downRate + $1.upRate }
        if activeConnectionsCount != active.count {
            activeConnectionsCount = active.count
        }
        clampConnectionCaches()
    }

    /// Aggregate LAN gateway clients from a connections snapshot.
    ///
    /// Source filtering goes through `ConnOriginClassifier` and keeps only
    /// `.lan` rows (TS-7) — loopback / this host's own IPs / fake-ip (v4 **and**
    /// v6) / external public peers are excluded, the same口径 the connections
    /// page「来源」column uses.
    ///
    /// Two things this deliberately does *not* do any more, because both made
    /// the numbers disagree badly with the kernel's own:
    ///
    ///  * **Totals are not accumulated from per-tick deltas.** A delta needs a
    ///    previous sample, so the first tick of every connection contributed
    ///    zero — and most LAN traffic is short-lived connections that are born
    ///    and die between two polls, so the bulk of their bytes was never
    ///    counted at all. Bytes of connections that closed were dropped outright
    ///    for the same reason. Totals are now `Σ live connection bytes` (an
    ///    absolute figure straight from mihomo) plus a per-device accumulator
    ///    for connections that have since closed — continuous across a close,
    ///    because the bytes move from one term to the other rather than
    ///    vanishing.
    ///  * **Rates are not raw byte deltas.** They were displayed as B/s while
    ///    actually being "bytes since the previous poll", and the poll interval
    ///    is 1.5 s on the Connections page, 3 s elsewhere and 30 s in the
    ///    background — so the same traffic read 2×, 3× or 20× high depending on
    ///    which page happened to be open. Divided by measured elapsed time now.
    func updateGatewayDevices(from items: [ConnectionItem]) {
        let nowTime = Date()

        // Any of the several `gatewayDevices.removeAll()` sites (profile switch,
        // gateway off, kernel restart, memory guard) must also reset the byte
        // bookkeeping, or a device that comes back gets the old accumulator
        // added on top of its fresh live bytes. One check covers all of them.
        if gatewayDevices.isEmpty && !gatewayConnBytes.isEmpty {
            gatewayConnBytes.removeAll(keepingCapacity: false)
            gatewayClosedBytes.removeAll(keepingCapacity: false)
        }

        let elapsed = max(0.2, nowTime.timeIntervalSince(lastGatewaySampleAt))
        // A first sample has no interval to divide by; report totals, no rate.
        let hasBaseline = lastGatewaySampleAt != .distantPast
        lastGatewaySampleAt = nowTime

        // 本机地址集合由 `recordHistoryOnly` 每拍无条件刷新（CONN-3：网关 OFF 时
        // 连接页「来源」列也要用），这里直接读发布值，不再自己采 getifaddrs。
        var liveUp = [String: Int64](), liveDown = [String: Int64]()
        var liveConns = [String: Int]()
        var seenIDs = Set<String>()
        // 设备类型的端口指纹：只有这 5 个端口有明确含义（见 DeviceIdentityResolver），
        // 用位掩码累计，热路径上每次连接只多一次字典读写，不建 Set。
        var identityMask = [String: Int]()

        for c in items {
            let srcIP = c.metadata.sourceIP ?? ""
            // TS-7：与连接页「来源」列同一口径（ConnOriginClassifier），只收 .lan。
            // 旧手写过滤只挡 127.0.0.1/::1 两个点，漏了 127/8 其余地址与 v6 fake-ip
            // 段，还会把 external 公网对端混进「已接入设备」。
            let origin = ConnOriginClassifier.classify(
                inboundName: c.metadata.inboundName,
                inboundPort: c.metadata.inboundPort,
                sourceIP: c.metadata.sourceIP,
                localIPs: localIPs)
            guard origin.kind == .lan else { continue }
            seenIDs.insert(c.id)
            liveUp[srcIP, default: 0] += c.upload
            liveDown[srcIP, default: 0] += c.download
            liveConns[srcIP, default: 0] += 1
            gatewayConnBytes[c.id] = (srcIP, c.upload, c.download)
            if let bit = Self.identityFingerprint(c.metadata.destinationPort) {
                identityMask[srcIP, default: 0] |= bit
            }
        }

        // Retire connections that were live last tick and are gone now, keeping
        // their final byte counts on the device they belonged to.
        for (id, rec) in gatewayConnBytes where !seenIDs.contains(id) {
            var acc = gatewayClosedBytes[rec.ip] ?? (0, 0)
            acc.up += rec.up
            acc.down += rec.down
            gatewayClosedBytes[rec.ip] = acc
            gatewayConnBytes.removeValue(forKey: id)
        }

        var newGatewayDevices = gatewayDevices
        for ip in Set(newGatewayDevices.keys).union(liveUp.keys) {
            let closed = gatewayClosedBytes[ip] ?? (up: Int64(0), down: Int64(0))
            let totalUp = closed.up + (liveUp[ip] ?? 0)
            let totalDown = closed.down + (liveDown[ip] ?? 0)
            let conns = liveConns[ip] ?? 0

            var dev = newGatewayDevices[ip] ?? GatewayDevice(
                ip: ip,
                activeConnections: 0,
                uploadRate: 0,
                downloadRate: 0,
                totalUpload: totalUp,
                totalDownload: totalDown,
                firstSeen: nowTime,
                lastSeen: nowTime
            )
            // `max(0, …)` is belt-and-braces: both terms are monotonic, so a
            // negative delta would mean the kernel reset its counters.
            let dUp = max(0, totalUp - dev.totalUpload)
            let dDown = max(0, totalDown - dev.totalDownload)
            dev.activeConnections = conns
            dev.uploadRate = hasBaseline ? Int64(Double(dUp) / elapsed) : 0
            dev.downloadRate = hasBaseline ? Int64(Double(dDown) / elapsed) : 0
            dev.totalUpload = totalUp
            dev.totalDownload = totalDown
            if conns > 0 { dev.lastSeen = nowTime }
            // 身份：MAC 来自 ARP（由 `refreshDeviceIdentitiesIfNeeded` 限频刷新），
            // 类型再按端口指纹兜底。拿不到就留 nil，界面显示「未知」。
            //
            // 设备空闲那一拍既没有端口指纹、ARP 也可能老化了——此时**保留上一次
            // 认出来的身份**，而不是把它擦成「未知」：用户看到的是「这台是谁」，
            // 不是「这一拍查到了什么」。
            let fresh = DeviceIdentityResolver.identify(
                mac: gatewayMACs[ip],
                observedPorts: Self.ports(fromMask: identityMask[ip] ?? 0))
            // TS-8：逐字段保留——本拍 MAC 或类型任一缺失就补旧值，而不是只在
            // 「两者都空」时才保留。否则设备空闲拍（无端口指纹、ARP 老化）类型
            // 会闪回「未知」，与上面注释的承诺矛盾。
            var merged = fresh
            if let old = dev.identity, fresh.mac.isEmpty || fresh.deviceType.isEmpty {
                let keepMAC = fresh.mac.isEmpty && !old.mac.isEmpty
                let keepType = fresh.deviceType.isEmpty && !old.deviceType.isEmpty
                if keepMAC || keepType {
                    merged = DeviceIdentity(mac: keepMAC ? old.mac : fresh.mac,
                                            vendor: keepMAC ? old.vendor : fresh.vendor,
                                            deviceType: keepType ? old.deviceType : fresh.deviceType,
                                            evidence: keepType ? old.evidence : fresh.evidence)
                }
            }
            dev.identity = merged
            newGatewayDevices[ip] = dev
        }

        // Drop devices that have been idle for >10 minutes, and let go of their
        // accumulator at the same time so the two never drift apart.
        for (ip, dev) in newGatewayDevices
        where dev.activeConnections == 0 && nowTime.timeIntervalSince(dev.lastSeen) >= 600 {
            newGatewayDevices.removeValue(forKey: ip)
            gatewayClosedBytes.removeValue(forKey: ip)
        }
        if newGatewayDevices != gatewayDevices {
            gatewayDevices = newGatewayDevices
        }
    }

    // MARK: - 设备身份（MAC / 厂商 / 类型）

    /// 有明确身份含义的目标端口，顺序即位序号。
    private static let identityFingerprintPorts = [5223, 5228, 7680, 5353, 1900]

    private static func identityFingerprint(_ port: String?) -> Int? {
        guard let p = port.flatMap({ Int($0) }) else { return nil }
        guard let idx = identityFingerprintPorts.firstIndex(of: p) else { return nil }
        return 1 << idx
    }

    private static func ports(fromMask mask: Int) -> Set<Int> {
        var out = Set<Int>()
        for (idx, port) in identityFingerprintPorts.enumerated() where mask & (1 << idx) != 0 {
            out.insert(port)
        }
        return out
    }

    /// ARP 刷新间隔。`arp -an` 要 fork 一个进程（约 10–20 ms），绝不能每拍都跑；
    /// 而 ARP 条目本身也只在设备上线/离线时才变，20 s 足够跟上。
    static let arpRefreshInterval: TimeInterval = 20

    /// 限频刷新 IP → MAC 缓存。仅在网关模式下运行，且同一时刻只有一个刷新在飞。
    func refreshDeviceIdentitiesIfNeeded(now: Date) {
        guard gatewayModeOn, !arpRefreshInFlight else { return }
        guard now.timeIntervalSince(lastARPRefreshAt) >= Self.arpRefreshInterval else { return }
        arpRefreshInFlight = true
        lastARPRefreshAt = now
        Task { [weak self] in
            let map = await Task.detached(priority: .utility) { Self.readARPMap() }.value
            guard let self else { return }
            self.arpRefreshInFlight = false
            guard let map else { return }
            // ARP 表只覆盖同网段最近通信过的设备；跨三层网关时查不到，属正常。
            // 上限保护：一张局域网 ARP 表不该把内存撑大。
            self.gatewayMACs = map.count > 1024 ? [:] : map
        }
    }

    /// 解析 `/usr/sbin/arp -an`。单独成函数是为了能在后台线程调用。
    ///
    /// F25：带 5s 超时。旧实现同步 `readDataToEndOfFile` + `waitUntilExit`，
    /// arp 一旦挂起，`arpRefreshInFlight` 永久锁死，设备身份从此不再刷新。
    /// 现在后台读 + 限时等待：超时先 SIGTERM、宽限 1s 仍不退就 SIGKILL，
    /// 返回 nil 交给下一个限频拍重试。
    nonisolated static func readARPMap() -> [String: String]? {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/sbin/arp")
        proc.arguments = ["-an"]
        let pipe = Pipe()
        proc.standardOutput = pipe
        proc.standardError = FileHandle.nullDevice
        do { try proc.run() } catch { return nil }
        let lock = NSLock()
        var buffer = Data()
        let readDone = DispatchSemaphore(value: 0)
        let fh = pipe.fileHandleForReading
        DispatchQueue.global(qos: .utility).async {
            let d = fh.readDataToEndOfFile()
            lock.lock()
            buffer = d
            lock.unlock()
            readDone.signal()
        }
        guard readDone.wait(timeout: .now() + 5) == .success else {
            proc.terminate()
            if readDone.wait(timeout: .now() + 1) != .success {
                kill(proc.processIdentifier, SIGKILL)
            }
            return nil
        }
        proc.waitUntilExit()
        lock.lock()
        let data = buffer
        lock.unlock()
        guard proc.terminationStatus == 0,
              let text = String(data: data, encoding: .utf8) else { return nil }
        var map: [String: String] = [:]
        for line in text.split(separator: "\n") {
            if let entry = DeviceIdentityResolver.parseARPLine(String(line)) {
                map[entry.ip] = entry.mac
            }
        }
        return map
    }

    /// Single-pass dashboard aggregation (runs once per connections snapshot,
    /// not per SwiftUI render — the key fix for dashboard stutter).
    static func computeDashRaw(_ conns: [ConnectionItem]) -> DashStats {
        var pg = [String: Double](), hosts = [String: Double](), nodes = [String: Double]()
        var procs = [String: Double](), rules = [String: Double]()
        var hostSet = Set<String>()
        for c in conns {
            let b = Double(c.upload + c.download)
            let group = c.chains.last ?? "?"
            let host = c.metadata.host?.isEmpty == false ? c.metadata.host! : (c.metadata.destinationIP ?? "?")
            let node = c.chains.first ?? "?"
            let process = c.metadata.process ?? "—"
            let ruleType = c.rule
            
            if group != "?" && !group.isEmpty { pg[group, default: 0] += b }
            if host != "?" { hosts[host, default: 0] += b; hostSet.insert(host) }
            if node != "?" { nodes[node, default: 0] += b }
            if process != "—" { procs[process, default: 0] += b }
            rules[ruleType, default: 0] += 1
            
        }
        func top(_ m: [String: Double]) -> [Rank] {
            m.sorted { $0.value > $1.value }.prefix(5).map { Rank(name: $0.key, value: $0.value) }
        }
        var d = DashStats()
        d.policyGroups = top(pg); d.hosts = top(hosts); d.nodes = top(nodes)
        d.procs = top(procs); d.rules = top(rules)
        d.uniqueHosts = hostSet.count
        return d
    }

    /// This process' **resident set size** (RSS) in bytes, via Mach
    /// `mach_task_basic_info.resident_size` — the same number `ps -o rss`
    /// reports.
    ///
    /// This was previously `task_vm_info.phys_footprint`, which also counts
    /// compressed memory and runs ~170–200 MB above RSS on this process. That
    /// mismatch made the v1.1.16 memory guard spin: the threshold (250 MB) was
    /// calibrated against RSS ("healthy idle 80–150 MB") but compared against
    /// `phys_footprint` (which read 309–317 MB at idle), so the guard fired
    /// every 15 s for 2 hours without ever bringing the number down — 463
    /// actions in one field capture, none of them effective, because the bulk
    /// of `phys_footprint` is compressed pages the guard cannot shed.
    ///
    /// Switching to RSS means the number the guard sees and the number the
    /// user sees in Activity Monitor are the same — and both reflect memory
    /// the guard's cache-trimming can actually affect.
    /// Uses `MACH_TASK_BASIC_INFO` rather than the older `TASK_BASIC_INFO`:
    /// the legacy flavour predates 64-bit and Apple documents the `mach_`
    /// variant as its replacement. Both report identical values here, so this
    /// costs nothing and removes a future-SDK hazard.
    ///
    /// Returning 0 on failure is deliberate and safe: `AppMemoryGuardPolicy`
    /// treats anything at or below `softLimit` as healthy, so a failed read
    /// makes the guard do nothing rather than wrongly wipe the caches the user
    /// is looking at.
    static func residentMemoryBytes() -> UInt64 {
        var info = mach_task_basic_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<mach_task_basic_info>.size / MemoryLayout<natural_t>.size)
        let kr = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), $0, &count)
            }
        }
        return kr == KERN_SUCCESS ? UInt64(info.resident_size) : 0
    }

    func closeAllConnections() {
        Task {
            do { try await api.closeAllConnections(); showToast("已断开所有连接", kind: .ok) }
            catch { showToast("断开连接失败", kind: .error) }
        }
    }

    func closeConnection(id: String) {
        Task {
            do {
                try await api.closeConnection(id: id)
            } catch {
                showToast("断开连接失败：\(error.localizedDescription)", kind: .error)
                logKernel("断开连接失败 \(id)：\(error.localizedDescription)")
            }
        }
    }

    /// Close every *active* connection whose host (or dstIP when host is empty)
    /// equals `host`. mihomo has no per-host close endpoint, so we enumerate
    /// the cached active set and fire DELETE per id.
    func closeConnections(host: String) {
        let ids = cachedConns.filter { ($0.host.isEmpty ? $0.dstIP : $0.host) == host }.map { $0.id }
        guard !ids.isEmpty else { return }
        Task {
            var failed = 0
            var lastError = ""
            for id in ids {
                do { try await api.closeConnection(id: id) }
                catch { failed += 1; lastError = error.localizedDescription }
            }
            if failed == 0 {
                showToast("已断开 \(ids.count) 条 \(host)", kind: .ok)
            } else if failed < ids.count {
                showToast("已断开 \(ids.count - failed) 条，\(failed) 条失败：\(lastError)", kind: .warn)
            } else {
                showToast("断开失败：\(lastError)", kind: .error)
            }
        }
    }

    func flushDnsCache() {
        Task {
            do { try await api.flushDnsCache(); showToast("DNS 缓存已刷新", kind: .ok) }
            catch { showToast("刷新 DNS 缓存失败", kind: .error) }
        }
    }

    func clearAllCache() {
        Task {
            do {
                try await api.flushDnsCache()
                try await api.flushFakeIpCache()
                showToast("DNS 及 Fake‑IP 缓存已清空", kind: .ok)
            } catch {
                showToast("清空缓存失败", kind: .error)
            }
        }
    }
}
