import SwiftUI
import ObjectiveC
import Darwin

// MARK: - App Delegate

final class AppDelegate: NSObject, NSApplicationDelegate {
    /// Boot the model here rather than from the main window's `.onAppear`.
    ///
    /// A login-item launch (SMAppService) starts ClashHalo in the background:
    /// SwiftUI does not instantiate a `Window` scene's content until that window
    /// is actually ordered on screen, so `.onAppear` never fired and `start()`
    /// never ran. The menu bar extra, however, is live from the first frame — so
    /// the user could open it and hit Proxy / TUN against a model that had never
    /// called `store.load()`. With `profiles` still empty both toggles take their
    /// "no profile" guard and answer "请先导入配置", for configs that are sitting
    /// on disk. Nothing else in `start()` had run either: no kernel auto-start,
    /// no polling, no helper check — the menu bar just sat disconnected until the
    /// user happened to open the main window.
    ///
    /// Launching is the right trigger for all of that; a window being drawn is
    /// not. `start()` is idempotent (guarded by `started`), so the `.onAppear`
    /// call below remains as a harmless backstop.
    func applicationDidFinishLaunching(_ notification: Notification) {
        MainActor.assumeIsolated { AppModel.shared.start() }
    }

    func applicationWillTerminate(_ notification: Notification) {
        AppDelegate.performCleanup()
    }

    /// Closing the last window must NOT quit the app.
    ///
    /// 产品语义（用户明确要求）：**⌘W 只关窗口，⌘Q 才退出应用**。代理客户端常驻菜单栏
    /// 是常态——关掉窗口只是不想看界面，代理、TUN、菜单栏图标应当继续工作；反过来让
    /// “关窗”顺手拆掉内核与系统代理，用户会以为是自己把网弄断了。
    ///
    /// AppKit 语义提醒（与直觉相反）：这里返回 `true` 才**允许**关闭最后一个窗口后退出。
    /// 历史上是 `false`（常驻），中间改成 `true`（关窗即退，靠 `applicationShouldTerminate`
    /// 兜 TUN 收尾），现按用户要求改回 `false`。由于主窗口的关闭已被
    /// `MainWindowCloseKeepsRunning` 拦成“收起来”，正常路径根本不会走到“最后一个窗口
    /// 被销毁”；这个 `false` 是兜底：任何意外销毁窗口的路径都不该把正在代理的进程带走。
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    /// Quit is always a real quit — but with TUN up it *waits* for the tunnel to
    /// come down before the process exits.
    ///
    /// The danger this avoids: the Helper arms a client-death watchdog on every
    /// authenticated client (`Sources/Helper/main.swift`, `armClientWatch`), and
    /// `handleClientExit` calls `stopMihomoInternal()` whenever a root kernel
    /// exists. So any abrupt exit hands the root kernel to a ~2 s timer that stops
    /// it *without* the system-proxy disable and DNS restore `performCleanup()`
    /// runs first — leaving DNS pinned to a resolver that is no longer answering.
    ///
    /// `.terminateLater` is exactly the AppKit affordance for this: it says "I am
    /// not ready, hold the quit" and obliges us to call
    /// `reply(toApplicationShouldTerminate:)` when we are. Because AppKit keeps
    /// the app alive until that reply, the teardown below still has a live XPC
    /// client and a live helper connection — which is precisely what the abrupt
    /// path loses.
    ///
    /// Only TUN-on needs the wait. With TUN off there is nothing worth waiting for
    /// and `.terminateNow` keeps quit instant.
    ///
    /// This hook also catches the app-menu ⌘Q, the menu-bar power button, and
    /// `terminate(_:)` from anywhere — including AppKit's own auto-generated ⌘Q
    /// menu item, which calls `terminate(_:)` directly and never touches any
    /// ClashHalo code.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard AppDelegate.shouldKeepTunnelAlive() else { return .terminateNow }
        AppDelegate.teardownAndQuit()
        return .terminateLater
    }

    /// Drives the delayed reply for `.terminateLater`.
    ///
    /// Runs off the main thread on purpose: `performCleanup()` is synchronous and
    /// blocks on XPC round-trips, so running it on the main actor would freeze the
    /// UI for the duration of the teardown. The reply itself is delivered back on
    /// the main queue, as AppKit requires.
    ///
    /// The reply is one-shot and guarded by a timeout. That guard is not
    /// decoration: a `.terminateLater` that never gets its reply leaves the app
    /// alive but half-dead — windowless, unquittable, with the user forced to
    /// force-quit. `performCleanup()` waits on XPC with its own timeouts, but a
    /// wedged helper or a hung DNS restore must not be able to strand the quit,
    /// so whichever of the two arrives first wins and the other is a no-op.
    private static let _quitReplyOnce = DispatchSemaphore(value: 1)

    private static func replyQuitOnce() {
        guard _quitReplyOnce.wait(timeout: .now()) == .success else { return }
        NSApp.reply(toApplicationShouldTerminate: true)
    }

    private static func teardownAndQuit() {
        AppModel.appendAppLog("[退出] TUN 正在运行，正在关闭内核并还原系统代理与 DNS，完成后退出")
        DispatchQueue.global(qos: .userInitiated).async {
            performCleanup()
            DispatchQueue.main.async { AppDelegate.replyQuitOnce() }
        }
        // Belt and braces: never let a wedged teardown strand the quit. The
        // teardown normally finishes well inside this window (measured ~1 s), so
        // this only ever fires when something is genuinely stuck — and then
        // exiting is better than hanging, because `performCleanup()`'s remaining
        // steps are already covered by the Helper's client-death cleanup.
        DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + 8) {
            DispatchQueue.main.async {
                if _quitReplyOnce.wait(timeout: .now()) == .success {
                    AppModel.appendAppLog("[退出] 拆除超过 8 秒仍未完成，已强制退出（剩余清理交 Helper 与下次启动）")
                    NSApp.reply(toApplicationShouldTerminate: true)
                }
            }
        }
    }

    /// Dock-click recovery for the ordinary case where the window was closed but
    /// the app is still running (menu-bar resident, no window).
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        guard !flag else { return true }
        MainActor.assumeIsolated { AppModel.shared.activateApp() }
        return true
    }

    /// Does this exit have to tear the tunnel down?
    ///
    /// Quitting with TUN up is the case that needs the *waiting* teardown in
    /// `applicationShouldTerminate`: the root kernel owns a utun and has
    /// redirected system DNS into it, so exiting before that is undone lets the
    /// Helper's client-death watchdog kill the kernel ~2 s later with DNS still
    /// pointing into the dead tunnel. With TUN off there is nothing to undo and
    /// quit stays instant.
    ///
    /// `@MainActor` because it reads `AppModel.tunOn`; the delegate callbacks and
    /// the `MenuBarPanel` power button all run on the main thread.
    @MainActor
    static func shouldKeepTunnelAlive() -> Bool {
        AppModel.shared.tunOn
    }

    /// Synchronous teardown: kill kernel + clear system proxy.
    /// Called from both the app delegate (normal quit) and signal handlers (SIGTERM/INT).
    /// Thread-safe and idempotent via a one-shot semaphore.
    /// Ordering is leak-safe by design: system proxy OFF first (so there is never
    /// a window where the proxy points at a kernel we already killed), then DNS,
    /// then the kernel itself.
    ///
    /// Every privileged step goes through a *fresh* XPC connection. The cached
    /// `XPCManager.shared.helper()` proxy is documented throughout this codebase
    /// as silently dropping calls after long-lived use — using it here meant the
    /// quit-time proxy reset could quietly fail and leave a 127.0.0.1 proxy
    /// pointing at a dead kernel (observed: total blackout after the app exits).
    ///
    /// The kernel is stopped through the helper as well, not just `killall`:
    /// this process runs as the user and therefore *cannot* signal a root-owned
    /// mihomo (TUN mode), which is why the helper is asked first.
    ///
    /// This *does* now race the helper's own client-death cleanup
    /// (`Sources/Helper/main.swift`, `handleClientExit`, which stops root mihomo
    /// ~2 s after the GUI process dies) — but by design, not by accident: quit
    /// with TUN up returns `.terminateLater`, so this teardown runs while the
    /// process is still alive and the helper watchdog has not been triggered.
    /// The watchdog only fires if this teardown is itself wedged, and then its
    /// work is the fallback rather than a competitor.
    static func performCleanup() {
        // One-shot: the first caller proceeds, subsequent callers return immediately
        guard _cleanupOnce.wait(timeout: .now()) == .success else { return }

        // 0. Flush traffic history (best effort). save() is throttled to a 5 s
        //    cadence, so quitting right after activity would otherwise lose the
        //    last batch; it touches no network state, so it must not reorder or
        //    delay the steps below. On the main thread (willTerminate) run it
        //    synchronously — a semaphore wait there would block the very actor
        //    the Task needs, stalling quit by the full timeout. From the signal
        //    handler's background queue, hop via MainActor with a bounded wait.
        if Thread.isMainThread {
            MainActor.assumeIsolated {
                AppModel.shared.history.save()
            }
        } else {
            let historyFlush = DispatchSemaphore(value: 0)
            Task { @MainActor in
                AppModel.shared.history.save()
                historyFlush.signal()
            }
            _ = historyFlush.wait(timeout: .now() + 1)
        }

        // 1. System proxy OFF — ONLY if macOS system proxy currently points to OUR
        // mixed-port. If a co-resident proxy client (e.g. Clash Verge Rev) currently
        // owns the system proxy on another loopback port, do not touch it.
        let configText = (try? String(contentsOfFile:
            NSHomeDirectory() + "/Library/Application Support/ClashHalo/config.yaml", encoding: .utf8)) ?? ""
        let ourProxyPort = KernelStartupPlan.mixedPort(
            inValue: KernelStartupPlan.topLevelScalar("mixed-port", in: configText), defaultPort: 7890)
        if !EngineControl.clearableProxyServices(ourPort: ourProxyPort).isEmpty {
            if !EngineControl.systemProxyOwnedByOther(ourPort: ourProxyPort) {
                _ = callHelperSync { helper, done in
                    helper.setSystemProxy(enabled: false, port: ourProxyPort, withReply: done)
                }
            }
            // Helper 失败、不可达或漏掉离线网卡时由本地补清；已清干净则立即返回。
            if !EngineControl.clearSystemProxyLocalSync(port: ourProxyPort) {
                AppModel.appendAppLog("[退出] 系统代理未能完全关闭，交 Helper 与下次启动继续清理")
            }
        }

        // 2. Restore system DNS if TUN had redirected it into the (now dying)
        //    tunnel — otherwise all DNS black-holes after quit. Targets the
        //    service recorded at redirect time (N9), falling back to default.
        //
        //    Runs unconditionally: every caller now reaches this with the tunnel
        //    meant to come down. Quit used to be the exception — TUN-on quit was
        //    cancelled and the app hid in the menu bar, so cleanup had to be
        //    skipped there. That behaviour is gone: `applicationShouldTerminate`
        //    now holds the quit (`.terminateLater`) until this teardown finishes,
        //    so there is no longer any keep-alive branch to guard against.
        //
        //    审查高-1 修复：恢复**失败/超时也必须保留账本**。旧实现无论成败都在
        //    最后无条件清掉三个 key —— 一次 2s 超时就让整个状态机永久失忆：
        //    系统 DNS 仍钉在 198.18.x，而 `restoreTunnelDNS()` 首行 guard 直接
        //    return、reconcile 两个分支同时失明，只剩自带盲区的 sweep 兜底，
        //    用户看到的正是「退出 ClashHalo 之后全网打不开」。
        //
        //    现在清账动作完全交给 `TunnelDNSLedger.restore`：它只在 networksetup
        //    写成功后清 key，失败则保留待重试。保留是安全的，有两条独立兜底：
        //      · Helper 的客户端死亡看门狗（kqueue NOTE_EXIT → handleClientExit
        //        → restoreDNSIfTunnelPinned），GUI 一死就会还原 DNS；
        //      · 下次启动的 reconcile / sweep，按账本与观测状态续修。
        //
        //    两个属主都要还原（TUN 的 198.18.x、代理 redir-host 模式的
        //    127.0.0.1）：退出后内核已停，两者指向的解析器都不会再应答。
        //    限时仍是 2s —— 退出不能挂住；超时现在只是「留着账本交给上面两条
        //    兜底」，不再是「失忆 + 黑洞」。
        //
        //    前置 `isAnyActive()`（同步读 UserDefaults，零 fork）：没有账就不必
        //    起 Task、也不必等信号量。信号处理路径上并发运行时可能已经不可用，
        //    无条件等待会让**每次退出**都白等满 2 秒。
        //    No keep-alive branch here, and none is possible: TUN intent is never
        //    persisted and the Helper stops any root kernel ~2 s after the GUI
        //    process dies (`handleClientExit` → `stopMihomoInternal`), so a
        //    tunnel cannot survive a quit no matter what this function does.
        //    Quit therefore always means "tear down", and both the DNS restore
        //    and the kernel stop below stay unconditional.
        if TunnelDNSLedger.isAnyActive() {
            let sema = DispatchSemaphore(value: 0)
            Task {
                await TunnelDNSLedger.restoreAll(log: { AppModel.appendAppLog($0) })
                sema.signal()
            }
            if sema.wait(timeout: .now() + 2) == .timedOut {
                AppModel.appendAppLog("[DNSLedger] 退出清理：DNS 还原限时未完成，**保留账本**交 Helper 死亡清理与下次启动续修")
            }
        }

        // 3. Stop the kernel: helper first (only it can signal a root-owned
        //    mihomo), then signal only our own user-mode kernel binary. A
        //    global `killall mihomo` would kill other clients' kernels too.
        _ = callHelperSync { helper, done in
            helper.stopMihomo(withReply: done)
        }
        terminateUserManagedKernels()

        // 4. 日志收尾（2026-11-17 审查）：app.log 已改为缓冲写（≤32 行或 0.5s
        //    定界 flush）。退出是落盘尾部日志的最后机会——「为什么一退出就坏」
        //    的排查恰恰依赖这几行。
        AppModel.flushAppLogNow()
    }

    /// Signal only mihomo processes whose executable is ClashHalo's own user
    /// kernel path. Root kernels are owned by the Helper and stopped via XPC.
    private static func terminateUserManagedKernels() {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/ps")
        p.arguments = ["-axww", "-o", "pid=,uid=,comm="]
        let out = Pipe()
        p.standardOutput = out; p.standardError = Pipe()
        guard (try? p.run()) != nil else { return }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        let text = String(data: data, encoding: .utf8) ?? ""
        let suffix = "/Library/Application Support/ClashHalo/bin/mihomo"
        for row in text.split(separator: "\n") {
            var rest = row.drop { $0 == " " }
            guard let pidEnd = rest.firstIndex(of: " "), let pid = Int32(rest[..<pidEnd]) else { continue }
            rest = rest[pidEnd...].drop { $0 == " " }
            guard let uidEnd = rest.firstIndex(of: " "), let uid = UInt32(rest[..<uidEnd]) else { continue }
            let comm = String(rest[uidEnd...].drop { $0 == " " })
            guard uid != 0, comm.hasSuffix(suffix) else { continue }
            kill(pid, SIGTERM)
        }
    }

    /// 限时的一次性特权调用。只有 Helper 明确应答成功才返回 true；
    /// 通信出错、超时与执行失败一律为 false，由调用方走本地兜底。
    @discardableResult
    private static func callHelperSync(
        timeout: TimeInterval = 2.0,
        _ body: (HelperProtocol, @escaping (Bool) -> Void) -> Void
    ) -> Bool {
        guard XPCManager.shared.checkStatus() == .enabled else { return false }
        let conn = NSXPCConnection(machServiceName: "com.clashhalo.helper", options: .privileged)
        conn.remoteObjectInterface = NSXPCInterface(with: HelperProtocol.self)
        conn.resume()
        defer { conn.invalidate() }
        let reply = SyncReply()
        guard let proxy = conn.remoteObjectProxyWithErrorHandler({ _ in reply.finish(false) }) as? HelperProtocol else {
            return false
        }
        body(proxy) { reply.finish($0) }
        return reply.wait(timeout: timeout)
    }

    private static let _cleanupOnce = DispatchSemaphore(value: 1)
}

// MARK: - ⌘W vs ⌘Q

/// 把主窗口的「关闭」改成「收起来」—— ⌘W 只关窗口，不退出应用。
///
/// AppKit 的 `performClose:`（⌘W、红灯按钮都走它）会问 delegate `windowShouldClose:`，
/// SwiftUI 默认答"关掉并销毁窗口"。配合 `applicationShouldTerminateAfterLastWindowClosed`
/// 就是"⌘W = 退出应用 + 拆内核"，对常驻菜单栏的代理客户端是错的行为。
///
/// 这里只在 `windowShouldClose` 里 `orderOut` 并返回 false，其余选择器全部转发给
/// SwiftUI 原来的 delegate（委派代理模式），所以 SwiftUI 自己的窗口管理不受影响。
/// 窗口实例因此保留：Dock 图标点击（`applicationShouldHandleReopen`）与菜单栏
/// 「打开主窗口」都能把它原样唤回，滚动位置、当前页签也都还在。
final class MainWindowCloseKeepsRunning: NSObject, NSWindowDelegate {
    weak var forward: NSWindowDelegate?

    override func responds(to aSelector: Selector!) -> Bool {
        if aSelector == #selector(NSWindowDelegate.windowShouldClose(_:)) { return true }
        return forward?.responds(to: aSelector) ?? super.responds(to: aSelector)
    }

    override func forwardingTarget(for aSelector: Selector!) -> Any? { forward }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        sender.orderOut(nil)
        // 前排轮询按这个 flag 决定是否降频（`isMainWindowVisible`）；`orderOut`
        // 不一定触发 SwiftUI 的 onDisappear，这里显式置假。
        MainActor.assumeIsolated { AppModel.shared.isMainWindowVisible = false }
        return false
    }
}

/// 把上面的代理挂到 SwiftUI 主窗口上（幂等，只挂一次）。
///
/// `NSWindow.delegate` 是 weak 的，所以代理由窗口的关联对象持有，避免被立刻释放。
struct MainWindowCloseGuard: NSViewRepresentable {
    private static var proxyKey: UInt8 = 0

    func makeNSView(context: Context) -> NSView {
        let probe = NSView(frame: .zero)
        // `makeNSView` 时视图还没进入窗口层级，取 window 要等下一轮 runloop。
        DispatchQueue.main.async {
            guard let window = probe.window else { return }
            window.titleVisibility = .hidden
            if window.delegate is MainWindowCloseKeepsRunning { return }
            let proxy = MainWindowCloseKeepsRunning()
            proxy.forward = window.delegate
            window.delegate = proxy
            objc_setAssociatedObject(window, &MainWindowCloseGuard.proxyKey, proxy, .OBJC_ASSOCIATION_RETAIN)
        }
        return probe
    }

    func updateNSView(_ nsView: NSView, context: Context) {}
}

// MARK: - App

/// Process entry. The same binary doubles as the MCP stdio bridge: when
/// launched with `--mcp-stdio` (by Claude Code / Claude Desktop / Cursor /
/// Cindy) it never starts AppKit — it just pipes stdin/stdout to the running
/// app's Unix socket. Normal launches fall through to SwiftUI.
@main
enum ClashHaloMain {
    static func main() {
        if CommandLine.arguments.contains("--mcp-stdio") {
            MCPStdioBridge.run()
        }
        ClashHaloApp.main()
    }
}

struct ClashHaloApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var appDelegate
    @StateObject private var model = AppModel.shared

    private static let pages: [(id: String, label: String)] = [
        ("dashboard", "仪表盘"), ("connections", "连接"), ("logs", "日志"),
        ("proxies", "代理节点"), ("rules", "规则"), ("subscriptions", "订阅"),
        ("config", "配置"), ("network", "网络"), ("map", "网络拓扑"), ("general", "设置")
    ]

    var body: some Scene {
        // Single-instance window: `WindowGroup` spawns a NEW window on every
        // openWindow(id:) call (it supports multiple windows), which piled up
        // duplicate windows from the menu-bar navigation. `Window` is a singleton
        // scene — openWindow(id:) fronts the existing one, or recreates it if closed.
        Window("ClashHalo", id: "main") {
            ContentView()
                .environmentObject(model)
                .tint(DS.Palette.accent)
                .frame(minWidth: 940, maxWidth: .infinity, minHeight: 620, maxHeight: .infinity)
                .onAppear { model.start() }
        }
        .defaultSize(width: 1180, height: 780)
        // Hidden title bar removes the redundant "ClashHalo" title band above
        // our custom PageToolbar while keeping native traffic-light controls.
        .windowStyle(.hiddenTitleBar)

        MenuBarExtra {
            MenuBarPanel()
                .environmentObject(model)
                .tint(DS.Palette.accent)
        } label: {
            Image(model.reachable ? "StatusBarConnected" : "StatusBarDisconnected")
        }
        .menuBarExtraStyle(.window)
        .commands {
            CommandMenu("ClashHalo") {
                Button("命令面板…") { model.commandPaletteVisible = true }
                    .keyboardShortcut("k", modifiers: .command)
                Divider()
                Button("切换系统代理") { model.toggleSystemProxy() }
                    .keyboardShortcut("p", modifiers: [.command, .option])
                Button("切换 TUN") { model.toggleTUN() }
                    .keyboardShortcut("t", modifiers: [.command, .option])
                Button("重载配置") { model.reloadActiveConfig() }
                    .keyboardShortcut("r", modifiers: [.command, .shift])
                Divider()
                ForEach(Array(Self.pages.enumerated()), id: \.offset) { index, page in
                    if index < 9 {
                        Button(page.label) { model.route = page.id }
                            .keyboardShortcut(KeyEquivalent(Character("\(index + 1)")), modifiers: .command)
                    }
                }
            }
        }
    }
}
