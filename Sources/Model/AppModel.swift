import Foundation
import Combine
import SwiftUI
import AppKit
import Network
import SystemConfiguration
import ServiceManagement

/// `LiveMetrics` only holds values that update about once a second and that no app logic branches
/// on: observers of `AppModel` are not woken by changes in it.
struct TrafficSample: Equatable {
    let at: Date
    let up: Double
    let down: Double
}

@MainActor final class LiveMetrics: ObservableObject {
    /// Kernel RSS in bytes. Not mihomo's `/memory`: that is Go heap in use, which can be far
    /// above residency once macOS compresses memory (363 MB heap against 148 MB resident measured).
    @Published var memory: Int64 = 0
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

/// Per-service proxy coverage, which the merged `systemProxyOn` view cannot express.
/// Refreshed only at apply time and reset to `.off` by `syncSystemProxyState`, so the
/// detail can be stale while the proxy is on.
struct SystemProxyStatus: Equatable {
    enum Mode: Equatable {
        case off
        case active
        /// Effectively on, but at least one target service stayed direct —
        /// traffic on that uplink bypasses mihomo.
        case partial
    }
    var mode: Mode = .off
    var targetServices: [String] = []
    var failedServices: [String] = []
}

/// 放在类型外，供属性默认值与测试共用。
let kDirectExcludeAcceptedKey = "tun.directExclude.accepted"

@MainActor final class AppModel: ObservableObject {
    static let shared = AppModel()
    let api = MihomoClient.shared
    let engine = EngineControl.shared
    let store = ConfigStore()
    let history = TrafficHistory()
    let updater = AppUpdater.shared
    let mcp = MCPController()

    private var lastGatewayHelperFailLog: Date = .distantPast
    /// Earliest time the Gateway health check may skip re-asserting sysctl.
    /// Reset to `.distantPast` on failure so a broken state retries at once.
    private var gatewaySysctlRefreshDue: Date = .distantPast
    /// 下一次网关 DNS 体检的时刻：健康时 60 s 一次，不健康时 300 s 一次。
    /// 不健康只表示不自动重载内核，体检本身必须继续。
    private var gatewayDNSProbeDue: Date = .distantPast
    private var gatewayDNSWarned = false
    private var gatewayDNSHeartbeatDue: Date = .distantPast
    private var lastGatewayDNSFailLog: Date = .distantPast
    private var lastGatewayDNSFailKey = ""
    private var lastGatewayDNSVerdict: GatewayDNSVerdict?
    private var lastGatewayDNSProbeAt: Date?
    private var backgroundWatchTicks = 0
    /// 控制 API 就绪后 DNS 监听才 bind，实测相差数百毫秒到数秒。首次体检必须排在这个宽限之后，
    /// 否则会把「内核正在起」误判为「监听没了」。
    static let kGatewayDNSStartupGrace: TimeInterval = 20
    /// Backoff for declaration repair, the only fault allowed to reload the kernel. It must not
    /// reload every minute forever when something else keeps rewriting the file.
    private var gatewayDeclareRepairDue: Date = .distantPast
    private var gatewayDeclareRepairFailures = 0

    // Same-value @Published writes still fire didSet, hence the guards.
    @Published var route = "dashboard" {
        didSet {
            guard route != oldValue else { return }
            reconcileActiveStreams()
        }
    }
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
    /// 必须同时判断窗口可见：`onDisappear` 在窗口隐藏时不保证触发，flag 会停在 true。
    /// 只看 flag 的话，隐藏窗口后前台循环里的 /connections 抓取会全部被跳过。
    var connectionsPageLive: Bool { isConnectionsPageActive && isMainWindowVisible }
    @Published var reachable = false {
        didSet {
            // The window can already be visible when the kernel becomes reachable again. Without a
            // reconcile here the WebSockets stay nil and the dashboard shows all-zero cards.
            if oldValue != reachable {
                // 不可达期间重开主窗口时，UI 侧不会置位这个 flag，恢复可达时按真实窗口状态补一次。
                // 这里只置真，置假归 UI 事件。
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
    /// 本机所有非环回网卡地址，随连接快照刷新。连接表的「来源」列逐行求值，
    /// 不能每行调一次 `NetScanner.interfaces()`。
    @Published var localIPs: Set<String> = []
    /// IP → 归一化 MAC。不发布：设备列表本身是 `@Published`，身份跟着设备一起刷新。
    var gatewayMACs: [String: String] = [:]
    var arpRefreshInFlight = false
    var lastARPRefreshAt: Date = .distantPast
    /// Kept separately from `prevConnBytes`: the memory guards trim and clear that dictionary,
    /// and losing an entry would silently drop a device's traffic.
    var gatewayConnBytes: [String: (ip: String, up: Int64, down: Int64)] = [:]
    var gatewayClosedBytes: [String: (up: Int64, down: Int64)] = [:]
    /// Denominator for per-device rates. It must be measured, because the caller's cadence
    /// varies between 1 s and 30 s.
    var lastGatewaySampleAt: Date = .distantPast

    @Published var groups: [ProxyGroup] = []
    @Published var nodes: [String: Node] = [:]
    @Published var testing: Set<String> = []
    @Published var proxiesLoading = false
    @Published var proxiesError: String?
    var nodeToProvider: [String: String] = [:]

    /// provider 名 → 最近一次刷新失败的原因。mihomo 的 `GET /providers/proxies` 对失败订阅只回
    /// `proxies: []`，原因只出现在刷新时 `PUT` 的 503 正文里，必须在那一刻留存。
    @Published var providerIssues: [String: String] = [:]

    @Published var activeConnectionsCount = 0
    var cachedConns: [Conn] = []
    var cachedClosedConnections: [Conn] = []
    var prevConnBytes: [String: (up: Int64, down: Int64)] = [:]
    var activeConnsSet: Set<String> = []
    var totalConnsCount = 0

    /// Caps resident `Conn` rows: a P2P burst can push several thousand connections, each with
    /// ~300–800 B of strings, freshly allocated every tick. Rows are sorted by rate before
    /// truncation, and the count in the UI comes from `activeConnectionsCount`, which stays exact.
    static let maxCachedConns = 2000
    static let maxClosedConns = 200

    /// Deliberately not `@Published` on this object: any `AppModel` change invalidates every
    /// observer, so a per-second tick would re-render the whole window. A nested `ObservableObject`
    /// does not propagate; views that show these numbers observe `live` directly.
    let live = LiveMetrics()
    @AppStorage("trafficRefreshInterval") public var trafficRefreshInterval: Double = 2.0
    @Published var dash = DashStats()
    var lastUIUpdate = Date.distantPast


    @Published var configs: [String: Any] = [:]

    @Published var rules: [RuleEntry] = []

    @Published var pendingApplyID: String? = nil
    @Published private(set) var kernelLogs: [String] = []
    /// 日志行按 0.3 s 合并发布。逐行发布会让整棵视图树和菜单反复失效，而 macOS 26A428 上
    /// SwiftUI 的延迟刷新可能与主线程的 AppKit 布局并发，触发 `NSStatusItem` / `NSMenu` 断言崩溃。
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

    /// GUI 侧持久日志 `~/Library/Logs/ClashHalo/app.log`，超过约 2 MB 时清空。
    /// 主线程、退出清理和信号处理会并发调用，缓冲由 appLogLock 保护。
    /// 满 32 行或 0.5 s 才落盘，避免日志风暴时逐行同步 IO；代价是崩溃时最多丢 32 行。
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

    /// 取 buffer 与清 task 标记都在锁内，写文件在锁外，避免日志风暴时长时间持锁。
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

    private var connFetchFailStreak = 0
    private var connFetchFailLastLogged = Date.distantPast

    func noteConnectionsFetchFailure(_ error: Error) {
        connFetchFailStreak += 1
        let now = Date()
        // 连续两次失败说明内核在重载或已经退出，立即交给 reconnect() 探活：它负责回滚 DNS，
        // 拖延期间整机解析都是黑洞。
        if connFetchFailStreak >= 2, reachable, throttleAllows("connFetch.reconnect", interval: 10) {
            logKernel("连接快照连续 \(connFetchFailStreak) 次获取失败（\(error.localizedDescription)），触发内核探活与恢复")
            Task { await self.reconnect() }
        }
        guard now.timeIntervalSince(connFetchFailLastLogged) >= 30 else { return }
        connFetchFailLastLogged = now
        let endpoint = "\(api.host):\(api.port)"
        logKernel("连接快照获取失败（连续 \(connFetchFailStreak) 次，端点 \(endpoint)，内核 pid \(kernelPIDDescription())）：\(error.localizedDescription)")
    }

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

    @Published var systemProxyOn = false
    @Published var systemProxyStatus = SystemProxyStatus()
    @Published var tunOn = false {
        didSet {
            guard tunOn != oldValue else { return }
            // 立刻更新 App Nap 断言，不等 60 s 巡检：晚一拍，巡检本身就可能被节流。
            updateKeepAwakeAssertion()
        }
    }
    /// 日志与 toast 共用的限频时间戳，键由调用点自己定。
    var throttleStamps: [String: Date] = [:]
    var lastLoggedProbeError: String?
    /// In-flight guard so the auto-teardown paths in refreshConfigs and verifyTUNConfig don't run
    /// `applyTUNState` concurrently with each other or with a user toggle.
    var tunAutoTeardownInFlight = false
    /// TUN IPv6 接管闸门：未证实健康即按断供处理，`tunPatchBody` 据此增删 `2000::/3` 排除项。
    /// 唯一推进点是 AppModel+Config 的 `refreshTUNIPv6Gate`。
    var tunIPv6Gate = TUNIPv6Health.Gate()
    /// 闸门状态已变但尚未下发到内核。
    var tunIPv6PatchPending = false
    /// True while a probe-confirmed dead data plane is being rebuilt. Unlike
    /// `tunAutoTeardownInFlight`, TUN stays desired on. A second probe result meanwhile is dropped.
    var tunDataPlaneRecoveryInFlight = false
    var tunDataPlaneHealth = TUNDataPlaneHealthState()
    /// 公网出口探测的节流：成功后 5 分钟、失败后 60 秒内不重做，否则节点短暂抖动会被
    /// 滑动窗口放大成反复自愈。本地 fake-ip 探测仍每轮跑。
    var tunPublicEgressProbeDue: Date = .distantPast
    /// Cancelled when the user turns TUN off or the app exits, so a late result cannot restart a
    /// kernel the user no longer wants.
    var tunDataPlaneProbeTask: Task<Void, Never>?
    /// 在排探针的触发时刻。合并调度取 min(既有, 新请求)，不能 cancel 后重建倒计时：
    /// 事件风暴会把探针无限顺延，而且没有任何日志。
    /// `tunProbeLastRunDate` 用于饿死保底：超过 2×delay 仍未跑成就立即排程。
    var tunProbeScheduledFireDate: Date?
    var tunProbeLastRunDate: Date?
    var tunProbeRunning = false
    var tunProbeMergeLogAt: Date = .distantPast
    /// A recovery restarts the kernel and fires path updates; the cooldown keeps those from
    /// immediately starting another recovery.
    var tunDataPlaneRecoveryCooldownUntil: Date = .distantPast
    /// Zombie TUN: the pinned utun is still UP and owns routes while `tunOn == false`. Two
    /// consecutive detections confirm it. The remedy is a kernel restart: the privileged
    /// `cleanupTUNResidual` would also sweep another VPN's healthy 198.18 tunnel, so it is only a
    /// fallback after a restart. After three failed restarts a long cooldown prevents a restart loop.
    var zombieTunStrikes = 0
    var zombieTunRestarts = 0
    var zombieTunRepairInFlight = false
    /// A restart itself fires path-update storms, so two remedies need a minimum gap.
    var zombieTunCooldownUntil: Date = .distantPast
    var tunLoopSentinel = TUNLoopSentinel()
    var tunLoopTripInFlight = false
    /// Kernel log-storm watchdog. A broken read loop in the kernel can burn 1.3 cores and write
    /// 18 MB/s of log while the API, the route table and the data-plane probe all stay healthy.
    /// Log growth is the one signal such a loop cannot hide. See `observeKernelLogStorm`.
    var kernelLogBytesLastSample: Int64 = -1
    var kernelLogSampleAt: Date?
    /// 1 = in-place device rebuild, 2 = full-process rebuild, ≥3 = report only, so a remedy that
    /// does not help never becomes a restart loop.
    var kernelLogStormTrips = 0
    /// Until this time refreshConfigs must not derive tunOn to false. Bringing TUN up fires a storm
    /// of path updates that can briefly make one of the tunOn criteria false, and the OFF cascade
    /// (route cleanup, DNS restore) has already run when the signal recovers. Turning TUN on and
    /// explicit teardowns are exempt.
    /// 档位按重建成本：常规开启 30 s，僵尸自愈重启内核 45 s，就地重建设备 60 s。改值需实机回归。
    var tunStateSettleUntil: Date = .distantPast
    /// 10 s 实测不够：开启成功 21 s 后的路径变化仍重建了整条隧道。30 s 覆盖 configd 重挂 utun 的尾巴。
    static let kTunBringUpSettleWindow: TimeInterval = 30
    /// TUN 开着且这么久之内通过过公网验收时，忽略重复的开启请求：它只会重建隧道并丢掉全部在途连接。
    /// 真正需要重建的路径此刻 tunOn 已为 false 或已超过本窗，不受影响。
    static let kTunRebuildSuppressionWindow: TimeInterval = 60
    /// 最近一次 TUN 开启通过真实公网验收（或经重启确认 utun 已现）的时刻，
    /// 幂等闸门的唯一依据。
    var lastTunEnableAcceptedAt: Date?
    /// Circuit breaker for the interface-missing auto-teardown. Each teardown drops every
    /// connection, so a TUN that cannot stay up would loop enable → teardown every 10–30 s.
    /// Reaching `kTunFlapMaxTeardowns` within `kTunFlapWindow` latches `tunFlapAbandoned`, which
    /// stops the automatic re-enable. A user toggle clears the latch, and so does a TUN that stays
    /// healthy past `kTunFlapHealthyReset`.
    var tunFlapTeardownCount = 0
    var tunFlapWindowStart: Date = .distantPast
    var tunFlapLastTeardown: Date = .distantPast
    var tunFlapAbandoned = false
    static let kTunFlapMaxTeardowns = 3
    static let kTunFlapWindow: TimeInterval = 600
    static let kTunFlapHealthyReset: TimeInterval = 120
    /// Every TUN teardown also turns Gateway off, but the user's intent has not changed. This flag
    /// restores Gateway on the next successful TUN enable; without it LAN clients silently lose
    /// their gateway and DNS. Cleared when the user turns Gateway off and once a restore is attempted.
    var gatewayPendingTunRestore = false
    /// Digest of the coexistence plan last accepted by the kernel; lets the reconciler skip needless
    /// PATCHes. Write it only after a confirmed apply, or a dropped PATCH would be skipped forever.
    var lastCoexistenceFingerprint = ""
    /// 用户已采纳的直连网段。下发前必须用当前规则重新校验（`refreshDirectExclusions`），
    /// 否则规则改了以后，路由仍按旧决定生效。
    var directExcludeAccepted: [String] =
        UserDefaults.standard.stringArray(forKey: kDirectExcludeAcceptedKey) ?? []
    /// 本轮真正生效的直连网段（已采纳 ∩ 当前建议）。`reconcileCoexistenceIfChanged` 与
    /// `applyTUNState` 都读它，保证口径一致。
    var directExcludeActive: [String] = []
    /// The fingerprint is written only after the PATCH and the route push both return. Without this
    /// flag, two path callbacks inside that window would each run the whole reconcile.
    var coexistenceReconcileInFlight = false
    let configRefresh = RefreshCoalescer()
    /// Persisted user intent; never inferred from leftover config (see refreshConfigs).
    /// `@Published` rather than `@AppStorage` so EnvironmentObject views re-render.
    @Published var gatewayModeOn: Bool = UserDefaults.standard.bool(forKey: "net.gatewayModeOn") {
        didSet {
            guard oldValue != gatewayModeOn else { return }
            UserDefaults.standard.set(gatewayModeOn, forKey: "net.gatewayModeOn")
            updateKeepAwakeAssertion()
            // Do not re-arm the repair breakers here: TUN teardown cascades also write this property,
            // so every flap would re-arm a repair that had already given up. Only
            // `resetGatewayRepairBreakers()`, called from the user's own toggle, does that.
        }
    }

    /// Call only from the user's own toggle. Automatic state changes (the TUN teardown cascade and
    /// its restore) must not re-arm the health checks.
    func resetGatewayRepairBreakers() {
        gatewayDNSProbeDue = .distantPast
        gatewayDNSWarned = false
        gatewayDNSHeartbeatDue = .distantPast
        lastGatewayDNSFailKey = ""
        lastGatewayDNSFailLog = .distantPast
        gatewayDeclareRepairFailures = 0
        gatewayDeclareRepairDue = .distantPast
    }
    /// Set only when a repair ran, so a quiet system keeps the previous report instead of replacing
    /// it with an empty one every 30 s.
    struct RouteRepairReport: Equatable {
        let at: Date
        /// `"100.64.0.0/10 → utun8"` per entry.
        let fixed: [String]
        let remaining: [String]
        /// 本轮对端接口的地址变化。网段归属没变但地址变了时，本机钉住老地址的静态路由会黑洞所有 100.x。
        let addressChanges: [String]

        init(at: Date, fixed: [String], remaining: [String], addressChanges: [String] = []) {
            self.at = at
            self.fixed = fixed
            self.remaining = remaining
            self.addressChanges = addressChanges
        }
    }
    @Published var lastRouteRepair: RouteRepairReport?
    var routeAuditHeartbeatDue: Date = .distantPast
    var lastPeerAddressSnapshot = PeerAddressSnapshot()
    /// utun 连续缺失超过阈值才认作故障。
    var tunLossWindow = TunLossWindow()
    var kernelExitRecoveryInFlight = false
    /// root 内核退出没有 XPC 事件（见 `KernelProcessProbe`），靠这个 1 s 定时器发现。
    var kernelLivenessTimer: Timer?
    /// 上一次在进程表里看到的本应用内核 pid；nil 表示「还没起来/已确认退出」。
    var lastObservedKernelPID: Int32?
    /// 撤回旧静态路由后有对端网段失去承载，需要用户点「重建 Tailscale 路由」。
    /// tailscaled 只在 Reconfig 时装路由，外部删掉后不会自愈，所以要在界面上提示。
    @Published var peerRoutingNeedsReplay = false
    @Published var replayingPeerRouting = false
    /// 无人承载的前缀 → 连续未恢复轮数（`RouteAuditPolicy.escalateMissing`）。
    var peerMissingRounds: [String: Int] = [:]
    /// 旧版本的静态绕行路由是否已确认撤回。只有 Helper 明确应答成功才置真，
    /// 否则过期路由会永久留在表里，100.x 一直是 EADDRNOTAVAIL。
    var legacyRouteWithdrawalDone = false
    var legacyRouteWithdrawalNextAttempt: Date = .distantPast
    /// True while `applyGatewayMode(true)` is running. `gatewayModeOn` is committed only at the end,
    /// so until then the config declares Gateway while the switch is off. Code that treats that as
    /// leftover state must wait, or it undoes the enable still in progress.
    var gatewayApplyInFlight = false
    /// Single-flight gate for `verifyGatewayConfig`: its triggers can overlap.
    var gatewayVerifyInFlight = false

    /// Bumps whenever `config.yaml` content changes. UI that caches a YAML snapshot must reload on
    /// this, because `configFilePath` is stable across rewrites.
    @Published private(set) var configContentEpoch: UInt64 = 0
    func noteConfigContentChanged() { configContentEpoch &+= 1 }

    /// `configs` is empty while the kernel is stopped, so read the port from config.yaml before
    /// falling back to the default. A wrong port here points the system proxy at a port nothing
    /// listens on and blackholes all traffic.
    var proxyPort: Int {
        if let p = (configs["mixed-port"] as? Int) ?? (configs["port"] as? Int) { return p }
        if let disk = engine.readConfigFile(),
           let p = (disk["mixed-port"] as? Int) ?? (disk["port"] as? Int) { return p }
        return 7890
    }

    /// Write through `setShowDock(_:)` so the activation policy is re-applied; a `didSet` here would
    /// not fire when written through the `$showDock` binding.
    @AppStorage("ui.showDock") var showDock = true
    @Published var launchAtLoginOn = false
    @AppStorage("ui.menuBarGroups") var menuBarGroups = true
    @AppStorage("proxies.closeOnSwitch") var closeOnSwitch = false

    @Published var closedConns = 0
    var lastUpTotal: Int64 = 0
    var lastDownTotal: Int64 = 0
    var hasTrafficBaseline = false
    var lastCacheFlush = Date.distantPast
    var staleConnWatch = StaleConnectionWatch()
    var kernelGuardState = KernelMemoryGuardPolicy.State()
    var lastKernelMemorySample = Date.distantPast
    var kernelMemoryInFlight = false
    var kernelReapInFlight = false
    var lastStaleReap = Date.distantPast
    /// Rate limit and futility tracking for `enforceAppMemoryGuard`. The guard is called from every
    /// hot path and would otherwise keep thrashing the caches when trimming does not help.
    var appMemoryGuardState = AppMemoryGuardPolicy.State()
    /// Startup grace for the memory guard: the launch burst briefly crosses the soft tier and decays
    /// on its own (383 MB at +15 s, 197 MB steady), so trimming then is futile.
    let launchedAt = Date()
    var lastInterface: String? = nil

    @Published var toast: ToastPayload?
    private var toastDismissTask: Task<Void, Never>?

    @AppStorage("ui.zashboardURL") var zashboardURL = "https://board.zash.run.place/"

    private var pathMonitor: NWPathMonitor?
    private var signalSources: [AnyObject] = []
    private var networkOnline = true
    /// Gates background activity during sleep so wake-up callbacks don't race with half-restored
    /// subsystems.
    var sleeping = false
    /// 睡前开着的功能；`AppModel+Config` 的用户开关也要更新它。
    var sleepIntent = SleepIntent()
    /// 再次入睡时取消：旧的恢复流程不得与新状态竞态。
    private var wakeRecoveryTask: Task<Void, Never>?
    private var started = false
    /// 启动期 helper check 是否已结束（成败都算），见 start()。
    private var startupHelperCheckDone = false
    private var cancellables = Set<AnyCancellable>()
    var proxyAutoRestore = ProxyAutoRestore()
    /// 进行中的自动关闭；恢复前必须等它结束，否则恢复会被随后落地的关闭抵消。
    private var proxyAutoOffTask: Task<Void, Never>?
    private var proxyAutoRestoreInFlight = false

    private var trafficWS: WSHandle?

    private var logWS: WSHandle?
    private var pollTask: Task<Void, Never>?
    /// Samples this process' RSS on its own timer, independent of the kernel streams, so the readout
    /// does not freeze while the kernel is idle or reconnecting.
    private var appMemTimer: Timer?
    /// Lets `reconcileActiveStreams()` tell a real hidden→visible transition, which refreshes
    /// everything, from the many other reasons it runs.
    private var wasUIActive = false
    private var reconnectTask: Task<Void, Never>?
    private var bgTickCount = 0

    private static let logDF: DateFormatter = { let f = DateFormatter(); f.dateFormat = "HH:mm:ss"; return f }()

    /// Runs the ramp first, then repeats its final interval, so `maxAttempts` is honoured beyond the
    /// length of the ramp.
    private static func backoff(_ ramp: [UInt64], attempts: Int) -> [UInt64] {
        guard attempts > ramp.count, let last = ramp.last else {
            return Array(ramp.prefix(max(0, attempts)))
        }
        return ramp + Array(repeating: last, count: attempts - ramp.count)
    }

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

    /// PATCH `/configs` returns before utun is fully up; refreshing too early reports tunOn=false.
    /// A cold root kernel needed ~9 s to create the utun on a real profile; 20 attempts ≈ 14 s.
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

        // Views observe only `AppModel`, so changes in these nested objects must be forwarded or the
        // views go stale.
        engine.objectWillChange
            .sink { [weak self] in self?.objectWillChange.send() }
            .store(in: &cancellables)

        store.objectWillChange
            .sink { [weak self] in self?.objectWillChange.send() }
            .store(in: &cancellables)

        mcp.objectWillChange
            .sink { [weak self] in self?.objectWillChange.send() }
            .store(in: &cancellables)

        if zashboardURL.contains("zashboard.vercel.app") {
            zashboardURL = "https://board.zash.run.place/"
        }

        engine.onLog = { [weak self] msg in self?.logKernel(msg) }
        // 内核退出后系统解析器仍指着 198.18.0.1，整机 DNS 全黑。立刻走重连，它首先回滚 DNS。
        engine.onKernelExit = { [weak self] text in
            guard let self else { return }
            self.logKernel(text)
            self.scheduleKernelExitRecovery()
        }
        // 整份 reload 会拆 utun；在这里统一声明重建窗口，不靠每个调用点记得。
        engine.onWillReload = { [weak self] in
            self?.tunLossWindow.expectDisruption(for: 30, at: Date())
        }
        startKernelLivenessWatch()
        XPCManager.shared.onLog = { [weak self] msg in
            Task { @MainActor in self?.logKernel(msg) }
        }
        updater.onLog = { [weak self] msg in self?.logKernel(msg) }
        applyActivationPolicy()
        refreshLaunchAtLogin()
        // 每次启动给固定设备名一次重试机会：一次瞬态失败不能永久放弃 pin，否则僵尸 TUN 判定会
        // 跨会话一直降级。必须放在下面 pinnedDeviceActive 快照之前。
        if UserDefaults.standard.bool(forKey: Self.kTunPinUnsupportedKey) {
            UserDefaults.standard.set(false, forKey: Self.kTunPinUnsupportedKey)
            logKernel("启动：重置 tun.device.pinUnsupported，本次会话将重试 \(kPinnedTunDevice) 设备名固定（此前因瞬态失败被永久放弃）")
        }
        // With a fixed device name, a co-resident proxy sharing the 198.18 fake-ip space is never taken
        // for ours or torn down as our residue.
        NetScanner.pinnedDeviceActive = pinnedTunDevice != nil
        // 内置 Tailnet 移除后的一次性存量清理（幂等）。必须早于 ensureInstalled：后者会重写
        // config.yaml，而清理器要用 `mihomo -t` 校验清理后的真实文件（规则指向已删节点是 fatal）。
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
        // Starts before the kernel so local agents can connect during a slow cold start.
        mcp.startIfNeeded()
        let replacedSecret = engine.ensureInstalled()
        mark("ensureInstalled")
        api.applyController(fromConfigAt: engine.configFilePath)  // discover endpoint before probing
        store.load()
        history.load()
        mark("store/history")

        // 内核启动不等其他特权准备工作，唯一例外是 helper check：身份决策最多等它 10 s。
        // 升级窗口里若先起用户态内核，随后要为 TUN/网关做 root 升级重启，丢掉全部在途连接，
        // 还有数据目录属主撕裂的风险。check 可能停在密码框上几分钟，所以不能无限等；
        // 超时后它在后台继续跑，由 TUN/网关开启流程完成升级。
        let helperCheck = Task { @MainActor in
            let ok = await engine.checkAndUpgradeHelperIfNeeded()
            startupHelperCheckDone = true
            return ok
        }
        let kernelBoot = Task { @MainActor in
            // `ensureInstalled` may have replaced a weak secret on disk, but mihomo binds its secret at
            // process start and a reload does not change it. A kernel left from a previous session would
            // reject the new secret and look dead, so probe with the old one and restart it if it answers.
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

            // Must not run concurrently with the branches below: a cleanup racing ahead of the probe would
            // see the default `reachable == false` and disable a system proxy the running kernel owns.
            await api.probe(timeout: 0.25)
            let alive = api.reachable
            mark("probe(reachable=\(alive))")
            // 上次带着 TUN 异常退出时，临时出网口仍留在配置里。
            if !alive { restoreUserEgressInterface() }

            // Detached: `networksetup` behind XPC is slow, and the kernel start must not queue behind it.
            let residualCleanup = Task { @MainActor in
                guard !alive else { return }
                // Only clear the proxy when its port is free or owned by our kernel. Another proxy app may be
                // listening there and own the system proxy; never switch that off.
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
                // 清理只改了盘，存活内核仍按旧配置跑，必须重载。
                if tailnetReport.configChanged {
                    do { try await reloadConfigExpectingTUNWindow(engine.configFilePath) }
                    catch { logKernel("按清理后配置重载内核失败：\(error.localizedDescription)") }
                }
            } else if store.profiles.isEmpty {
                // `ensureInstalled()` recreates a factory config.yaml when it is missing, so an auto-start here
                // would run a kernel on a placeholder config right after the user wiped everything.
                logKernel("启动探测：无配置文件，跳过内核自动启动")
                tunOn = false
                systemProxyOn = false
                reachable = false
            } else {
                logKernel("启动探测：内核未响应，自动启动内核…")
                tunOn = false
                systemProxyOn = false
                reachable = false
                // Start as root whenever the helper is available. Mixing root and user sessions leaves
                // `cache.db`, `providers/`, `ruleset/` and the geo databases owned by root, and a user-mode
                // kernel then silently fails to write them.
                //
                // 身份决策前最多等 helper check 10 s。超时不取消它，之后 TUN/网关开启流程会按可用性升级重启。
                let helperWaitDeadline = Date().addingTimeInterval(10)
                while !startupHelperCheckDone && Date() < helperWaitDeadline {
                    try? await Task.sleep(nanoseconds: 100_000_000)
                }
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
            // A kernel that outlived the previous session can still hold connections made while forwarding
            // was on; release them as the toggle paths do.
            await dropAllConnectionsWhenIdle()
        }

        Task {
            // 宽限必须先装上再等 check：密码框可能挂几十秒，期间的网关体检会把「内核 DNS 还没 bind 完」
            // 读成「监听没了」，造成误报和 300 s 退避。
            gatewayDNSProbeDue = Date().addingTimeInterval(Self.kGatewayDNSStartupGrace)
            _ = await helperCheck.value
            mark("helper check")

            _ = await kernelBoot.value
            mark("startup complete")
            logKernel(String(format: "启动完成：App RSS %.0f MB", Double(Self.residentMemoryBytes()) / 1_000_000))

            if !tailnetReport.keychainResidue.isEmpty {
                showToast("内置 Tailnet 已移除；有 \(tailnetReport.keychainResidue.count) 项旧凭据未能删除，请在「密码与密钥」中手动清理", kind: .warn)
            } else if tailnetReport.configChanged {
                showToast("内置 Tailnet 已移除，旧节点/规则已清理；如需继续使用 tailnet 请安装系统 Tailscale 客户端", kind: .warn)
            }
            startNetworkMonitor()
            installSignalHandlers()
            observeSleepWake()

            try? await Task.sleep(nanoseconds: 10_000_000_000)
            _ = await updater.checkForUpdates()
        }
    }

    /// 200 ms 去抖：内核退出时多路探测会同时到达，各跑一次重连等于把 DNS 回滚做三遍。
    private func scheduleKernelExitRecovery() {
        guard !kernelExitRecoveryInFlight else { return }
        kernelExitRecoveryInFlight = true
        Task {
            try? await Task.sleep(nanoseconds: 200_000_000)
            self.kernelExitRecoveryInFlight = false
            await self.reconnect()
        }
    }

    /// root 内核退出时 App 拿不到 terminationHandler；等连接快照或巡检发现，期间系统 DNS 一直
    /// 指着已失效的 fake-ip 网关。
    ///
    /// 放在 `.common` 模式：默认模式下用户拖窗口或开菜单时定时器会被挂起。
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

    /// 只在「见过之后消失」时触发。不能只看 `pid == nil`：App 启动、内核切换、TUN 重建期间
    /// 进程本来就不存在，那样会引发重连风暴。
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

        // Re-discover the endpoint on every reconnect: a profile switch can change
        // external-controller or secret.
        api.applyController(fromConfigAt: engine.configFilePath)

        let wasReachable = self.reachable
        await api.probe()
        if !api.reachable {
            // A hot reload does not rebind the REST port, so disk may name a port the running kernel does
            // not use. Before declaring the kernel dead, try the last endpoint that answered with HTTP 200
            // and, if it works, pin disk back to it.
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
                // 一次探测落空不能判死：冷启动或唤醒后网络栈还在抖，误判会触发 teardown（关 TUN、还原 DNS、
                // 关系统代理）。300 ms 后再确认一次。
                try? await Task.sleep(nanoseconds: 300_000_000)
                await api.probe()
            }
        }
        // Never adopt another proxy client's kernel just because its unauthenticated controller answered
        // `/version`. Checked only on the transition, so steady state costs no forks.
        if api.reachable && !wasReachable {
            let endpointOwned = await engine.controllerBelongsToUs(host: api.host, port: api.port, secret: api.secret)
            if !endpointOwned {
                logKernel("⚠️ 拒绝接入端口 \(api.port) 上的控制器：监听进程不属于 ClashHalo 管理的内核（可能是其他代理客户端）")
                api.reachable = false
                api.lastProbeErrorOverride = "端口 \(api.port) 由非本应用内核进程监听（端口冲突）"
            }
        }
        // 不可达期间每 3 s 跑一次，等值写也会触发 objectWillChange，白刷整棵视图树。
        if reachable != api.reachable { reachable = api.reachable }
        if version != api.version { version = api.version }
        // 401（密钥不匹配）与连接被拒（内核没起来）在界面上都是「不可达」，处置却完全不同，
        // 所以要记录原因。只在原因变化时记，避免刷屏。
        if !api.reachable {
            if let why = api.lastProbeError, why != lastLoggedProbeError {
                lastLoggedProbeError = why
                logKernel("内核 API 不可达：\(why)")
            }
            // 根模式下内核由 Helper 持有，App 拿不到退出码，只能把它日志的最后 20 行留在 App 日志里。
            if wasReachable, engine.runningAsRoot, throttleAllows("kernel.rootExitEvidence", interval: 60) {
                let tail = await engine.rootKernelLogTail(lines: 20)
                logKernel("内核进程不告而别（root 模式，Helper 未上报退出码）"
                          + (tail.isEmpty ? "；root 日志无内容" : "；最后 20 行：\(tail)"))
            }
        } else if lastLoggedProbeError != nil {
            lastLoggedProbeError = nil
        }
        
        if reachable && !wasReachable {
            await restoreAutoDisabledProxyIfNeeded(reason: "内核恢复")
        }

        guard reachable else {
            // refreshConfigs does not run while disconnected, so the toggle would stay on.
            // 等值短路：不可达期间每 3 s 跑一次，等值写也会刷新整棵视图树。
            if tunOn { tunOn = false }
            // Do not clear gatewayModeOn here: it is the user's persisted intent. A transient outage would
            // erase it and let refreshConfigs strip the gateway config. verifyGatewayConfig reconciles the
            // actual state once the core is reachable again.
            if !gatewayDevices.isEmpty { gatewayDevices.removeAll(keepingCapacity: false) }

            // Only when the kernel was reachable and just crashed, not when the user turned it off.
            if wasReachable && !engine.isBusy {
                await restoreTunnelDNS()
                if systemProxyOn {
                    proxyAutoRestore.autoDisabled()
                    _ = await engine.setSystemProxy(enabled: false, port: proxyPort)
                    systemProxyOn = false
                    showToast("内核已断开，自动关闭系统代理以防断网", kind: .warn)
                }
            }
            
            reconnectTask?.cancel()
            reconnectTask = Task { [weak self] in
                try? await Task.sleep(nanoseconds: 3_000_000_000)
                guard !Task.isCancelled else { return }
                // Clear the slot before reconnecting: the success path cancels `reconnectTask`, which must only
                // ever hit a sleeping retry, never the reconnect this task is about to run.
                self?.reconnectTask = nil
                await self?.reconnect()
            }
            return
        }
        // Cancel any pending retry, or it would stop the streams and probe again seconds after we
        // recovered.
        reconnectTask?.cancel()
        reconnectTask = nil

        syncSystemProxyState()
        await refreshProxies()
        reconcileActiveStreams()
    }

    private func reconcileActiveStreams() {
        // 必须在任何 early return 之前：内核不可达或系统正在睡时，也不能把这个断言顺手关掉。
        updateKeepAwakeAssertion()
        guard !sleeping else {
            stopStreams()
            return
        }
        guard reachable else {
            // 只停依赖 API 的数据流，僵尸巡检必须活着：内核假死而 utun 仍残留，正是它要处理的情况。
            // 可见态由前台循环负责，隐藏态由 60 s 安全巡检负责。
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
            startAppMemorySampling()
            startPolling()
            stopBackgroundSafetyWatch()

            // Only on a real hidden→visible transition: this also runs on route changes and reconnects,
            // where a full refresh would be a burst of redundant requests.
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
            stopAppMemorySampling()
            wasUIActive = false
            // The health loop lives in `pollTask`, which is cancelled above. A zombie TUN that outlives its
            // kernel stays UP with its routes (174 entries seen after killing mihomo) while config says OFF,
            // and no `tunOn`-gated guard sees it, so a slow watch must keep running while hidden.
            startBackgroundSafetyWatch()
        }

        // 没有 UI 在屏就跑。不要加 `isConnectionsPageActive` 条件：窗口隐藏时 `onDisappear` 不一定跑，
        // flag 停在 true 会让这条定时器永远装不上。
        // 仅缺失时创建：cancel 后重建会清零 30 s 倒计时，频繁事件能把巡检无限顺延。
        if !activeUI {
            if pollTimer == nil {
                bgTickCount = 0
                pollTimer = Timer.scheduledTimer(withTimeInterval: 30.0, repeats: true) { [weak self] _ in
                    Task { @MainActor in
                        guard let self else { return }
                        guard !self.sleeping && self.networkOnline else { return }

                        do {
                            let snapshot = try await self.api.fetchConnectionsSnapshot()
                            await self.recordHistoryOnly(from: snapshot)
                            self.noteConnectionsFetchSuccess()
                        } catch {
                            self.noteConnectionsFetchFailure(error)
                        }

                        self.bgTickCount += 1
                        if self.bgTickCount >= 4 {
                            if self.gatewayModeOn && self.reachable {
                                await self.verifyGatewayConfig()
                            }
                            if self.tunOn && self.reachable {
                                await self.verifyTUNConfig()
                                await self.auditAndRepairPeerRoutes()
                            }
                            // Outside the gates above: a zombie TUN holds routes while tunOn is false.
                            await self.sweepZombieTUN()
                            self.bgTickCount = 0
                        }

                        // 窗口不可见期间，这条心跳是唯一能证明自愈还在跑的东西。`traffic-history.json` 只在 UI 在屏时
                        // 落盘，不能用它的 mtime 判断巡检是否停了。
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
            // 清集合前先扣减基线，否则下一次 detailed 快照会把现有连接全当新连接，「已关闭」计数跳增。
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

    func refreshVisibleData() async {
        async let proxies: Void = refreshProxies()
        async let configs: Void = refreshConfigs()
        async let snapshot: ConnectionsSnapshot? = {
            try? await api.fetchConnectionsSnapshot()
        }()

        _ = await proxies
        _ = await configs
        if let s = await snapshot {
            // recordHistoryOnly 已经调过 updateGatewayDevices，这里不能再调：同一份快照连采两次，
            // 时间差≈0，会把刚算出的设备速率清零。
            recordHistoryOnly(from: s)
        }
    }

    // MARK: - Memory sampling

    static let appMemorySampleInterval: TimeInterval = 2

    /// Slow because each reading costs a `ps` fork (see `KernelRSS`), unlike the app's own RSS.
    static let kernelMemorySampleInterval: TimeInterval = 60

    func startAppMemorySampling() {
        appMemTimer?.invalidate()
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

    /// How long a zombie tunnel may divert traffic unnoticed while the window is hidden.
    static let backgroundSafetyInterval: TimeInterval = 60

    /// 仅缺失时创建：cancel 后重建会清零 60 s 倒计时，频繁 reconcile 能把巡检无限顺延。
    func startBackgroundSafetyWatch() {
        guard backgroundSafetyTimer == nil else { return }
        backgroundSafetyTimer = Timer.scheduledTimer(
            withTimeInterval: Self.backgroundSafetyInterval, repeats: true
        ) { [weak self] _ in
            Task { @MainActor in await self?.runBackgroundSafetyWatch() }
        }
        logKernel("后台安全巡检启动：窗口不可见期间 60 s 巡检 + 30 s 数据轮询"
                + "（网关 DNS 每 60 s 真实查询复查）")
    }

    func stopBackgroundSafetyWatch() {
        backgroundSafetyTimer?.invalidate()
        backgroundSafetyTimer = nil
    }

    /// Health checks that must not depend on the UI being on screen. Calling `sweepZombieTUN` from
    /// both here and the visible path is safe: they share the `zombieTunRepairInFlight` flag.
    private func runBackgroundSafetyWatch() async {
        // 断言掉了不会报错，只会让所有巡检一起变慢，所以每次心跳都重新确认。
        updateKeepAwakeAssertion()
        backgroundWatchTicks += 1
        guard !sleeping else { return }
        // 必须放在 reachable 门之前：内核假死而 utun 仍持路由时，API 恰好不可达。
        await sweepZombieTUN()
        guard reachable else { return }
        await restoreAutoDisabledProxyIfNeeded(reason: "网络恢复")
        if gatewayModeOn {
            await verifyGatewayConfig()
        }
        // 隐藏窗口期间，bypass 列表可能被其他工具改写。函数只在缺项时写入，稳态零写入。
        if systemProxyOn {
            reconcileProxyBypassIfNeeded()
        }
    }

    /// 从没查过返回 -1。
    private func gatewayDNSProbeAgeSeconds() -> Int {
        guard let at = lastGatewayDNSProbeAt else { return -1 }
        return Int(Date().timeIntervalSince(at))
    }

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

    /// 网关 / TUN 开着时阻止 App Nap，否则 60 s 的巡检会静默变成每几十分钟一次。
    /// 刻意允许系统空闲睡眠：禁止睡眠意味着耗电与发热，不替用户决定。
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
    private var backgroundHeartbeatDue: Date = .distantPast
    private var keepAwakeToken: NSObjectProtocol?

    /// Rounded and written only on change: `live` is `@Published`, so identical values or
    /// sub-megabyte jitter would redraw every observer.
    private func sampleAppMemory() {
        let mb = Double(Self.residentMemoryBytes()) / 1_000_000
        let rounded = (mb * 10).rounded() / 10
        if abs(live.appMemoryMB - rounded) >= 0.05 {
            live.appMemoryMB = rounded
        }
    }

    /// Called from the connection loop because that also runs while the app is hidden, which is when
    /// the kernel growth this watches for happens.
    func sampleKernelMemory() {
        guard !kernelMemoryInFlight else { return }
        let now = Date()
        guard now.timeIntervalSince(lastKernelMemorySample) >= Self.kernelMemorySampleInterval
        else { return }
        kernelMemoryInFlight = true
        Task { [weak self] in
            let rss = await KernelRSS.read()
            guard let self else { return }
            self.kernelMemoryInFlight = false
            self.lastKernelMemorySample = Date()
            // nil means "not measurable right now", in practice the window of a kernel restart. Show zero,
            // but never pass it to the guard, which would read it as a recovery that did not happen.
            if self.live.memory != (rss ?? 0) { self.live.memory = rss ?? 0 }
            if let rss { self.enforceKernelMemoryGuard(rss: UInt64(max(rss, 0)), now: now) }
        }
    }

    /// The only situation that justifies polling `/connections` once a second.
    var gatewayDevicesOnScreen: Bool {
        gatewayModeOn && isMainWindowVisible && (route == "network" || route == "dashboard")
    }

    private func startPolling() {
        // pollTask 还活着就不能重建：重建会立即触发一次完整的 refreshConfigs，并把 30 s 健康巡检顺延。
        // 循环每拍动态读取判据，没有需要靠重建注入的状态。
        if let task = pollTask, !task.isCancelled { return }
        pollTask = Task { [weak self] in
            // Deadlines rather than tick counts: the tick rate speeds up while a gateway device list is on
            // screen, and counting ticks would speed up the config refresh and health check with it.
            var configDue = Date.distantPast
            var healthDue = Date().addingTimeInterval(30)
            var gatewayDue = Date.distantPast
            var dashDue = Date.distantPast
            // `self.reachable` 不能做循环条件：内核假死时僵尸 TUN 可能仍持着路由，巡检和内存警卫必须继续跑。
            // 恢复后走 `reconnect()`：DNS / 系统代理回退由它单一负责，自己置 `reachable` 会跳过那段回退。
            // 这里不自动重启内核：那是用户能感觉到的动作，兜不住时提示人工处理。
            var unreachableBackoff: UInt64 = 200_000_000
            while let self, !Task.isCancelled, self.isMainWindowVisible || self.isMenuBarVisible {
                if !self.reachable {
                    if Date() >= healthDue {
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
                // Config refresh is event-driven; this 60 s fallback only catches changes the app did not
                // initiate, such as geo-auto-update.
                if Date() >= configDue {
                    await self.refreshConfigs()
                    configDue = Date().addingTimeInterval(60)
                }

                // The Connections page has its own 1.5 s poller; don't add another one.
                if self.gatewayModeOn, !self.connectionsPageLive, Date() >= gatewayDue {
                    do {
                        let snapshot = try await self.api.fetchConnectionsSnapshot()
                        self.recordHistoryOnly(from: snapshot)
                        self.noteConnectionsFetchSuccess()
                    } catch {
                        self.noteConnectionsFetchFailure(error)
                    }
                    gatewayDue = Date().addingTimeInterval(self.gatewayDevicesOnScreen ? 1 : 3)
                }

                if !self.connectionsPageLive, !self.gatewayModeOn, Date() >= dashDue {
                    do {
                        let snapshot = try await self.api.fetchConnectionsSnapshot()
                        self.recordHistoryOnly(from: snapshot)
                        self.noteConnectionsFetchSuccess()
                    } catch {
                        self.noteConnectionsFetchFailure(error)
                    }
                    dashDue = Date().addingTimeInterval(3)
                }

                if Date() >= healthDue {
                    if self.gatewayModeOn {
                        await self.verifyGatewayConfig()
                    }
                    if self.tunOn {
                        await self.verifyTUNConfig()
                        await self.refreshTUNIPv6Gate()
                        // The coexistence fingerprint cannot catch an auto-route hijack, so this runs every time.
                        await self.auditAndRepairPeerRoutes()
                    }
                    // Outside the tunOn branch: a zombie TUN exists while the config says OFF. It also resets its own
                    // strike counter when the system is clean.
                    await self.sweepZombieTUN()
                    await self.restoreAutoDisabledProxyIfNeeded(reason: "网络恢复")
                    healthDue = Date().addingTimeInterval(30)
                }

                // The guard rate-limits itself, so running it every iteration is cheap.
                self.enforceAppMemoryGuard()

                try? await Task.sleep(nanoseconds: self.gatewayDevicesOnScreen ? 500_000_000
                                                                              : 3_000_000_000)
            }
        }
    }

    private var pollTimer: Timer?

    // MARK: Toast

    func showToast(_ s: String, kind: ToastKind = .info, duration: TimeInterval = DS.Motion.toastHold) {
        // While a kernel operation runs, .info messages are its step progress and go to the persistent
        // busyStep banner. Only withEngineBusy owns busyStep's lifecycle, so an unrelated terminal toast
        // cannot wipe the banner.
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

    private func prepareForSleep() {
        sleeping = true

        sleepIntent.captureBeforeSleep(tun: tunOn, systemProxy: systemProxyOn, gateway: gatewayModeOn)

        stopStreams()  // avoids a reconnect race on wake
        reconnectTask?.cancel()
        reconnectTask = nil
        // 上一轮唤醒恢复针对的是旧状态，继续跑会与新状态竞态。
        wakeRecoveryTask?.cancel()
        wakeRecoveryTask = nil

        prevConnBytes.removeAll(keepingCapacity: false)
        // 先扣基线再清集合，否则唤醒后「已关闭」计数会跳增。
        totalConnsCount = max(0, totalConnsCount - activeConnsSet.count)
        activeConnsSet.removeAll(keepingCapacity: false)
        cachedConns.removeAll(keepingCapacity: false)
        cachedClosedConnections.removeAll(keepingCapacity: false)

        logKernel("系统即将休眠，已保存状态并释放内存")
    }

    private func recoverFromWake() {
        sleeping = false
        // Every socket the kernel still holds predates this sleep. Arming condemns only the ones that
        // stay silent from here on, which makes the reap safe to run unattended.
        staleConnWatch.arm(now: Date())
        XPCManager.shared.resetConnection()   // tear down stale Mach ports

        logKernel("系统唤醒，正在恢复连接与服务...")

        wakeRecoveryTask?.cancel()
        sleepIntent.recoveryStarted()
        wakeRecoveryTask = Task {
            // Network interfaces need a moment to re-associate after wake.
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            guard !Task.isCancelled, !sleeping else { return }

            await api.probe(timeout: 1.0)

            if !api.reachable {
                logKernel("唤醒后内核未响应，正在重启...")
                await engine.ensureRunningAsync()

                if await waitForKernelReady(maxAttempts: 6) {
                    logKernel("内核已重启")
                } else {
                    logKernel("内核重启超时")
                }
            }

            await reconnect()
            guard !Task.isCancelled, !sleeping else { return }

            // The caller of applyTUNState must own engine.isBusy, or a user toggle could start a second
            // enable flow concurrently.
            if sleepIntent.tun && !tunOn {
                if engine.isBusy {
                    logKernel("唤醒恢复：TUN 开关操作进行中，跳过（30s 巡检会对账）")
                } else {
                    logKernel("恢复 TUN 模式...")
                    engine.isBusy = true
                    defer { engine.isBusy = false }
                    await applyTUNState(true, reason: "睡眠唤醒恢复")
                }
            }
            // Wake can re-mount utun under mihomo, so probe the data plane instead of trusting the
            // interface table to mean the fd is live.
            if sleepIntent.tun || tunOn {
                scheduleTUNDataPlaneProbe(reason: "睡眠唤醒", delay: 3.0)
            }
            // 唤醒是 IPv6 断供的高发时刻（RA 重发需要时间），立即采样一次。
            await refreshTUNIPv6Gate()

            if sleepIntent.systemProxy && !systemProxyOn {
                logKernel("恢复系统代理...")
                _ = await restoreSystemProxy(reason: "睡眠唤醒")
            }

            // 只有开关被级联关掉或 config 声明真的丢了才重载：重载会丢掉全部在途连接。
            // 声明要读磁盘而不是 configs：睡眠期间内核若重启过，configs 还是睡前快照。
            // 失败不改写 gatewayModeOn：瞬态故障不能改掉用户意图，巡检会继续重试。
            guard !Task.isCancelled, !sleeping else { return }
            if sleepIntent.gateway && reachable {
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
                    let patched = await reapplyGatewayOverrides()
                    if patched {
                        gatewayModeOn = true
                        // Enable IP forwarding only after the config is confirmed reloaded.
                        let ok = await engine.setGatewayMode(enabled: true)
                        logKernel(ok ? "网关中枢已恢复"
                                     : "网关中枢配置已恢复，IP 转发启用失败（巡检会继续重试）")
                        if !ok {
                            showToast("网关配置已恢复，但 IP 转发启用失败，请检查特权服务", kind: .warn)
                        }
                    } else {
                        // 事务内部已提示失败原因并回滚了文件，这里不叠加 toast、不改写开关意图。
                        logKernel("网关中枢恢复失败：保留开关意图，健康巡检会继续重试")
                    }
                }
            }

            guard !Task.isCancelled, !sleeping else { return }
            sleepIntent.recoveryFinished()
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
            Task {
                await api.probe()
                // probe 之后的每一步都是写动作（系统代理恢复 / TUN 重建 / 网关体检），入睡后一律不再执行。
                guard !sleeping else { return }
                if api.reachable {
                    await refreshConfigs()
                    await restoreAutoDisabledProxyIfNeeded(reason: "网络恢复")
                    if tunOn && !engine.isBusy {
                        // 上面的 await 期间可能已经入睡。
                        guard !sleeping else { return }
                        // Take the busy slot before `await defaultInterface()`: otherwise two path-update tasks can both
                        // pass the check and run applyTUNState concurrently. Released by defer so a cancellation cannot
                        // leak it and block all later toggles. `withEngineBusy` does not fit: its body cannot be awaited.
                        engine.isBusy = true
                        var rebuilt = false, ifaceMoved = false
                        do {
                            defer { engine.isBusy = false }
                            let currentIface = await EngineControl.defaultInterface()
                            ifaceMoved = currentIface != nil && currentIface != lastInterface
                            // Recorded unconditionally, so a value left stale by the
                            // settle window below cannot fire a rebuild once it closes.
                            if let iface = currentIface { lastInterface = iface }
                            // Bringing TUN up *is* a path change: the settle window keeps
                            // its own path-update storm from rebuilding the tunnel again.
                            if (onlineChanged || ifaceMoved) && Date() >= tunStateSettleUntil
                                && !tunFlapAbandoned && !sleeping {
                                await applyTUNState(true, reason: "网络路径变化")
                                rebuilt = true
                            }
                        }
                        // 必须在放锁之后：对账与探测都会拒绝在内核忙时执行。
                        // 对端隧道上下线、网段增减不会移动默认路由，只能靠这次对账发现。
                        if !rebuilt { await reconcileCoexistenceIfChanged() }
                        if onlineChanged || ifaceMoved {
                            scheduleTUNDataPlaneProbe(reason: "网络拓扑变化", delay: 2.5)
                        }
                    }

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
            prevConnBytes.removeAll(keepingCapacity: false)
            // 先扣基线再清集合，否则「已关闭」计数会跳增。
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

    func syncSystemProxyState() {
        // SCDynamicStoreCopyProxies needs no root. HTTP, HTTPS and SOCKS must all point at our mixed-port:
        // checking HTTP alone shows ON while the other traffic silently connects directly.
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
        // The merged view cannot see per-service state, so while ON keep the detail from the last
        // acceptance check.
        if systemProxyOn {
            if systemProxyStatus.mode == .off { systemProxyStatus.mode = .active }
        } else {
            systemProxyStatus = SystemProxyStatus()
        }

        // Repairs bypass lists that lack the LAN private ranges; without them LAN hosts are tunneled into
        // mihomo, which returns 502.
        if systemProxyOn {
            reconcileProxyBypassIfNeeded()
        }
    }

    /// Writes via `networksetup` from the GUI (no root needed) and not through the Helper: an outdated
    /// Helper carries an old 3-entry list and would overwrite a correct one.
    private func reconcileProxyBypassIfNeeded() {
        // Off the MainActor: the probe forks `networksetup` per service, ~30–100 ms each.
        Task.detached(priority: .utility) {
            // Drops the header line and disabled (`*`-prefixed) services.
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
            // Only touch services that carry our proxy, never the bypass state of others. The port is not
            // compared because a config switch may have moved it since the proxy was enabled.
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
                // 只对日志限频，写入不受影响：缺了就补。
                let now = Date()
                if now.timeIntervalSince(self.throttleStamps["bypassReconcileDetected"] ?? .distantPast) > 300 {
                    self.throttleStamps["bypassReconcileDetected"] = now
                    self.logKernel("检测到系统代理 bypass 缺少局域网网段，正在本地直接补齐（不经过 Helper）...")
                }
            }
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

    /// 网关体检：配置声明还在吗（读 config.yaml，因为 `GET /configs` 不报 `dns`）；本机 53 端口能否
    /// 真实解析；IP 转发是否开着。
    ///
    /// 只有声明丢失才允许重载内核。全量重载会丢掉全部在途连接，却修不了「探测不到监听」的真实成因：
    /// 端口被别的 resolver 占着、内核刚起还没绑完、上游解析失败。
    private func verifyGatewayConfig() async {
        guard gatewayModeOn && reachable else { return }
        // The write path reloads the kernel more than once. A check landing in between would see a config
        // or listener that is legitimately absent and "repair" it with another full reload.
        guard !gatewayApplyInFlight else { return }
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

        // Read sysctl first (no fork, no XPC) so the steady state never contacts the helper.
        // Re-asserting on a slow cadence is still required: `setGatewayMode` also records
        // `gateway = true` in the helper's session state, which `handleClientExit` uses to turn forwarding
        // off if this app dies. A helper restart loses that state, and forwarding would outlive the app.
        if EngineControl.ipForwardingEnabled(), Date() < gatewaySysctlRefreshDue {
            return
        }

        // Probe first, so a dead helper is not hammered with XPC calls.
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

    /// 一个 NOERROR 应答同时证明监听存在且解析路径通；SERVFAIL/NXDOMAIN 一律算不健康。
    /// 返回值只影响下次体检的节奏，这条路径没有任何重载动作。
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
            // 探测途中声明被改掉了：交给下一轮走声明修复，不在这里重载。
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

    private func logGatewayDNSOnce(key: String, _ message: String) {
        let now = Date()
        guard key != lastGatewayDNSFailKey || now.timeIntervalSince(lastGatewayDNSFailLog) > 300 else { return }
        lastGatewayDNSFailKey = key
        lastGatewayDNSFailLog = now
        logKernel(message)
    }

    /// 重载调用返回时监听可能还没重建完，所以用真实查询判断，不看 HTTP 调用是否返回。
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

    /// 唯一会重载内核的自愈动作。调用方必须已经判定声明真的丢了，且「修好了」必须用一次真实查询确认。
    private func repairGatewayDeclaration() async {
        logKernel("检测到网关配置声明丢失（allow-lan / dns.listen 0.0.0.0:53），正在恢复…")

        // A profile switch also drops skip-auth-prefixes. Feeding the current auth array back in makes the
        // reconcile derive the LAN prefixes again; otherwise `authentication` locks out forwarded clients.
        var repairOverrides = Self.gatewayOverrides
        if let auth = configs["authentication"] as? [Any], !auth.isEmpty {
            repairOverrides["authentication"] = auth
        }
        let (repairPatch, _, repairWarnings) = reconcileAccessControlWithGateway(repairOverrides)
        for w in repairWarnings { logKernel("网关自愈：\(w)") }
        engine.setTopLevelScalars(repairPatch)
        persistTunStateForReload()
        do {
            try await reloadConfigExpectingTUNWindow(engine.configFilePath)
            await refreshConfigs()
        } catch {
            logKernel("网关配置恢复失败：\(error.localizedDescription)")
        }

        // `refreshConfigs` re-reads the file, so this checks the real state, not what we just wrote.
        let allowLan = (configs["allow-lan"] as? Bool) == true
        let listen = (configs["dns"] as? [String: Any])?["listen"] as? String
        if allowLan && listen == kGatewayDNSListen {
            gatewayDeclareRepairFailures = 0
            gatewayDeclareRepairDue = .distantPast
        } else {
            gatewayDeclareRepairFailures += 1
            // 2, 4, 8 … minutes, capped: something else keeps rewriting this file.
            let backoff = min(120.0 * pow(2, Double(gatewayDeclareRepairFailures - 1)), 900)
            gatewayDeclareRepairDue = Date().addingTimeInterval(backoff)
            logKernel("网关配置写入后未生效，\(Int(backoff / 60)) 分钟后重试"
                    + "（配置文件可能被订阅更新或配置切换覆盖）")
            return
        }

        // `reloadConfig` returns on acceptance; the DNS server is re-bound afterwards.
        gatewayDNSProbeDue = Date().addingTimeInterval(60)
        if await waitForGatewayDNS(upTo: 8) {
            gatewayDNSWarned = false
            let list = NetScanner.lanIPv4Addresses().joined(separator: "、")
            logKernel("网关配置已自动恢复（\(list.isEmpty ? "本机" : list) 实测 NOERROR 应答）")
        }
    }

    /// 按缺失原因分开，因为处置完全不同：
    ///  * `.reloading`：缺失仍在观察窗内。`PUT /configs?force=true` 会拆掉 utun 再重建，不能当成故障。
    ///  * `.kernelGone`：内核 API 也不可达，处置权属于 `reconnect()`；在这里关 TUN 会把可恢复的
    ///    进程退出变成不可恢复的配置破坏。
    ///  * `.lost`：内核仍可达且缺失持续超阈值，才是真的接口丢失。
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
            // Hold both flags until applyTUNState(false) really completes, so refreshConfigs' auto-teardown
            // and user toggles cannot run alongside it. Not `withEngineBusy`: it is fire-and-forget, so the
            // guard would clear before the teardown finishes.
            guard !engine.isBusy, !tunAutoTeardownInFlight,
                  Date() >= tunStateSettleUntil else { return }
            tunAutoTeardownInFlight = true
            engine.isBusy = true
            defer {
                engine.isBusy = false
                tunAutoTeardownInFlight = false
            }
            logKernel("TUN 接口已连续缺失 \(Int(seconds))s 且内核仍可达，重载/重建免签窗口已排除，正在自动关闭...")
            // Both teardown sites must feed the flap breaker, or a flap driven by this probe alone loops
            // forever. `noteTunInterfaceTeardown` shows its own toast when it latches.
            if !noteTunInterfaceTeardown() {
                showToast("TUN 接口异常，已自动关闭", kind: .warn)
            }
            await applyTUNState(false, reason: "30s 巡检：接口连续缺失 \(Int(seconds))s 自动关闭")
            // Physically neutralize a downed mihomo utun so its DNS resolver stops pinning 198.18.0.1.
            // Gated on hasDownedMihomoTun to spare co-resident VPNs sharing the 198.18.x range.
            if NetScanner.hasDownedMihomoTun() {
                logKernel("检测到僵尸 TUN 残留，请求特权服务物理清理...")
                let ok = await XPCManager.shared.callCleanupTUNResidual()
                if ok != true {
                    logKernel("僵尸 TUN 物理清理: 特权服务未完成或不可达")
                }
            }
            return
        }

        if tunFlapTeardownCount > 0,
           Date().timeIntervalSince(tunFlapLastTeardown) > Self.kTunFlapHealthyReset {
            resetTunFlapBreaker()
        }

        // nil 表示读取失败，不能当成「网关不在 DNS 列表里」去重推：那是在未知状态下改写系统 DNS，
        // 可能把用户真实配置洗掉。
        let gateway = tunnelDNSAddress()
        if let current = await EngineControl.currentSystemDNS() {
            if !current.contains(gateway) {
                logKernel("检测到 TUN DNS 发生漂移，正在重新重定向...")
                await enableTunnelDNS()
            }
        } else {
            logKernel("读取系统 DNS 失败，跳过本轮 TUN DNS 漂移校验（不在未知状态下改写 DNS）")
        }

        // Peer tunnels accept and withdraw subnets without touching the default route, so the
        // network-change hook never sees it. Fingerprint-gated: a steady topology sends no PATCH.
        await reconcileCoexistenceIfChanged()

        // Interface UP and healthy routes are not enough: macOS can re-mount utun100 under mihomo and
        // leave a stale fd. Only a DNS probe to the fake-ip gateway exercises the data plane.
        scheduleTUNDataPlaneProbe(reason: "巡检")

        // A broken in-kernel loop can burn cores and fill the disk with logs while every packet-level
        // check stays green.
        await observeKernelLogStorm()
    }

    // MARK: Menu-bar app preferences

    func applyActivationPolicy() {
        NSApp.setActivationPolicy(showDock ? .regular : .accessory)
    }

    func setShowDock(_ on: Bool) {
        showDock = on
        applyActivationPolicy()
    }

    func activateApp() {
        NSApp.activate(ignoringOtherApps: true)
        for w in NSApp.windows where w.styleMask.contains(.titled) {
            w.makeKeyAndOrderFront(nil)
        }
    }

    func refreshLaunchAtLogin() {
        launchAtLoginOn = (SMAppService.mainApp.status == .enabled)
    }

    func copyProxyCommand() {
        let port = proxyPort
        let cmd = "export https_proxy=http://127.0.0.1:\(port) http_proxy=http://127.0.0.1:\(port) all_proxy=socks5://127.0.0.1:\(port)"
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(cmd, forType: .string)
        showToast("已复制终端代理命令", kind: .ok)
    }

    func reloadActiveConfig() {
        withEngineBusy {
            _ = await self.performReloadActiveConfig()
        }
    }

    /// The caller must own `isBusy`.
    @discardableResult
    func performReloadActiveConfig() async -> Bool {
        guard reachable else {
            showToast("内核未连接，无法重载", kind: .error)
            return false
        }
        showToast("正在重载配置…")
        persistTunStateForReload()
        do {
            try await reloadConfigExpectingTUNWindow(engine.configFilePath)
            await refreshConfigs()
            await refreshProxies()
            await refreshRules()

            // The reload re-reads the profile's original values, so the Gateway overrides must be applied
            // again. Use the shared transaction, which validates and rolls back on failure.
            if gatewayModeOn {
                let gatewayOK = await reapplyGatewayOverrides()
                if !gatewayOK {
                    // 事务内部已提示失败原因并回滚了文件，这里不再叠加 toast。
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

    /// Restores the backup if the kernel reload fails. With the kernel down, the disk write alone
    /// counts as success. `onFinished(false)` means the write failed or was rolled back.
    func applyRuleEditorSave(save: @escaping () -> Bool, onFinished: ((Bool) -> Void)? = nil) {
        applyConfigSave(save: save,
                        successToast: "规则已保存并重载",
                        saveFailureToast: "规则保存失败",
                        diskOnlyToast: "规则已保存到磁盘（内核未运行，启动后生效）",
                        reloadFailurePrefix: "规则重载",
                        onFinished: onFinished)
    }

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
        // 抢不到锁时 `withEngineBusy` 不执行 body，`onFinished` 也就永远不来。
        // 这里补一次 false，否则调用方会一直停在「保存中」。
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
                let gatewayOK = await reapplyGatewayOverrides()
                if !gatewayOK {
                    logKernel("规则保存网关级联：网关配置未能重新应用（已按事务回滚），请检查「网络」页网关状态")
                }
            }
            showToast(successToast, kind: .ok)
            return true
        } catch {
            if !backup.isEmpty {
                // 走统一回滚入口：保证权限不从 0600 退化为 0644，并在 ConfigWriteAudit 留痕。
                await restoreConfigSnapshot(backup, at: path, writer: "applyRuleEditorSaveAsync")
                noteConfigContentChanged()
            }
            showToast("\(reloadFailurePrefix)失败，已回滚磁盘：\(error.localizedDescription)", kind: .error)
            return false
        }
    }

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
                let reason = firstReason.map { "（\($0.prefix(60))）" } ?? ""
                showToast("更新完成: 成功 \(successCount) 个, 失败 \(failNames.count) 个 (\(failedList))\(reason)",
                          kind: .warn)
            }
        }
    }

    func openConfigDir() {
        let dir = NSHomeDirectory() + "/Library/Application Support/ClashHalo"
        NSWorkspace.shared.open(URL(fileURLWithPath: dir))
    }

    /// Prefers the built-in panel over plain HTTP. The external panel is HTTPS, and browsers block an
    /// HTTPS page from reaching the local `http://` / `ws://` controller as mixed content.
    func openZashboard() {
        guard reachable else { showToast("内核未运行，无法打开 Zashboard", kind: .warn); return }
        let host = api.host
        let port = String(api.port)
        let secret = api.secret.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? ""
        let isDark = NSApp.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let theme = isDark ? "dark" : "light"

        // zashboard reads these from location.hash to fill in the login.
        let hash = "#/?hostname=\(host)&port=\(port)&secret=\(secret)&https=false&theme=\(theme)"

        // The built-in panel is served only when config.yaml declares external-ui and the bundle carries
        // it; neither is guaranteed, so probe before opening.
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

            var base = zashboardURL.trimmingCharacters(in: .whitespacesAndNewlines)
            if !base.hasSuffix("/") && !base.hasSuffix("index.html") { base += "/" }
            if let url = URL(string: base + hash) { NSWorkspace.shared.open(url) }
        }
    }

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
                // Clean up before `exit(0)`: otherwise the Helper's client-death watchdog stops the root kernel
                // without restoring the system proxy and DNS, which leaves DNS pinned to a dead resolver.
                // This handler runs on a global queue, so the semaphore wait cannot deadlock the main actor.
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

    /// 更新检查必须直连 GitHub：系统代理开着而内核已死时，经代理的请求会跟着一起失败。
    /// 空代理字典 = 忽略系统代理/PAC。
    private let directSession: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 15
        config.connectionProxyDictionary = [:]
        return URLSession(configuration: config)
    }()

    var onLog: ((String) -> Void)?

    private init() {}

    var currentVersion: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0.0.0"
    }

    var currentBuild: Int {
        Int(Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "0") ?? 0
    }

    /// ClashHalo_v1.0.1_build_29_mac.dmg -> 29
    private func parseBuildNumber(from filename: String) -> Int? {
        let pattern = "build_(\\d+)"
        guard let regex = try? NSRegularExpression(pattern: pattern, options: []) else { return nil }
        let nsString = filename as NSString
        let results = regex.matches(in: filename, options: [], range: NSRange(location: 0, length: nsString.length))
        guard let match = results.first, match.numberOfRanges > 1 else { return nil }
        let buildStr = nsString.substring(with: match.range(at: 1))
        return Int(buildStr)
    }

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

            let version = tagName.hasPrefix("v") ? String(tagName.dropFirst()) : tagName
            latestVersion = version
            releaseNotes = json["body"] as? String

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

    private func isNewer(newVersion: String, newBuild: Int?, than currentVersion: String, currentBuild: Int) -> Bool {
        let newParts = newVersion.split(separator: ".").compactMap { Int($0) }
        let currentParts = currentVersion.split(separator: ".").compactMap { Int($0) }

        for i in 0..<max(newParts.count, currentParts.count) {
            let newVal = i < newParts.count ? newParts[i] : 0
            let currentVal = i < currentParts.count ? currentParts[i] : 0

            if newVal > currentVal { return true }
            if newVal < currentVal { return false }
        }

        if let newB = newBuild {
            return newB > currentBuild
        }
        return false
    }

    func downloadUpdate() async -> URL? {
        // A second concurrent call would overwrite `downloadContinuation`: the first task's result would
        // resume the second continuation, and the first one would leak.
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
                        // Resume the stored continuation, not the captured `cont`: cancelDownload() may already have
                        // resumed it, and the same continuation must not be resumed twice.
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

            // 下载同样直连，原因同 directSession。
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

    func verifyDownload(at url: URL) -> Bool {
        guard FileManager.default.fileExists(atPath: url.path) else {
            onLog?("文件验证失败：文件不存在")
            return false
        }

        do {
            let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
            if let size = attributes[.size] as? UInt64, size > 1_000_000 {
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

    func installUpdate(from url: URL) {
        onLog?("打开更新包：\(url.path)")
        NSWorkspace.shared.open(url)
    }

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

        installUpdate(from: downloadedURL)

        return true
    }

    func cancelDownload() {
        downloadTask?.cancel()
        downloadTask = nil
        isDownloading = false
        downloadProgress = 0
        downloadContinuation?.resume(returning: nil)
        downloadContinuation = nil
        onLog?("下载已取消")
    }

    func reset() {
        updateAvailable = false
        latestVersion = nil
        downloadURL = nil
        releaseNotes = nil
        downloadProgress = 0
    }
}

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
    /// Same gateway audit as the background watch, exposed for the MCP self-heal tool.
    func mcpVerifyGatewayConfig() async { await verifyGatewayConfig() }
}
