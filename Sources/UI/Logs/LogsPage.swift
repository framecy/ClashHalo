import SwiftUI
import AppKit

// MARK: - Logs

struct LogsPage: View {
    @EnvironmentObject var M: AppModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @StateObject private var VM = LogsViewModel()
    @State private var q = ""
    @State private var paused = false
    @State private var frozen: [Log] = []
    @State private var levelFilter = "ALL"
    @State private var autoScroll = true
    @State private var wrapLines = false

    var body: some View {
        let source = paused ? frozen : VM.logs
        let rows = source.filter { l in
            let levelOK = levelFilter == "ALL" || l.level.lowercased() == levelFilter.lowercased()
            let queryOK = q.isEmpty || l.text.localizedCaseInsensitiveContains(q)
            return levelOK && queryOK
        }
        VStack(spacing: 0) {
            // P2-3：手搓顶栏改为共享 PageToolbar —— 左侧级别分段器 + 搜索，
            // 右侧暂停/导出/行数，高度与分割线与其它页同一条契约。
            PageToolbar(leading: {
                // Client-side filter. Changing this must not write kernel
                // `log-level` or resubscribe; the kernel level is an advanced
                // setting with a much larger blast radius.
                DSSegmentedControl(selection: $levelFilter,
                                   choices: [DSChoice("全部", "ALL")] + AppModel.logLevelOptions
                                    .filter { $0.value != "silent" }
                                    .map { DSChoice($0.label, $0.value) })
                .frame(width: 360)
                .help("仅过滤当前页面显示，不修改内核 log-level。")

                HStack(spacing: DS.Spacing.s) {
                    Image(systemName: "magnifyingglass").foregroundColor(.secondary).font(.dsBody)
                    TextField("过滤日志内容…", text: $q)
                        .textFieldStyle(.plain)
                        .font(.dsBody)
                }
                .dsSearchFieldChrome(maxWidth: 220)
            }, actions: {
                Button { paused.toggle(); if paused { frozen = VM.logs } } label: {
                    Label(paused ? "继续" : "暂停", systemImage: paused ? "play.fill" : "pause.fill")
                }
                .dsButton()

                Button { autoScroll.toggle() } label: {
                    Label(autoScroll ? "自动滚动" : "手动定位", systemImage: autoScroll ? "arrow.down.to.line" : "hand.raised")
                }
                .dsButton(autoScroll ? .secondary : .prominent)

                Button { wrapLines.toggle() } label: {
                    Label(wrapLines ? "不换行" : "换行", systemImage: wrapLines ? "arrow.right.to.line" : "arrow.turn.down.right")
                }
                .dsButton()

                Button { copyLogs(rows) } label: { Label("复制", systemImage: "doc.on.doc") }
                    .dsButton()

                Button { VM.clear(); frozen = [] } label: { Label("清空", systemImage: "trash") }
                    .dsButton()

                Button { exportLogs(rows) } label: { Label("导出", systemImage: "square.and.arrow.up") }
                    .dsButton()

                HStack(spacing: DS.Spacing.s - 2) {
                    Circle().fill(paused ? Color.secondary : DS.Palette.accent).frame(width: 6, height: 6)
                    Text(VM.droppedCount > 0 ? "\(rows.count) 行 · 丢弃 \(VM.droppedCount)" : "\(rows.count) 行")
                        .font(.dsMono).foregroundColor(.secondary)
                }
            })
            // UI-6：不可达 ≠ 空态。内核没连上时给「重试」而不是让用户对着
            // 「等待日志流…」干等；loading（已订阅、日志还没到）与真空态分开。
            if !M.reachable {
                ContentUnavailable("内核未连接，无法订阅日志流", "doc.text.magnifyingglass") {
                    Task { await M.reconnect(); VM.start() }
                }
            } else if source.isEmpty {
                VStack(spacing: DS.Spacing.m) {
                    ProgressView().controlSize(.small)
                    Text(paused ? "暂停中，暂无日志" : "等待日志流…")
                        .font(.dsBody).foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if rows.isEmpty {
                ContentUnavailable("无匹配日志", "magnifyingglass")
            } else {
                ScrollViewReader { sp in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: DS.Spacing.xs / 2) {
                            ForEach(rows.reversed()) { l in
                                HStack(alignment: .top, spacing: DS.Spacing.s) {
                                    Text(l.time).font(.dsMono).foregroundColor(.secondary)
                                    Text(l.level.uppercased()).font(.dsBodyBold)
                                        .foregroundColor(logColor(l.level)).frame(width: 46, alignment: .leading)
                                    Text(highlighted(l.text)).font(.dsMono).textSelection(.enabled)
                                        .lineLimit(wrapLines ? nil : 1)
                                        .fixedSize(horizontal: false, vertical: wrapLines)
                                    Spacer(minLength: 0)
                                }
                                .padding(.horizontal, DS.Spacing.m)
                                .padding(.vertical, 1)
                                .id(l.id)
                                .contextMenu {
                                    Button("复制此行") {
                                        NSPasteboard.general.clearContents()
                                        NSPasteboard.general.setString("\(l.time) [\(l.level.uppercased())] \(l.text)", forType: .string)
                                    }
                                }
                            }
                        }.padding(.vertical, DS.Spacing.xs)
                    }
                    .onChange(of: VM.logs.count) {
                        // Newest-first: keep the latest line pinned to the top.
                        if !paused, autoScroll, let newest = rows.last {
                            withAnimation(DS.Motion.resolve(DS.Motion.micro, reduce: reduceMotion)) {
                                sp.scrollTo(newest.id, anchor: .top)
                            }
                        }
                    }
                }
            }
        }
        .onAppear {
            VM.start()
        }
        .onDisappear {
            VM.stop()
        }
        // UI-1：内核未就绪时打开本页，start() 的 reachable guard 直接返回，
        // 内核恢复后必须补一次 start，否则页面永久失联（start 内 guard 保留）。
        .onChange(of: M.reachable) { _, up in
            if up { VM.start() }
        }
    }

    private func exportLogs(_ rows: [Log]) {
        let text = rows.map { "\($0.time) [\($0.level.uppercased())] \($0.text)" }.joined(separator: "\n")
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "clashhalo-logs.txt"
        panel.allowedContentTypes = [.plainText]
        if panel.runModal() == .OK, let url = panel.url {
            // UI-7：写盘失败（权限/磁盘满/路径失效）不能吞掉再报成功。
            do {
                try text.write(to: url, atomically: true, encoding: .utf8)
                M.showToast("已导出 \(rows.count) 行日志", kind: .ok)
            } catch {
                M.showToast("导出失败：\(error.localizedDescription)", kind: .error)
            }
        }
    }

    private func copyLogs(_ rows: [Log]) {
        let text = rows.map { "\($0.time) [\($0.level.uppercased())] \($0.text)" }.joined(separator: "\n")
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        M.showToast("已复制 \(rows.count) 行日志", kind: .ok)
    }

    private func highlighted(_ text: String) -> AttributedString {
        let needle = q.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !needle.isEmpty else { return AttributedString(text) }
        var attr = AttributedString()
        var cursor = text.startIndex
        while let r = text.range(of: needle, options: .caseInsensitive,
                                 range: cursor..<text.endIndex) {
            attr.append(AttributedString(text[cursor..<r.lowerBound]))
            var hit = AttributedString(text[r])
            hit.backgroundColor = DS.Palette.warn.opacity(0.22)
            attr.append(hit)
            cursor = r.upperBound
        }
        attr.append(AttributedString(text[cursor...]))
        return attr
    }
    private func logColor(_ l: String) -> Color {
        switch l { case "warning": return DS.Palette.warn; case "error": return DS.Palette.error; case "debug": return .secondary; default: return DS.Palette.info }
    }
}

@MainActor final class LogsViewModel: ObservableObject {
    @Published var logs: [Log] = []
    @Published var droppedCount = 0

    private var logWS: WSHandle?
    private var logBuffer: [Log] = []
    private var logFlushTimer: Timer?
    private var logSeq = 0
    private let api = MihomoClient.shared
    private let M = AppModel.shared
    /// Subscribe at the lowest level so the page can filter client-side without
    /// rewriting the kernel's persisted `log-level`.
    private let streamLevel = "debug"

    /// 日志级别从 M.configs["log-level"] 读取，修改时写回内核
    var logLevel: String {
        (M.configs["log-level"] as? String) ?? "warning"
    }

    private static let logDF: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        return f
    }()

    func start() {
        guard api.reachable else { return }
        // UI-1：reachable 翻转会让 onChange 再调 start()；幂等守卫防止
        // 重复订阅与 flush Timer 泄漏（stop() 会把两者都清掉）。
        guard logFlushTimer == nil else { return }

        logs.removeAll()
        logBuffer.removeAll()
        droppedCount = 0

        // Subscribe to logs stream
        subscribeLogs()

        // Timer for flushing logs in batches (debounce)
        logFlushTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.flushLogs()
            }
        }
    }

    func stop() {
        logWS?.cancel()
        logWS = nil
        logFlushTimer?.invalidate()
        logFlushTimer = nil

        // Completely clear memory
        logs.removeAll(keepingCapacity: false)
        logBuffer.removeAll(keepingCapacity: false)
        droppedCount = 0
    }

    func clear() {
        logs.removeAll(keepingCapacity: false)
        logBuffer.removeAll(keepingCapacity: false)
        droppedCount = 0
    }

    func changeLogLevel(_ level: String) {
        guard level != logLevel else { return }

        logs.removeAll(keepingCapacity: true)
        logBuffer.removeAll(keepingCapacity: true)
        logWS?.cancel()

        // 写入内核持久化（log-level 是 load-time-only，需 patchPersistent）
        Task {
            // 返回值不在这里用：失败时事务已回滚并弹了错误 toast，而 logLevel
            // 仍读 M.configs 里的旧级别，下面照样要重订阅 —— 上面已经把列表
            // 清空、WS 取消了，不重订阅才会让界面看起来“日志坏了”。
            await M.patchPersistent(["log-level": level])
            subscribeLogs()
        }
    }

    private func subscribeLogs() {
        guard api.reachable else { return }
        logWS = api.stream("/logs?level=\(streamLevel)", type: LogTick.self) { [weak self] l in
            Task { @MainActor in
                self?.onLog(l)
            }
        }
    }

    private func onLog(_ l: LogTick) {
        logSeq += 1
        logBuffer.append(Log(id: logSeq, time: Self.logDF.string(from: Date()), level: l.type, text: l.payload))
    }

    private func flushLogs() {
        guard !logBuffer.isEmpty else { return }

        logs.append(contentsOf: logBuffer)
        logBuffer.removeAll(keepingCapacity: true)

        if logs.count > 300 {
            let dropped = logs.count - 300
            logs.removeFirst(dropped)
            droppedCount += dropped
        }
    }
}

