import Foundation

// MARK: - AppModel · Connections & Traffic

extension AppModel {
    func onTraffic(_ t: TrafficTick) {
        if t.up != live.curUp { live.curUp = t.up }
        if t.down != live.curDown { live.curDown = t.down }

        let now = Date()
        live.recordTraffic(up: Double(t.up), down: Double(t.down), at: now,
                           minInterval: max(1, trafficRefreshInterval))

        // Appending on every route publishes @Published arrays and re-evaluates the whole
        // EnvironmentObject tree, so only do it where the sparkline is visible.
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
        // On the first snapshot, or after a kernel restart resets the counters, only set the baseline;
        // otherwise the kernel's entire prior lifetime would be charged to today.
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
        // `s.memory` is deliberately unused: it is Go heap inuse, not residency. Kernel memory is
        // sampled as RSS and reclaimed by closing the sockets that hold it.
        sampleKernelMemory()

        enforceAppMemoryGuard()

        let items = s.connections ?? []
        let hour = Calendar.current.component(.hour, from: Date())

        // Per-connection stats are skipped when no UI is visible, to limit background CPU and memory churn.
        let needDetailedStats = isMainWindowVisible || isMenuBarVisible

        // The per-connection temporaries below would otherwise stay in the main run loop's autorelease
        // pool until the next `await`, piling up several ticks of garbage.
        // `loopTrip` is handled after the pool closes, because route forensics forks a process.
        var loopTrip: TUNLoopTrip?
        let watchNow = Date()
        autoreleasepool {
        // Silence tracking and the self-loop sentinel must run before the visibility branch: dead
        // connections accumulate and a zombie TUN loops while no UI is visible.
        // `localIPs` is refreshed unconditionally because the connections page needs it with the gateway
        // off too. The equality check avoids invalidating the view tree every tick.
        let localIPsThisTick = Set(NetScanner.interfaces().flatMap { $0.ipv4 })
        if localIPs != localIPsThisTick { localIPs = localIPsThisTick }

        var liveIDs = Set<String>(minimumCapacity: items.count)
        // Classify on background ticks too, so the ledger stays continuous.
        var tickDirect = 0.0, tickProxy = 0.0, tickReject = 0.0, tickDown = 0.0
        var tickRejectCount = 0
        let overCap = items.count > 2000
        var tickRates: [String: Int64] = [:]
        if overCap { tickRates.reserveCapacity(items.count) }
        for c in items {
            liveIDs.insert(c.id)
            staleConnWatch.observe(id: c.id, bytes: c.upload + c.download,
                                   tcp: c.metadata.network == "tcp", now: watchNow)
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
        tunLoopSentinel.reap(excluding: liveIDs)

        // The kernel total is authoritative: bytes of connections that vanished between snapshots go
        // to `unattributed` instead of being lost.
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
            // Equal-value @Published writes still invalidate the whole view tree.
            if activeConnectionsCount != activeIDs.count {
                activeConnectionsCount = activeIDs.count
            }

            if route == "dashboard" || route == "connections" {
                let next = Self.computeDashRaw(items)
                if next != dash { dash = next }
            }
        } else {
            // Gateway aggregation stays on so the Network page isn't empty when the window is reopened.
            if activeConnectionsCount != items.count {
                activeConnectionsCount = items.count
            }
            if gatewayModeOn {
                updateGatewayDevices(from: items)
            }
            if !activeConnsSet.isEmpty {
                // 清 activeConnsSet 前先扣减基线，否则下一次 detailed 快照会把在账连接当新连接重新计数，
                // 「已关闭」计数跳增。
                totalConnsCount = max(0, totalConnsCount - activeConnsSet.count)
                activeConnsSet.removeAll(keepingCapacity: false)
            }
        }

        // This is the loop sentinel's delta baseline, so it must be maintained on every tick,
        // including hidden ones with the gateway off.
        var bytes: [String: (up: Int64, down: Int64)] = [:]
        bytes.reserveCapacity(items.count)
        for c in items { bytes[c.id] = (c.upload, c.download) }
        prevConnBytes = bytes
        // Keep the busiest rows by tick rate. Ties break on id so the trim is deterministic.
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
        // Outside the autoreleasepool because route forensics forks `/sbin/route`. The handler is
        // self-guarded (`tunLoopTripInFlight`), so trips cannot stack up.
        if let trip = loopTrip {
            Task { @MainActor in await self.handleTUNLoopTrip(trip) }
        }
        // ARP 要 fork 进程，内部只在网关模式下按 20 s 限频执行。
        refreshDeviceIdentitiesIfNeeded(now: watchNow)
        // Rate-limited inside. Lets dead connections exposed by a wake or reconnect be closed without
        // waiting for RSS to cross the guard's tier.
        reapStaleConnections(now: watchNow)
        // App memory has its own timer (`startAppMemorySampling()`), which stops when no UI is on
        // screen. Kernel memory is sampled in this function because it grows in exactly those hours.
    }

    // MARK: - App memory guard

    static let appMemoryGuardPolicy = AppMemoryGuardPolicy()

    /// Must be called from every snapshot consumer; it is rate-limited internally.
    ///
    /// The soft tier keeps a small working set so the visible table does not go blank. The hard
    /// tier, or no visible UI, releases everything including the diffing bookkeeping. The policy
    /// suspends itself after a few ineffective attempts and re-arms only on genuine new growth.
    @discardableResult
    func enforceAppMemoryGuard() -> Bool {
        // The launch burst crosses the soft tier and decays on its own (383 MB at +15 s, 197 MB steady).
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
                // 先扣减基线，否则下一次 detailed 快照会重新计数在账连接，「已关闭」计数跳增。
                totalConnsCount = max(0, totalConnsCount - activeConnsSet.count)
                activeConnsSet.removeAll(keepingCapacity: false)
            }
            return true

        case let .soft(keepRows):
            // `cachedConns` is already sorted by rate, so the prefix keeps the busiest rows.
            cachedClosedConnections.removeAll(keepingCapacity: false)
            if cachedConns.count > keepRows {
                cachedConns = Array(cachedConns.prefix(keepRows))
            }
            return true
        }
    }

    // MARK: - Kernel memory guard

    static let kernelMemoryGuardPolicy = KernelMemoryGuardPolicy()

    static let staleReapInterval: TimeInterval = 600
    /// Ceiling on connections closed per round. A wider round (1039 candidates were observed) would
    /// be a visible cliff on the connections page.
    static let staleReapMaxPerRun = 400
    /// Per-id `DELETE`s before the round pauses, so a mass reclaim cannot look
    /// like a request storm to the kernel's own API server.
    static let staleReapBatch = 50

    /// Acts on the kernel's resident size, not its Go heap figure.
    ///
    /// Tier one closes stale connections, the only action that frees memory held by dead sockets.
    /// Tier two also flushes the fake-ip/DNS caches, which grow over weeks. There is deliberately no
    /// automatic kernel restart: the user would feel it, so the guard suspends and says so instead.
    func enforceKernelMemoryGuard(rss: UInt64, now: Date) {
        let decision = Self.kernelMemoryGuardPolicy.decide(rss: rss, now: now,
                                                           state: &kernelGuardState)
        let mb = rss / 1_000_000

        switch decision.transition {
        case .none:
            break
        case .engaged:
            // Deliberately silent: the reap round logs when it closes something, and logging here would
            // fire on every boot that sits above the tier.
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

    /// Only per-id closes of ids the watch proved silent: `DELETE /connections` would also drop live
    /// sessions such as an idle SSH shell, a resuming download or an IM push socket.
    ///
    /// An id is forgotten only after its DELETE succeeded. Forgetting it earlier would make a failed
    /// close re-enter the watch with its silence clock reset, so it would never be reaped.
    func reapStaleConnections(now: Date, force: Bool = false) {
        guard !kernelReapInFlight else { return }
        guard force || now.timeIntervalSince(lastStaleReap) >= Self.staleReapInterval
        else { return }
        let doomed = staleConnWatch.candidates(now: now)
        guard !doomed.isEmpty else { return }
        lastStaleReap = now

        let batch = Array(doomed.prefix(Self.staleReapMaxPerRun))
        // `kernelReapInFlight` prevents overlapping rounds, so ids need no up-front forget.
        kernelReapInFlight = true
        Task { [weak self] in
            guard let self else { return }
            defer { self.kernelReapInFlight = false }
            var sent = 0
            var index = batch.startIndex
            while index < batch.endIndex {
                let end = Swift.min(index + Self.staleReapBatch, batch.endIndex)
                for id in batch[index..<end] {
                    // mihomo 对不存在的 id 也回 204，2xx 不能证明真关掉了连接，
                    // 所以这里只统计「请求已送达」，是否消失由下一次 `reap(excluding:)` 收敛。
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

    /// `Array(_:prefix:)` allocates a right-sized buffer, which also releases the capacity left
    /// over from a connection spike.
    func clampConnectionCaches() {
        if cachedConns.count > Self.maxCachedConns {
            cachedConns = Array(cachedConns.prefix(Self.maxCachedConns))
        }
        if cachedClosedConnections.count > Self.maxClosedConns {
            cachedClosedConnections = Array(cachedClosedConnections.prefix(Self.maxClosedConns))
        }
    }

    /// 连接页快照写入缓存的唯一入口。顺序不可变：新关闭的连接插入历史**头部** →
    /// 活跃列表按速率降序整体替换 → `activeConnectionsCount` 赋值 → 截断。
    /// 先排序，截断才会保留最忙的连接；先赋值，计数才不受截断影响。
    func adoptConnectionSnapshot(active: [Conn], newClosed: [Conn]) {
        if !newClosed.isEmpty {
            cachedClosedConnections.insert(contentsOf: newClosed, at: 0)
        }
        cachedConns = active.sorted { $0.downRate + $0.upRate > $1.downRate + $1.upRate }
        if activeConnectionsCount != active.count {
            activeConnectionsCount = active.count
        }
        clampConnectionCaches()
    }

    /// Aggregates LAN gateway clients from a connections snapshot.
    ///
    /// Totals are live connection bytes plus a per-device accumulator for closed connections, not
    /// summed per-tick deltas: a delta misses the first tick and short-lived connections entirely.
    /// Rates divide by measured elapsed time because the poll interval varies (1.5 s on the
    /// Connections page, 3 s elsewhere, 30 s in the background).
    func updateGatewayDevices(from items: [ConnectionItem]) {
        let nowTime = Date()

        // Every `gatewayDevices.removeAll()` site must also reset the byte bookkeeping, or a returning
        // device gets the old accumulator added to its live bytes. This check covers all of them.
        if gatewayDevices.isEmpty && !gatewayConnBytes.isEmpty {
            gatewayConnBytes.removeAll(keepingCapacity: false)
            gatewayClosedBytes.removeAll(keepingCapacity: false)
        }

        let elapsed = max(0.2, nowTime.timeIntervalSince(lastGatewaySampleAt))
        // A first sample has no interval to divide by; report totals, no rate.
        let hasBaseline = lastGatewaySampleAt != .distantPast
        lastGatewaySampleAt = nowTime

        // `localIPs` 由 `recordHistoryOnly` 每次快照刷新，这里不再自己采 getifaddrs。
        var liveUp = [String: Int64](), liveDown = [String: Int64]()
        var liveConns = [String: Int]()
        var seenIDs = Set<String>()
        // 用位掩码累计端口指纹，避免在热路径上建 Set。
        var identityMask = [String: Int]()

        for c in items {
            let srcIP = c.metadata.sourceIP ?? ""
            // 必须与连接页「来源」列同一口径，只收 .lan：其余 127/8、v6 fake-ip 与公网对端都不是已接入设备。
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

        // Keep the final byte counts of vanished connections on the device they belonged to.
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
            // A negative delta would mean the kernel reset its counters.
            let dUp = max(0, totalUp - dev.totalUpload)
            let dDown = max(0, totalDown - dev.totalDownload)
            dev.activeConnections = conns
            dev.uploadRate = hasBaseline ? Int64(Double(dUp) / elapsed) : 0
            dev.downloadRate = hasBaseline ? Int64(Double(dDown) / elapsed) : 0
            dev.totalUpload = totalUp
            dev.totalDownload = totalDown
            if conns > 0 { dev.lastSeen = nowTime }
            let fresh = DeviceIdentityResolver.identify(
                mac: gatewayMACs[ip],
                observedPorts: Self.ports(fromMask: identityMask[ip] ?? 0))
            // 逐字段保留旧值：设备空闲时没有端口指纹、ARP 也可能老化，不能让已认出的身份闪回「未知」。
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

        // Remove the accumulator together with the idle device so the two never drift apart.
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

    /// 顺序即位掩码的位序号。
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
            // ARP 表只覆盖同网段最近通信过的设备，跨三层网关时查不到属正常。条目数上限用于限制内存。
            self.gatewayMACs = map.count > 1024 ? [:] : map
        }
    }

    /// 解析 `/usr/sbin/arp -an`，在后台线程调用。
    /// 必须带超时：arp 一旦挂起，`arpRefreshInFlight` 会永久锁死，设备身份不再刷新。
    /// 超时返回 nil，由下一次限频刷新重试。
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

    /// Resident set size in bytes, the same number `ps -o rss` reports.
    ///
    /// Not `phys_footprint`: it also counts compressed memory, reads about 170–200 MB higher here,
    /// and the guard's thresholds are calibrated against RSS.
    /// Returning 0 on failure is safe: `AppMemoryGuardPolicy` treats it as healthy and does nothing.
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

    /// mihomo has no per-host close endpoint, so this fires one DELETE per cached active connection.
    /// Matches on dstIP when host is empty.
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
