import SwiftUI
import AppKit

// MARK: - YAML syntax-highlighting editor with line numbers

/// 可复用的 YAML 编辑器（SwiftUI 布局行号列 + NSTextView 正文，不依赖 NSRulerView 槽位）：
/// - 等宽字体 + 语法高亮（键 / 注释 / 数字 / 布尔字面量 / 字符串，全部走 DS.Palette 令牌）
/// - 左侧行号列与正文滚动同步；Tab 键插入 2 空格，回车自动继承当前行缩进
/// - 关闭智能引号 / 智能破折号 / 自动文本替换，保证粘贴 YAML 不被 macOS 改坏
struct YAMLEditor: NSViewRepresentable {
    @Binding var text: String
    var placeholder: String = ""
    var isEditable: Bool = true
    var onChange: () -> Void = {}

    static let monoFont = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)

    func makeNSView(context: Context) -> NSView {
        let container = NSView()

        let scroll = NSScrollView()
        scroll.drawsBackground = false
        scroll.contentView.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = false
        scroll.autohidesScrollers = true
        scroll.borderType = .noBorder

        let tv = NSTextView(frame: .zero)
        tv.delegate = context.coordinator
        tv.isRichText = false
        tv.font = Self.monoFont
        tv.isAutomaticQuoteSubstitutionEnabled = false
        tv.isAutomaticDashSubstitutionEnabled = false
        tv.isAutomaticTextReplacementEnabled = false
        tv.isAutomaticSpellingCorrectionEnabled = false
        tv.smartInsertDeleteEnabled = false
        tv.allowsUndo = true
        tv.drawsBackground = false
        tv.textColor = NSColor.textColor
        tv.textContainerInset = NSSize(width: 10, height: 10)
        tv.isVerticallyResizable = true
        tv.isHorizontallyResizable = false
        tv.autoresizingMask = [.width]
        tv.textContainer?.widthTracksTextView = true

        scroll.documentView = tv

        let gutter = YAMLLineGutterView(textView: tv)
        gutter.translatesAutoresizingMaskIntoConstraints = false
        scroll.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(gutter)
        container.addSubview(scroll)

        NSLayoutConstraint.activate([
            gutter.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            gutter.topAnchor.constraint(equalTo: container.topAnchor),
            gutter.bottomAnchor.constraint(equalTo: container.bottomAnchor),
            gutter.widthAnchor.constraint(equalToConstant: 42),

            scroll.leadingAnchor.constraint(equalTo: gutter.trailingAnchor),
            scroll.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            scroll.topAnchor.constraint(equalTo: container.topAnchor),
            scroll.bottomAnchor.constraint(equalTo: container.bottomAnchor),
        ])

        scroll.contentView.postsBoundsChangedNotifications = true
        context.coordinator.observedClipView = scroll.contentView
        NotificationCenter.default.addObserver(
            context.coordinator,
            selector: #selector(Coordinator.boundsDidChange(_:)),
            name: NSView.boundsDidChangeNotification,
            object: scroll.contentView
        )

        context.coordinator.textView = tv
        context.coordinator.gutter = gutter
        tv.string = text
        context.coordinator.highlight()
        gutter.refresh()
        return container
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        guard let tv = context.coordinator.textView else { return }
        if tv.string != text {
            let sel = tv.selectedRange()
            tv.string = text
            let maxLen = (tv.string as NSString).length
            tv.setSelectedRange(NSRange(location: min(sel.location, maxLen), length: 0))
            context.coordinator.highlight()
            context.coordinator.gutter?.refresh()
        }
        if tv.isEditable != isEditable {
            tv.isEditable = isEditable
            tv.isSelectable = true
        }
        context.coordinator.gutter?.needsDisplay = true
    }

    static func dismantleNSView(_ nsView: NSView, coordinator: Coordinator) {
        if let clip = coordinator.observedClipView {
            NotificationCenter.default.removeObserver(coordinator, name: NSView.boundsDidChangeNotification, object: clip)
        }
        coordinator.highlightTimer?.invalidate()
    }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: YAMLEditor
        weak var textView: NSTextView?
        weak var gutter: YAMLLineGutterView?
        weak var observedClipView: NSClipView?
        var highlightTimer: Timer?

        init(_ p: YAMLEditor) { parent = p }

        deinit {
            NotificationCenter.default.removeObserver(self)
            highlightTimer?.invalidate()
        }

        @objc func boundsDidChange(_ note: Notification) {
            gutter?.needsDisplay = true
        }

        func textDidChange(_ notification: Notification) {
            guard let tv = textView else { return }
            parent.text = tv.string
            parent.onChange()
            gutter?.refresh()
            scheduleHighlight()
        }

        func textView(_ textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
            guard parent.isEditable else { return false }
            if commandSelector == #selector(NSResponder.insertTab(_:)) {
                textView.insertText("  ", replacementRange: textView.selectedRange())
                return true
            }
            if commandSelector == #selector(NSResponder.insertNewline(_:)) {
                let s = textView.string as NSString
                let loc = textView.selectedRange().location
                let lineRange = s.lineRange(for: NSRange(location: loc, length: 0))
                let line = s.substring(with: lineRange)
                let leading = line.prefix(while: { $0 == " " }).count
                let insertion = "\n" + String(repeating: " ", count: leading)
                textView.insertText(insertion, replacementRange: textView.selectedRange())
                return true
            }
            return false
        }

        private func scheduleHighlight() {
            highlightTimer?.invalidate()
            highlightTimer = Timer.scheduledTimer(withTimeInterval: 0.15, repeats: false) { [weak self] _ in
                self?.highlight()
            }
        }

        func highlight() {
            guard let tv = textView, let storage = tv.textStorage else { return }
            let full = tv.string as NSString
            let sel = tv.selectedRange()
            storage.beginEditing()
            let base = NSRange(location: 0, length: full.length)
            storage.addAttribute(.foregroundColor, value: NSColor.textColor, range: base)
            storage.addAttribute(.font, value: YAMLEditor.monoFont, range: base)
            highlightKeys(in: full, storage: storage)
            apply(#":\s*"[^"\n]*""#, NSColor(DS.Palette.download), full, storage)
            apply(#":\s*'[^'\n]*'"#, NSColor(DS.Palette.download), full, storage)
            apply(#":\s*-?[0-9]+(\.[0-9]+)?(\s|$|,|\])"#, NSColor(DS.Palette.warn), full, storage)
            apply(#"\b(true|false)\b"#, NSColor(DS.Palette.accent), full, storage)
            apply(#"#[^\n]*"#, NSColor.secondaryLabelColor, full, storage)
            storage.endEditing()
            tv.setSelectedRange(sel)
        }

        private func highlightKeys(in text: NSString, storage: NSTextStorage) {
            let keyColor = NSColor(DS.Palette.info)
            let str = text as String
            var lineStart = str.startIndex
            while lineStart < str.endIndex {
                let lineEnd = str[lineStart...].firstIndex(of: "\n") ?? str.endIndex
                let line = str[lineStart..<lineEnd]
                if let colon = Self.mappingKeyColon(in: line) {
                    let range = NSRange(
                        location: str.distance(from: str.startIndex, to: lineStart),
                        length: str.distance(from: lineStart, to: colon)
                    )
                    storage.addAttribute(.foregroundColor, value: keyColor, range: range)
                }
                if lineEnd == str.endIndex { break }
                lineStart = str.index(after: lineEnd)
            }
        }

        private static func mappingKeyColon(in line: Substring) -> String.Index? {
            var i = line.startIndex
            while i < line.endIndex && (line[i] == " " || line[i] == "\t") { i = line.index(after: i) }
            if i < line.endIndex && line[i] == "-" {
                i = line.index(after: i)
                if i < line.endIndex && line[i] == " " { i = line.index(after: i) }
            }
            if i < line.endIndex && (line[i] == "{" || line[i] == "[") { return nil }
            guard i < line.endIndex else { return nil }
            let first = line[i]
            if first == "#" || first == "[" || first == "{" || first == "?" { return nil }

            if first == "'" || first == "\"" {
                let q = first
                i = line.index(after: i)
                while i < line.endIndex {
                    if line[i] == q {
                        var next = line.index(after: i)
                        while next < line.endIndex && line[next] == " " { next = line.index(after: next) }
                        guard next < line.endIndex, line[next] == ":" else { return nil }
                        return next
                    }
                    i = line.index(after: i)
                }
                return nil
            }

            while i < line.endIndex {
                let ch = line[i]
                if ch == ":" {
                    let after = line.index(after: i)
                    guard after == line.endIndex else {
                        let n = line[after]
                        return (n == " " || n == "\t" || n == "[" || n == "{") ? i : nil
                    }
                    return i
                }
                if ch == "#" || ch == "[" || ch == "{" { return nil }
                i = line.index(after: i)
            }
            return nil
        }

        private func apply(_ pattern: String, _ color: NSColor, _ s: NSString, _ storage: NSTextStorage) {
            guard let re = try? NSRegularExpression(pattern: pattern) else { return }
            re.enumerateMatches(in: s as String, range: NSRange(location: 0, length: s.length)) { m, _, _ in
                if let r = m?.range { storage.addAttribute(.foregroundColor, value: color, range: r) }
            }
        }
    }
}

// MARK: - Synchronized line-number gutter

final class YAMLLineGutterView: NSView {
    private weak var tv: NSTextView?
    private let numberFont = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .regular)

    init(textView: NSTextView) {
        self.tv = textView
        super.init(frame: .zero)
    }

    required init(coder: NSCoder) { fatalError("init(coder:) not used") }

    func refresh() { needsDisplay = true }

    override func draw(_ dirtyRect: NSRect) {
        NSColor(DS.Palette.controlBg).setFill()
        bounds.fill()
        NSColor(DS.Palette.separator).setFill()
        NSRect(x: bounds.width - 1, y: 0, width: 1, height: bounds.height).fill()

        guard let tv = tv, let lm = tv.layoutManager, let tc = tv.textContainer,
              let clip = tv.enclosingScrollView?.contentView else { return }

        let ns = tv.string as NSString
        let lineHeight = lm.defaultLineHeight(for: YAMLEditor.monoFont)
        let docHeight = max(tv.frame.height, lm.usedRect(for: tc).height + tv.textContainerInset.height * 2)
        let originInTV = tv.convert(NSPoint.zero, from: clip).y

        var lineNo = 1
        var idx = 0
        let attrs: [NSAttributedString.Key: Any] = [
            .font: numberFont,
            .foregroundColor: NSColor.secondaryLabelColor
        ]
        while idx <= ns.length {
            let lr = ns.lineRange(for: NSRange(location: idx, length: 0))
            let gr = lm.glyphRange(forCharacterRange: NSRange(location: lr.location, length: min(1, lr.length)), actualCharacterRange: nil)
            let rect = lm.lineFragmentRect(forGlyphAt: gr.location, effectiveRange: nil)
            // rect.origin.y in lineFragment is relative to textContainer origin (0) for non-flipped layout manager
            let yFromContainerTop = rect.origin.y + tv.textContainerInset.height
            let yFromVisibleTop = yFromContainerTop - originInTV
            let yBottomUp = bounds.height - yFromVisibleTop - lineHeight + 1
            _ = docHeight
            if yBottomUp + lineHeight >= 0 && yBottomUp <= bounds.height {
                let s = NSAttributedString(string: "\(lineNo)", attributes: attrs)
                let x = max(4, bounds.width - s.size().width - 8)
                s.draw(at: NSPoint(x: x, y: yBottomUp))
            }
            lineNo += 1
            if lr.upperBound <= idx || lr.length == 0 { break }
            idx = lr.upperBound
        }
    }
}
