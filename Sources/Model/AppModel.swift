import Foundation
import Combine
import SwiftUI
import AppKit
import Network
import SystemConfiguration
import ServiceManagement

// Central app state & orchestration hub. Domain logic is split into extensions:
//   AppModel+Proxies.swift      — groups / nodes / selection / latency
//   AppModel+Connections.swift  — traffic / connections / dashboard / cache
//   AppModel+Config.swift       — profiles / config / switches / rules
// This file keeps the shared state and the lifecycle (start/reconnect/streams).

/// High-frequency counters the UI shows but nothing else reacts to.
///
/// Kept off `AppModel` on purpose — see the `live` property there for why. Add
/// something here only if it updates on the order of once a second *and* is
/// consumed by a small, self-contained piece of UI; anything the app's own logic
/// branches on belongs on `AppModel`, where observers expect to be woken.
struct TrafficSample: Equatable {
    let at: Date
    let up: Double
    let down: Double
}

@MainActor final class LiveMetrics: ObservableObject {
    /// Kernel resident size, bytes — the same number `ps -o rss` reports.
    ///
    /// Not mihomo's `/memory`: that is Go heap inuse, which is real memory but
    /// not residency — a two-hour capture held 363 MB of heap against 148 MB
    /// resident because macOS had compressed the difference. RSS is what the
    /// guard's actions can actually move. See `KernelMemoryGuardPolicy`.
    @Published var memory: Int64 = 0
    /// This app's resident size, MB.
    @Published var appMemoryMB = 0.0
    @Published var curDown: Int64 = 0
    @Published var curUp: Int64 = 0
    @Published var downSeries: [Double] = Array(repeating: 0, count: 120)
    @Published var upSeries: [Double] = Array(repeating: 0, count: 120)
    /// Timestamped ring buffer kept even while the dashboard/menu bar are
    /// hidden. `downSeries`/`upSeries` remain the published visible window.
    private(set) var ring: [TrafficSample] = []
    private let ringCapacity = 600
    private var lastRecordedAt = Date.distantPast

    func recordTraffic(up: Double, down: Double, at: Date = Date(), minInterval: TimeInterval = 1.0) {
        guard at.timeIntervalSince(lastRecordedAt) >= minInterval else { return }
        lastRecordedAt = at
        ring.append(TrafficSample(at: at, up: up, down: down))
        if ring.count > ringCapacity { ring.removeFirst(ring.count - ringCapacity) }
    }

    func samples(in window: TimeInterval, now: Date = Date()) -> [TrafficSample] {
        let cutoff = now.addingTimeInterval(-window)
        return ring.filter { $0.at >= cutoff }
    }
}

/// Structured coverage view of the system proxy (P1 状态模型).
///
/// `systemProxyOn` remains the *effective* view (merged SCDynamicStore:
/// HTTP+HTTPS+SOCKS of the primary service) that every toggle binds to. This
/// carries what that merged view cannot express — which target network
/// services actually carry the proxy. It is refreshed at apply time (toggle /
/// restore acceptance); `syncSystemProxyState` resets it to `.off` whenever
/// the effective view says off, and leaves stale coverage detail in place
/// while on (per-service detail is only re-derived on the next apply).
struct SystemProxyStatus: Equatable {
    enum Mode: Equatable {
        /// Off (or nothing of ours landed).
        case off
        /// On and every target service carries HTTP+HTTPS+SOCKS.
        case active
        /// Effectively on, but at least one target service stayed direct —
        /// traffic on that uplink bypasses mihomo.
        case partial
    }
    var mode: Mode = .off
    /// Target services at the last acceptance check.
    var targetServices: [String] = []
    /// Services that failed to take the proxy at the last acceptance check.
    var failedServices: [String] = []
}

/// 直连网段采纳记录的 UserDefaults 键。放在类型外，供属性默认值与测试共用。
let kDirectExcludeAcceptedKey = "tun.directExclude.accepted"

@MainActor final class AppModel: ObservableObject {
    static let shared = AppModel()
    let api = MihomoClient.shared
    let engine = EngineControl.shared
    let store = ConfigStore()
    let history = TrafficHistory()
    let updater = AppUpdater.shared
    let mcp = MCPController()

    // Throttle for verifyGatewayConfig's "helper unreachable" log so a dead
    // LaunchDaemon doesn't flood KernelLog every 30s poll cycle.
    private var lastGatewayHelperFailLog: Date = .distantPast
    /// Earliest time the Gateway health check may skip re-asserting sysctl.
    /// Reset to `.distantPast` on failure so a broken state retries at once.
    private var gatewaySysctlRefreshDue: Date = .distantPast
    /// 下一次「网关 DNS 真实查询」体检的时刻。
    ///
    /// 一次体检 = 1 次回环查询 + 每个局域网地址 1 次查询，都是 1.2 s 预算的
    /// UDP 报文——没有 fork、没有特权、不解析任何人类可读输出（旧实现 fork
    /// `netstat` 再匹配 `*.53`，在 macOS 27 上从这里 fork 出来的 netstat 一个
    /// 字节都不输出，于是 12 次启动 12 次误判，见 `GatewayDNSHealth.swift`）。
    ///
    /// 健康时 60 s 一次；不健康时降到 300 s 但**继续看**——「已停止自动重载」
    /// 不等于「不再观察」，旧实现把这两件事混成了同一个开关。
    private var gatewayDNSProbeDue: Date = .distantPast
    /// 本轮「局域网地址上没有应答」是否已经报告过（日志 + toast 只说一次，
    /// 恢复时再清掉并打一条恢复记录）。
    private var gatewayDNSWarned = false
    /// 健康时的低频心跳，给现场留可核对的痕迹。
    private var gatewayDNSHeartbeatDue: Date = .distantPast
    /// 失败日志的节流（同一结论 5 分钟内只说一次）。
    private var lastGatewayDNSFailLog: Date = .distantPast
    private var lastGatewayDNSFailKey = ""
    /// 最近一次网关 DNS 体检结论，给后台心跳一句话用。
    private var lastGatewayDNSVerdict: GatewayDNSVerdict?
    /// 最近一次真实查询网关 DNS 的时刻。后台心跳据此说明"自愈链路多久没动过"，
    /// 这是隐藏窗口期间唯一能证明查询还在跑的量。
    private var lastGatewayDNSProbeAt: Date?
    /// 60 s 后台安全巡检的实际执行次数（含隐藏态）。
    private var backgroundWatchTicks = 0
    /// 启动后给内核留的绑定期：`kernel ready` 只代表控制 API 起来了，DNS 监听
    /// 是随后才 bind 的（本机实测两者可以差数百毫秒到数秒）。首次体检排在这个
    /// 宽限之后，否则「内核正在起」会被读成「监听没了」。
    static let kGatewayDNSStartupGrace: TimeInterval = 20
    /// Earliest time a *declaration* repair may reload again, and how many in a
    /// row have failed to stick. A profile switch clearing the overrides is both
    /// real and fixable — and it is the **only** fault allowed to reload the
    /// kernel — but it still must not reload every minute forever if something
    /// upstream keeps rewriting the file back.
    private var gatewayDeclareRepairDue: Date = .distantPast
    private var gatewayDeclareRepairFailures = 0

    // Navigation + theme
    // didSet guards: same-value @Published writes still fire didSet, and every
    // reconcile run rebuilds pollTask with fire-immediately dues (a heavy
    // refreshConfigs burst). Route clicks, window focus and menu-bar toggles
    // must not each pay that cost.
    @Published var route = "dashboard" {
        didSet {
            guard route != oldValue else { return }
            reconcileActiveStreams()
        }
    }
    /// Command palette visibility (⌘K). Driven from the app menu and ContentView.
    @Published var commandPaletteVisible = false
    @Published var isMainWindowVisible = false {
        didSet {
            guard isMainWindowVisible != oldValue else { return }
            reconcileActiveStreams()
        }
    }
    @Published var isMenuBarVisible = false {
        didSet {
            guard isMenuBarVisible != oldValue else { return }
            reconcileActiveStreams()
        }
    }
    @Published var isConnectionsPageActive = false {
        didSet {
            guard isConnectionsPageActive != oldValue else { return }
            reconcileActiveStreams()
        }
    }
    /// 连接页**真的在屏**（窗口可见 + 页面选中的那个）才算活跃。
    ///
    /// 这条 `&& isMainWindowVisible` 不是保险丝而是判据修正：`onDisappear` 在
    /// 窗口隐藏时并不保证触发，flag 会停在 true，而「连接页有自己的 1.5 s 轮询」
    /// 这句豁免前提是一个能看见的页面。旧实现拿裸 flag 豁免，结果隐藏窗口后
    /// 前台循环里的 /connections 抓取全被跳过，看板和流量历史一起冻住。
    var connectionsPageLive: Bool { isConnectionsPageActive && isMainWindowVisible }
    // Connection status
    @Published var reachable = false {
        didSet {
            // reachable transition must reconcile streams: the window can be
            // visible while the kernel is briefly unreachable (restart,
            // sleep). When reachable flips back to true, streams must restart
            // — without this, traffic/memory WebSockets stay nil after a
            // reconnect that completes while the window is already visible,
            // and the dashboard shows all-zero cards until a manual route
            // change or window visibility toggle.
            if oldValue != reachable {
                // LIFE-11（AppModel 半边）：不可达期间重开主窗口时，UI 侧的
                // didBecomeKey 断言被 `if M.reachable` 门挡住，flag 停在 false；
                // 恢复可达时按真实窗口状态补一次。只在「titled 主窗口确实在屏
                // 而 flag 为假」时置真——置假仍归 UI 事件（onDisappear / 最小化 /
                // ⌘W），这里不碰，避免与 UI 域的判定半边冲突。本 App 只有一个
                // titled 窗口（Window("ClashHalo", id: "main")），与 activateApp
                // 的窗口枚举同一口径。
                if reachable && !isMainWindowVisible {
                    let mainOnScreen = NSApp.windows.contains {
                        $0.styleMask.contains(.titled) && $0.isVisible && !$0.isMiniaturized
                    }
                    if mainOnScreen { isMainWindowVisible = true }
                }
                reconcileActiveStreams()
            }
        }
    }
    @Published var version = "?"
    @Published var mode = "rule"          // rule / global / direct
    @Published var uploadTotal: Int64 = 0
    @Published var downloadTotal: Int64 = 0
    @Published var gatewayDevices: [String: GatewayDevice] = [:]
    /// 本机所有非环回网卡地址（`getifaddrs`），随连接快照刷新、等值短路。
    /// 连接「来源」判定（`ConnOriginClassifier`）要用它把「本机进程」与「局域网设备」
    /// 分开；连接表可选「来源」列会逐行求值，不能每行调一次 `NetScanner.interfaces()`。
    @Published var localIPs: Set<String> = []
    /// IP → 归一化 MAC，来自 `arp -an`（限频刷新，见 `refreshDeviceIdentitiesIfNeeded`）。
    /// 不发布：设备列表本身是 `@Published`，身份跟着设备一起刷新。
    var gatewayMACs: [String: String] = [:]
    var arpRefreshInFlight = false
    var lastARPRefreshAt: Date = .distantPast
    /// Last-seen absolute byte counts for every *gateway client* connection,
    /// keyed by connection id. Kept separately from `prevConnBytes` on purpose:
    /// that dictionary is capped, trimmed and cleared by the memory guards, and
    /// losing an entry there would silently drop a device's traffic. This one
    /// only ever holds LAN clients' connections, so it stays small.
    var gatewayConnBytes: [String: (ip: String, up: Int64, down: Int64)] = [:]
    /// Per-device bytes carried over from connections that have already closed.
    var gatewayClosedBytes: [String: (up: Int64, down: Int64)] = [:]
    /// When `updateGatewayDevices` last ran — the denominator for per-device
    /// rates, which must be measured rather than assumed because the caller's
    /// cadence varies between 1 s, 1.5 s, 3 s and 30 s.
    var lastGatewaySampleAt: Date = .distantPast

    // Proxies
    @Published var groups: [ProxyGroup] = []
    @Published var nodes: [String: Node] = [:]    // name → node
    @Published var testing: Set<String> = []
    @Published var proxiesLoading = false
    @Published var proxiesError: String?
    /// Maps proxy node name → proxy-provider name for nodes sourced from proxy-providers.
    /// Used by the test engine to route healthcheck via /providers/proxies/{provider}/healthcheck.
    var nodeToProvider: [String: String] = [:]

    /// 订阅（provider）最近一次刷新失败的原因：provider 名 → 中文原因。
    ///
    /// 为什么放在 AppModel 而不是只打日志：mihomo 的 `GET /providers/proxies` 对
    /// 失败订阅只回 `proxies: []`（没有 error 字段），唯一能拿到原因的地方是
    /// `PUT` 的 503 正文，而且只在刷新那一刻存在。刷新结果必须留到界面上能看到
    /// 的地方——订阅页用它给卡片打「失败原因」角标。每次刷新开始时清空。
    @Published var providerIssues: [String: String] = [:]

    // Connections (temporary caches for compatibility)
    @Published var activeConnectionsCount = 0
    var cachedConns: [Conn] = []
    var cachedClosedConnections: [Conn] = []
    var prevConnBytes: [String: (up: Int64, down: Int64)] = [:]
    var activeConnsSet: Set<String> = []
    var totalConnsCount = 0

    /// Hard ceiling on how many `Conn` rows stay resident.
    ///
    /// `cachedConns` is replaced wholesale each tick, so it never grows without
    /// bound in the literal sense — but a download / P2P burst can push several
    /// thousand live connections, and each `Conn` carries 14 `String` fields
    /// (~300–800 B). Keeping the whole set resident means multiple MB of freshly
    /// allocated strings per tick, which is what actually fragments the heap.
    /// Rows are sorted by rate before truncation, so what gets dropped is always
    /// the idle tail; the count shown in the UI comes from
    /// `activeConnectionsCount`, which stays exact.
    static let maxCachedConns = 2000
    /// Closed-connection ring is user-facing history only — same reasoning.
    static let maxClosedConns = 200

    /// Per-second telemetry, deliberately **not** published on this object.
    ///
    /// `AppModel` carries 44 `@Published` properties and a dozen views observe it,
    /// so `ObservableObject` semantics turn any one mutation into an invalidation
    /// of every observer: a traffic tick re-laid-out the sidebar, the toolbar and
    /// every page, once a second, for as long as data was flowing. That is the
    /// re-render storm `sample` kept catching in `StackLayout.sizeThatFits`.
    ///
    /// Nesting an `ObservableObject` breaks the propagation — a change here does
    /// not notify AppModel's observers — which is precisely the point. Views that
    /// display these numbers observe `live` directly (see `LiveMetricsView`s in
    /// the dashboard), so the invalidation is scoped to the few small subviews
    /// that actually change.
    let live = LiveMetrics()
    @AppStorage("trafficRefreshInterval") public var trafficRefreshInterval: Double = 2.0
    @Published var dash = DashStats()
    var lastUIUpdate = Date.distantPast


    // Config
    @Published var configs: [String: Any] = [:]

    // Rules
    @Published var rules: [RuleEntry] = []

    // Kernel Logs (Startup/Process logs)
    // Make this the canonical home for the in-flight apply flag.
    @Published var pendingApplyID: String? = nil
    @Published private(set) var kernelLogs: [String] = []
    /// 未发布的暂存缓冲 + 合并节拍（2026-10-15 崩溃修复）。
    ///
    /// macOS 26A428 上 SwiftUI 会把高频图事务延迟到协作线程池刷新
    /// （GraphHost.asyncTransaction → flushTransactions），延迟刷新携带
    /// 菜单栏/主菜单更新时与主线程的 AppKit 布局并发 → `NSStatusItem
    /// setVisible:` / `-[NSMenu itemArray]` 断言 abort。两份崩溃报告
    /// （07:16:24 / 07:21:12）零应用帧，纯框架竞态；碰撞概率正比于
    /// 图事务量。旧实现 logKernel 每写一行都 @Published append ——
    /// 整棵 ContentView 树 + 菜单栏图标 + 主菜单全量失效，启动 1.2s 内
    /// 十几笔事务（新版日志行更多：账本/pin/探针不再饿死），恰好撞上
    /// 窗口布局期。
    ///
    /// 现改为 0.3s 合并发布：突发期事务量降一个数量级；文件日志
    /// （appendAppLog）仍逐行同步写，事后诊断能力不减；日志页面最多
    /// 延迟 0.3s 刷新，无感。全部状态只在 MainActor 上触碰。
    private var pendingLogLines: [String] = []
    private var logFlushScheduled = false

    func logKernel(_ msg: String) {
        let line = "[\(Self.logDF.string(from: Date()))] \(msg)"
        pendingLogLines.append(line)
        print("KernelLog: \(msg)")
        Self.appendAppLog(line)
        guard !logFlushScheduled else { return }
        logFlushScheduled = true
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 300_000_000)
            guard let self else { return }
            self.logFlushScheduled = false
            guard !self.pendingLogLines.isEmpty else { return }
            self.kernelLogs.append(contentsOf: self.pendingLogLines)
            self.pendingLogLines.removeAll(keepingCapacity: true)
            if self.kernelLogs.count > 100 {
                self.kernelLogs.removeFirst(self.kernelLogs.count - 100)
            }
        }
    }

    /// Persistent GUI-side log at `~/Library/Logs/ClashHalo/app.log`.
    ///
    /// The in-memory ring is capped at 100 lines and `print` is block-buffered
    /// when stdout is not a TTY, so neither survives long enough to diagnose a
    /// timing bug after the fact. The Helper has had `helper.log` all along;
    /// this is its GUI counterpart, and the two interleave by wall clock.
    /// Truncated at ~2 MB — diagnostics, not an audit trail.
    /// F15：appendAppLog 是 nonisolated——主线程的 logKernel 与退出清理 /
    /// 信号处理所在的全局队列会并发进来，整段文件操作由 appLogLock 串行化。
    /// 2026-11-17 审查：每行一次「开文件→判大小→seek→写→关」在日志风暴下是
    /// 同步 IO 瓶颈（2026-09-12 形态 ~18MB/s）。改为锁保护下的缓冲：满 32 行
    /// 立即 flush，否则 0.5s 定界 flush；代价是崩溃丢尾部 ≤32 行——风暴期
    /// 不被磁盘 IO 拖死优先。退出清理走 flushAppLogNow() 兜底。
    private static let appLogLock = NSLock()
    private nonisolated(unsafe) static var appLogBuffer: [String] = []
    private nonisolated(unsafe) static var appLogFlushTask: Task<Void, Never>?

    nonisolated static func appendAppLog(_ line: String) {
        let stamped = "[\(appLogDF.string(from: Date()))] \(line)\n"
        var flushNow = false
        appLogLock.lock()
        appLogBuffer.append(stamped)
        if appLogBuffer.count >= 32 {
            flushNow = true
        } else if appLogFlushTask == nil {
            appLogFlushTask = Task.detached(priority: .utility) {
                try? await Task.sleep(nanoseconds: 500_000_000)
                Self.flushAppLogBuffer()
            }
        }
        appLogLock.unlock()
        if flushNow { Self.flushAppLogBuffer() }
    }

    /// 取走缓冲并一次性落盘。单飞语义：取 buffer 与清 task 标记都在锁内，
    /// 写文件在锁外（风暴期不长时间持锁）；append 的「是否需要排 flush」
    /// 判定也在同一把锁内，不存在丢失 flush 的窗口。
    nonisolated static func flushAppLogBuffer() {
        var lines: [String] = []
        appLogLock.lock()
        lines = appLogBuffer
        appLogBuffer.removeAll(keepingCapacity: true)
        appLogFlushTask = nil
        appLogLock.unlock()
        guard !lines.isEmpty else { return }
        let dir = NSHomeDirectory() + "/Library/Logs/ClashHalo"
        let path = dir + "/app.log"
        let fm = FileManager.default
        try? fm.createDirectory(atPath: dir, withIntermediateDirectories: true)
        guard let data = lines.joined().data(using: .utf8) else { return }
        if !fm.fileExists(atPath: path) { fm.createFile(atPath: path, contents: nil) }
        guard let h = try? FileHandle(forWritingTo: URL(fileURLWithPath: path)) else { return }
        defer { try? h.close() }
        if let size = try? h.seekToEnd(), size > 2_000_000 {
            try? h.truncate(atOffset: 0)
        }
        _ = try? h.seekToEnd()
        h.write(data)
    }

    /// 退出清理 / 信号路径的同步兜底：把缓冲里还没到定界的行全部落盘。
    nonisolated static func flushAppLogNow() {
        Self.flushAppLogBuffer()
    }

    // MARK: 连接快照失败留痕

    /// 连接快照获取失败的限频留痕（2026-11-17 审查）。单次瞬态可容忍（轮询
    /// 原有约定），但内核长时间假死时「数据停更」零留痕会让排查只能靠猜——
    /// 对齐 noteConfigFetchFailure 的 30s 限频口径，不因 3s 轮询刷爆日志。
    private var connFetchFailStreak = 0
    private var connFetchFailLastLogged = Date.distantPast

    func noteConnectionsFetchFailure(_ error: Error) {
        connFetchFailStreak += 1
        let now = Date()
        // 连续两次拿不到快照就不再只是"这一拍运气不好"：内核要么在重载，要么
        // 已经走了。旧实现只写一行日志（还限频 30s），于是内核退出后 App 静默
        // 空转，直到下一次 `/configs` 失败才反应过来 —— 现场量到的 DNS 黑洞
        // 是 53 秒。这里主动把探活权交给 reconnect()（它拥有 DNS 回滚）。
        if connFetchFailStreak >= 2, reachable, throttleAllows("connFetch.reconnect", interval: 10) {
            logKernel("连接快照连续 \(connFetchFailStreak) 次获取失败（\(error.localizedDescription)），触发内核探活与恢复")
            Task { await self.reconnect() }
        }
        guard now.timeIntervalSince(connFetchFailLastLogged) >= 30 else { return }
        connFetchFailLastLogged = now
        let endpoint = "\(api.host):\(api.port)"
        logKernel("连接快照获取失败（连续 \(connFetchFailStreak) 次，端点 \(endpoint)，内核 pid \(kernelPIDDescription())）：\(error.localizedDescription)")
    }

    /// 内核进程号的诊断描述（用户模式可直读；根模式由 Helper 持有，App 只知
    /// 道"在跑/不在跑"）。写进日志是为了让"快照拿不到"能对上"哪个进程没了"。
    private func kernelPIDDescription() -> String {
        if let p = engine.userKernelProcess {
            return String(p.processIdentifier) + (p.isRunning ? "" : "（已退出）")
        }
        return engine.runningAsRoot ? "root 模式（由特权服务持有）" : "未知"
    }

    func noteConnectionsFetchSuccess() {
        connFetchFailStreak = 0
    }

    private static let appLogDF: DateFormatter = {
        let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"; return f
    }()

    // Master switches
    @Published var systemProxyOn = false
    /// Coverage detail behind `systemProxyOn` — see `SystemProxyStatus`.
    @Published var systemProxyStatus = SystemProxyStatus()
    @Published var tunOn = false {
        didSet {
            guard tunOn != oldValue else { return }
            // F17：意图翻转立刻按住/释放 App Nap 断言，不再只靠 reconcile
            // 与 60s 巡检补——断言晚到一拍，巡检就可能被节流一拍。
            updateKeepAwakeAssertion()
        }
    }
    /// 限频时间戳表（日志与 toast 共用，键由调用点自己定）。
    ///
    /// 失败原因会被 3 s / 60 s 两种节拍重复撞见；不限频就等于把日志刷满，而刷满的
    /// 日志没有诊断价值，反复弹的 toast 只会训练用户忽略提示。
    var throttleStamps: [String: Date] = [:]
    /// 上一次写进日志的探测失败原因（P1-3）。只用于“原因变化才记录”，
    /// 不可达期间的重连重试因此不会刷屏。
    var lastLoggedProbeError: String?
    /// In-flight guard so the B10 auto-teardown (config says TUN on but interface
    /// gone) and the verifyTUNConfig 30 s probe don't both fire `applyTUNState`
    /// concurrently with a user toggle / restart. Re-arming it to `false`
    /// happens once that teardown lands and refreshConfigs reconciles `tunOn`.
    /// Internal (not `private`) so the `AppModel+Config` extension can access it.
    var tunAutoTeardownInFlight = false
    /// TUN IPv6 接管闸门（`TUNIPv6Health.Gate`，纯逻辑状态机）：未证实健康
    /// 即按断供处理，`tunPatchBody` 据此增删 `2000::/3` 排除项。运行时状态，
    /// 不落盘；由 30s 巡检 / 唤醒 / applyTUNState 前置采样推进。setter 故意
    /// internal：唯一推进点是 AppModel+Config 的 `refreshTUNIPv6Gate`。
    internal(set) var tunIPv6Gate = TUNIPv6Health.Gate()
    /// True while a TUN *data-plane* self-heal is mid-flight (probe-confirmed
    /// dead fd → full process rebuild). Distinct from `tunAutoTeardownInFlight`
    /// (which tears TUN *off* when the interface is gone) because recovery keeps
    /// TUN *desired on* and rebuilds the kernel. One anomaly may start at most
    /// one recovery; a second probe result while this is true is dropped.
    var tunDataPlaneRecoveryInFlight = false
    /// Consecutive-failure counter for the TUN data-plane DNS probe. Reset on
    /// success, on user-driven TUN off, and after a completed recovery cycle.
    /// See `TUNDataPlaneHealthState` / `Sources/Model/TUNDataPlaneProbe.swift`.
    var tunDataPlaneHealth = TUNDataPlaneHealthState()
    /// 巡检公网出口 HTTPS 探测的节流门：上一轮成功后 5 分钟、失败后 60 秒内
    /// 不重做（2026-11-20 实机「频繁弹 toast」反馈：30s 巡检每轮打真实 HTTPS，
    /// 节点 4s 抖动会被滑动窗口放大成自愈链连弹）。本地 fake-ip 探测仍每轮跑。
    var tunPublicEgressProbeDue: Date = .distantPast
    /// In-flight probe Task, cancelled when the user turns TUN off or the app
    /// is about to exit so a late result cannot restart a kernel the user no
    /// longer wants.
    var tunDataPlaneProbeTask: Task<Void, Never>?
    /// 探针合并调度状态（2026-10-14 审查中-9 修复）：
    /// - `tunProbeScheduledFireDate`：在排任务的预定触发时刻；合并调度取
    ///   min(既有, 新请求)，保证高频事件风暴只能把探针拉早/保持，永远推不
    ///   晚（旧实现每个事件都 cancel+重建倒计时，风暴下探针被无限顺延、
    ///   永不执行且零日志——整条数据面防线静默失效）。任务开始执行或被
    ///   取消时置 nil。
    /// - `tunProbeLastRunDate`：runner 最近一次实际开跑的时刻（饿死保底
    ///   判据：超过 2×delay 仍未跑成即强制立即排程）。
    /// - `tunProbeRunning`：探针轮执行中标志，维持「至多一轮在跑」的既有
    ///   不变量（合并调度的并入目标）。
    /// - `tunProbeMergeLogAt`：合并日志限频（风暴期 10s 至多一条；保底日志
    ///   不限频）。
    var tunProbeScheduledFireDate: Date?
    var tunProbeLastRunDate: Date?
    var tunProbeRunning = false
    var tunProbeMergeLogAt: Date = .distantPast
    /// Earliest time a new data-plane recovery may start. Prevents a recovery
    /// that itself restarts the kernel (and fires path-update storms) from
    /// immediately re-entering recovery on the next poll.
    var tunDataPlaneRecoveryCooldownUntil: Date = .distantPast
    /// Config-OFF zombie TUN state (pinned utun still UP and still owning
    /// routes while `tunOn == false`) — see `sweepZombieTUN`. Two strikes
    /// (consecutive 30 s detections) confirm before anything fires; the remedy
    /// is a kernel restart only — the broad privileged `cleanupTUNResidual`
    /// would also sweep a co-resident proxy VPN's healthy 198.18 tunnel, so it
    /// stays a post-restart fallback for residue that outlived its holder.
    /// After three restarts that failed to stick we stand down behind a long
    /// cooldown: a remedy that does not land must never become a restart loop.
    var zombieTunStrikes = 0
    var zombieTunRestarts = 0
    var zombieTunRepairInFlight = false
    /// Minimum gap between two zombie-TUN remedies (a restart itself fires
    /// path-update storms; the sweep must not chase its own tail).
    var zombieTunCooldownUntil: Date = .distantPast
    /// TUN self-loop sentinel — pure state machine, see `TUNLoopSentinel`.
    /// Driven from `recordHistoryOnly`'s per-connection diff, consumed by
    /// `handleTUNLoopTrip`.
    var tunLoopSentinel = TUNLoopSentinel()
    /// Drops further trips while one is mid-route-forensics / recovery.
    var tunLoopTripInFlight = false
    /// Kernel log-storm watchdog state (mihomo incident 2026-09-12: the
    /// batch-read loop was pinned to an fd that died at device creation on
    /// macOS 27 beta — EBADF-spun at ~118k CSW/s, 1.3 cores with zero
    /// traffic, 18MB/s of `batch read packet` lines, 63 GB in an hour —
    /// while the control API, the route table AND the data-plane probe all
    /// stayed green: the healthy paths served every packet-level check.
    /// Log growth is the one signal an error loop cannot hide behind.
    /// Sampled on the verifyTUNConfig cadence; see `observeKernelLogStorm`.
    var kernelLogBytesLastSample: Int64 = -1
    var kernelLogSampleAt: Date?
    /// Trips per app session (escalation ladder in `observeKernelLogStorm`):
    /// 1 = in-place device rebuild, 2 = full-process rebuild, ≥3 = report only.
    /// A remedy that does not land must never become a restart loop.
    var kernelLogStormTrips = 0
    /// Settle window after a successful TUN enable. Bringing TUN up fires a
    /// storm of NWPathMonitor updates (utun creation, auto-route injection,
    /// system-DNS switch) whose concurrent refreshConfigs runs can transiently
    /// see one of the four tunOn criteria false and flip the switch off — the
    /// signals recover seconds later but the OFF cascade (route cleanup + DNS
    /// restore) has already run. Within this window refreshConfigs must not
    /// derive tunOn to false; turning ON and every *explicit* teardown path
    /// (user toggle off, stopEngine, kernel-unreachable reconnect) are exempt.
    ///
    /// 取值地图（2026-10-14 审查低级项，记录各档用途；改值需实机回归，
    /// 勿轻动）：
    /// - 30s：常规 bring-up（PATCH 成功 / restart 回退 / 重建后 utun 已现）
    ///   ——覆盖 utun 创建 + 路由装载的 NWPathMonitor 风暴。原值 10s 实测漏过
    ///   真实风暴：2026-11-27 09:06:03 开启成功，09:06:24（+21s）一次路径变化
    ///   又把整条隧道重建了一遍（日志无来源标注，靠排除法定位到
    ///   NWPathMonitor 分支），故上调到 30s 并配套幂等闸门
    ///   `kTunRebuildSuppressionWindow`；
    /// - 45s：healDetachedTUN 僵尸自愈重启——整内核 restart +
    ///   waitForKernelReady 全程；
    /// - 60s：rebuildTUNDeviceInPlace 就地重建——disable→等待→enable 两段
    ///   PATCH + configd 重挂设备，流程最长故档位最大。
    /// 三档不同是重建成本不同所致。与数据面自愈重入门
    /// `tunDataPlaneRecoveryCooldownUntil`（30s）不矛盾：settle 门「状态
    /// 推导」（半建立状态不得被判为丢失），cooldown 门「补救重演」（自愈
    /// 自身的风暴不得立刻触发下一次自愈）；僵尸补救冷却另成体系（120s
    /// 两次自愈最小间隔 / 1800s 三次无效后的熔断，见 zombieTunCooldownUntil）。
    var tunStateSettleUntil: Date = .distantPast
    /// 常规 bring-up 的 settle 档位。10s 时漏过一次真实风暴（2026-11-27：
    /// 09:06:03 开启成功后，09:06:24 的路径变化事件仍重建了整条隧道），
    /// 30s 覆盖 configd 重挂 utun 的尾巴；实际上限仍是一个
    /// verifyTUNConfig 周期，真需要重建不会被永久推迟。
    static let kTunBringUpSettleWindow: TimeInterval = 30
    /// 重复开启的抑制窗：TUN 正开着、且这么久之内通过过真实公网验收时，
    /// 再来一次开启请求只会重建隧道并丢掉全部在途连接，直接忽略。
    /// 内核重启 / 自愈 / 用户开关这些「真需要重建」的路径此刻 tunOn 已为
    /// false，或距验收已超过本窗，都不会被挡住。
    static let kTunRebuildSuppressionWindow: TimeInterval = 60
    /// 最近一次 TUN 开启通过真实公网验收（或经重启确认 utun 已现）的时刻，
    /// 幂等闸门的唯一依据。
    var lastTunEnableAcceptedAt: Date?
    /// Circuit breaker for the *interface-missing* auto-teardown.
    ///
    /// Every such teardown drops every live connection, so a TUN that cannot
    /// stay up turns the health check itself into the outage: enable → utun
    /// vanishes → teardown → the user (or the path monitor) enables again →
    /// repeat every 10–30 s. The data-plane self-heal already has a terminal
    /// state (`fallbackCloseTUNAfterFailedRecovery`); this is the same idea for
    /// the path that actually fires in the field.
    ///
    /// Counted within a rolling window: `kTunFlapWindow` seconds after the first
    /// teardown of a run. Reaching `kTunFlapMaxTeardowns` latches
    /// `tunFlapAbandoned`, which stops the *automatic* re-enable (the path
    /// monitor) from feeding the loop. An explicit user toggle always clears the
    /// latch — asking again is a decision, not a retry — and so does a TUN that
    /// stays healthy past `kTunFlapHealthyReset`.
    var tunFlapTeardownCount = 0
    var tunFlapWindowStart: Date = .distantPast
    var tunFlapLastTeardown: Date = .distantPast
    var tunFlapAbandoned = false
    static let kTunFlapMaxTeardowns = 3
    static let kTunFlapWindow: TimeInterval = 600
    static let kTunFlapHealthyReset: TimeInterval = 120
    /// Gateway was on when TUN went down, so it must come back when TUN does.
    ///
    /// Gateway requires TUN, so every TUN teardown cascades Gateway off — sysctl
    /// forwarding, the `allow-lan` / `dns.listen=0.0.0.0:53` overrides, the lot.
    /// Nothing put it back: turning TUN off and on again (or a single automatic
    /// interface-loss teardown) silently left every LAN client that routes
    /// through this machine with no gateway and no DNS. The switch in the UI
    /// went dark, but the user's *intent* did not change — this flag carries it
    /// across the gap so the next successful TUN enable restores Gateway too.
    ///
    /// Cleared by an explicit "turn Gateway off", and once a restore is attempted.
    var gatewayPendingTunRestore = false
    /// Digest of the coexistence plan last *accepted* by the kernel. Lets the
    /// reconciler skip a PATCH when the peer-tunnel topology has not moved —
    /// mihomo ACKs a PATCH before deciding it can apply it, so unnecessary
    /// pushes are a way to lose a real change, not just wasted work.
    /// Written only after a confirmed apply (same gate as provenance); never
    /// stage-and-forget on a dropped PATCH or the reconciler will skip forever.
    /// Internal so the `AppModel+Config` extension can access it.
    var lastCoexistenceFingerprint = ""
    /// 已采纳的直连网段（IP 型 DIRECT 规则 → `tun.route-exclude-address`）。
    ///
    /// 这是**用户意图**，存 UserDefaults。下发前一定会用当前规则重新校验
    /// （`refreshDirectExclusions`）：用户改了规则、或某条被更早的非 DIRECT 规则
    /// 遮住时，旧决定不能再继续生效——否则规则和路由会各说各话。
    var directExcludeAccepted: [String] =
        UserDefaults.standard.stringArray(forKey: kDirectExcludeAcceptedKey) ?? []
    /// 本轮 TUN 会话里真正生效的直连网段（`directExcludeAccepted` ∩ 当前建议）。
    /// `reconcileCoexistenceIfChanged` 与 `applyTUNState` 都读它，保证两处口径一致。
    var directExcludeActive: [String] = []
    /// True while `reconcileCoexistenceIfChanged` is mid-flight. The fingerprint
    /// above cannot do this job: it is written only after the PATCH and the XPC
    /// route push both return, so two path callbacks arriving inside that window
    /// each read the *old* fingerprint and run the whole reconcile — observed in
    /// the field as paired "检测到网络拓扑变化"/"静态路由同步 成功" lines 85 ms
    /// apart, i.e. two whole-block `tun` PATCHes for one topology change.
    var coexistenceReconcileInFlight = false
    /// Coalesces concurrent refreshConfigs callers onto one in-flight run
    /// (see refreshConfigs) — the path-update storm used to stack 3+ parallel
    /// runs that raced the static-route inject/cleanup XPC calls.
    var refreshConfigsTask: Task<Void, Never>?
    /// User intent for 网关中枢. Persisted so a restart restores a deliberate ON,
    /// but never auto-flips from residual config (see refreshConfigs).
    /// Kept as `@Published` (not `@AppStorage`) so EnvironmentObject views
    /// re-render; UserDefaults is mirrored in didSet.
    @Published var gatewayModeOn: Bool = UserDefaults.standard.bool(forKey: "net.gatewayModeOn") {
        didSet {
            guard oldValue != gatewayModeOn else { return }
            UserDefaults.standard.set(gatewayModeOn, forKey: "net.gatewayModeOn")
            // F17：与 tunOn 同理，意图翻转立刻更新 App Nap 断言。
            updateKeepAwakeAssertion()
            // NOTE: re-arming the repair breakers used to live here. It cannot:
            // this property is written by cascades, not just by the user — a TUN
            // teardown sets it false and the follow-up restore sets it true
            // again, so every flap silently re-armed a repair that had already
            // given up, and "已停止自动重载" was replaced by another reload storm
            // minutes later. Only `resetGatewayRepairBreakers()`, called from the
            // user's own toggle, re-arms now.
        }
    }

    /// Re-arm the Gateway health checks. Toggling Gateway by hand is the user's
    /// "I have dealt with it, try again" signal: probe now, forget the previous
    /// failure episode, and drop the declaration-repair backoff. Automatic state
    /// changes (the TUN teardown cascade and its restore) must never count as
    /// one — that is why re-arming lives here and not in `gatewayModeOn.didSet`.
    func resetGatewayRepairBreakers() {
        gatewayDNSProbeDue = .distantPast
        gatewayDNSWarned = false
        gatewayDNSHeartbeatDue = .distantPast
        lastGatewayDNSFailKey = ""
        lastGatewayDNSFailLog = .distantPast
        gatewayDeclareRepairFailures = 0
        gatewayDeclareRepairDue = .distantPast
    }
    /// What the last route audit actually changed, for the UI to show. Set only
    /// when a repair ran, so a quiet system leaves the previous report standing
    /// rather than replacing it with an empty one every 30 s.
    struct RouteRepairReport: Equatable {
        let at: Date
        /// `"100.64.0.0/10 → utun8"` per entry.
        let fixed: [String]
        /// Drifts the repair did not resolve, described in full.
        let remaining: [String]
        /// 本轮观察到的对端接口地址变化（"tailscale / utun3：新增 100.100.1.21，
        /// 消失 100.100.1.20"）。以前这类变化根本不被检查：网段归属没变，
        /// 巡检照旧报"正常"，而本机钉住老地址的静态路由已经在黑洞所有 100.x。
        let addressChanges: [String]

        init(at: Date, fixed: [String], remaining: [String], addressChanges: [String] = []) {
            self.at = at
            self.fixed = fixed
            self.remaining = remaining
            self.addressChanges = addressChanges
        }
    }
    @Published var lastRouteRepair: RouteRepairReport?
    /// Earliest time the route audit may log a "nothing to do" heartbeat.
    var routeAuditHeartbeatDue: Date = .distantPast
    /// 上一轮巡检看到的对端接口地址（peer → iface → IPv4）。用于发现"节点换了"。
    var lastPeerAddressSnapshot = PeerAddressSnapshot()
    /// 「utun 不见了」的持续观察窗（问题 3）：只有连续缺失超过阈值才认作故障。
    var tunLossWindow = TunLossWindow()
    /// 内核退出恢复去抖（见 `scheduleKernelExitRecovery`）。
    var kernelExitRecoveryInFlight = false
    /// 1 s 一次的内核存亡探针。root 内核退出没有 XPC 事件（见 `KernelProcessProbe`），
    /// 靠这个定时器把「内核已死」从 3 s 级探测提前到 1 s 级。
    var kernelLivenessTimer: Timer?
    /// 上一次在进程表里看到的本应用内核 pid；nil 表示「还没起来/已确认退出」。
    var lastObservedKernelPID: Int32?
    /// 撤回旧静态路由后复核发现有对端网段失去承载 —— 需要用户点一下「重建 Tailscale 路由」。
    ///
    /// 为什么不能只记日志：tailscaled 只在 Reconfig 时装路由，外部删掉后不会
    /// 自愈（1.6.0 附录实测），而这条前缀背后是整条 tailnet。用户不该靠读
    /// 日志才知道 100.x 为什么不通。
    @Published var peerRoutingNeedsReplay = false
    /// 手动重建 Tailscale 路由进行中（UI 据此禁用按钮）。
    @Published var replayingPeerRouting = false
    /// 无人承载的前缀 → 连续未恢复轮数（`RouteAuditPolicy.escalateMissing`）。
    var peerMissingRounds: [String: Int] = [:]
    /// 旧版本静态绕行路由是否已确认撤回（本进程内）。
    ///
    /// 只有 Helper 明确应答成功才置真；拒绝或不可达都保留假值并按退避重试，
    /// 否则「升级后第一次启动时 Helper 正好没响应」会让那批过期路由永久留在
    /// 表里 —— 而它们存在一天，100.x 就一天是 EADDRNOTAVAIL。
    var legacyRouteWithdrawalDone = false
    /// 下次允许重试撤回旧静态路由的时间（失败退避：Helper 拒绝 5 分钟、
    /// 特权服务不可达 60 秒）。
    var legacyRouteWithdrawalNextAttempt: Date = .distantPast
    /// True while `applyGatewayMode(true)` is midway through writing and
    /// reloading the Gateway overrides.
    ///
    /// `gatewayModeOn` is user intent and is only committed once the whole
    /// enable has succeeded, so for the duration of the transaction the config
    /// on disk says Gateway while the flag says otherwise. Every consumer that
    /// reads "declares Gateway but the switch is off" as *residue from a past
    /// session* has to sit out that window, or it will undo the enable that is
    /// still in progress — which is exactly what `refreshConfigs` did, from a
    /// call `applyGatewayMode` makes itself.
    var gatewayApplyInFlight = false
    /// N10: single-flight gate for `verifyGatewayConfig` — its three triggers
    /// (foreground 30s tick, background 2min tick, network change) can overlap,
    /// and each overlapping run reloads the kernel (dropping every connection).
    var gatewayVerifyInFlight = false

    /// Snapshot of allow-lan / bind-address / dns.listen before Gateway mode
    /// overrode them, used to restore config.yaml when Gateway is disabled.
    var preGatewayAllowLan: Bool?
    var preGatewayBindAddress: String?
    var preGatewayDNSListen: String?

    /// Bumps whenever on-disk `config.yaml` content changes (rules save, profile
    /// apply, gateway overrides, successful reload). UI that caches a YAML
    /// snapshot (e.g. RulesPage / RuleEditorModel) should reload on change —
    /// `configFilePath` alone is stable across content rewrites.
    @Published private(set) var configContentEpoch: UInt64 = 0
    func noteConfigContentChanged() { configContentEpoch &+= 1 }

    /// The proxy port from the running config. Centralises the repeated
    /// `(configs["mixed-port"] ?? configs["port"] ?? 7890)` lookup.
    ///
    /// `configs` is only populated by `refreshConfigs`, which needs a reachable
    /// kernel — so with the core stopped (a fresh launch, or the user stopping
    /// it from the sidebar) it is empty and the literal 7890 was the answer.
    /// Enabling the system proxy from that state pointed macOS at a port the
    /// profile may never listen on, and the user got a proxy switch that flips
    /// on and blackholes everything. config.yaml is on disk either way and knows
    /// the real port, so read it before falling back to the default.
    var proxyPort: Int {
        if let p = (configs["mixed-port"] as? Int) ?? (configs["port"] as? Int) { return p }
        if let disk = engine.readConfigFile(),
           let p = (disk["mixed-port"] as? Int) ?? (disk["port"] as? Int) { return p }
        return 7890
    }

    // Menu-bar app preferences
    /// Show the Dock icon (.regular) vs menu-bar-only (.accessory).
    /// Toggle via `setShowDock(_:)` so the activation policy is re-applied — a
    /// `didSet` here would not fire when written through the `$showDock` binding.
    @AppStorage("ui.showDock") var showDock = true
    /// Mirror of SMAppService launch-at-login state (not @Published by the system).
    @Published var launchAtLoginOn = false
    /// Show the per-policy-group node selectors in the menu-bar panel. Off keeps
    /// the panel compact when a profile has many groups.
    @AppStorage("ui.menuBarGroups") var menuBarGroups = true
    /// When on, switching a proxy node closes all existing connections so live
    /// traffic immediately re-dials through the newly selected node instead of
    /// lingering on the old one.
    @AppStorage("proxies.closeOnSwitch") var closeOnSwitch = false

    // Dashboard session aggregates
    @Published var closedConns = 0
    var lastUpTotal: Int64 = 0
    var lastDownTotal: Int64 = 0
    var hasTrafficBaseline = false
    var lastCacheFlush = Date.distantPast
    /// Per-connection silence tracking that decides which kernel connections
    /// are corpses rather than idle sockets, plus the give-up/re-arm bookkeeping
    /// for the kernel memory guard. See `KernelMemoryGuard.swift`.
    var staleConnWatch = StaleConnectionWatch()
    var kernelGuardState = KernelMemoryGuardPolicy.State()
    /// Throttle and overlap guard for the `ps` fork behind `KernelRSS.read()`.
    var lastKernelMemorySample = Date.distantPast
    var kernelMemoryInFlight = false
    /// Overlap guard for the batched close loop.
    var kernelReapInFlight = false
    var lastStaleReap = Date.distantPast
    /// Bookkeeping for `enforceAppMemoryGuard`: rate limiting plus the
    /// give-up/re-arm cycle. The guard is called from every hot path (1.5 s
    /// connections poll, 3 s gateway poll, foreground loop), so without the
    /// rate limit it would thrash the caches several times a second once the
    /// footprint settles just above the threshold — and without the futility
    /// tracking it would keep doing that forever when the memory is not in
    /// those caches at all. See `AppMemoryGuardPolicy`.
    var appMemoryGuardState = AppMemoryGuardPolicy.State()
    /// Startup grace for the memory guard: the first half-minute carries a
    /// launch burst (config load, first full snapshots, TUN bring-up) that
    /// transiently crosses the soft tier and decays on its own — observed
    /// 383 MB at +15 s → 197 MB steady. Trimming then is futile work.
    let launchedAt = Date()
    var lastInterface: String? = nil

    // Toast — single-slot, generation-guarded (see showToast).
    @Published var toast: ToastPayload?
    /// Cancels the previous auto-dismiss so rapid showToast calls don't wipe a newer message.
    private var toastDismissTask: Task<Void, Never>?

    // External Panels
    @AppStorage("ui.zashboardURL") var zashboardURL = "https://board.zash.run.place/"

    private var pathMonitor: NWPathMonitor?
    private var signalSources: [AnyObject] = []
    private var networkOnline = true
    /// True while the system is sleeping — gates background activity so
    /// wake-up callbacks don't race with half-restored subsystems.
    /// Internal (not `private`) so the `AppModel+Config` extension can gate on it.
    var sleeping = false
    /// Saved state before sleep: used to restore after wake
    private var preSleepTunOn = false
    private var preSleepSystemProxyOn = false
    private var preSleepGatewayOn = false
    /// F16：唤醒恢复任务。再次入睡时取消（prepareForSleep），流程内也查
    /// sleeping 兜底——睡-醒-睡快循环里旧恢复流程不得与新状态竞态。
    private var wakeRecoveryTask: Task<Void, Never>?
    /// One-shot guard — `start()` must run exactly once per app lifetime.
    private var started = false
    /// LIFE-7：启动期 helper check 是否已结束（成败都算）。kernelBoot 的
    /// 身份决策据此做 bounded await（最多 10 s，见 start()）。
    private var startupHelperCheckDone = false
    /// Combine subscriptions owned by this model (e.g. engine → UI forwarding).
    private var cancellables = Set<AnyCancellable>()
    /// 自动关闭过的系统代理是否等待自动恢复（见 `restoreAutoDisabledProxyIfNeeded`）。
    var proxyAutoRestore = ProxyAutoRestore()
    /// 进行中的自动关闭；恢复前必须等它结束，否则恢复会被随后落地的关闭抵消。
    private var proxyAutoOffTask: Task<Void, Never>?
    private var proxyAutoRestoreInFlight = false

    private var trafficWS: WSHandle?

    private var logWS: WSHandle?
    private var pollTask: Task<Void, Never>?
    /// Samples this process' own RSS on a fixed cadence, independent of every
    /// network stream. App memory is a local `task_info()` read — coupling it
    /// to mihomo's `/memory` WebSocket (as the previous build did) meant the
    /// dashboard froze whenever the kernel was idle, reconnecting, or pushing
    /// its opening `{"inuse":0}` placeholder frame.
    private var appMemTimer: Timer?
    /// Tracks the previous UI-visible state so `reconcileActiveStreams()` can
    /// tell a genuine hidden→visible transition (refresh everything now) from
    /// the many other reasons it runs while already visible (route change,
    /// reconnect, connections-page toggle) — those must not each fire a full
    /// refresh burst.
    private var wasUIActive = false
    private var reconnectTask: Task<Void, Never>?
    private var bgTickCount = 0

    private static let logDF: DateFormatter = { let f = DateFormatter(); f.dateFormat = "HH:mm:ss"; return f }()

    /// Backoff schedule that actually honours `maxAttempts`: the ramp runs first,
    /// then its final interval repeats for the remaining attempts.
    ///
    /// Both wait loops used to do `for i in 0..<min(maxAttempts, delays.count)`,
    /// which silently capped every caller at the hardcoded array length —
    /// `waitForKernelReady(maxAttempts: 12)` really waited 8 times (~3.2 s). A
    /// cold root-kernel start that is still loading geodata was therefore
    /// declared a timeout while it was on its way up.
    private static func backoff(_ ramp: [UInt64], attempts: Int) -> [UInt64] {
        guard attempts > ramp.count, let last = ramp.last else {
            return Array(ramp.prefix(max(0, attempts)))
        }
        return ramp + Array(repeating: last, count: attempts - ramp.count)
    }

    /// Smart wait for kernel to be ready using exponential backoff.
    /// Returns true if kernel is reachable, false if timeout.
    func waitForKernelReady(maxAttempts: Int = 8) async -> Bool {
        await api.probe(timeout: 0.1)
        if api.reachable {
            return true
        }
        let ramp: [UInt64] = [20_000_000, 50_000_000, 100_000_000, 200_000_000,
                              300_000_000, 500_000_000, 1_000_000_000, 1_000_000_000]
        for delay in Self.backoff(ramp, attempts: maxAttempts) {
            try? await Task.sleep(nanoseconds: delay)
            await api.probe(timeout: 0.3)
            if api.reachable {
                return true
            }
        }
        return false
    }

    /// Wait until mihomo's TUN interface (198.18.x proxyTun) is visible.
    /// PATCH `/configs` returns before utun is fully up; refreshing too early
    /// reports tunOn=false and flashes a false "开启失败" toast.
    ///
    /// Budget matters: a *cold* root kernel has to parse the profile and load
    /// geodata before it creates the utun. Measured ~9 s on a real profile,
    /// against the old ~4.4 s ceiling — which is exactly why enabling TUN failed
    /// on the first attempt and "worked" on the second (by then the interface
    /// from the first attempt already existed). 20 attempts ≈ 14 s of headroom.
    func waitForTUNInterface(maxAttempts: Int = 20) async -> Bool {
        // maxAge 0: bypass the interface cache — a cached negative taken just
        // before the utun appeared would otherwise stall every poll ~1.5s.
        if await NetScanner.mihomoTunInterface(maxAge: 0) != nil { return true }
        let ramp: [UInt64] = [
            50_000_000, 100_000_000, 150_000_000, 200_000_000,
            300_000_000, 400_000_000, 500_000_000, 700_000_000,
            1_000_000_000, 1_000_000_000
        ]
        for delay in Self.backoff(ramp, attempts: maxAttempts) {
            try? await Task.sleep(nanoseconds: delay)
            if await NetScanner.mihomoTunInterface(maxAge: 0) != nil { return true }
        }
        return false
    }

    // MARK: Lifecycle

    func start() {
        guard !started else { return }
        started = true
        let t0 = Date()
        func mark(_ what: String) {
            logKernel("启动耗时：\(what) +\(String(format: "%.3f", Date().timeIntervalSince(t0)))s")
        }

        // Forward the engine's @Published changes (isBusy / isRoot / helperVersion
        // / runningAsRoot) into this model's objectWillChange so EnvironmentObject
        // consumers re-render on them. Previously the busy spinner / status dot
        // updated only by piggybacking on a coincident AppModel publish (a toast);
        // the sidebar tri-state, busy banner, and Helper-update badge now refresh
        // deterministically. All these engine fields are low-frequency (uptimeSec
        // is never ticked), so this is not a per-frame re-render source.
        engine.objectWillChange
            .sink { [weak self] in self?.objectWillChange.send() }
            .store(in: &cancellables)

        // Same reasoning for the profile store: `store.profiles` / `activeID` are
        // rendered through `@EnvironmentObject AppModel` on the config page and on
        // the dashboard's getting-started card, but the store never published
        // through this model — those views refreshed only when some unrelated
        // AppModel publish happened to coincide (a toast, a tick). Importing a
        // profile could therefore leave the empty state on screen. Store writes
        // are user-frequency (import / delete / activate), not per-frame.
        store.objectWillChange
            .sink { [weak self] in self?.objectWillChange.send() }
            .store(in: &cancellables)

        // MCP controller (pending approvals / runtime status) is rendered through
        // AppModel's EnvironmentObject tree, so forward its changes too.
        mcp.objectWillChange
            .sink { [weak self] in self?.objectWillChange.send() }
            .store(in: &cancellables)

        // Migrate old dead Vercel URL to the new official one
        if zashboardURL.contains("zashboard.vercel.app") {
            zashboardURL = "https://board.zash.run.place/"
        }

        // Inject log sinks so the engine/helper layers report events without
        // referencing AppModel directly (decoupling — they no longer call
        // AppModel.shared).
        engine.onLog = { [weak self] msg in self?.logKernel(msg) }
        // 内核退出是事件，不是"探测失败"。收到就立刻走一次重连：那条链路的
        // 首要动作是回滚 DNS（`restoreTunnelDNS`），否则系统解析器还指着
        // 198.18.0.1 —— 一个已经随内核消失的假网关，整机 DNS 全黑。
        engine.onKernelExit = { [weak self] text in
            guard let self else { return }
            self.logKernel(text)
            self.scheduleKernelExitRecovery()
        }
        // 引擎层的整份 reload 也会拆 utun；把「重建窗口」声明给它，而不是让
        // 每个调用点各自记得先开免签。
        engine.onWillReload = { [weak self] in
            self?.tunLossWindow.expectDisruption(for: 30, at: Date())
        }
        startKernelLivenessWatch()
        XPCManager.shared.onLog = { [weak self] msg in
            Task { @MainActor in self?.logKernel(msg) }
        }
        updater.onLog = { [weak self] msg in self?.logKernel(msg) }
        applyActivationPolicy()        // Dock icon visibility per saved preference
        refreshLaunchAtLogin()         // sync the launch-at-login mirror
        // 重置「pin 不支持」持久标志（2026-10-14 审查低级项修复）：该标志原先
        // 没有任何重置点——一次瞬态失败（如 utun100 恰好被占、configd 竞态）就
        // **永久**放弃固定设备名，`upDetachedMihomoTun` / cleanupTUNResidual 的
        // UP 形态判定等身份化判据随之永久降级，僵尸巡检从此失明。现在每次启动
        // 给一次重试机会：若本机确实 pin 不上，本会话内会再次失败并重新置位
        // （会话内行为与旧版完全一致），只是不再把上一次会话的失败判定跨会话
        // 永久化。必须放在下面 pinnedDeviceActive 快照之前。
        if UserDefaults.standard.bool(forKey: Self.kTunPinUnsupportedKey) {
            UserDefaults.standard.set(false, forKey: Self.kTunPinUnsupportedKey)
            logKernel("启动：重置 tun.device.pinUnsupported，本次会话将重试 \(kPinnedTunDevice) 设备名固定（此前因瞬态失败被永久放弃）")
        }
        // Tell the scanner whether our utun answers to a fixed name, so a
        // co-resident proxy sharing the 198.18 fake-ip space is never taken for
        // ours (nor torn down as our residue). See `kPinnedTunDevice`.
        NetScanner.pinnedDeviceActive = pinnedTunDevice != nil
        // v1.6.0：内置 Tailnet 已移除。这里做一次性存量清理（幂等）：
        // config.yaml / profiles/*.yaml、Keychain、UserDefaults、tsnet 状态目录。
        // 必须早于 ensureInstalled——后者会重写 config.yaml，而清理器要用
        // `mihomo -t` 对清理后的真实文件自证（规则指向已删节点是 fatal）。
        let tailnetReport = TailnetRemnantCleaner.run(
            configPath: engine.configFilePath,
            profilesDir: (engine.configFilePath as NSString).deletingLastPathComponent + "/profiles",
            kernelPath: (engine.configFilePath as NSString).deletingLastPathComponent + "/bin/mihomo",
            writeConfig: { engine.writeConfigFile($0, writer: "tailnetRemnantCleaner") }
        )
        if tailnetReport.ran {
            logKernel("内置 Tailnet 残留清理：改文件 \(tailnetReport.changedFiles.count) 个，摘节点 \(tailnetReport.removedNodes.count) 个，凭据残留 \(tailnetReport.keychainResidue.count) 个；告警 \(tailnetReport.warnings.joined(separator: "；"))")
        }
        mark("prelude")
        // MCP server (UDS + optional HTTP). Starts before the kernel so local
        // agents can connect during a slow cold start; tool calls simply report
        // kernel_reachable=false until it is up.
        mcp.startIfNeeded()
        let replacedSecret = engine.ensureInstalled()
        mark("ensureInstalled")
        api.applyController(fromConfigAt: engine.configFilePath)   // B1: discover endpoint before probing
        store.load()
        history.load()
        mark("store/history")

        // Kernel first, everything else in parallel.
        //
        // The kernel used to start only *after* a serial chain that has nothing
        // to do with starting it: helper handshake (≤1.5 s) → helper version
        // fetch (≤2 s) → a full-timeout probe of a kernel we already know is not
        // running (1 s) → clearing a residual system proxy over XPC (which forks
        // several `networksetup`) → restoring DNS (another fork). The kernel's
        // own initialization is ~170 ms, so nearly all of the cold-start wait was
        // queueing behind privileged housekeeping. None of that is a precondition
        // for a *user-mode* start, so it now runs concurrently. The one piece
        // that gates the *identity* decision is the helper check below — bounded
        // to 10 s (LIFE-7), not the unbounded serial chain of old.
        //
        // LIFE-7：helper check 单飞先行。身份决策（kernelBoot 内）最多等它
        // 10 s：升级窗口里旧 Helper 正被替换，此刻白起一个用户态内核，几秒后
        // 就要为 TUN/网关做一次 root 升级重启（全量重载、丢全部在途连接，还有
        // 数据目录属主撕裂风险）。但 check 可能弹密码框挂几分钟，不能无限挡住
        // 启动——超时按既有 best-effort 继续，check 在后台跑完后，若 Helper
        // 可用且 TUN/网关意图在开，既有开启流程自会升级。
        let helperCheck = Task { @MainActor in
            let ok = await engine.checkAndUpgradeHelperIfNeeded()
            startupHelperCheckDone = true
            return ok
        }
        let kernelBoot = Task { @MainActor in
            // hardenControllerConfig() (inside ensureInstalled above) may have just
            // swapped a secret it judged weak — but a kernel from a previous session
            // (crash / force-quit / a root TUN kernel outliving a plain user-mode
            // quit) can still be alive and authenticating with the value we just
            // overwrote on disk. mihomo binds its control-plane secret once at
            // process start — a config reload never reaches that live listener —
            // so probe with the OLD secret to tell "kernel dead" from "kernel alive
            // but now on a secret nobody else knows", and restart it if so.
            // Otherwise file/kernel/client end up permanently split on which secret
            // is correct, and every probe below reads as "kernel dead" (a secret
            // mismatch and a dead kernel both surface as the same request failure)
            // even though it's still running.
            if let oldSecret = replacedSecret, !oldSecret.isEmpty {
                let newSecret = api.secret
                api.secret = oldSecret
                await api.probe(timeout: 0.25)
                let staleKernelAlive = api.reachable
                api.secret = newSecret
                if staleKernelAlive {
                    await engine.restart(preferRoot: engine.isRoot)
                    _ = await waitForKernelReady(maxAttempts: 8)
                }
            }

            // Probe first and branch on the result. Both branches below depend on
            // "is a kernel already alive?", so this must NOT be read concurrently:
            // a residual-cleanup task racing ahead of the probe would see the
            // still-default `reachable == false` on a *warm* start and disable a
            // system proxy the running kernel legitimately owns.
            // Short timeout: a live local controller answers in single-digit ms;
            // the old 1 s default was pure dead time on the common cold start.
            await api.probe(timeout: 0.25)
            let alive = api.reachable
            mark("probe(reachable=\(alive))")

            // Residual cleanup only applies when no kernel is running, and it is
            // the slow part (networksetup forks behind an XPC round trip). Detach
            // it so the kernel start does not queue behind it.
            let residualCleanup = Task { @MainActor in
                guard !alive else { return }
                // Only clear a leftover loopback system proxy when its target port is
                // free or owned by ClashHalo's own kernel. If Clash Verge Rev (or another
                // proxy app) is actively listening on 7890 and owning the system proxy,
                // never switch it off.
                let canClear = await EngineControl.portIsFreeOrOwnedByManagedKernel(
                    proxyPort, kernelPath: NSHomeDirectory() + "/Library/Application Support/ClashHalo/bin/mihomo")
                if canClear {
                    _ = await engine.setSystemProxy(enabled: false, port: proxyPort)
                } else {
                    logKernel("mixed-port \(proxyPort) 由其他应用监听，保留现有系统代理设置不做清理")
                }
                await restoreTunnelDNS()
                syncSystemProxyState()
                mark("residual cleanup")
            }

            if alive {
                logKernel("启动探测：内核存活，同步状态…")
                // 存量清理只改了盘；存活内核（上一会话的 root 内核，或崩溃后
                // 遗留的进程）仍按旧配置跑：tsnet 节点继续拨号、ts:// 策略继续
                // 劫持 ts.net。这里必须确定性重载，不能靠 api.reachable——它在
                // 本次探测之前是初始化值，正是上面这段被跳过的地方。
                if tailnetReport.configChanged {
                    do { try await reloadConfigExpectingTUNWindow(engine.configFilePath) }
                    catch { logKernel("按清理后配置重载内核失败：\(error.localizedDescription)") }
                }
            } else if store.profiles.isEmpty {
                // Nothing to run. `ensureInstalled()` has just recreated a
                // factory config.yaml (it does that whenever the file is
                // missing), so an unconditional auto-start here would raise a
                // kernel on a placeholder config right after the user wiped
                // everything — a listening proxy port and a "运行中" badge for a
                // configuration they deleted. Stay down until a profile exists.
                logKernel("启动探测：无配置文件，跳过内核自动启动")
                tunOn = false
                systemProxyOn = false
                reachable = false
            } else {
                logKernel("启动探测：内核未响应，自动启动内核…")
                tunOn = false
                systemProxyOn = false
                reachable = false
                // Single-identity kernel: start as root whenever the helper is
                // available, otherwise fall back to user mode.
                //
                // Running the kernel sometimes as root (TUN) and sometimes as the
                // user (everything else) splits ownership of the shared data
                // directory: a root session leaves `cache.db`, `providers/`,
                // `ruleset/`, `ui/` and the geo databases owned by root with 0755,
                // after which a user-mode kernel can read but not *write* them.
                // The failures are silent — `store-selected` / `store-fake-ip`
                // stop persisting, `geo-auto-update` cannot replace the .dat
                // files, and subscription/rule-provider refreshes cannot update
                // their cache (observed: "[CacheFile] can't open cache file:
                // permission denied", and a provider stuck re-fetching forever).
                // Keeping one identity removes the whole class of problem, and it
                // also makes enabling TUN a pure config change instead of a
                // privilege-switch restart.
                //
                // LIFE-7：身份决策前 bounded await helper check（最多 10 s）。
                // check 单飞先行（见 start() 顶部），这里只轮询完成标志，不重复
                // 调用它；100 ms 一跳让出 MainActor，check 的密码框/安装流程照常
                // 推进。超时不取消 check——它继续在后台跑，这里按既有 best-effort
                // 握手决定身份（Helper 若只是升级中短暂不可达，随后 TUN/网关开启
                // 流程会按可用性升级重启）。
                let helperWaitDeadline = Date().addingTimeInterval(10)
                while !startupHelperCheckDone && Date() < helperWaitDeadline {
                    try? await Task.sleep(nanoseconds: 100_000_000)
                }
                // `isRoot` 以一次真实握手为准——check 成功时 verifyConnectivity
                // 有 2 s 缓存，这里几乎零成本。
                engine.isRoot = await XPCManager.shared.verifyConnectivity()
                await engine.ensureRunningAsync(preferRoot: engine.isRoot)
                mark("kernel spawned(root=\(engine.runningAsRoot), helper=\(engine.isRoot))")
                let bootReady = await waitForKernelReady(maxAttempts: 8)
                mark("kernel ready(reachable=\(bootReady))")
                if !bootReady {
                    let verdict = await engine.validateConfig()
                    if let cfgErr = verdict.message, !verdict.isEnvironmentFailure {
                        logKernel("配置校验未通过，内核无法启动：\(cfgErr)")
                        showToast("内核启动失败：配置无效（\(cfgErr.prefix(60))）", kind: .error)
                    } else {
                        logKernel("内核启动后控制面未应答（若与其它代理客户端同机运行，请查看上方端口占用提示或 mihomo-user.log）")
                    }
                }
            }
            await reconnect()
            mark("reconnect")
            _ = await residualCleanup.value
            // Adopting a kernel that outlived a previous session (warm start) can
            // inherit connections established while a forwarding face was still
            // on. With everything now off they would keep flowing through the
            // kernel, so release them here too — same guard, same reasoning as
            // the toggle paths.
            await dropAllConnectionsWhenIdle()
        }

        Task {
            // Helper install/upgrade still gates *privileged* features (root TUN,
            // gateway). LIFE-7 后它也 bounded 地挡在身份决策前（最多 10 s，见
            // kernelBoot 内的轮询），不再是完全并行的旁观者；预授权说明框仍尽早
            // 弹出。这里 await 的是上面单飞任务的值，不会二次触发安装/升级。
            //
            // F18：网关 DNS 启动宽限**先装上再等 check**。密码框可能挂几十秒，
            // 若等 check 结束才装宽限，期间事件驱动的网关体检（网络变化/reconnect）
            // 会把「内核 DNS 还没 bind 完」读成「监听没了」——误报 + 300 s 退避。
            // 宽限期把「正在起」与「真的没起来」分开（判据演进见 GatewayDNSHealth.swift）。
            gatewayDNSProbeDue = Date().addingTimeInterval(Self.kGatewayDNSStartupGrace)
            _ = await helperCheck.value
            mark("helper check")

            _ = await kernelBoot.value
            mark("startup complete")
            // RSS sample at the end of the boot sequence — the launch burst
            // (config load + first snapshots + TUN bring-up) peaks around here,
            // and the guard's 30 s grace window (see enforceAppMemoryGuard)
            // deliberately does not act during it.
            logKernel(String(format: "启动完成：App RSS %.0f MB", Double(Self.residentMemoryBytes()) / 1_000_000))

            if !tailnetReport.keychainResidue.isEmpty {
                showToast("内置 Tailnet 已移除；有 \(tailnetReport.keychainResidue.count) 项旧凭据未能删除，请在「密码与密钥」中手动清理", kind: .warn)
            } else if tailnetReport.configChanged {
                showToast("内置 Tailnet 已移除，旧节点/规则已清理；如需继续使用 tailnet 请安装系统 Tailscale 客户端", kind: .warn)
            }
            startNetworkMonitor()
            installSignalHandlers()
            observeSleepWake()

            // 后台检查应用更新（延迟10秒，避免影响启动速度）
            try? await Task.sleep(nanoseconds: 10_000_000_000)
            _ = await updater.checkForUpdates()
        }
    }

    /// 内核退出后的一次性恢复：立刻重探 + 回滚 DNS，并把开关状态对齐真实情况。
    ///
    /// 用 200 ms 去抖，而不是直接 `await reconnect()`：内核退出往往伴随
    /// Helper 的清理回调与 App 自己的 3 s 探活同时到达，三路各跑一次重连等于
    /// 把 DNS 回滚做三遍（每次都要写系统 DNS 并等 `scutil`）。
    private func scheduleKernelExitRecovery() {
        guard !kernelExitRecoveryInFlight else { return }
        kernelExitRecoveryInFlight = true
        Task {
            try? await Task.sleep(nanoseconds: 200_000_000)
            self.kernelExitRecoveryInFlight = false
            await self.reconnect()
        }
    }

    /// 1 s 内核存亡探针（事件源，不是轮询业务状态）。
    ///
    /// 为什么需要它：root 内核退出时 Helper 只写自己的日志，App 拿不到
    /// terminationHandler；原来的发现路径是 3 s 一次的连接快照（失败两次才
    /// 重连）或配置刷新。2026-09-16 现场内核在 06:22:03 消失，直到 06:22:32
    /// 的 30 s 巡检才有人处理，而系统 DNS 仍是 `198.18.0.0` —— 53 s 的解析黑洞。
    ///
    /// 放在 `.common` 模式：默认模式下只要用户在拖窗口/开菜单，定时器就会被
    /// 挂起，而这恰好是用户最可能注意到"网断了"的时刻。
    func startKernelLivenessWatch() {
        guard kernelLivenessTimer == nil else { return }
        let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.checkKernelLiveness() }
        }
        RunLoop.main.add(timer, forMode: .common)
        kernelLivenessTimer = timer
        logKernel("内核存亡探针启动：1 s 进程表检查（root 内核退出不再等 3 s 刷新）")
    }

    func stopKernelLivenessWatch() {
        kernelLivenessTimer?.invalidate()
        kernelLivenessTimer = nil
        lastObservedKernelPID = nil
    }

    /// 只做「从见过到没见过」的状态迁移；从没启动过内核时不触发。
    ///
    /// 不能只看 `pid == nil` 就重连：App 启动、内核切换、TUN 重建的正常窗口里
    /// 进程本来就不存在，那样会把自己变成重连风暴的源头。
    private func checkKernelLiveness() {
        guard !sleeping, !engine.isBusy else { return }
        if let pid = KernelProcessProbe.pid() {
            lastObservedKernelPID = pid
            return
        }
        guard let last = lastObservedKernelPID else { return }
        lastObservedKernelPID = nil
        logKernel("内核进程已消失（pid \(last)，1 s 存亡探针）——立即回滚 DNS 并重连")
        // 内核已确认不在，系统 DNS 若还指着 fake-ip 网关就是纯黑洞；这里不依赖
        // `reconnect()` 的 wasReachable 门（App 状态可能先一步变成不可达）。
        Task { await self.restoreTunnelDNS() }
        scheduleKernelExitRecovery()
    }

    func reconnect() async {
        stopStreams()

        // B1: re-discover the controller endpoint each reconnect, so a profile
        // switch that changes external-controller/secret is picked up.
        api.applyController(fromConfigAt: engine.configFilePath)

        // Purely observation-based: Is the official mihomo REST API responding?
        let wasReachable = self.reachable
        await api.probe()
        if !api.reachable {
            // Disk `external-controller` may differ from the port the running
            // kernel is actually bound to (hot reload does not rebind REST).
            // Before declaring the kernel dead, try the last endpoint that
            // answered us with HTTP 200 and, if it works, pin disk back to it.
            if let confirmed = api.confirmedEndpoint, let colon = confirmed.lastIndex(of: ":"),
               let confirmedPort = Int(confirmed[confirmed.index(after: colon)...]) {
                let diskHost = api.host, diskPort = api.port, diskSecret = api.secret
                let liveHost = String(confirmed[..<colon])
                api.host = liveHost
                api.port = confirmedPort
                api.secret = api.confirmedSecret ?? diskSecret
                await api.probe(timeout: 0.8)
                if api.reachable {
                    logKernel("控制器端点已对齐运行中内核（\(confirmed)，磁盘配置曾指向 \(diskHost):\(diskPort)）")
                    engine.setTopLevelScalars(
                        ["external-controller": "127.0.0.1:\(confirmedPort)", "secret": api.secret],
                        writer: "reconnect.alignConfirmed")
                } else {
                    api.host = diskHost; api.port = diskPort; api.secret = diskSecret
                }
            }
            if !api.reachable {
                // P1-2：原先只在“刚才还活着”（`wasReachable`）时才补探一次。冷启动 /
                // 合盖唤醒后网络栈还在抖，第一次探测落空就判死会级联到 unreachable
                // teardown（tunOn 被关、DNS 被还原、系统代理被关）。改成任何一次失败
                // 都补一次 300 ms 后的确认，代价只有在“真死”时多一次 300 ms。
                try? await Task.sleep(nanoseconds: 300_000_000)
                await api.probe()
            }
        }
        // Ownership check on adoption (unreachable → reachable): never adopt another
        // proxy client's kernel just because its unauthenticated controller answered
        // `/version`. Only checked on the transition so steady-state costs zero forks.
        if api.reachable && !wasReachable {
            let endpointOwned = await engine.controllerBelongsToUs(host: api.host, port: api.port, secret: api.secret)
            if !endpointOwned {
                logKernel("⚠️ 拒绝接入端口 \(api.port) 上的控制器：监听进程不属于 ClashHalo 管理的内核（可能是其他代理客户端）")
                api.reachable = false
                api.lastProbeErrorOverride = "端口 \(api.port) 由非本应用内核进程监听（端口冲突）"
            }
        }
        // LIFE-9 同款等值短路（审查 2026-11-17）：不可达期间 reconnect 每 3 s
        // 跑一次，等值写 false→false 也会触发 objectWillChange，白刷整棵视图树。
        if reachable != api.reachable { reachable = api.reachable }
        if version != api.version { version = api.version }
        // P1-3：把失败原因写进日志。401（密钥不匹配）与“连接被拒（内核没起来）”
        // 在界面上都是“不可达”，但处置完全不同。只在原因变化时记录，避免 3 s 重试
        // 把日志刷满。
        if !api.reachable {
            if let why = api.lastProbeError, why != lastLoggedProbeError {
                lastLoggedProbeError = why
                logKernel("内核 API 不可达：\(why)")
            }
            // 根模式下内核由 Helper 持有，App 拿不到退出码，日志文件仍可读：
            // 把它的最后 20 行留在 App 日志里，用户报障时不必再教他去找
            // /Library/Logs（现场报告的原话是「内核自行退出且零日志」）。
            if wasReachable, engine.runningAsRoot, throttleAllows("kernel.rootExitEvidence", interval: 60) {
                let tail = await engine.rootKernelLogTail(lines: 20)
                logKernel("内核进程不告而别（root 模式，Helper 未上报退出码）"
                          + (tail.isEmpty ? "；root 日志无内容" : "；最后 20 行：\(tail)"))
            }
        } else if lastLoggedProbeError != nil {
            lastLoggedProbeError = nil
        }
        
        if reachable && !wasReachable {
            // Just came online
            await restoreAutoDisabledProxyIfNeeded(reason: "内核恢复")
        }

        guard reachable else {
            // Core unreachable — TUN can't be active, so clear the switch to
            // keep the UI consistent (tunOn is normally driven by
            // refreshConfigs, which won't run while disconnected, leaving the
            // toggle stuck "on").
            // LIFE-9：等值短路——不可达期间这段每 3 s 跑一次，@Published 的
            // 等值写也会触发 objectWillChange，白刷新整棵视图树。
            if tunOn { tunOn = false }
            // gatewayModeOn is the user's intent — the toggle is persisted to
            // UserDefaults via didSet (AGENTS: never inferred from config).
            // Clearing it here would (a) rewrite the persisted intent on every
            // transient kernel outage and (b) let refreshConfigs' residual
            // cleanup strip the gateway config, leaving the switch
            // unrecoverable without a manual re-toggle. TUN's intent is
            // re-derived from config; the gateway's actual state is
            // reconciled by verifyGatewayConfig on the 30 s health tick once
            // the core is reachable again.
            if !gatewayDevices.isEmpty { gatewayDevices.removeAll(keepingCapacity: false) }

            // Only auto-disable proxy/DNS if the kernel WAS reachable and just crashed,
            // NOT when it's just intentionally turned off by the user.
            if wasReachable && !engine.isBusy {
                await restoreTunnelDNS()
                if systemProxyOn {
                    proxyAutoRestore.autoDisabled()
                    _ = await engine.setSystemProxy(enabled: false, port: proxyPort)
                    systemProxyOn = false
                    showToast("内核已断开，自动关闭系统代理以防断网", kind: .warn)
                }
            }
            
            // Cancel any previous retry to avoid parallel reconnect races.
            reconnectTask?.cancel()
            reconnectTask = Task { [weak self] in
                try? await Task.sleep(nanoseconds: 3_000_000_000)
                guard !Task.isCancelled else { return }
                // Hand off the pending slot before firing: the success-path
                // cancel must only ever hit a still-sleeping retry, never the
                // recovery reconnect this task is about to run.
                self?.reconnectTask = nil
                await self?.reconnect()
            }
            return
        }
        // Connected — cancel any pending retry from an earlier failure so a
        // stale sleeping task can't fire a surprise reconnect (with its
        // stopStreams + probe) seconds after we already recovered.
        reconnectTask?.cancel()
        reconnectTask = nil

        syncSystemProxyState()   // re-sync after reconnect in case proxy was toggled externally
        await refreshProxies()
        reconcileActiveStreams()
    }

    private func reconcileActiveStreams() {
        // 断言要在任何 early return 之前更新：内核暂时不可达、系统正在睡，都不该
        // 让「后台巡检保持运行」这件事被顺手关掉。
        updateKeepAwakeAssertion()
        guard !sleeping else {
            stopStreams()
            return
        }
        guard reachable else {
            // LIFE-6 集成：内核不可达 ≠ 巡检停摆。停掉依赖 API 的数据流，但僵尸
            // 巡检必须活着——内核假死 + utun 残留正是幽灵流量事故形态，合盖时
            // 最常发生。可见态由前台循环负责 sweep（它自带不可达退避重探，
            // P0-4）；隐藏态由 60 s 安全巡检负责（sweep 内部区分可达/不可达）。
            trafficWS?.cancel(); trafficWS = nil
            pollTimer?.invalidate(); pollTimer = nil
            stopAppMemorySampling()
            if isMainWindowVisible || isMenuBarVisible {
                if pollTask == nil { startPolling() }
                stopBackgroundSafetyWatch()
            } else {
                pollTask?.cancel(); pollTask = nil
                startBackgroundSafetyWatch()
            }
            return
        }

        let activeUI = isMainWindowVisible || isMenuBarVisible

        if activeUI {
            if trafficWS == nil {
                trafficWS = api.stream("/traffic", type: TrafficTick.self) { [weak self] t in
                    Task { @MainActor in self?.onTraffic(t) }
                }
            }
            // Kernel memory is not sampled here. It used to be mihomo's `/memory`
            // WebSocket, and that placement was wrong on two counts: the stream
            // only runs while UI is visible, so the number froze at its last
            // value across every background hour — which is exactly when the
            // growth being measured happens — and the figure itself is Go heap
            // inuse rather than residency (see `KernelMemoryGuardPolicy`).
            // `live.memory` is now real RSS, sampled on the connection loop in
            // `sampleKernelMemory()` and kicked once here so the first frame
            // after a hidden→visible transition is not blank.
            startAppMemorySampling()
            startPolling()
            // The visible path's 30 s health loop owns the zombie sweep again.
            stopBackgroundSafetyWatch()

            // Coming back from hidden: everything on screen is as stale as the
            // time spent hidden, so refresh once immediately instead of making
            // the user look at the pre-hide snapshot until the next tick.
            // Edge-triggered — `reconcileActiveStreams()` also runs on route
            // changes and reconnects, and a full refresh on every one of those
            // would be a burst of redundant requests.
            let resuming = !wasUIActive
            wasUIActive = true
            Task { [weak self] in
                guard let self else { return }
                if resuming {
                    await self.refreshVisibleData()
                } else {
                    await self.refreshProxies()
                }
            }
        } else {
            trafficWS?.cancel()
            trafficWS = nil
            pollTask?.cancel()
            pollTask = nil
            // No UI on screen: nothing reads `live.appMemoryMB`, so stop
            // sampling rather than keep a 2 s timer alive in the background.
            stopAppMemorySampling()
            wasUIActive = false
            // …but do NOT stop guarding the two states that damage the machine
            // while nobody is watching. The 30 s health loop lives inside
            // `pollTask`, which is cancelled just above, so a zombie TUN that
            // outlives its kernel (interface UP, still owning routes, config
            // saying OFF) survives indefinitely once the window is closed —
            // reproduced here by SIGKILLing mihomo with TUN up: `utun100` stayed
            // UP still holding 174 route entries, and with the window shut the
            // app logged nothing for 20+ minutes and never noticed. That is the
            // same shape as the 2026-09-16 self-loop, which inflated a single
            // connection to 10.8 TB of phantom traffic precisely because no
            // guard fires when `tunOn == false`.
            //
            // The hidden-state cadence is deliberately slow: this only has to
            // beat "user notices the network is broken", and each tick costs a
            // getifaddrs scan (no fork) in the common case.
            startBackgroundSafetyWatch()
        }

        // 后台慢速轮询：只要没有 UI 在屏就跑。
        //
        // 旧条件多带了一个 `!isConnectionsPageActive`，而连接页的
        // `onDisappear` 在「窗口被隐藏」时不一定跑——于是这个 flag 可以一直是
        // true，这条定时器就一次都没被装上。2026-11-08 现场：13:27 窗口隐藏后
        // `traffic-history.json` 到晚上 22:00 都没再更新过，网关 DNS 的
        // 「每 5 分钟静默复查」也就从来没发生过。连接页自己的 1.5 s 轮询覆盖的是
        // 一个**可见**的页面，不能拿来给「没有 UI」的情况免签。
        //
        // LIFE-10：合并制——已在跑就不 cancel+重建。reconcile 在路由/焦点/
        // 连接页切换等事件上都会跑，旧实现每次把 30 s 倒计时清零，频繁事件能把
        // 巡检无限顺延（与探针「合并调度、禁止 cancel+重建」同一条纪律）。
        // 仅缺失时创建；UI 在屏时停掉，交回前台循环。
        if !activeUI {
            if pollTimer == nil {
                bgTickCount = 0
                pollTimer = Timer.scheduledTimer(withTimeInterval: 30.0, repeats: true) { [weak self] _ in
                    Task { @MainActor in
                        guard let self else { return }
                        guard !self.sleeping && self.networkOnline else { return }

                        // Record traffic history
                        do {
                            let snapshot = try await self.api.fetchConnectionsSnapshot()
                            await self.recordHistoryOnly(from: snapshot)
                            self.noteConnectionsFetchSuccess()
                        } catch {
                            self.noteConnectionsFetchFailure(error)
                        }

                        // Health check every 2 minutes (every 4 ticks at 30s interval)
                        self.bgTickCount += 1
                        if self.bgTickCount >= 4 {
                            if self.gatewayModeOn && self.reachable {
                                await self.verifyGatewayConfig()
                            }
                            if self.tunOn && self.reachable {
                                await self.verifyTUNConfig()
                                await self.auditAndRepairPeerRoutes()
                            }
                            // The complement: tunOn == false only *now* has a
                            // watchdog (config-off zombie holding routes) — all
                            // existing TUN guards are gated on tunOn.
                            await self.sweepZombieTUN()
                            self.bgTickCount = 0
                        }

                        // 低频心跳（15 分钟）：窗口不可见期间唯一能证明"这套自愈还在
                        // 跑"的东西。流量历史在这里是写不出去的——`recordHistoryOnly`
                        // 为了省内存只在 UI 在屏时汇总，所以拿 `traffic-history.json`
                        // 的 mtime 判断巡检有没有跑是错的（2026-11-08 的排查就是这么
                        // 误判的：文件不动只说明没人在看，不说明定时器停了）。
                        if Date() >= self.backgroundHeartbeatDue {
                            self.backgroundHeartbeatDue = Date().addingTimeInterval(900)
                            self.logKernel("后台轮询心跳：活动连接 \(self.activeConnectionsCount) 条"
                                         + "，\(self.gatewayHealthSummary())"
                                         + "；60 s 巡检 \(self.backgroundWatchTicks) 次"
                                         + "，上次网关 DNS 查询 \(self.gatewayDNSProbeAgeSeconds()) 秒前")
                        }
                    }
                }
            }
        } else {
            pollTimer?.invalidate()
            pollTimer = nil
        }
        
        if !isMainWindowVisible {
            cachedConns.removeAll(keepingCapacity: false)
            cachedClosedConnections.removeAll(keepingCapacity: false)
            prevConnBytes.removeAll(keepingCapacity: false)
            // CONN-2：清 activeConnsSet 前先扣减基线——否则下一拍 detailed 快照
            // 会把全部在账连接当「新连接」重新计数，「已关闭」计数跳增。
            totalConnsCount = max(0, totalConnsCount - activeConnsSet.count)
            activeConnsSet.removeAll(keepingCapacity: false)
            logKernel("主窗口不可见，已释放 AppModel 内存缓存")
        }
    }

    private func stopStreams() {
        trafficWS?.cancel(); trafficWS = nil
        pollTimer?.invalidate(); pollTimer = nil
        pollTask?.cancel(); pollTask = nil
        stopAppMemorySampling()
    }

    // MARK: - Resume refresh

    /// Refresh everything the visible UI shows, right now.
    ///
    /// Called on a hidden→visible transition. While hidden, the traffic and
    /// memory streams are torn down and the connections poll is stopped, so on
    /// return every readout is as stale as the time spent hidden. Waiting for
    /// the normal cadence would leave the user looking at the pre-hide snapshot
    /// for up to a full poll interval; the requests below are the same ones the
    /// poll loop makes, just pulled forward.
    ///
    /// The fetches run concurrently because they are independent and this sits
    /// directly between the user and a visibly stale window — serially they
    /// would add up to roughly the sum of their latencies instead of the max.
    func refreshVisibleData() async {
        // The app-memory sampler is already (re)started by
        // `reconcileActiveStreams()` before this runs, and it takes its first
        // reading synchronously — so the most prominent number on the
        // dashboard is correct before any of the network work below begins.

        async let proxies: Void = refreshProxies()
        async let configs: Void = refreshConfigs()
        async let snapshot: ConnectionsSnapshot? = {
            try? await api.fetchConnectionsSnapshot()
        }()

        _ = await proxies
        _ = await configs
        if let s = await snapshot {
            // recordHistoryOnly 在 detailed 与后台两个分支里都已按 gatewayModeOn
            // 调过 updateGatewayDevices——这里不再调第二遍：同一份快照连采两次，
            // 第二次的时间差≈0，会把刚算出的设备速率清零。
            recordHistoryOnly(from: s)
        }
    }

    // MARK: - Memory sampling

    /// How often the app's own RSS is resampled while any UI is on screen.
    ///
    /// `task_info()` is a local syscall costing microseconds and no network,
    /// so this is far cheaper than the connection polling it sits alongside;
    /// 2 s keeps the readout visibly live without being a busy loop.
    static let appMemorySampleInterval: TimeInterval = 2

    /// How often the **kernel's** RSS is resampled.
    ///
    /// Unlike the app's own reading this costs a `ps` fork (see `KernelRSS`),
    /// so it rides the connection loop rather than the 2 s UI timer. One fork a
    /// minute against a metric that drifted by single-digit MB per day in the
    /// field is the right trade.
    static let kernelMemorySampleInterval: TimeInterval = 60

    /// Start (or restart) the independent app-memory sampler.
    ///
    /// Idempotent: callers may invoke it on every visibility change without
    /// stacking timers.
    func startAppMemorySampling() {
        appMemTimer?.invalidate()
        // Sample immediately so the dashboard shows a real number on the first
        // frame instead of 0 until the first interval elapses. The kernel read
        // needs no special-casing: its throttle starts armed (`distantPast`),
        // so the first call after launch always goes through and later ones
        // cannot, which is what keeps a route-change burst of `reconcileActiveStreams`
        // from forking `ps` repeatedly.
        sampleAppMemory()
        sampleKernelMemory()
        appMemTimer = Timer.scheduledTimer(withTimeInterval: Self.appMemorySampleInterval,
                                           repeats: true) { [weak self] _ in
            Task { @MainActor in self?.sampleAppMemory() }
        }
    }

    func stopAppMemorySampling() {
        appMemTimer?.invalidate()
        appMemTimer = nil
    }

    // MARK: - 后台安全巡检（窗口不可见时仍在跑）

    /// Cadence of the hidden-state safety watch. 60 s is chosen against the
    /// failure it guards: a zombie tunnel only matters once it starts diverting
    /// traffic, and a minute of unnoticed diversion is a far better trade than
    /// leaving 174 hijacked routes installed until the user happens to open the
    /// window. It is also the interval the visible path already tolerates for
    /// its slow config fallback.
    static let backgroundSafetyInterval: TimeInterval = 60

    /// Start the always-on guard timer. 合并制（LIFE-10）：已在跑就不动它——
    /// cancel+重建会清零 60 s 倒计时，频繁 reconcile（路由/焦点/连接页切换）
    /// 能把巡检无限顺延，与探针被禁的反模式同形。仅缺失时创建。
    func startBackgroundSafetyWatch() {
        guard backgroundSafetyTimer == nil else { return }
        backgroundSafetyTimer = Timer.scheduledTimer(
            withTimeInterval: Self.backgroundSafetyInterval, repeats: true
        ) { [weak self] _ in
            Task { @MainActor in await self?.runBackgroundSafetyWatch() }
        }
        // 只在真正创建时记一条：这条日志是"隐藏窗口后自愈到底有没有上线"的
        // 现场证据。2026-11-08 那次排查之所以只能靠推断，是因为整条链路
        // 在窗口一关之后既不写文件也不写日志，谁在跑、跑了没有，全是猜的。
        // （旧实现每次 reconcile 重建都打一条，日志成对出现反而掩盖了
        // 倒计时被反复清零的事实。）
        logKernel("后台安全巡检启动：窗口不可见期间 60 s 巡检 + 30 s 数据轮询"
                + "（网关 DNS 每 60 s 真实查询复查）")
    }

    func stopBackgroundSafetyWatch() {
        backgroundSafetyTimer?.invalidate()
        backgroundSafetyTimer = nil
    }

    /// The subset of the 30 s health loop that must not depend on the UI being
    /// on screen. Today that is only the zombie-TUN sweep, which is the one
    /// guard whose subject is invisible to every `tunOn`-gated check.
    ///
    /// `sweepZombieTUN` carries its own guards (not busy, settle window,
    /// upDetachedMihomoTun, and — since LIFE-6 — an internal reachable/unreachable
    /// split), so calling it from here cannot double-fire with the visible path
    /// in a harmful way — both funnel into the same `zombieTunRepairInFlight`
    /// flag. It runs even when the kernel API is unreachable: that is exactly
    /// when a zombie TUN outlives its kernel.
    private func runBackgroundSafetyWatch() async {
        // 每次心跳先确认「这台机器还在替别人干活」的断言没掉——它是唯一一件
        // 掉了不会报错、只会让上面所有巡检一起变慢的事。
        updateKeepAwakeAssertion()
        backgroundWatchTicks += 1
        guard !sleeping else { return }
        // LIFE-6 集成：僵尸巡检不再依赖 reachable——「内核假死 + utun 残留持路由」
        // 正是幽灵流量事故形态，且最常发生在合盖隐藏期。sweepZombieTUN 内部区分
        // 两态（不可达 + 配置关 + pin 残留 → 两击确认后 heal；可达 → 原判据），
        // 所以这里先跑它，再让网关 DNS 等依赖 API 的自愈留在 reachable 门后。
        await sweepZombieTUN()
        guard reachable else { return }
        await restoreAutoDisabledProxyIfNeeded(reason: "网络恢复")
        // 网关 DNS 的自愈也挂在这条线上，因为它是唯一一条「不看 UI 也要跑」的
        // 定时器（60 s）。`verifyGatewayConfig` 自带节流与单飞，插一行的成本
        // 就是一次 sysctl 读（稳态下不到 1 ms），换来的是隐藏窗口时也有人看。
        if gatewayModeOn {
            await verifyGatewayConfig()
        }
        // F13：bypass 对账也挂上这条 60 s 线。隐藏窗口期间系统代理的 bypass
        // 列表被外部改写（旧版 Helper / 其他工具）时，原来只有 reconnect 才修。
        // 只在系统代理开着时查（与 syncSystemProxyState 同一道门）；函数内部
        // 自带「缺了才写」的幂等门，稳态零写入，日志在函数内限频。
        if systemProxyOn {
            reconcileProxyBypassIfNeeded()
        }
    }

    /// 距上次真实查询网关 DNS 过去多少秒（从没查过返回 -1）。
    private func gatewayDNSProbeAgeSeconds() -> Int {
        guard let at = lastGatewayDNSProbeAt else { return -1 }
        return Int(Date().timeIntervalSince(at))
    }

    /// 后台心跳里的一句话网关状态（不探测，只复述最近一次结论）。
    private func gatewayHealthSummary() -> String {
        guard gatewayModeOn else { return "网关关闭" }
        switch lastGatewayDNSVerdict {
        case .healthy(let addrs):
            return "网关 DNS 正常（\(addrs.joined(separator: "、"))）"
        case .lanUnanswered(let addrs, _, _):
            return "网关 DNS 无应答（\(addrs.joined(separator: "、"))），每 5 分钟复查"
        case .undetermined(let why):
            return "网关 DNS 未判定（\(why)）"
        case .declarationDrift:
            return "网关声明丢失，正在恢复"
        case nil:
            return "网关 DNS 待首次体检"
        }
    }

    /// App Nap 断言：网关 / TUN 开着就按住，别让系统把定时器节流掉。
    ///
    /// 这两个模式的意义就是「App 在后台也替整台机器（或整个局域网）干活」，
    /// 而 macOS 对后台 App 的定时器合并/挂起正是这条链路最安静的死法：没有
    /// 报错、没有崩溃，只是每 60 s 的巡检变成每几十分钟一次。全仓此前没有任何
    /// `beginActivity`（`grep -rn beginActivity Sources` 为空）。
    ///
    /// 用 `.userInitiatedAllowingIdleSystemSleep`：只要不 App Nap，同时**不**阻止
    /// 系统空闲睡眠。禁止睡眠是另一个产品决策（笔记本上是实打实的耗电与发热），
    /// 何况合盖/空闲睡下去本来就是用户的选择，本轮不擅自改。
    func updateKeepAwakeAssertion() {
        let needed = gatewayModeOn || tunOn
        if needed {
            guard keepAwakeToken == nil else { return }
            keepAwakeToken = ProcessInfo.processInfo.beginActivity(
                options: [.userInitiatedAllowingIdleSystemSleep],
                reason: "网关 / TUN 开启：后台健康巡检不能被 App Nap 节流")
            logKernel("已按住 App Nap 断言（网关 / TUN 开启期间后台巡检保持运行）")
        } else {
            guard let token = keepAwakeToken else { return }
            ProcessInfo.processInfo.endActivity(token)
            keepAwakeToken = nil
        }
    }

    private var backgroundSafetyTimer: Timer?
    /// 后台心跳的下次落盘时刻（见 30 s 隐藏态轮询）。
    private var backgroundHeartbeatDue: Date = .distantPast
    /// `beginActivity` 的令牌（见 `updateKeepAwakeAssertion`）。
    private var keepAwakeToken: NSObjectProtocol?

    /// One RSS reading, pushed to the UI only when it actually changed.
    ///
    /// The equality short-circuit matters: `live` is `@Published`, and RSS is
    /// flat for long stretches, so writing an identical value every 2 s would
    /// invalidate every view observing `live` for nothing.
    private func sampleAppMemory() {
        let mb = Double(Self.residentMemoryBytes()) / 1_000_000
        // Round to the precision the UI actually renders ("%.0f MB") so that
        // sub-megabyte jitter does not trigger a redraw per tick.
        let rounded = (mb * 10).rounded() / 10
        if abs(live.appMemoryMB - rounded) >= 0.05 {
            live.appMemoryMB = rounded
        }
    }

    /// Resample the kernel's resident size, honouring the fork throttle, and
    /// hand the reading to `enforceKernelMemoryGuard`.
    ///
    /// Called from the connection loop, which is the only thing that still runs
    /// while the app is hidden — the growth this watches for happens behind a
    /// closed lid, so a UI-visible-only sampler would have been blind to the
    /// entire incident it exists for.
    func sampleKernelMemory() {
        guard !kernelMemoryInFlight else { return }
        let now = Date()
        guard now.timeIntervalSince(lastKernelMemorySample) >= Self.kernelMemorySampleInterval
        else { return }
        kernelMemoryInFlight = true
        // `KernelRSS.read()` forks `ps` off-main; the result hops back here.
        // Same read-to-EOF-then-wait shape as `EngineControl.managedKernels`,
        // and the same single exit path, so the in-flight flag cannot be left
        // set by a cancelled or abandoned read.
        Task { [weak self] in
            let rss = await KernelRSS.read()
            guard let self else { return }
            self.kernelMemoryInFlight = false
            self.lastKernelMemorySample = Date()
            // nil means "not measurable right now", which in practice is the
            // stop/start window of a kernel restart. Zero is the honest number
            // for the tile — there is no kernel holding anything — but it must
            // not reach the guard: 0 would read as a 400 MB effective drop and
            // log a recovery that never happened. The previous action's verdict
            // stays unsettled and is rendered against the next real reading,
            // which is the comparison that actually means something.
            if self.live.memory != (rss ?? 0) { self.live.memory = rss ?? 0 }
            if let rss { self.enforceKernelMemoryGuard(rss: UInt64(max(rss, 0)), now: now) }
        }
    }

    /// True when a gateway client list is actually being looked at, which is the
    /// only situation that justifies polling `/connections` once a second.
    var gatewayDevicesOnScreen: Bool {
        gatewayModeOn && isMainWindowVisible && (route == "network" || route == "dashboard")
    }

    private func startPolling() {
        // 合并制（LIFE-10 同一纪律，2026-11-17 审查）：pollTask 还活着就绝不
        // cancel+重建。loop 每拍动态读取 gatewayModeOn / connectionsPageLive /
        // tunOn / reachable 等判据，没有任何需要靠重建注入的状态；而重建会把
        // configDue 打回 `.distantPast`（一次完整 refreshConfigs 突发：HTTP +
        // yaml 合并 + TUN 探针 + DNS 对账），并把 30 s 健康巡检顺延——route
        // 点击 / 窗口可见性翻转正因如此在 :118-121 承诺「不得每次都付这个成本」。
        // 唯一需要重建的情形是任务已停（隐藏态 reconcile 已 cancel + nil）。
        if let task = pollTask, !task.isCancelled { return }
        pollTask = Task { [weak self] in
            // Deadlines rather than tick counters. The tick rate is no longer
            // fixed — it speeds up while a gateway device list is on screen —
            // and counting ticks would have dragged the 12 s config refresh and
            // the 30 s health check up to 3× faster along with it. That would
            // have meant three times as many kernel reloads from the gateway
            // repair path, i.e. paying for a smoother readout with dropped
            // connections. Each job keeps its own wall-clock cadence instead.
            var configDue = Date.distantPast          // fire immediately (initial sync)
            var healthDue = Date().addingTimeInterval(30)
            var gatewayDue = Date.distantPast
            // Dashboard data (totals, hosts, rules, nodes, distribution) is driven
            // by /connections snapshots. Without this poll, dashboard cards stay
            // frozen at their initial value — the old code only polled /connections
            // for gateway mode, leaving non-gateway users with all-zero cards.
            var dashDue = Date.distantPast
            // P0-4：`self.reachable` 不再是循环条件。
            //
            // 内核假死（API 不可达）与“僵尸 TUN 仍持着路由”经常同时发生，而
            // `sweepZombieTUN`（含它专为这个夹缝加的“盲区”诊断日志）、内存警卫、
            // 以及内核恢复后的第一时间对账都挂在这个循环上 —— 循环一退，防线比
            // 故障先停摆，之后要等下一次界面事件才会重启轮询。
            //
            // 不可达期间只做三件廉价的事：跑到期的健康巡检、内存警卫、带指数
            // 退避的重探（200 ms → 2 s 上限）。探活后走与事件驱动同一条
            // `reconnect()`：内核刚死时的 DNS / 系统代理回退由它单一属主负责，
            // 这里自己置 `reachable` 会跳过那段回退。
            //
            // 注意这里**不**自动重启内核：看门狗不做自动重启（AGENTS.md），那
            // 是唯一用户能感觉到的动作，兜不住时提示人工处理。
            var unreachableBackoff: UInt64 = 200_000_000
            while let self, !Task.isCancelled, self.isMainWindowVisible || self.isMenuBarVisible {
                if !self.reachable {
                    if Date() >= healthDue {
                        // LIFE-6：僵尸巡检内部区分可达/不可达——不可达 + 配置关 +
                        // pin 残留仍 UP 持路由时走两击确认自愈，不再只留盲区日志。
                        // 健康 TUN 不会误杀（upDetachedMihomoTun 判据 + !tunOn 门控）。
                        await self.sweepZombieTUN()
                        healthDue = Date().addingTimeInterval(30)
                    }
                    self.enforceAppMemoryGuard()
                    await self.api.probe(timeout: 0.5)
                    if self.api.reachable {
                        unreachableBackoff = 200_000_000
                        await self.reconnect()
                        continue
                    }
                    try? await Task.sleep(nanoseconds: unreachableBackoff)
                    unreachableBackoff = min(unreachableBackoff * 2, 2_000_000_000)
                    continue
                }
                // Config is now event-driven: every patchConfig / reloadConfig
                // call already invokes refreshConfigs(). The 12 s poll was
                // picking up kernel-internal changes (geo-auto-update, etc.)
                // at a heavy cost (HTTP + JSONSerialization + NSDictionary.isEqual
                // + readConfigFile line scan). Demote to a 60 s slow fallback
                // that only catches changes the app did not initiate itself.
                if Date() >= configDue {
                    await self.refreshConfigs()       // heavy: HTTP + yaml merge + TUN probe
                    configDue = Date().addingTimeInterval(60)
                }

                // Gateway device list is driven by /connections snapshots. The
                // Connections page owns a 1.5s poller of its own; everywhere
                // else (Network page, dashboard, menu bar) we pull a lightweight
                // snapshot here so 已接入设备 stays live without the heavy
                // Conn-row conversion. DnsPage reuses cachedConns — no third poller.
                if self.gatewayModeOn, !self.connectionsPageLive, Date() >= gatewayDue {
                    do {
                        let snapshot = try await self.api.fetchConnectionsSnapshot()
                        self.recordHistoryOnly(from: snapshot)
                        self.noteConnectionsFetchSuccess()
                    } catch {
                        // Transient API blip — skip this tick, but leave a trace.
                        self.noteConnectionsFetchFailure(error)
                    }
                    gatewayDue = Date().addingTimeInterval(self.gatewayDevicesOnScreen ? 1 : 3)
                }

                // Dashboard data poll: fetch /connections to update totals,
                // top hosts/rules/nodes, distribution, and active connection count.
                // Skip when the Connections page is active (it has its own 1.5s
                // poller) or when gateway mode already polls /connections above.
                if !self.connectionsPageLive, !self.gatewayModeOn, Date() >= dashDue {
                    do {
                        let snapshot = try await self.api.fetchConnectionsSnapshot()
                        self.recordHistoryOnly(from: snapshot)
                        self.noteConnectionsFetchSuccess()
                    } catch {
                        // Transient API blip — skip this tick, but leave a trace.
                        self.noteConnectionsFetchFailure(error)
                    }
                    // 3s cadence matches the original foreground spec; the
                    // snapshot is lightweight (no per-connection row conversion
                    // when not on the Connections page).
                    dashDue = Date().addingTimeInterval(3)
                }

                if Date() >= healthDue {
                    if self.gatewayModeOn {
                        await self.verifyGatewayConfig()
                    }
                    if self.tunOn {
                        await self.verifyTUNConfig()
                        // IPv6 上行健康闸门（断供→2000::/3 排除；翻转时重下发
                        // tun PATCH）。放在 tunOn 分支内：TUN 关闭时排除项无意义。
                        await self.refreshTUNIPv6Gate()
                        // Cheap and independent of the coexistence fingerprint —
                        // see `auditAndRepairPeerRoutes` for why the fingerprint
                        // cannot catch an auto-route hijack.
                        await self.auditAndRepairPeerRoutes()
                    }
                    // Complement of the tunOn branch above: a zombie TUN that
                    // exists while the config says OFF is invisible to every
                    // tunOn-gated guard. Fires both directions (also resets its
                    // own strike counter when the system is clean).
                    await self.sweepZombieTUN()
                    await self.restoreAutoDisabledProxyIfNeeded(reason: "网络恢复")
                    healthDue = Date().addingTimeInterval(30)
                }

                // Foreground safety net. The other two guard sites hang off a
                // connections snapshot, and neither fires when the window is
                // open on a page that isn't Connections with gateway mode off —
                // the common case, and exactly where RSS was observed sitting at
                // 350 MB with nothing ever reclaiming it. The guard rate-limits
                // itself, so running it each iteration is cheap.
                self.enforceAppMemoryGuard()

                try? await Task.sleep(nanoseconds: self.gatewayDevicesOnScreen ? 500_000_000
                                                                              : 3_000_000_000)
            }
        }
    }

    private var pollTimer: Timer?

    // MARK: Toast

    /// Show a single global toast. Replaces any existing toast and cancels its
    /// dismiss timer so rapid successive calls don't clear the newest message.
    func showToast(_ s: String, kind: ToastKind = .info, duration: TimeInterval = DS.Motion.toastHold) {
        // During a busy kernel operation, progress (.info) messages ARE the
        // step indicator — route them to the persistent busyStep banner instead
        // of the transient toast slot so they don't flash by. Terminal results
        // (.ok/.warn/.error) still use the toast. busyStep's lifecycle is owned
        // solely by withEngineBusy (seed at start, nil in defer) so a concurrent
        // unrelated terminal toast can't wipe the in-progress banner; the banner
        // is gated on `engine.isBusy` so a stale step never shows once idle.
        if engine.isBusy && kind == .info {
            engine.busyStep = s
            return
        }
        toastDismissTask?.cancel()
        toast = ToastPayload(text: s, kind: kind)
        let hold = UInt64(max(0.5, duration) * 1_000_000_000)
        toastDismissTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: hold)
            guard !Task.isCancelled else { return }
            self?.toast = nil
        }
    }

    private func startNetworkMonitor() {
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { [weak self] path in
            let online = path.status == .satisfied
            Task { [weak self] in
                await self?.handleNetworkChange(online: online)
            }
        }
        monitor.start(queue: .global(qos: .background))
        pathMonitor = monitor
    }

    // MARK: Sleep / Wake lifecycle

    private func observeSleepWake() {
        let ws = NSWorkspace.shared.notificationCenter
        ws.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in
            self?.prepareForSleep()
        }
        ws.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.recoverFromWake() }
        }
    }

    /// Gracefully suspend background activity before the system sleeps.
    /// Prevents reconnect storms and stale-proxy crashes on wake.
    private func prepareForSleep() {
        sleeping = true

        // Save current state
        preSleepTunOn = tunOn
        preSleepSystemProxyOn = systemProxyOn
        preSleepGatewayOn = gatewayModeOn

        stopStreams()       // cancel WS — avoids 4× reconnect race on wake
        reconnectTask?.cancel()
        reconnectTask = nil
        // F16：上一轮唤醒恢复若还在跑（睡-醒-睡快循环），取消它——
        // 它的恢复动作针对的是上一次唤醒的状态，继续跑会与新状态竞态。
        wakeRecoveryTask?.cancel()
        wakeRecoveryTask = nil

        // Proactively free memory: clear large connection tracking maps
        prevConnBytes.removeAll(keepingCapacity: false)
        // CONN-2：先扣基线再清集合，唤醒后首拍 detailed 快照重新计数时
        // 「已关闭」才不会跳增（与隐藏态/离线两处同一模式）。
        totalConnsCount = max(0, totalConnsCount - activeConnsSet.count)
        activeConnsSet.removeAll(keepingCapacity: false)
        cachedConns.removeAll(keepingCapacity: false)
        cachedClosedConnections.removeAll(keepingCapacity: false)

        logKernel("系统即将休眠，已保存状态并释放内存")
    }

    /// Re-establish connectivity after system wake. Delays briefly to let
    /// the network stack come back up, then forces a clean reconnect.
    private func recoverFromWake() {
        sleeping = false
        // Every socket the kernel still holds predates this interruption.
        // `StaleConnectionWatch` will only condemn the ones that stay silent
        // from here on, which is what makes the reap safe to run unattended.
        staleConnWatch.arm(now: Date())
        XPCManager.shared.resetConnection()   // tear down stale Mach ports

        logKernel("系统唤醒，正在恢复连接与服务...")

        // F16：存下唤醒恢复任务，再次入睡时取消（prepareForSleep）——旧实现
        // 裸 Task，睡-醒-睡快循环里上一轮恢复会与新状态竞态。流程内也在关键
        // 节点查 sleeping/取消，兜住取消尚未送达的窗口。
        wakeRecoveryTask?.cancel()
        wakeRecoveryTask = Task {
            // Network interfaces need a moment to re-associate after wake (reduced from 2s to 1s)
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            guard !Task.isCancelled, !sleeping else { return }

            // Probe kernel health
            await api.probe(timeout: 1.0)

            if !api.reachable {
                // Kernel died during sleep — restart it
                logKernel("唤醒后内核未响应，正在重启...")
                await engine.ensureRunningAsync()

                // Wait for kernel to come up using smart backoff (reduced from 8 attempts)
                if await waitForKernelReady(maxAttempts: 6) {
                    logKernel("内核已重启")
                } else {
                    logKernel("内核重启超时")
                }
            }

            // Reconnect and restore state
            await reconnect()
            guard !Task.isCancelled, !sleeping else { return }

            // Restore TUN if it was active before sleep. applyTUNState's
            // contract is "caller owns engine.isBusy" — this path used to call
            // it bare, racing a user toggle into two concurrent enable flows.
            if preSleepTunOn && !tunOn {
                if engine.isBusy {
                    logKernel("唤醒恢复：TUN 开关操作进行中，跳过（30s 巡检会对账）")
                } else {
                    logKernel("恢复 TUN 模式...")
                    engine.isBusy = true
                    defer { engine.isBusy = false }
                    await applyTUNState(true, reason: "睡眠唤醒恢复")
                }
            }
            // Sleep/wake can re-mount utun under mihomo the same way a topology
            // change does. Accept the restored TUN with a delayed data-plane probe
            // rather than assuming the interface table means the fd is live.
            if preSleepTunOn || tunOn {
                scheduleTUNDataPlaneProbe(reason: "睡眠唤醒", delay: 3.0)
            }
            // 唤醒是 IPv6 断供的高发时刻（RA 重发需要时间）——立即采样一次，
            // 保证 TUN v6 接管闸门在唤醒后的首个 TUN PATCH 前就是新鲜的。
            await refreshTUNIPv6Gate()

            // Restore system proxy if it was active before sleep
            if preSleepSystemProxyOn && !systemProxyOn {
                logKernel("恢复系统代理...")
                // Unified restore: verified against the mixed-port listener and
                // SCDynamicStore — partial coverage no longer flips the toggle.
                _ = await restoreSystemProxy(reason: "睡眠唤醒")
            }

            // Restore Gateway config overrides if it was active before sleep.
            // A kernel restart during sleep re-reads config.yaml from disk,
            // which may have lost the Gateway overrides (allow-lan +
            // dns.listen=0.0.0.0:53) — e.g. an auto-teardown restored the
            // pre-gateway snapshot. Re-inject them so Gateway clients keep working.
            //
            // LIFE-4：加门 + 手工持锁 + 失败不改写意图。
            // · 只有「开关被级联关掉」或「config 声明真的丢了」才重载；健康时
            //   一次 PUT force 会丢掉全部在途连接，而唤醒本身不改 config。
            // · 声明读盘而不是读 configs：睡眠期间内核若重启过，configs 还是
            //   睡前快照；磁盘才是重启内核实际加载的那份（drift 的判据本体）。
            // · 手工持 isBusy + defer（对齐上面 TUN 恢复的锁纪律）。
            // · 失败只日志（事务自带错误 toast），不再 gatewayModeOn=false——
            //   意图不可被瞬态故障改写（同 reconnect 不可达分支写下的原则），
            //   30s/60s 巡检会继续对账重试。
            guard !Task.isCancelled, !sleeping else { return }
            if preSleepGatewayOn && reachable {
                let disk = engine.readConfigFile() ?? [:]
                let declaresGateway = (disk["allow-lan"] as? Bool) == true
                    && (disk["dns"] as? [String: Any])?["listen"] as? String == kGatewayDNSListen
                if gatewayModeOn && declaresGateway {
                    logKernel("唤醒恢复：网关声明完好，跳过重载（保留在途连接）")
                } else if engine.isBusy {
                    logKernel("唤醒恢复：网关开关操作进行中，跳过（30s 巡检会对账）")
                } else {
                    logKernel("恢复网关中枢配置...")
                    engine.isBusy = true
                    defer { engine.isBusy = false }
                    // 与 selectForApply 的网关级联同一条事务（备份→写盘→
                    // mihomo -t 校验→重载→失败回滚），不再裸写 + 盲目重试三轮。
                    let patched = await patchPersistentTransactional(AppModel.gatewayOverrides)
                    if patched {
                        // 声明已确认写回：恢复睡前意图（这是成功路径，不是瞬态改写）。
                        gatewayModeOn = true
                        // Only enable sysctl IP forwarding after config is confirmed reloaded
                        let ok = await engine.setGatewayMode(enabled: true)
                        logKernel(ok ? "网关中枢已恢复"
                                     : "网关中枢配置已恢复，IP 转发启用失败（巡检会继续重试）")
                        if !ok {
                            showToast("网关配置已恢复，但 IP 转发启用失败，请检查特权服务", kind: .warn)
                        }
                    } else {
                        // 事务内部已弹过具体失败原因并回滚了文件，这里只补一条
                        // 日志说明后果，不叠加 toast、不改写开关意图。
                        logKernel("网关中枢恢复失败：保留开关意图，健康巡检会继续重试")
                    }
                }
            }

            logKernel("唤醒恢复完成")
        }
    }

    @MainActor private func handleNetworkChange(online: Bool) {
        guard !sleeping else { return }   // ignore transient state during sleep/wake
        let onlineChanged = networkOnline != online
        networkOnline = online
        // Going offline and coming back are both interruptions: a connection
        // that was already silent when the path dropped is not going to revive.
        if onlineChanged { staleConnWatch.arm(now: Date()) }
        
        if online {
            // Re-sync state when coming back online or when path changes
            Task {
                await api.probe()
                // 入睡瞬间到达的路径事件：probe 之后的每一步都是写动作
                // （系统代理恢复 / TUN 重建 / 网关体检），入睡后一律不再执行
                // （2026-11-17 审查 P2：旧实现只在入口查一次 sleeping）。
                guard !sleeping else { return }
                if api.reachable {
                    await refreshConfigs()
                    await restoreAutoDisabledProxyIfNeeded(reason: "网络恢复")
                    // If TUN is supposed to be on, ensure it's healthy and interface is pinned
                    if tunOn && !engine.isBusy {
                        // 二次复查：上面 refreshConfigs / restoreSystemProxy 的
                        // await 之后可能已经入睡（2026-11-17 审查 P2）。
                        guard !sleeping else { return }
                        // Reserve the busy slot synchronously: the rebuild decision
                        // needs `await defaultInterface()` below, and a check that
                        // far from the set let two path-update tasks race into two
                        // concurrent applyTUNState flows. Manual isBusy + defer (not
                        // `withEngineBusy`) because this runs fire-and-forget inside
                        // a Task whose caller cannot await the body, and a Task
                        // cancellation mid-await would otherwise leak isBusy=true
                        // forever and block all later toggles (see the analogous
                        // teardown pattern in verifyTUNConfig / refreshConfigs B10).
                        engine.isBusy = true
                        defer { engine.isBusy = false }
                        let currentIface = await EngineControl.defaultInterface()
                        let ifaceMoved = currentIface != nil && currentIface != lastInterface
                        // Recorded unconditionally, so a value left stale by the
                        // settle window below cannot fire a rebuild once it closes.
                        if let iface = currentIface { lastInterface = iface }
                        // Bringing TUN up *is* a path change: creating utun100 and
                        // injecting the exclude routes moves the default interface,
                        // and NWPathMonitor reports it milliseconds later. Reading
                        // that as an external NIC switch made the enable rebuild the
                        // tunnel it had just finished building — two
                        // `PATCH(enable=true)` 250 ms apart, each dropping every live
                        // connection. The settle window already guards refreshConfigs,
                        // verifyTUNConfig and the coexistence paths against this same
                        // storm; this was the one handler still reacting to it, and
                        // the only one that answered by rebuilding the tunnel.
                        //
                        // A genuine NIC change inside the 10 s window is therefore
                        // deferred, not lost: verifyTUNConfig re-checks on its 30 s
                        // cadence once the window closes.
                        if (onlineChanged || ifaceMoved) && Date() >= tunStateSettleUntil
                            && !tunFlapAbandoned && !sleeping {
                            await applyTUNState(true, reason: "网络路径变化")
                        } else {
                            // No NIC change, but a peer tunnel may have connected,
                            // disconnected, or had its accepted subnets change —
                            // none of which moves the default route. Cheap because
                            // it PATCHes only when the plan fingerprint moves.
                            await reconcileCoexistenceIfChanged()
                        }
                        // Topology change itself never restarts the kernel for a
                        // data-plane fault — normal detach/attach is common and
                        // must not thrash mihomo. After the route table settles,
                        // a DNS probe decides whether the fd is still live.
                        if onlineChanged || ifaceMoved {
                            scheduleTUNDataPlaneProbe(reason: "网络拓扑变化", delay: 2.5)
                        }
                    }

                    // Gateway health check: verify config is still intact after network change
                    if gatewayModeOn && reachable {
                        await verifyGatewayConfig()
                    }
                }
            }
        } else if onlineChanged {
            // Network offline: disable system proxy to prevent traffic being
            // blocked by a proxy pointing at a (potentially) dead kernel.
            if systemProxyOn {
                proxyAutoRestore.autoDisabled()
                proxyAutoOffTask = Task {
                    _ = await engine.setSystemProxy(enabled: false, port: proxyPort)
                    systemProxyOn = false
                    showToast("网络断开，已自动关闭系统代理", kind: .warn)
                }
            }
            // Only restore DNS if the kernel is also gone — if TUN is still
            // alive the tunnel DNS should stay; refreshConfigs will reconcile.
            Task {
                await api.probe(timeout: 1.0)
                if !api.reachable { await restoreTunnelDNS() }
            }
            // Proactively free memory when going offline
            prevConnBytes.removeAll(keepingCapacity: false)
            // CONN-2：先扣基线再清集合（同隐藏态/睡前两处）。
            totalConnsCount = max(0, totalConnsCount - activeConnsSet.count)
            activeConnsSet.removeAll(keepingCapacity: false)
            logKernel("网络离线，已释放连接追踪缓存")
        }
    }

    /// 恢复此前自动关闭的系统代理。条件不满足时保留意图，由 30 / 60 s 巡检重试。
    func restoreAutoDisabledProxyIfNeeded(reason: String) async {
        guard proxyAutoRestore.pending, !proxyAutoRestoreInFlight else { return }
        proxyAutoRestoreInFlight = true
        defer { proxyAutoRestoreInFlight = false }
        await proxyAutoOffTask?.value
        if systemProxyOn { proxyAutoRestore.restored(); return }
        guard proxyAutoRestore.shouldRestore(proxyOn: systemProxyOn, reachable: reachable, busy: engine.isBusy,
                                             online: networkOnline, sleeping: sleeping) else { return }
        if await restoreSystemProxy(reason: reason) {
            proxyAutoRestore.restored()
            showToast("\(reason)，已自动恢复系统代理", kind: .ok)
        } else if throttleAllows("proxy.autoRestore", interval: 600) {
            showToast("\(reason)，但系统代理未能恢复，稍后会重试", kind: .warn)
        }
    }

    /// Read the current macOS system proxy state and sync the toggle. Uses
    /// SCDynamicStoreCopyProxies which works without root — reads the effective
    /// merged proxy settings for the primary interface.
    func syncSystemProxyState() {
        // Read the effective macOS proxy state (no root) so the toggle matches
        // reality on launch / reconnect. GUI-side inline of the helper's
        // readCurrentState — ProxyManager is only in the Helper target.
        //
        // Strict triple-protocol check: the legacy read only looked at HTTP,
        // which let "any one protocol up" mask "HTTPS+SOCKS still off" — the
        // toggle said ON while half the traffic silently direct-connected.
        // Require HTTP + HTTPS + SOCKS to all point at this Mac's mixed-port.
        guard let dict = SCDynamicStoreCopyProxies(nil) as? [String: Any] else {
            systemProxyOn = false
            return
        }
        let port = proxyPort
        func enabled(_ key: String) -> Bool { (dict[key] as? Int) == 1 }
        func hostIsOurs(_ key: String) -> Bool {
            (dict[key] as? String) == "127.0.0.1"
        }
        func portMatches(_ key: String) -> Bool {
            (dict[key] as? Int) == port
        }
        let httpOk  = enabled(kCFNetworkProxiesHTTPEnable as String)
            && hostIsOurs(kCFNetworkProxiesHTTPProxy as String)
            && portMatches(kCFNetworkProxiesHTTPPort as String)
        let httpsOk = enabled(kCFNetworkProxiesHTTPSEnable as String)
            && hostIsOurs(kCFNetworkProxiesHTTPSProxy as String)
            && portMatches(kCFNetworkProxiesHTTPSPort as String)
        let socksOk = enabled(kCFNetworkProxiesSOCKSEnable as String)
            && hostIsOurs(kCFNetworkProxiesSOCKSProxy as String)
            && portMatches(kCFNetworkProxiesSOCKSPort as String)
        systemProxyOn = httpOk && httpsOk && socksOk
        // Maintain the structured coverage status. The merged view cannot see
        // per-service state, so while ON we keep the detail from the last
        // acceptance check; while OFF there is nothing to describe.
        if systemProxyOn {
            if systemProxyStatus.mode == .off { systemProxyStatus.mode = .active }
        } else {
            systemProxyStatus = SystemProxyStatus()
        }

        // If our system proxy is active but the bypass domains are stale (missing
        // LAN private ranges, e.g. upgraded from a build that only wrote
        // localhost/127.0.0.1/*.local), silently re-apply the full bypass list so
        // LAN hosts (NAS/routers at 10.x/192.168.x/172.16-31.x) stop being tunneled
        // into mihomo (which returns 502). Idempotent — only acts when a gap is
        // detected. This is how an app upgrade reaches "proxy already on" users
        // without asking them to toggle the switch off and on.
        if systemProxyOn {
            reconcileProxyBypassIfNeeded()
        }
    }

    /// Re-apply the full bypass-domain list if the current one is missing any
    /// essential local range. Writes directly via `networksetup` on the GUI side
    /// (the user can change their own network services without root) — does NOT
    /// route through the XPC Helper, so a stale installed Helper carrying the old
    /// 3-entry list cannot clobber a correct one back to stale. Idempotent.
    private func reconcileProxyBypassIfNeeded() {
        // Self-heal the system-proxy bypass list on every reconnect. Probe AND
        // write both run off the MainActor inside one Task.detached — the probe
        // forks `networksetup -getproxybypassdomains` per service, which would
        // stall the main thread if done inline (each call ~30–100 ms). The
        // authoritative required list is `kProxyBypassDomains` (single source of
        // truth shared with the XPC Helper and the local fallback) so this
        // reconcile and the Helper can never drift apart again.
        Task.detached(priority: .utility) {
            // Enumerate network services the same way the write side does
            // (dropFirst skips the "An asterisk (*) ..." header, filter empty
            // and disabled `*`-prefixed lines) — replaces the previous hardcoded
            // `Wi-Fi` probe which mis-fired on Ethernet-only / tethered hosts.
            func services() -> [String] {
                let list = Process()
                list.executableURL = URL(fileURLWithPath: "/usr/sbin/networksetup")
                list.arguments = ["-listallnetworkservices"]
                let listPipe = Pipe(); list.standardOutput = listPipe; list.standardError = Pipe()
                guard (try? list.run()) != nil else { return [] }
                let data = listPipe.fileHandleForReading.readDataToEndOfFile()
                list.waitUntilExit()
                let out = String(data: data, encoding: .utf8) ?? ""
                return out.split(separator: "\n").dropFirst().compactMap { line -> String? in
                    let s = String(line).trimmingCharacters(in: .whitespaces)
                    return (s.isEmpty || s.hasPrefix("*")) ? nil : s
                }
            }
            // Probe the current bypass of every active service. Reconcile fires
            // (writes the authoritative list to ALL services) as soon as ANY one
            // service is missing any required entry — the write side is already
            // an all-services overwrite, so this only decides the gate.
            func currentBypass(of svc: String) -> Set<String> {
                let p = Process()
                p.executableURL = URL(fileURLWithPath: "/usr/sbin/networksetup")
                p.arguments = ["-getproxybypassdomains", svc]
                let pipe = Pipe(); p.standardOutput = pipe; p.standardError = Pipe()
                guard (try? p.run()) != nil else { return [] }
                let data = pipe.fileHandleForReading.readDataToEndOfFile()
                p.waitUntilExit()
                let out = String(data: data, encoding: .utf8) ?? ""
                return Set(out.split(separator: "\n").map { String($0).trimmingCharacters(in: .whitespaces) })
            }
            // Only reconcile services that actually carry our proxy. The old
            // probe spanned *every* enabled service and then wrote the full
            // bypass list to all of them — while the proxy write itself only
            // targets the active subset. That mismatch rewrote bypass state on
            // services that never proxied through us. A service counts as
            // "ours" when its HTTP proxy is enabled and points at loopback;
            // the port is not compared because a config switch may have moved
            // it since the proxy was enabled.
            func carriesOurProxy(of svc: String) -> Bool {
                let p = Process()
                p.executableURL = URL(fileURLWithPath: "/usr/sbin/networksetup")
                p.arguments = ["-getwebproxy", svc]
                let pipe = Pipe(); p.standardOutput = pipe; p.standardError = Pipe()
                guard (try? p.run()) != nil else { return false }
                let data = pipe.fileHandleForReading.readDataToEndOfFile()
                p.waitUntilExit()
                let out = String(data: data, encoding: .utf8) ?? ""
                let parsed = ProxyServicePlan.parseGetProxyOutput(out)
                return parsed.enabled && parsed.host == "127.0.0.1"
            }
            let svcs = services().filter { carriesOurProxy(of: $0) }
            guard !svcs.isEmpty else { return }
            let required = kProxyBypassDomains
            let missing = svcs.contains { svc in
                let cur = currentBypass(of: svc)
                return required.contains { !cur.contains($0) }
            }
            guard missing else { return }

            await MainActor.run {
                // F13：60 s 后台巡检也会走到这里——同一条结论 5 分钟内只说
                // 一次，外部反复改写 bypass 时日志不被刷满（与 logGatewayDNSOnce
                // 同一纪律）。写入本身不受限频影响：缺了就补。
                let now = Date()
                if now.timeIntervalSince(self.throttleStamps["bypassReconcileDetected"] ?? .distantPast) > 300 {
                    self.throttleStamps["bypassReconcileDetected"] = now
                    self.logKernel("检测到系统代理 bypass 缺少局域网网段，正在本地直接补齐（不经过 Helper）...")
                }
            }
            // Write directly via `networksetup` on the GUI side (the user can
            // change their own network services without root), NOT through the
            // XPC Helper. An out-of-date installed Helper still carries the old
            // bypass list and would silently overwrite a correct one back to the
            // stale 3-entry list — perpetuating the 502 instead of fixing it.
            let bypass = kProxyBypassDomains
            for svc in svcs {
                let p = Process()
                p.executableURL = URL(fileURLWithPath: "/usr/sbin/networksetup")
                p.arguments = ["-setproxybypassdomains", svc] + bypass
                p.standardOutput = Pipe(); p.standardError = Pipe()
                try? p.run(); p.waitUntilExit()
            }
            await MainActor.run {
                let now = Date()
                if now.timeIntervalSince(self.throttleStamps["bypassReconcileDone"] ?? .distantPast) > 300 {
                    self.throttleStamps["bypassReconcileDone"] = now
                    self.logKernel("系统代理 bypass 已本地补齐局域网网段（共 \(svcs.count) 个网络服务）")
                }
            }
        }
    }

    /// 网关体检。三条判据各自回答一个**不同**的问题，混起来就是旧实现的病根。
    ///
    ///  1. 配置里还声明着网关吗？（`allow-lan` + `dns.listen == 0.0.0.0:53`，
    ///     读的是 config.yaml 而不是运行态：mihomo 的 `GET /configs` 根本不报
    ///     `dns`。）丢了是**真能修**的漂移（切订阅会把它覆盖掉），也只有它能
    ///     触发内核重载。
    ///  2. 局域网客户端现在真能解析吗？向本机 53 端口要一次真实解析，见
    ///     `auditGatewayDNSListener` / `GatewayDNSCheck`。——不能只报告，不动内核。
    ///  3. IP 转发还开着吗？`sysctl` 只读，必要时经 Helper 补一次。
    ///
    /// 为什么「探测不到监听」不再触发重载：全量重载（`PUT /configs?force=true`）
    /// 会重建 DNS、全部 in/outbound 与 TUN，**丢掉全部在途连接**，而它修不了
    /// 这个故障的三个真实成因——端口被别的 resolver 占着、内核刚起还没绑完、
    /// 上游解析失败。2026-11 之前的代码把它当万能修复：本机日志里 12 次启动
    /// 对应 12 次「正在重新应用（第 1/2 次）」，每次再断一次网，而 mihomo 早在
    /// 0.5 s 前就打出了 `DNS server(UDP) listening at: [::]:53`——探测本身在说谎
    /// （失败原因见 `GatewayDNSHealth.swift` 头注释）。
    private func verifyGatewayConfig() async {
        guard gatewayModeOn && reachable else { return }
        // Never audit a Gateway that is still being applied. The write path
        // reloads the kernel more than once, and a health check landing between
        // those reloads sees a config or a listener that is legitimately absent
        // for another second — then "repairs" it with another full reload.
        guard !gatewayApplyInFlight else { return }
        // Three independent triggers (30 s foreground tick, 60 s background
        // safety watch, 2 min hidden tick, network change) can overlap —
        // single-flight the whole audit.
        guard !gatewayVerifyInFlight else { return }
        gatewayVerifyInFlight = true
        defer { gatewayVerifyInFlight = false }

        let allowLan = (configs["allow-lan"] as? Bool) == true
        let dnsListen = (configs["dns"] as? [String: Any])?["listen"] as? String

        if !(allowLan && dnsListen == kGatewayDNSListen) {
            if Date() >= gatewayDeclareRepairDue {
                await repairGatewayDeclaration()
            }
        } else if Date() >= gatewayDNSProbeDue {
            let unhealthy = await auditGatewayDNSListener()
            gatewayDNSProbeDue = Date().addingTimeInterval(unhealthy ? 300 : 60)
        }

        // Forwarding already on, and the helper heard from us recently enough:
        // there is nothing for this check to do, so it should cost nothing. The
        // read is a privilege-free `sysctlbyname` — no fork, no XPC — and it
        // comes first precisely so the steady state never opens a connection at
        // all. Probing the helper before deciding whether we need it was the
        // remaining expense: 10 of every 15 handshakes in a 5-minute steady state
        // asked "are you there?" only to conclude there was nothing to ask for.
        // `engine.isRoot` stays current regardless — `pollStatus` refreshes it on
        // its own 60 s cadence.
        //
        // The refresh deadline is why this is a skip and not a short-circuit.
        // `setGatewayMode` does more than write sysctl — it also records
        // `gateway = true` in the helper's session state, which is what tells
        // `handleClientExit` to turn forwarding back off if this app dies. That
        // state does not survive a helper restart (its own upgrade), so going
        // permanently quiet would leave a restarted helper believing Gateway was
        // never on, and forwarding would outlive the app. Re-asserting on a slow
        // cadence keeps that recovery intact.
        if EngineControl.ipForwardingEnabled(), Date() < gatewaySysctlRefreshDue {
            return
        }

        // Something needs doing. Don't hammer XPC when the helper is clearly down
        // (missing binary / EX_CONFIG LaunchDaemon); probe first, throttle logs.
        let helperUp = await XPCManager.shared.verifyConnectivity()
        if !helperUp {
            engine.isRoot = false
            let now = Date()
            if now.timeIntervalSince(lastGatewayHelperFailLog) > 60 {
                lastGatewayHelperFailLog = now
                logKernel("网关 sysctl 校验跳过：特权服务不可达（请重新安装 Helper）")
            }
            return
        }

        let sysctlOK = await engine.setGatewayMode(enabled: true)
        if sysctlOK {
            gatewaySysctlRefreshDue = Date().addingTimeInterval(300)
        } else {
            gatewaySysctlRefreshDue = .distantPast
            let now = Date()
            if now.timeIntervalSince(lastGatewayHelperFailLog) > 60 {
                lastGatewayHelperFailLog = now
                logKernel("网关 sysctl 启用失败，请检查特权服务状态")
            }
        }
    }

    /// 问本机 53 端口要一次真实解析，回答「局域网客户端现在能不能用」。
    ///
    /// 这是替代 netstat 文本匹配的那一步：一个 NOERROR 应答同时证明监听存在、
    /// socket 属于 DNS、解析路径通；SERVFAIL/NXDOMAIN 一律算不健康（那是断网
    /// 签名，不是健康签名——同一口径见 `DNSProbe.validate`）。
    ///
    /// 返回值只影响下次体检的节奏，**不影响要不要重载内核**：这条路径没有
    /// 任何重载动作。见 `GatewayDNSCheck.evaluate`。
    @discardableResult
    private func auditGatewayDNSListener() async -> Bool {
        let lanIPs = NetScanner.lanIPv4Addresses()
        let loopback = await GatewayDNSProbe.probe(host: "127.0.0.1")
        var observations: [GatewayDNSObservation] = []
        for ip in lanIPs {
            let outcome = await GatewayDNSProbe.probe(host: ip)
            observations.append(GatewayDNSObservation(address: ip, outcome: outcome))
        }
        let verdict = GatewayDNSCheck.evaluate(
            allowLan: (configs["allow-lan"] as? Bool) == true,
            dnsListen: (configs["dns"] as? [String: Any])?["listen"] as? String,
            lan: observations,
            loopback: loopback)

        lastGatewayDNSVerdict = verdict
        lastGatewayDNSProbeAt = Date()
        switch verdict {
        case .healthy(let addresses):
            let wasWarned = gatewayDNSWarned
            gatewayDNSWarned = false
            let list = addresses.joined(separator: "、")
            if wasWarned {
                logKernel("网关 DNS 已恢复在 53 端口监听（\(list) 实测 NOERROR 应答），自动校验重新生效。")
            } else if Date() >= gatewayDNSHeartbeatDue {
                gatewayDNSHeartbeatDue = Date().addingTimeInterval(1800)
                logKernel("网关 DNS 监听正常（\(list) 实测 NOERROR 应答）")
            }
            return false

        case .declarationDrift:
            // 探到一半声明被别人改掉了：交给下一轮走声明修复，不在这里重载。
            return false

        case .undetermined(let why):
            logGatewayDNSOnce(key: "undetermined",
                              "网关 DNS 体检跳过：\(why)（不改节奏、不动内核）")
            return false

        case .lanUnanswered(let addresses, let gotReply, let loopbackAnswered):
            let list = addresses.joined(separator: "、")
            let hint: String
            if gotReply {
                hint = "有应答但解析失败（SERVFAIL 等）—— 这是上游或规则的问题，不是监听问题"
            } else if loopbackAnswered {
                hint = "回环 127.0.0.1:53 正常应答，说明内核 DNS 活着但局域网地址没有应答 —— 查 dns.listen 是否被改写、或 53 已被其他程序占用"
            } else {
                hint = "回环与局域网地址都没有应答 —— 内核 DNS 未起或 53 已被其他程序占用（内核自己的 DNS server 行在 /Library/Logs/ClashHalo/mihomo-root.log）"
            }
            logGatewayDNSOnce(key: "unanswered-\(gotReply)-\(loopbackAnswered)",
                              "网关 DNS 体检未通过：\(list) 没有 NOERROR 应答。\(hint)。"
                              + "不会自动重载内核 —— 重载修不了这些成因，只会再断一次网；下一轮 5 分钟后复查。")
            if !gatewayDNSWarned {
                gatewayDNSWarned = true
                showToast("网关 DNS 在局域网地址上无应答，客户端可能解析不了（详见日志）", kind: .warn)
            }
            return true
        }
    }

    /// 同一条结论 5 分钟内只落一次盘，换结论立刻记。
    private func logGatewayDNSOnce(key: String, _ message: String) {
        let now = Date()
        guard key != lastGatewayDNSFailKey || now.timeIntervalSince(lastGatewayDNSFailLog) > 300 else { return }
        lastGatewayDNSFailKey = key
        lastGatewayDNSFailLog = now
        logKernel(message)
    }

    /// 等网关 DNS 真的能解析，最多 `budget` 秒。给「重载之后监听还没重建完」
    /// 的那段窗口用——判据是真实查询，不是「HTTP 调用返回了」。
    private func waitForGatewayDNS(upTo budget: TimeInterval) async -> Bool {
        let deadline = Date().addingTimeInterval(budget)
        while true {
            for ip in NetScanner.lanIPv4Addresses() {
                if await GatewayDNSProbe.probe(host: ip, timeout: 0.6) == .valid { return true }
            }
            guard Date() < deadline else { return false }
            try? await Task.sleep(nanoseconds: 500_000_000)
        }
    }

    /// 把配置里的网关声明写回去。
    ///
    /// 这是**唯一**会重载内核的自愈动作，所以两条纪律写死在这里：重载只在声明
    /// 真的丢了时发生（调用方已经判过，见 `GatewayDNSCheck.evaluate`），且
    /// 「修好了」必须用一次真实查询确认——v1.1.10 把「HTTP 调用返回」当成修好，
    /// 于是 113 个连着的周期里一直宣称「网关配置已自动恢复」，而监听根本没起来。
    private func repairGatewayDeclaration() async {
        logKernel("检测到网关配置声明丢失（allow-lan / dns.listen 0.0.0.0:53），正在恢复…")

        // Re-declare through the access-control reconcile (same as
        // applyGatewayMode): a profile switch drops skip-auth-prefixes along
        // with the overrides, and a bare re-declare left forwarded clients
        // locked out by `authentication`. Feeding the current auth array back
        // in makes the reconcile re-derive the LAN skip prefixes.
        var repairOverrides = Self.gatewayOverrides
        if let auth = configs["authentication"] as? [Any], !auth.isEmpty {
            repairOverrides["authentication"] = auth
        }
        let (repairPatch, _, repairWarnings) = reconcileAccessControlWithGateway(repairOverrides)
        for w in repairWarnings { logKernel("网关自愈：\(w)") }
        engine.setTopLevelScalars(repairPatch)
        do {
            try await reloadConfigExpectingTUNWindow(engine.configFilePath)
            await refreshConfigs()
        } catch {
            logKernel("网关配置恢复失败：\(error.localizedDescription)")
        }

        // Did the declaration actually take? `refreshConfigs` re-reads the file,
        // so this is a real answer rather than a restatement of what we wrote.
        let allowLan = (configs["allow-lan"] as? Bool) == true
        let listen = (configs["dns"] as? [String: Any])?["listen"] as? String
        if allowLan && listen == kGatewayDNSListen {
            gatewayDeclareRepairFailures = 0
            gatewayDeclareRepairDue = .distantPast
        } else {
            gatewayDeclareRepairFailures += 1
            // 2, 4, 8 … minutes, capped. Something else owns this file;
            // fighting it once a minute helps nobody.
            let backoff = min(120.0 * pow(2, Double(gatewayDeclareRepairFailures - 1)), 900)
            gatewayDeclareRepairDue = Date().addingTimeInterval(backoff)
            logKernel("网关配置写入后未生效，\(Int(backoff / 60)) 分钟后重试"
                    + "（配置文件可能被订阅更新或配置切换覆盖）")
            return
        }

        // Measure, don't assume — but give the kernel time to finish what the
        // reload only just accepted (`reloadConfig` returns on acceptance; the
        // DNS server is rebuilt and re-bound afterwards).
        gatewayDNSProbeDue = Date().addingTimeInterval(60)
        if await waitForGatewayDNS(upTo: 8) {
            gatewayDNSWarned = false
            let list = NetScanner.lanIPv4Addresses().joined(separator: "、")
            logKernel("网关配置已自动恢复（\(list.isEmpty ? "本机" : list) 实测 NOERROR 应答）")
        }
    }

    /// Verify TUN DNS redirection and interface existence, re-apply or disable if issues detected.
    /// This catches two failure modes:
    /// 1. DNS drift: system DNS was reset by macOS (e.g. network change)
    /// 2. Interface loss: mihomo's utun disappeared while other utun interfaces remain
    /// 一次 TUN 接口存在性采样，并判断「内核还活不活」。
    ///
    /// 三种结论刻意分开，因为处置完全不同：
    ///
    ///  * `.present`  —— 接口在，继续做 DNS/共存校验。
    ///  * `.reloading`—— 缺了但还在观察窗内（默认 10s）。`PUT /configs?force=true`
    ///    会拆掉 utun 再重建，这段空窗期里**任何**基于单次快照的判定都会把一次
    ///    正常重载读成故障 —— 旧实现正是在这里永久关掉 TUN，还顺手删静态路由。
    ///  * `.kernelGone`—— 缺了，而且内核 API 也不可达。这时「接口消失」是结果而
    ///    不是故障：处置权属于 `reconnect()`（它负责 1s 级回滚 DNS 与系统代理）。
    ///    在这里关 TUN 只会把一次可恢复的进程退出变成不可恢复的配置破坏。
    ///  * `.lost`     —— 缺了、内核仍可达、且持续超阈值：这才是真的接口丢失。
    enum TUNInterfaceSample: Equatable {
        case present
        case reloading(elapsed: TimeInterval)
        case kernelGone(reason: String)
        case lost(seconds: TimeInterval)
    }

    /// 采样一次并用 `tunLossWindow` 结案。会顺带刷新 `api.reachable`。
    func sampleTUNInterface(reason: String) async -> TUNInterfaceSample {
        let present = await NetScanner.mihomoTunInterface(maxAge: 0.5) != nil
        let verdict = tunLossWindow.observe(missing: !present, at: Date())
        switch verdict {
        case .present:
            return .present
        case .pending(let elapsed):
            if throttleAllows("tun.lossWindow", interval: 300) {
                logKernel("TUN 接口暂不可见（已 \(Int(elapsed))s，\(reason)）：内核可能正在重载，本轮不判定丢失")
            }
            return .reloading(elapsed: elapsed)
        case .confirmed(let seconds):
            // 先探活：内核已退出时「接口消失」只是结果，不该按接口故障处置。
            await api.probe()
            guard api.reachable else {
                return .kernelGone(reason: api.lastProbeError ?? "内核 API 无响应")
            }
            return .lost(seconds: seconds)
        }
    }

    private func verifyTUNConfig() async {
        guard tunOn && reachable && !sleeping else { return }

        // Check 1: 接口还在不在 —— 但先分清「真的没了 / 正在重载 / 内核已退出」。
        //
        // 旧实现只看一次快照，而 `PUT /configs?force=true` 是整份重建（拆 utun →
        // 建 utun），1–3 秒内路由表里没有那个名字。巡检撞上这个窗口就宣布接口
        // 丢失、永久关掉 TUN，用户看到的却是「改个规则代理就没了」。
        switch await sampleTUNInterface(reason: "30s 巡检") {
        case .present:
            break
        case .reloading:
            return
        case .kernelGone(let why):
            tunLossWindow.reset()
            logKernel("TUN 巡检：接口缺失且内核已退出（\(why)）——按内核退场处置（回滚 DNS），不关闭 TUN 配置")
            await reconnect()
            return
        case .lost(let seconds):
            // Share the in-flight guard with refreshConfigs' B10 auto-teardown so
            // the 3 s poll and this 30 s probe never both fire `applyTUNState`.
            // Also hold `engine.isBusy` for the duration so a user toggle / restart
            // landing mid-teardown is rejected (P2 root-cause: the detached
            // teardown previously raced the user's applyTUNState). We bypass
            // `withEngineBusy` here because it is fire-and-forget — the caller
            // cannot await its body, so the in-flight guard would clear before
            // the teardown actually finishes. Manual isBusy + defer guarantees
            // the guard clears only after applyTUNState(false) truly completes.
            guard !engine.isBusy, !tunAutoTeardownInFlight,
                  Date() >= tunStateSettleUntil else { return }
            tunAutoTeardownInFlight = true
            engine.isBusy = true
            defer {
                engine.isBusy = false
                tunAutoTeardownInFlight = false
            }
            // 归因只写已经证实的事实：连续缺失超过窗口、且内核 API 仍可达。
            // 旧文案「可能与其他 utun 服务并存导致冲突」是猜测，现场报告里它
            // 误导了整轮排查（真正原因是整份重载拆了接口，或内核已死）。
            logKernel("TUN 接口已连续缺失 \(Int(seconds))s 且内核仍可达，重载/重建免签窗口已排除，正在自动关闭...")
            // Both teardown sites must feed the flap breaker, or a flap driven by
            // this 30 s probe alone never counts and the loop runs forever.
            // `noteTunInterfaceTeardown` emits its own terminal toast when it
            // latches, so only announce the ordinary teardown here.
            if !noteTunInterfaceTeardown() {
                showToast("TUN 接口异常，已自动关闭", kind: .warn)
            }
            await applyTUNState(false, reason: "30s 巡检：接口连续缺失 \(Int(seconds))s 自动关闭")
            // Fallback (shared with refreshConfigs B10): physically neutralize a
            // lingering downed mihomo utun via the privilege Helper so its DNS
            // resolver can't keep pinning 198.18.0.1. Gated on hasDownedMihomoTun
            // to spare co-resident VPNs sharing the 198.18.x range.
            if NetScanner.hasDownedMihomoTun() {
                logKernel("检测到僵尸 TUN 残留，请求特权服务物理清理...")
                let ok = await XPCManager.shared.callCleanupTUNResidual()
                if ok != true {
                    logKernel("僵尸 TUN 物理清理: 特权服务未完成或不可达")
                }
            }
            return
        }

        // Interface present and TUN has been up a while: the previous flap run is
        // no longer evidence of anything, so let the breaker forget it.
        if tunFlapTeardownCount > 0,
           Date().timeIntervalSince(tunFlapLastTeardown) > Self.kTunFlapHealthyReset {
            resetTunFlapBreaker()
        }

        // Check 2: Verify DNS redirection is still active
        //
        // currentSystemDNS 是三态：nil = 读取失败。失败时**不得**当"网关不在
        // DNS 列表里"去重推——那等于在未知系统状态下改写 DNS，可能把用户
        // 真实配置洗掉。放弃本轮校验，等下一拍（60s 巡检）再试。
        let gateway = tunnelDNSAddress()
        if let current = await EngineControl.currentSystemDNS() {
            if !current.contains(gateway) {
                logKernel("检测到 TUN DNS 发生漂移，正在重新重定向...")
                await enableTunnelDNS()
            }
        } else {
            logKernel("读取系统 DNS 失败，跳过本轮 TUN DNS 漂移校验（不在未知状态下改写 DNS）")
        }

        // Check 3: Re-converge coexistence. Peer tunnels accept and withdraw
        // subnets on their own schedule, without touching the default route, so
        // the network-change hook never sees it — before this, a TUN session left
        // running simply kept whatever exclusions and static routes it had at
        // bring-up, however wrong they had since become. Fingerprint-gated, so a
        // steady topology costs one detection pass and no PATCH.
        await reconcileCoexistenceIfChanged()

        // Check 4: TUN data-plane liveness. Interface UP + route table healthy is
        // not enough — macOS re-mounts utun100 under mihomo and leaves a stale
        // fd that still looks alive from the outside. A DNS probe to the fake-ip
        // gateway is the only check that actually exercises the data plane.
        // Topology change alone never restarts: normal detach/attach is common.
        scheduleTUNDataPlaneProbe(reason: "巡检")

        // Check 5: kernel log-storm watchdog. A broken in-kernel loop can burn
        // cores and fill the disk while every packet-level check stays green
        // (2026-09-12: v1.19.30 recvmsgx EBADF spin, 63GB log in an hour).
        // Gated on reachable — the storm hammers a *live* kernel's log sink.
        await observeKernelLogStorm()
    }

    // MARK: Menu-bar app preferences

    /// Apply the Dock-icon policy: `.regular` shows the Dock icon, `.accessory`
    /// makes ClashHalo a menu-bar-only app (no Dock icon / Cmd-Tab entry).
    func applyActivationPolicy() {
        NSApp.setActivationPolicy(showDock ? .regular : .accessory)
    }

    /// Persist the Dock-icon preference and apply it immediately.
    func setShowDock(_ on: Bool) {
        showDock = on
        applyActivationPolicy()
    }

    /// Bring the app (and its main window) to the front from the menu bar.
    /// Window (re)creation is handled by the caller via `openWindow(id:)`; this
    /// activates the app and fronts any existing titled window (works in
    /// `.accessory` mode too, where there is no Dock icon).
    func activateApp() {
        NSApp.activate(ignoringOtherApps: true)
        for w in NSApp.windows where w.styleMask.contains(.titled) {
            w.makeKeyAndOrderFront(nil)
        }
    }

    /// Sync the launch-at-login mirror from the system service (macOS 13+).
    func refreshLaunchAtLogin() {
        launchAtLoginOn = (SMAppService.mainApp.status == .enabled)
    }

    /// Copy a shell snippet that points a terminal at the local proxy.
    func copyProxyCommand() {
        let port = proxyPort
        let cmd = "export https_proxy=http://127.0.0.1:\(port) http_proxy=http://127.0.0.1:\(port) all_proxy=socks5://127.0.0.1:\(port)"
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(cmd, forType: .string)
        showToast("已复制终端代理命令", kind: .ok)
    }

    /// Hot-reload the config the kernel is actually running (config.yaml on disk),
    /// via `/configs?force=true` — works whether or not a profile is managed.
    /// Holds `isBusy` so it does not race TUN/profile/rule writes.
    func reloadActiveConfig() {
        withEngineBusy {
            _ = await self.performReloadActiveConfig()
        }
    }

    /// Awaitable reload body. Caller owns `isBusy` when used from another busy op.
    @discardableResult
    func performReloadActiveConfig() async -> Bool {
        guard reachable else {
            showToast("内核未连接，无法重载", kind: .error)
            return false
        }
        showToast("正在重载配置…")
        persistTunStateForReload()    // preserve running TUN *and its pinned device* across the reload
        do {
            try await reloadConfigExpectingTUNWindow(engine.configFilePath)
            await refreshConfigs()
            await refreshProxies()
            await refreshRules()

            // Gateway cascade: reload re-reads config.yaml from disk, which
            // has the original profile values. If Gateway was on, re-inject
            // the overrides (allow-lan + dns.listen=0.0.0.0:53) so it keeps working.
            //
            // LIFE-4：与 selectForApply 的级联同一条事务（备份→写盘→mihomo -t
            // 校验→重载→失败回滚），不再裸写 setTopLevelScalars + reload——
            // 那份重复实现既不校验也不回滚，失败时文件已改过却无人还原。
            if gatewayModeOn {
                let gatewayOK = await patchPersistentTransactional(AppModel.gatewayOverrides)
                if !gatewayOK {
                    // 事务内部已经弹出具体失败原因并回滚了文件，这里只补一条
                    // 日志说明后果，不再叠加 toast 盖掉那条更有信息量的提示。
                    logKernel("网关级联：网关配置未能重新应用（已按事务回滚），请检查「网络」页网关状态")
                }
            }

            noteConfigContentChanged()
            showToast("配置已重载", kind: .ok)
            return true
        } catch {
            showToast("重载失败：\(error.localizedDescription)", kind: .error)
            return false
        }
    }

    /// Transactional disk write + optional kernel reload for rule-editor saves.
    /// - Takes a pre-write backup; on reload failure restores it.
    /// - Kernel down: disk write still allowed (explicit toast); starts clean later.
    /// - Holds `isBusy` via `withEngineBusy`.
    /// - `onFinished(true)` after a successful disk write (even if only disk);
    ///   `false` if the write itself failed or reload rolled the disk back.
    func applyRuleEditorSave(save: @escaping () -> Bool, onFinished: ((Bool) -> Void)? = nil) {
        applyConfigSave(save: save,
                        successToast: "规则已保存并重载",
                        saveFailureToast: "规则保存失败",
                        diskOnlyToast: "规则已保存到磁盘（内核未运行，启动后生效）",
                        reloadFailurePrefix: "规则重载",
                        onFinished: onFinished)
    }

    /// Generic config-text transaction for editors outside the rule page (e.g.
    /// proxy-chain editing). Same backup → reload → rollback chain as rules.
    func applyConfigSave(save: @escaping () -> Bool,
                         successToast: String,
                         saveFailureToast: String,
                         diskOnlyToast: String,
                         reloadFailurePrefix: String,
                         onFinished: ((Bool) -> Void)? = nil) {
        let started = withEngineBusy {
            let ok = await self.applyConfigSaveAsync(save: save,
                                                     successToast: successToast,
                                                     saveFailureToast: saveFailureToast,
                                                     diskOnlyToast: diskOnlyToast,
                                                     reloadFailurePrefix: reloadFailurePrefix)
            onFinished?(ok)
        }
        // P3-2：抢不到锁时 `withEngineBusy` 已经弹过“内核操作进行中”，但它不会执行
        // body —— `onFinished` 也就永远不来，调用方（规则页/连接页）会一直停在
        // “保存中”。这里补一次 false，让 UI 明确收尾。（toast 不重复弹。）
        if !started { onFinished?(false) }
    }

    @discardableResult
    func applyRuleEditorSaveAsync(save: () -> Bool) async -> Bool {
        await applyConfigSaveAsync(save: save,
                                   successToast: "规则已保存并重载",
                                   saveFailureToast: "规则保存失败",
                                   diskOnlyToast: "规则已保存到磁盘（内核未运行，启动后生效）",
                                   reloadFailurePrefix: "规则重载")
    }

    @discardableResult
    func applyConfigSaveAsync(save: () -> Bool,
                              successToast: String,
                              saveFailureToast: String,
                              diskOnlyToast: String,
                              reloadFailurePrefix: String) async -> Bool {
        let path = engine.configFilePath
        let backup = (try? String(contentsOfFile: path, encoding: .utf8)) ?? ""
        guard save() else {
            showToast(saveFailureToast, kind: .error)
            return false
        }
        noteConfigContentChanged()

        guard reachable else {
            showToast(diskOnlyToast, kind: .warn)
            return true
        }

        persistTunStateForReload()
        do {
            try await reloadConfigExpectingTUNWindow(path)
            await refreshConfigs()
            await refreshProxies()
            await refreshRules()
            if gatewayModeOn {
                // 对齐 performReloadActiveConfig / selectForApply（LIFE-4）：
                // 走统一事务，避免裸写 setTopLevelScalars + reload 漏校验与回滚。
                let gatewayOK = await patchPersistentTransactional(AppModel.gatewayOverrides)
                if !gatewayOK {
                    logKernel("规则保存网关级联：网关配置未能重新应用（已按事务回滚），请检查「网络」页网关状态")
                }
            }
            showToast(successToast, kind: .ok)
            return true
        } catch {
            if !backup.isEmpty {
                // 走统一回滚入口：保证 0600 权限不退化为 0644，并在 ConfigWriteAudit 留痕。
                await restoreConfigSnapshot(backup, at: path, writer: "applyRuleEditorSaveAsync")
                noteConfigContentChanged()
            }
            showToast("\(reloadFailurePrefix)失败，已回滚磁盘：\(error.localizedDescription)", kind: .error)
            return false
        }
    }

    /// Update every remote (HTTP) subscription, then re-apply the active one.
    func updateAllSubscriptions() {
        let remotes = store.profiles.filter { $0.source == "remote" }
        guard !remotes.isEmpty else { showToast("无远程订阅", kind: .warn); return }
        showToast("正在更新订阅…")
        Task {
            var successCount = 0
            var failNames: [String] = []
            var firstReason: String?
            for p in remotes {
                switch await store.updateRemote(p.id) {
                case .ok:
                    successCount += 1
                case .failed(let why):
                    failNames.append(p.name)
                    if firstReason == nil { firstReason = why }
                }
            }
            if !store.activeID.isEmpty { selectForApply(store.activeID) }
            if failNames.isEmpty {
                showToast("订阅已全部更新成功", kind: .ok)
            } else {
                let failedList = failNames.joined(separator: ", ")
                // 带上第一个原因：没有它，「失败 2 个」等于什么都没说。
                let reason = firstReason.map { "（\($0.prefix(60))）" } ?? ""
                showToast("更新完成: 成功 \(successCount) 个, 失败 \(failNames.count) 个 (\(failedList))\(reason)",
                          kind: .warn)
            }
        }
    }

    /// Reveal the data/config directory in Finder.
    func openConfigDir() {
        let dir = NSHomeDirectory() + "/Library/Application Support/ClashHalo"
        NSWorkspace.shared.open(URL(fileURLWithPath: dir))
    }

    /// Open the Zashboard panel in the default browser, pre-filled with
    /// the running kernel's controller host/port/secret and the current system
    /// appearance. Shared by the dashboard button and the menu-bar entry so the
    /// URL-building logic has one home. No-op with a toast if the kernel isn't up
    /// (the controller endpoint would be meaningless).
    ///
    /// Prefers the **built-in** panel served by mihomo at
    /// `http://<host>:<port>/ui/zashboard/` — this is pure HTTP on loopback,
    /// so there is no mixed-content issue. The external panel
    /// (`https://board.zash.run.place`) is HTTPS; a page served over HTTPS
    /// cannot fetch `ws://` or `http://` endpoints without the browser
    /// blocking them as mixed content, which is why “修改地址端口和密码都无法
    /// 登录进 mihomo 内核” — the fields were correct, the browser just refused
    /// to use them. Falls back to the external URL only if URL construction fails.
    func openZashboard() {
        guard reachable else { showToast("内核未运行，无法打开 Zashboard", kind: .warn); return }
        let host = api.host
        let port = String(api.port)
        let secret = api.secret.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? ""
        let isDark = NSApp.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let theme = isDark ? "dark" : "light"

        // Build the hash fragment that zashboard reads to auto-fill the login.
        // zashboard parses location.hash for hostname/port/secret/https.
        let hash = "#/?hostname=\(host)&port=\(port)&secret=\(secret)&https=false&theme=\(theme)"

        // Try the built-in panel first (pure HTTP, no mixed content). The dist
        // is only served when config.yaml declares external-ui AND the bundle
        // actually carries it — neither is guaranteed (fresh factory configs,
        // Debug builds) — so probe before opening and fall back to the external
        // panel instead of landing the user on a 404 tab.
        let builtInBase = "http://\(host):\(port)/ui/zashboard/"
        Task { @MainActor in
            var builtInUsable = false
            if let probe = URL(string: builtInBase) {
                var req = URLRequest(url: probe)
                req.timeoutInterval = 1.5
                req.httpMethod = "HEAD"
                if let (_, resp) = try? await URLSession.shared.data(for: req) {
                    builtInUsable = (resp as? HTTPURLResponse)?.statusCode == 200
                }
            }
            if builtInUsable, let url = URL(string: builtInBase + hash) {
                NSWorkspace.shared.open(url)
                return
            }
            logKernel("内置面板不可用，回退外部面板")

            // Fallback: external panel (may have mixed-content limitations).
            var base = zashboardURL.trimmingCharacters(in: .whitespacesAndNewlines)
            if !base.hasSuffix("/") && !base.hasSuffix("index.html") { base += "/" }
            if let url = URL(string: base + hash) { NSWorkspace.shared.open(url) }
        }
    }

    /// Register/unregister the app as a login item via `SMAppService`.
    func setLaunchAtLogin(_ on: Bool) {
        do {
            if on { try SMAppService.mainApp.register() }
            else { try SMAppService.mainApp.unregister() }
        } catch {
            showToast("开机自启动设置失败：\(error.localizedDescription)", kind: .error)
        }
        refreshLaunchAtLogin()
    }

    private func installSignalHandlers() {
        for sig in [SIGTERM, SIGINT] {
            signal(sig, SIG_IGN)
            let src = DispatchSource.makeSignalSource(signal: sig, queue: .global())
            src.setEventHandler {
                // A SIGTERM/SIGINT is a real quit, same as ⌘Q: tear down
                // properly, then exit. Doing the teardown *before* `exit(0)` is
                // the whole point — exiting first would hand the root kernel to
                // the Helper's client-death watchdog, which stops it ~2 s later
                // *without* the system-proxy and DNS restore that
                // `performCleanup()` runs first, leaving DNS pinned to a
                // resolver that no longer answers.
                //
                // `performCleanup()` is one-shot and synchronous, and this
                // handler runs on a global queue (never the main thread), so a
                // semaphore wait here cannot deadlock the main actor.
                AppDelegate.performCleanup()
                exit(0)
            }
            src.resume()
            signalSources.append(src)
        }
    }
}
import Foundation
import AppKit

/// Manages application updates from GitHub Releases.
/// Checks for new versions, downloads updates, and handles installation.
@MainActor
final class AppUpdater: ObservableObject {
    static let shared = AppUpdater()

    @Published var isChecking = false
    @Published var updateAvailable = false
    @Published var latestVersion: String?
    @Published var downloadURL: String?
    @Published var releaseNotes: String?
    @Published var downloadProgress: Double = 0
    @Published var isDownloading = false

    let repoOwner = "framecy"
    let repoName = "ClashHalo"
    private var downloadTask: URLSessionDownloadTask?
    private var lastLoggedProgress = -1
    private var downloadContinuation: CheckedContinuation<URL?, Never>?

    /// LIFE-12：更新检查必须直连 GitHub（对齐 KernelManager 的纪律）。
    /// 系统代理开着而内核已死时，经代理的更新请求会跟着一起死——更新自救
    /// 通道不能依赖它要修复的东西。ephemeral + 空代理字典 = 忽略系统代理/PAC。
    private let directSession: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 15
        config.connectionProxyDictionary = [:]
        return URLSession(configuration: config)
    }()

    var onLog: ((String) -> Void)?

    private init() {}

    /// Current app version from Info.plist
    var currentVersion: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0.0.0"
    }

    /// Current app build number from Info.plist
    var currentBuild: Int {
        Int(Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "0") ?? 0
    }

    /// Helper to extract build number from filename (e.g. ClashHalo_v1.0.1_build_29_mac.dmg -> 29)
    private func parseBuildNumber(from filename: String) -> Int? {
        let pattern = "build_(\\d+)"
        guard let regex = try? NSRegularExpression(pattern: pattern, options: []) else { return nil }
        let nsString = filename as NSString
        let results = regex.matches(in: filename, options: [], range: NSRange(location: 0, length: nsString.length))
        guard let match = results.first, match.numberOfRanges > 1 else { return nil }
        let buildStr = nsString.substring(with: match.range(at: 1))
        return Int(buildStr)
    }

    /// Check GitHub Releases for updates
    func checkForUpdates() async -> Bool {
        guard !isChecking else { return false }
        isChecking = true
        defer { isChecking = false }

        let currentDisplay = currentBuild > 0 ? "\(currentVersion) (\(currentBuild))" : currentVersion
        onLog?("检查更新：当前版本 \(currentDisplay)")

        let urlString = "https://api.github.com/repos/\(repoOwner)/\(repoName)/releases/latest"
        guard let url = URL(string: urlString) else {
            onLog?("更新检查失败：无效的 URL")
            return false
        }

        do {
            var request = URLRequest(url: url)
            request.setValue("application/vnd.github.v3+json", forHTTPHeaderField: "Accept")
            request.timeoutInterval = 15

            let (data, response) = try await directSession.data(for: request)

            guard let httpResponse = response as? HTTPURLResponse,
                  httpResponse.statusCode == 200 else {
                onLog?("更新检查失败：服务器响应异常")
                return false
            }

            guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                onLog?("更新检查失败：解析响应失败")
                return false
            }

            guard let tagName = json["tag_name"] as? String else {
                onLog?("更新检查失败：未找到版本标签")
                return false
            }

            // Remove 'v' prefix if present
            let version = tagName.hasPrefix("v") ? String(tagName.dropFirst()) : tagName
            latestVersion = version
            releaseNotes = json["body"] as? String

            // Find the asset and parse its build number
            var targetAsset: [String: Any]? = nil
            var remoteBuild: Int? = nil

            if let assets = json["assets"] as? [[String: Any]] {
                for asset in assets {
                    if let name = asset["name"] as? String,
                       let downloadURLStr = asset["browser_download_url"] as? String,
                       (name.hasSuffix(".dmg") || name.hasSuffix(".zip")) {
                        targetAsset = asset
                        remoteBuild = parseBuildNumber(from: name)
                        break
                    }
                }
            }

            // Compare versions and builds
            if isNewer(newVersion: version, newBuild: remoteBuild, than: currentVersion, currentBuild: currentBuild) {
                let displayVersion = remoteBuild != nil ? "\(version) (\(remoteBuild!))" : version
                onLog?("发现新版本：\(displayVersion)")

                if let asset = targetAsset, let downloadURLStr = asset["browser_download_url"] as? String {
                    downloadURL = downloadURLStr
                    updateAvailable = true
                    onLog?("找到更新包：\(asset["name"] as? String ?? "")")
                    return true
                } else {
                    onLog?("未找到可下载的更新包")
                    return false
                }
            } else {
                onLog?("当前已是最新版本")
                updateAvailable = false
                return false
            }
        } catch {
            onLog?("更新检查失败：\(error.localizedDescription)")
            return false
        }
    }

    /// Compare two semantic versions and build numbers
    private func isNewer(newVersion: String, newBuild: Int?, than currentVersion: String, currentBuild: Int) -> Bool {
        let newParts = newVersion.split(separator: ".").compactMap { Int($0) }
        let currentParts = currentVersion.split(separator: ".").compactMap { Int($0) }

        for i in 0..<max(newParts.count, currentParts.count) {
            let newVal = i < newParts.count ? newParts[i] : 0
            let currentVal = i < currentParts.count ? currentParts[i] : 0

            if newVal > currentVal { return true }
            if newVal < currentVal { return false }
        }

        // Semantic versions are equal, compare build numbers
        if let newB = newBuild {
            return newB > currentBuild
        }
        return false
    }

    /// Download the update package using custom delegate for dynamic progress reports
    func downloadUpdate() async -> URL? {
        // Reentrancy guard: a second concurrent call would overwrite
        // `downloadContinuation`, and the first delegate callback would then
        // drain the *second* continuation with the first task's result while
        // leaking the first. The update button is disabled while downloading,
        // but the model must hold the line itself.
        guard !isDownloading else {
            onLog?("已有下载进行中，忽略本次下载请求")
            return nil
        }
        guard let downloadURLString = downloadURL,
              let url = URL(string: downloadURLString) else {
            onLog?("下载失败：无效的下载链接")
            return nil
        }

        isDownloading = true
        downloadProgress = 0
        lastLoggedProgress = -1
        defer { isDownloading = false }

        onLog?("开始下载更新包...")

        return await withCheckedContinuation { cont in
            self.downloadContinuation = cont
            let delegate = DownloadDelegate(
                onProgress: { [weak self] progress in
                    Task { @MainActor in
                        self?.downloadProgress = progress
                        let pct = Int(progress * 100)
                        if pct % 10 == 0 && pct != self?.lastLoggedProgress {
                            self?.lastLoggedProgress = pct
                            self?.onLog?("下载进度：\(pct)%")
                        }
                    }
                },
                onComplete: { [weak self] result in
                    Task { @MainActor in
                        // Single resume ownership: drain the stored handle
                        // instead of resuming the captured `cont` directly.
                        // Otherwise a task.cancel() landing after
                        // cancelDownload() already resumed would resume the
                        // same continuation a second time (the delegate's own
                        // isCompleted lock cannot see that path).
                        guard let self, let cont = self.downloadContinuation else { return }
                        self.downloadContinuation = nil
                        switch result {
                        case .success(let dest):
                            self.downloadProgress = 1.0
                            self.onLog?("下载完成：\(dest.path)")
                            cont.resume(returning: dest)
                        case .failure(let error):
                            self.onLog?("下载失败：\(error.localizedDescription)")
                            cont.resume(returning: nil)
                        }
                    }
                }
            )

            // LIFE-12：下载同样直连（ephemeral + 空代理字典，同 directSession /
            // KernelManager）——代理开且内核死时，经系统代理的下载会一起死。
            let config = URLSessionConfiguration.ephemeral
            config.timeoutIntervalForRequest = 45
            config.timeoutIntervalForResource = 600
            config.connectionProxyDictionary = [:]

            let session = URLSession(configuration: config, delegate: delegate, delegateQueue: OperationQueue())
            let task = session.downloadTask(with: url)
            self.downloadTask = task
            task.resume()

            session.finishTasksAndInvalidate()
        }
    }

    /// Verify downloaded file integrity (basic size check)
    func verifyDownload(at url: URL) -> Bool {
        guard FileManager.default.fileExists(atPath: url.path) else {
            onLog?("文件验证失败：文件不存在")
            return false
        }

        do {
            let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
            if let size = attributes[.size] as? UInt64, size > 1_000_000 { // At least 1MB
                onLog?("文件验证通过：大小 \(size / 1_000_000) MB")
                return true
            } else {
                onLog?("文件验证失败：文件过小")
                return false
            }
        } catch {
            onLog?("文件验证失败：\(error.localizedDescription)")
            return false
        }
    }

    /// Open the downloaded file for user to install
    func installUpdate(from url: URL) {
        onLog?("打开更新包：\(url.path)")
        NSWorkspace.shared.open(url)
    }

    /// Full update flow: check → download → verify → prompt install
    func performUpdate() async -> Bool {
        guard await checkForUpdates() else {
            return false
        }

        guard updateAvailable else {
            return false
        }

        guard let downloadedURL = await downloadUpdate() else {
            return false
        }

        guard verifyDownload(at: downloadedURL) else {
            try? FileManager.default.removeItem(at: downloadedURL)
            return false
        }

        // Install (open the dmg/zip)
        installUpdate(from: downloadedURL)

        return true
    }

    /// Cancel ongoing download
    func cancelDownload() {
        downloadTask?.cancel()
        downloadTask = nil
        isDownloading = false
        downloadProgress = 0
        downloadContinuation?.resume(returning: nil)
        downloadContinuation = nil
        onLog?("下载已取消")
    }

    /// Reset update state
    func reset() {
        updateAvailable = false
        latestVersion = nil
        downloadURL = nil
        releaseNotes = nil
        downloadProgress = 0
    }
}

/// A private delegate helper that handles the downloading callbacks and updates progress dynamically
private final class DownloadDelegate: NSObject, URLSessionDownloadDelegate {
    let onProgress: (Double) -> Void
    let onComplete: (Result<URL, Error>) -> Void
    private let lock = NSLock()
    private var isCompleted = false

    init(onProgress: @escaping (Double) -> Void, onComplete: @escaping (Result<URL, Error>) -> Void) {
        self.onProgress = onProgress
        self.onComplete = onComplete
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64, totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        let progress = totalBytesExpectedToWrite > 0 ? Double(totalBytesWritten) / Double(totalBytesExpectedToWrite) : 0
        onProgress(progress)
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        lock.lock()
        guard !isCompleted else {
            lock.unlock()
            return
        }
        isCompleted = true
        lock.unlock()

        let tmpDir = FileManager.default.temporaryDirectory
        let fileName = downloadTask.originalRequest?.url?.lastPathComponent ?? "ClashHalo_Update.dmg"
        let destination = tmpDir.appendingPathComponent(fileName)

        try? FileManager.default.removeItem(at: destination)

        do {
            try FileManager.default.moveItem(at: location, to: destination)
            onComplete(.success(destination))
        } catch {
            onComplete(.failure(error))
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        lock.lock()
        guard !isCompleted else {
            lock.unlock()
            return
        }
        isCompleted = true
        lock.unlock()

        let err = error ?? NSError(domain: "AppUpdater", code: -1, userInfo: [NSLocalizedDescriptionKey: "下载未完成"])
        onComplete(.failure(err))
    }
}


// MARK: - MCP privileged wrappers (P2)

extension AppModel {
    /// Runs the same gateway audit the background watch uses (declaration drift
    /// is the only branch that reloads the kernel; DNS probe failures only
    /// report). Exposed for the MCP self-heal tool.
    func mcpVerifyGatewayConfig() async { await verifyGatewayConfig() }
}
