import SwiftUI
import ObjectiveC
import Darwin

// MARK: - App Delegate

final class AppDelegate: NSObject, NSApplicationDelegate {
    /// Boot the model here rather than from the main window's `.onAppear`: on a login-item
    /// launch SwiftUI does not create the window's content until it is ordered on screen,
    /// while the menu bar extra is live from the first frame and would act on a model that
    /// never loaded its profiles. `start()` is idempotent, so the `.onAppear` call is a backstop.
    func applicationDidFinishLaunching(_ notification: Notification) {
        MainActor.assumeIsolated { AppModel.shared.start() }
    }

    func applicationWillTerminate(_ notification: Notification) {
        AppDelegate.performCleanup()
    }

    /// ⌘W 只关窗口，⌘Q 才退出应用：关窗后代理、TUN 与菜单栏图标必须继续工作。
    /// 主窗口的关闭已被 `MainWindowCloseKeepsRunning` 拦成「收起来」，这里的 `false`
    /// 是兜底：任何意外销毁窗口的路径都不该把正在代理的进程带走。
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    /// With TUN up, hold the quit until the tunnel is down.
    ///
    /// An abrupt exit lets the Helper's client-death cleanup stop the root kernel before
    /// `performCleanup()` has disabled the system proxy and restored DNS, leaving DNS pinned
    /// to a dead resolver. `.terminateLater` keeps the app and its XPC connection alive until
    /// `reply(toApplicationShouldTerminate:)` is called.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard AppDelegate.shouldKeepTunnelAlive() else { return .terminateNow }
        AppDelegate.teardownAndQuit()
        return .terminateLater
    }

    /// One-shot reply for `.terminateLater`. A quit that never gets its reply leaves the
    /// app windowless and unquittable, so teardown and an 8 s timeout race; the first wins.
    /// Teardown runs off the main thread because `performCleanup()` blocks on XPC, and
    /// AppKit requires the reply on the main queue.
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
        // Never let a wedged teardown strand the quit (it normally takes ~1 s).
        // The Helper's client-death cleanup covers whatever is left undone.
        DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + 8) {
            DispatchQueue.main.async {
                if _quitReplyOnce.wait(timeout: .now()) == .success {
                    AppModel.appendAppLog("[退出] 拆除超过 8 秒仍未完成，已强制退出（剩余清理交 Helper 与下次启动）")
                    NSApp.reply(toApplicationShouldTerminate: true)
                }
            }
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        guard !flag else { return true }
        MainActor.assumeIsolated { AppModel.shared.activateApp() }
        return true
    }

    /// True when quitting has to wait for the tunnel teardown, i.e. TUN is on.
    @MainActor
    static func shouldKeepTunnelAlive() -> Bool {
        AppModel.shared.tunOn
    }

    /// Synchronous teardown, called from the app delegate and from signal handlers
    /// (SIGTERM/INT). Thread-safe and one-shot.
    ///
    /// The order matters: system proxy off first, so it never points at a dead kernel,
    /// then DNS, then the kernel. Every privileged step uses a fresh XPC connection, because
    /// the cached `XPCManager.shared.helper()` proxy can silently drop calls after long use.
    static func performCleanup() {
        guard _cleanupOnce.wait(timeout: .now()) == .success else { return }

        // Flush traffic history: save() is throttled to 5 s, so quitting would lose the last
        // batch. On the main thread it must run synchronously: a semaphore wait would block
        // the actor the Task needs. From the signal handler's queue, hop with a bounded wait.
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

        // Turn the system proxy off only if it points to our mixed-port. A co-resident
        // proxy client (e.g. Clash Verge Rev) may own it on another loopback port.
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
            // Helper 失败、不可达或漏掉离线网卡时由本地补清。
            if !EngineControl.clearSystemProxyLocalSync(port: ourProxyPort) {
                AppModel.appendAppLog("[退出] 系统代理未能完全关闭，交 Helper 与下次启动继续清理")
            }
        }

        // Restore system DNS for both owners (TUN's 198.18.x and the proxy's 127.0.0.1): neither
        // resolver answers once the kernel stops. 恢复失败或超时必须保留账本，由 Helper 的客户端
        // 死亡清理和下次启动的 reconcile / sweep 续修；清掉账本会让系统 DNS 一直钉在死地址上。
        // 限时 2s，退出不能挂住。先查 `isAnyActive()`：信号处理路径上并发运行时可能已不可用，
        // 无条件等待会让每次退出都白等满 2 秒。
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

        // Helper first: only it can signal a root-owned mihomo. Then signal only our own
        // user-mode kernel; a global `killall mihomo` would kill other clients' kernels.
        _ = callHelperSync { helper, done in
            helper.stopMihomo(withReply: done)
        }
        terminateUserManagedKernels()

        // app.log 是缓冲写，退出是落盘尾部日志的最后机会。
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

/// 把主窗口的「关闭」改成「收起来」：⌘W 只关窗口，不退出应用。
///
/// 只在 `windowShouldClose` 里 `orderOut` 并返回 false，其余选择器全部转发给
/// SwiftUI 原来的 delegate，所以 SwiftUI 自己的窗口管理不受影响。
final class MainWindowCloseKeepsRunning: NSObject, NSWindowDelegate {
    weak var forward: NSWindowDelegate?

    override func responds(to aSelector: Selector!) -> Bool {
        if aSelector == #selector(NSWindowDelegate.windowShouldClose(_:)) { return true }
        return forward?.responds(to: aSelector) ?? super.responds(to: aSelector)
    }

    override func forwardingTarget(for aSelector: Selector!) -> Any? { forward }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        sender.orderOut(nil)
        // 前台轮询按这个 flag 决定是否降频；`orderOut` 不一定触发 SwiftUI 的
        // onDisappear，必须显式置假。
        MainActor.assumeIsolated { AppModel.shared.isMainWindowVisible = false }
        return false
    }
}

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

/// Process entry. The same binary doubles as the MCP stdio bridge: with `--mcp-stdio`
/// it never starts AppKit and only pipes stdin/stdout to the running app's Unix socket.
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
        // `WindowGroup` would open a new window on every openWindow(id:) call;
        // `Window` is a singleton scene and fronts the existing one.
        Window("ClashHalo", id: "main") {
            ContentView()
                .environmentObject(model)
                .tint(DS.Palette.accent)
                .frame(minWidth: 940, maxWidth: .infinity, minHeight: 620, maxHeight: .infinity)
                .onAppear { model.start() }
        }
        .defaultSize(width: 1180, height: 780)
        // Hides the native title band while keeping the traffic-light controls.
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
