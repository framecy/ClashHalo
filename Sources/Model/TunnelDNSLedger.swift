import Foundation

// MARK: - 系统 DNS 重定向的记账层（解耦核心）
//
// 不变量：
// 1. `.tun` 与 `.proxy` 各持独立的 service pin 与快照，互不覆盖。
// 2. 快照只在读取成功时落盘；读取失败就放弃本轮重定向，下一拍再试。
// 3. 写系统 DNS 之前先落 pending，写成功才转正，写失败立即删除记录。
// 4. 恢复失败保留账本，退出路径也一样，否则系统 DNS 会永久钉在黑洞地址上。

/// 系统 DNS 重定向的属主。
///
/// - `.tun`：指向 fake-ip 网关（198.18.x）。该地址只在隧道活着时可达，隧道
///   一死就是全网解析黑洞，所以它的账本绝不能丢。
/// - `.proxy`：系统代理 + `enhanced-mode: redir-host` 时指向 127.0.0.1:53。
///   fake-ip 模式下不可写，否则不走代理的应用会连到不可路由的假地址。
enum DNSRedirectOwner: String, CaseIterable {
    case tun
    case proxy

    var label: String {
        switch self {
        case .tun: return "TUN fake-ip 网关"
        case .proxy: return "系统代理 127.0.0.1"
        }
    }

    // MARK: key 命名空间
    //
    // `.tun` 必须沿用历史 key 名：旧版本写下的记录仍要可读可清，否则升级会把
    // 在账的重定向变成无主残留。

    var overriddenKey: String {
        self == .tun ? "tun.dns.overridden" : "proxy.dns.overridden"
    }
    var savedKey: String {
        self == .tun ? "tun.dns.saved" : "proxy.dns.saved"
    }
    /// 重定向写入的网络服务名（默认服务会在 enable/restore 之间漂移）。
    var serviceKey: String {
        self == .tun ? "tun.dns.service" : "proxy.dns.service"
    }
    /// 「写入已发起但尚未确认」的标记，覆盖写完还没记账就崩溃的窗口。
    var pendingKey: String {
        self == .tun ? "tun.dns.pending" : "proxy.dns.pending"
    }
}

struct DNSLedgerRecord: Equatable {
    var owner: DNSRedirectOwner
    /// pin 住的网络服务名；`""` = 未 pin（旧版本记录）。
    var service: String
    /// 原 DNS 快照；`""` = 快照缺失（旧版本记录）。
    var snapshot: String
    /// `false` = pending：写入已发起但未确认成功。
    var committed: Bool

    var summary: String {
        "\(owner.label)｜服务 \(service.isEmpty ? "未 pin" : service)"
            + "｜快照 \(snapshot.isEmpty ? "缺失" : snapshot)"
            + "｜\(committed ? "已确认" : "pending")"
    }
}

enum DNSLedgerCodec {
    /// 「该服务本来没有配 DNS」的哨兵值，即 `networksetup -setdnsservers`
    /// 清空 DNS 所需的字面量。
    static let emptySentinel = "Empty"

    /// 空列表编码成哨兵而不是 `""`：`""` 专表「快照缺失」，哨兵表示「确认过
    /// 没有 DNS」。
    static func encode(_ servers: [String]) -> String {
        let cleaned = servers.map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        return cleaned.isEmpty ? emptySentinel : cleaned.joined(separator: ",")
    }

    /// `""`（快照缺失）与 `"Empty"` 都还原成 `["Empty"]`，让服务回到 DHCP 下发的
    /// DNS；空列表会写成一个语法错误的调用。
    static func decode(_ raw: String) -> [String] {
        let trimmed = raw.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty, trimmed != emptySentinel else { return [emptySentinel] }
        let parts = trimmed.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
        let cleaned = parts.filter { !$0.isEmpty }
        return cleaned.isEmpty ? [emptySentinel] : cleaned
    }

    /// sweep 专用：剔除快照里的 fake-ip 地址。旧版本可能把 198.18.x 当成用户原值
    /// 存过，直接回写等于把黑洞重新钉回去。剔完为空则回到 DHCP。
    static func sanitizedRestoreTarget(fromSnapshot raw: String) -> [String] {
        let kept = decode(raw).filter { $0 != emptySentinel && !TUNDNSAddress.isFakeIPResolver($0) }
        return kept.isEmpty ? [emptySentinel] : kept
    }
}

protocol DNSLedgerStore: AnyObject {
    func string(forKey key: String) -> String?
    func bool(forKey key: String) -> Bool
    func setString(_ value: String?, forKey key: String)
    func setBool(_ value: Bool, forKey key: String)
}

extension UserDefaults: DNSLedgerStore {
    func setString(_ value: String?, forKey key: String) {
        if let value { set(value, forKey: key) } else { removeObject(forKey: key) }
    }
    func setBool(_ value: Bool, forKey key: String) {
        set(value, forKey: key)
    }
}

protocol SystemDNSDriving {
    /// 三态：nil = 读取失败（超时/无默认服务），`[]` = 确认没有配 DNS。
    func currentDNS(service: String?) async -> [String]?
    @discardableResult
    func applyDNS(_ servers: [String], service: String?) async -> Bool
    func defaultService() async -> String?
}

// 生产适配器 `EngineControlDNSDriver` 在 `Sources/XPC/EngineControl.swift`。
// 本文件不可引入 impure 依赖，回归套件 Tests/DNSLedger 要单独编译它。

/// 系统 DNS 重定向记账的唯一属主。其他代码一律走这里的 API，**不要直接读写 `kDNS*Key`**。
enum TunnelDNSLedger {

    /// Protects injected dependencies AND multi-key UserDefaults snapshots.
    /// Never held across `await`; cross-await mutual exclusion uses `txnLock`.
    private static let stateLock = NSLock()

    private static var _store: DNSLedgerStore = UserDefaults.standard
    private static var _driver: SystemDNSDriving = EngineControlDNSDriver()
    private static var _logSink: (String) -> Void = { NSLog("[ClashHalo DNSLedger] %@", $0) }

    /// Serializes redirect / restore / restoreAll across `await`, so two owners or
    /// MainActor vs background cleanup cannot interleave between reading the
    /// ledger, applying DNS and committing.
    private static let txnLock = AsyncLock()

    static var store: DNSLedgerStore {
        get { stateLock.lock(); defer { stateLock.unlock() }; return _store }
        set { stateLock.lock(); defer { stateLock.unlock() }; _store = newValue }
    }
    static var driver: SystemDNSDriving {
        get { stateLock.lock(); defer { stateLock.unlock() }; return _driver }
        set { stateLock.lock(); defer { stateLock.unlock() }; _driver = newValue }
    }
    static var logSink: (String) -> Void {
        get { stateLock.lock(); defer { stateLock.unlock() }; return _logSink }
        set { stateLock.lock(); defer { stateLock.unlock() }; _logSink = newValue }
    }

    private static var currentStore: DNSLedgerStore {
        stateLock.lock(); defer { stateLock.unlock() }
        return _store
    }
    private static var currentDriver: SystemDNSDriving {
        stateLock.lock(); defer { stateLock.unlock() }
        return _driver
    }

    private static func emit(_ msg: String, _ log: ((String) -> Void)?) {
        let line = msg.hasPrefix("[DNSLedger]") ? msg : "[DNSLedger] " + msg
        if let log { log(line); return }
        let sink: (String) -> Void
        stateLock.lock()
        sink = _logSink
        stateLock.unlock()
        sink(line)
    }

    // MARK: 读

    static func record(for owner: DNSRedirectOwner) -> DNSLedgerRecord? {
        let st = currentStore
        stateLock.lock()
        defer { stateLock.unlock() }
        let committed = st.bool(forKey: owner.overriddenKey)
        let pending = st.bool(forKey: owner.pendingKey)
        guard committed || pending else { return nil }
        return DNSLedgerRecord(owner: owner,
                               service: st.string(forKey: owner.serviceKey) ?? "",
                               snapshot: st.string(forKey: owner.savedKey) ?? "",
                               committed: committed)
    }

    /// 该属主是否持有已确认的重定向（不含 pending）。
    static func isActive(_ owner: DNSRedirectOwner) -> Bool {
        let st = currentStore
        stateLock.lock(); defer { stateLock.unlock() }
        return st.bool(forKey: owner.overriddenKey)
    }

    static func isAnyActive() -> Bool {
        stateLock.lock(); defer { stateLock.unlock() }
        let st = _store
        return DNSRedirectOwner.allCases.contains {
            st.bool(forKey: $0.overriddenKey) || st.bool(forKey: $0.pendingKey)
        }
    }

    static func activeOwners() -> [DNSRedirectOwner] {
        stateLock.lock(); defer { stateLock.unlock() }
        let st = _store
        return DNSRedirectOwner.allCases.filter {
            st.bool(forKey: $0.overriddenKey) || st.bool(forKey: $0.pendingKey)
        }
    }

    /// 某属主 pin 的服务名（`""` = 未 pin）。
    static func pinnedService(for owner: DNSRedirectOwner) -> String {
        let st = currentStore
        stateLock.lock(); defer { stateLock.unlock() }
        return st.string(forKey: owner.serviceKey) ?? ""
    }

    // MARK: 写

    /// 把系统 DNS 重定向到 `servers`，并记账。幂等。
    ///
    /// - Returns: 系统 DNS 是否确实被写成 `servers`。false 时账本已回滚，
    ///   调用方可以下一拍重试。
    @discardableResult
    static func redirect(owner: DNSRedirectOwner,
                         servers: [String],
                         service: String? = nil,
                         log: ((String) -> Void)? = nil) async -> Bool {
        await txnLock.acquire()
        defer { txnLock.release() }
        return await redirectLocked(owner: owner, servers: servers, service: service, log: log)
    }

    private static func redirectLocked(owner: DNSRedirectOwner,
                                       servers: [String],
                                       service: String? = nil,
                                       log: ((String) -> Void)? = nil) async -> Bool {
        // `??` 右侧是 autoclosure，不能 await。
        let target: String?
        if let service, !service.isEmpty {
            target = service
        } else {
            target = await currentDriver.defaultService()
        }
        let targetName = target ?? "默认"

        // 服务漂移：旧 pin 服务上的重定向如果不先还原，会变成无主残留，用户把
        // 默认服务切回去时就是解析黑洞。
        if let existing = record(for: owner),
           !existing.service.isEmpty,
           let target,
           existing.service != target {
            emit("\(owner.label)：默认服务已从 \(existing.service) 漂移到 \(target)，先还原旧服务再重定向新服务", log)
            let restoredOld = await currentDriver.applyDNS(DNSLedgerCodec.decode(existing.snapshot),
                                                    service: existing.service)
            if restoredOld {
                emit("\(owner.label)：旧服务 \(existing.service) 已按快照还原", log)
            } else {
                // 旧服务还原失败不阻断接管：不接管新服务就是当下的黑洞，旧服务的
                // 残留由 sweepOrphanedTunnelDNS 按观测状态清理。
                emit("\(owner.label)：旧服务 \(existing.service) 还原失败，仍接管新服务（旧服务残留交 sweep 兜底）", log)
            }
            clear(owner: owner)
        }

        // 属主接管：继承对方的快照，保证最终还原到「任何重定向之前」的真值。
        // 这里不可清对方账本，要等 applyDNS 确认成功：提前清账后若写入失败，
        // 系统 DNS 仍是对方的重定向，却再没有快照可以还原。
        var inherited: String? = nil
        var takeoverOwners: [DNSRedirectOwner] = []
        for other in DNSRedirectOwner.allCases where other != owner {
            guard let rec = record(for: other) else { continue }
            // 服务相同才算接管。对方未 pin 是旧版本记录，写的是当时的默认服务。
            guard rec.service.isEmpty || rec.service == (target ?? "") else { continue }
            inherited = rec.snapshot
            takeoverOwners.append(other)
            emit("\(owner.label) 接管 \(other.label) 的重定向（\(rec.summary)），继承其快照以保证可还原到任何重定向之前", log)
        }

        // 已有同服务快照则沿用：重新快照会把我们自己写进去的解析器当成用户
        // 原值，恢复后仍是黑洞。
        let snapshot: String
        if let existing = record(for: owner), existing.service == (target ?? "") {
            snapshot = existing.snapshot
            emit("\(owner.label)：沿用既有快照（\(snapshot)），不重复快照", log)
        } else if let inherited {
            snapshot = inherited
        } else {
            guard let original = await currentDriver.currentDNS(service: target) else {
                // 读取失败 ≠ 没有 DNS。把 nil 存成 "Empty"，恢复时会把用户真实
                // 配置（可能是公司内网 DNS）洗成 DHCP。
                emit("\(owner.label)：读取服务 \(targetName) 的原 DNS 失败，放弃本轮重定向（快照缺失则将来无法还原，宁可不写）", log)
                return false
            }
            // 当前系统 DNS 里可能已带 fake-ip 地址（我们上次没记上账，或别的
            // 内核的残留），存下来会在恢复时把黑洞钉回系统，所以先剔除。没有
            // 用户会手填 198.18.x.x 当解析器。剔完为空即回到 DHCP。
            let cleaned = original.filter { !TUNDNSAddress.isFakeIPResolver($0) }
            if cleaned.count != original.count {
                let dropped = original.filter { TUNDNSAddress.isFakeIPResolver($0) }
                emit("\(owner.label)：快照剔除了 fake-ip 地址 \(dropped.joined(separator: ","))（那是重定向/残留，不是用户原值）", log)
            }
            snapshot = DNSLedgerCodec.encode(cleaned)
        }

        // pending 必须先落盘，再写系统 DNS。
        writePending(DNSLedgerRecord(owner: owner,
                                     service: target ?? "",
                                     snapshot: snapshot,
                                     committed: false))
        let ok = await currentDriver.applyDNS(servers, service: target)
        guard ok else {
            // 没有写入就不留记录，否则后续 restore 会还原一次从未发生的重定向，
            // 健康巡检也会误判重定向仍在生效。
            clear(owner: owner)
            emit("\(owner.label)：写入 \(servers.joined(separator: ",")) 到服务 \(targetName) 失败，已回滚账本（系统 DNS 未变，待下拍重试）", log)
            return false
        }
        commit(owner: owner)
        // 必须在 commit 之后才清被接管属主的账本。两步之间崩溃时两账并存是
        // 安全的（快照指向同一份真值，restoreAll 幂等），反过来会留下无主残留。
        for other in takeoverOwners {
            clear(owner: other)
        }
        emit("\(owner.label)：系统 DNS 已重定向到 \(servers.joined(separator: ","))（\(record(for: owner)?.summary ?? "记账缺失")）", log)
        return true
    }

    /// 还原某属主的系统 DNS 并清账。幂等：无账即视为成功。
    /// **只在写成功后清 key**，写失败保留账本供下次重试。
    ///
    /// - Returns: 是否已无需再还原（本来就无账，或还原写成功）。
    @discardableResult
    static func restore(owner: DNSRedirectOwner,
                        log: ((String) -> Void)? = nil) async -> Bool {
        await txnLock.acquire()
        defer { txnLock.release() }
        return await restoreLocked(owner: owner, log: log)
    }

    private static func restoreLocked(owner: DNSRedirectOwner,
                                      log: ((String) -> Void)? = nil) async -> Bool {
        guard let rec = record(for: owner) else { return true }
        let drv = currentDriver
        let servers = DNSLedgerCodec.decode(rec.snapshot)
        var ok = await drv.applyDNS(servers, service: rec.service.isEmpty ? nil : rec.service)
        if !ok, !rec.service.isEmpty {
            emit("\(owner.label)：原服务 \(rec.service) 不可用，回退当前默认服务", log)
            ok = await drv.applyDNS(servers, service: nil)
        }
        guard ok else {
            emit("\(owner.label)：恢复写入失败，**保留账本待重试**（\(rec.summary)）", log)
            return false
        }
        clear(owner: owner)
        emit("\(owner.label)：系统 DNS 已还原为 \(servers.joined(separator: ","))，账本已清", log)
        return true
    }

    @discardableResult
    static func restoreAll(log: ((String) -> Void)? = nil) async -> Bool {
        await txnLock.acquire()
        defer { txnLock.release() }
        var allOK = true
        for owner in DNSRedirectOwner.allCases {
            guard record(for: owner) != nil else { continue }
            let ok = await restoreLocked(owner: owner, log: log)
            allOK = allOK && ok
        }
        return allOK
    }

    /// 只清账本、不动系统 DNS。供 sweep 在整轮没有残留、没有写失败时使用。
    static func clear(owner: DNSRedirectOwner) {
        stateLock.lock()
        defer { stateLock.unlock() }
        let st = _store
        st.setBool(false, forKey: owner.overriddenKey)
        st.setBool(false, forKey: owner.pendingKey)
        st.setString(nil, forKey: owner.savedKey)
        st.setString(nil, forKey: owner.serviceKey)
    }

    /// 仅诊断/测试用；生产路径请走 `restore`。
    static func clearAll() {
        stateLock.lock()
        defer { stateLock.unlock() }
        let st = _store
        for owner in DNSRedirectOwner.allCases {
            st.setBool(false, forKey: owner.overriddenKey)
            st.setBool(false, forKey: owner.pendingKey)
            st.setString(nil, forKey: owner.savedKey)
            st.setString(nil, forKey: owner.serviceKey)
        }
    }

    // MARK: 内部

    private static func writePending(_ rec: DNSLedgerRecord) {
        stateLock.lock()
        defer { stateLock.unlock() }
        let st = _store
        st.setString(rec.snapshot, forKey: rec.owner.savedKey)
        st.setString(rec.service, forKey: rec.owner.serviceKey)
        st.setBool(true, forKey: rec.owner.pendingKey)
        st.setBool(false, forKey: rec.owner.overriddenKey)
    }

    private static func commit(owner: DNSRedirectOwner) {
        stateLock.lock()
        defer { stateLock.unlock() }
        let st = _store
        st.setBool(true, forKey: owner.overriddenKey)
        st.setBool(false, forKey: owner.pendingKey)
    }
}

/// FIFO async mutual-exclusion lock, non-reentrant. Safe to hold across
/// suspension points, unlike NSLock and NSRecursiveLock.
final class AsyncLock: @unchecked Sendable {
    private let lock = NSLock()
    private var isLocked = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func acquire() async {
        await withCheckedContinuation { cont in
            lock.lock()
            if !isLocked {
                isLocked = true
                lock.unlock()
                cont.resume()
            } else {
                waiters.append(cont)
                lock.unlock()
            }
        }
    }

    func release() {
        lock.lock()
        let next = waiters.isEmpty ? nil : waiters.removeFirst()
        if next == nil { isLocked = false }
        lock.unlock()
        next?.resume()
    }
}
