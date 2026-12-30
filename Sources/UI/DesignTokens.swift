import SwiftUI
import AppKit

// MARK: - Design Tokens
//
// Single source of truth for the ClashHalo design system. Spec: Docs/design.md

enum DS {

    // MARK: Colors

    enum Palette {
        static func dyn(_ name: String, light: NSColor, dark: NSColor) -> Color {
            Color(nsColor: NSColor(name: name, dynamicProvider: { appearance in
                appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? dark : light
            }))
        }

        // MARK: Brand

        static let accent = dyn("DS.accent", light: NSColor(srgbRed: 0x65 / 255.0, green: 0x42 / 255.0, blue: 0x8A / 255.0, alpha: 1), dark: NSColor(srgbRed: 0xB3 / 255.0, green: 0x96 / 255.0, blue: 0xE0 / 255.0, alpha: 1))

        static let accentSoft = dyn("DS.accentSoft", light: NSColor(srgbRed: 0x65 / 255.0, green: 0x42 / 255.0, blue: 0x8A / 255.0, alpha: 0.14), dark: NSColor(srgbRed: 0xB3 / 255.0, green: 0x96 / 255.0, blue: 0xE0 / 255.0, alpha: 0.20))

        static let accentStrong = dyn("DS.accentStrong", light: NSColor(srgbRed: 0x4A / 255.0, green: 0x2F / 255.0, blue: 0x6B / 255.0, alpha: 1), dark: NSColor(srgbRed: 0xC9 / 255.0, green: 0xB4 / 255.0, blue: 0xEE / 255.0, alpha: 1))

        // MARK: Surfaces — relative roles (canvas / chrome / sidebar / surface / inset / control)
        //
        // Invariant: sidebar and chrome are never brighter than canvas, and a surface
        // is always brighter than canvas. Docs/design.md §2.

        static let windowBg = dyn("DS.windowBg", light: NSColor(srgbRed: 0xF4 / 255.0, green: 0xF3 / 255.0, blue: 0xF0 / 255.0, alpha: 1), dark: NSColor(srgbRed: 0x19 / 255.0, green: 0x19 / 255.0, blue: 0x19 / 255.0, alpha: 1))

        static let sidebarBg = dyn("DS.sidebarBg", light: NSColor(srgbRed: 0xEA / 255.0, green: 0xE9 / 255.0, blue: 0xE4 / 255.0, alpha: 1), dark: NSColor(srgbRed: 0x13 / 255.0, green: 0x13 / 255.0, blue: 0x13 / 255.0, alpha: 1))

        /// Same fill as canvas, so there is no third bright band above the content.
        static let chromeBg = dyn("DS.chromeBg", light: NSColor(srgbRed: 0xF4 / 255.0, green: 0xF3 / 255.0, blue: 0xF0 / 255.0, alpha: 1), dark: NSColor(srgbRed: 0x19 / 255.0, green: 0x19 / 255.0, blue: 0x19 / 255.0, alpha: 1))

        /// Only for top-level surfaces or topology node glyphs, never for nested wells
        /// inside a card (use `insetBg`).
        static let surfaceBg = dyn("DS.surfaceBg", light: NSColor.white, dark: NSColor(srgbRed: 0x21 / 255.0, green: 0x21 / 255.0, blue: 0x21 / 255.0, alpha: 1))
        /// Back-compat alias. New code must use `surfaceBg` (design-audit enforces it outside this file).
        static let cardBg = surfaceBg

        /// Nested surface inside a card. Slightly darker than `surfaceBg` so nested rows
        /// never float white-on-white.
        static let insetBg = dyn("DS.insetBg", light: NSColor(srgbRed: 0xF6 / 255.0, green: 0xF5 / 255.0, blue: 0xF2 / 255.0, alpha: 1), dark: NSColor(srgbRed: 0x1B / 255.0, green: 0x1B / 255.0, blue: 0x1B / 255.0, alpha: 1))

        /// Input well: text fields, menu picker wells, segmented tracks. Recessed in Light but
        /// lifted above `surfaceBg` in Dark, so fields separate from dark cards.
        static let controlBg = dyn("DS.controlBg", light: NSColor(srgbRed: 0xEE / 255.0, green: 0xED / 255.0, blue: 0xE8 / 255.0, alpha: 1), dark: NSColor(srgbRed: 0x2D / 255.0, green: 0x2D / 255.0, blue: 0x2B / 255.0, alpha: 1))

        static let overlayBg = dyn("DS.overlayBg", light: NSColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.96), dark: NSColor(srgbRed: 0x2A / 255.0, green: 0x2A / 255.0, blue: 0x28 / 255.0, alpha: 0.96))
        static let ink = dyn("DS.ink", light: NSColor(srgbRed: 0x1F / 255.0, green: 0x1F / 255.0, blue: 0x1D / 255.0, alpha: 1), dark: NSColor(srgbRed: 0xF2 / 255.0, green: 0xF1 / 255.0, blue: 0xEC / 255.0, alpha: 1))
        static let onInk = dyn("DS.onInk", light: NSColor.white, dark: NSColor(srgbRed: 0x1F / 255.0, green: 0x1F / 255.0, blue: 0x1D / 255.0, alpha: 1))
        static let switchOff = dyn("DS.switchOff", light: NSColor(white: 0, alpha: 0.16), dark: NSColor(white: 1, alpha: 0.22))
        /// Fixed fill, never opacity-stacked, so the white thumb stays legible on white cards.
        static let switchOffDisabled = dyn("DS.switchOffDisabled", light: NSColor(white: 0, alpha: 0.28), dark: NSColor(white: 1, alpha: 0.28))
        static let neutralBadge = dyn("DS.neutralBadge", light: NSColor(white: 0, alpha: 0.09), dark: NSColor(white: 1, alpha: 0.12))
        static let selectionText = dyn("DS.selectionText", light: NSColor.white, dark: NSColor.white)
        static let selectionBadge = dyn("DS.selectionBadge", light: NSColor(white: 1, alpha: 0.22), dark: NSColor(white: 1, alpha: 0.22))
        /// Text on a `neutralBadge` or `accentSoft` fill. Plain `.secondary` on `neutralBadge`
        /// measures ~3.8:1, below WCAG 4.5:1.
        static let badgeText = dyn("DS.badgeText", light: NSColor(white: 0, alpha: 0.72), dark: NSColor(white: 1, alpha: 0.78))
        static let segSelected = dyn("DS.segSelected", light: NSColor.white, dark: NSColor(srgbRed: 0x3A / 255.0, green: 0x39 / 255.0, blue: 0x36 / 255.0, alpha: 1))

        // MARK: Status

        static let ok = dyn("DS.ok", light: NSColor(srgbRed: 0x28 / 255.0, green: 0xC8 / 255.0, blue: 0x40 / 255.0, alpha: 1), dark: NSColor(srgbRed: 0x32 / 255.0, green: 0xD7 / 255.0, blue: 0x4B / 255.0, alpha: 1))

        static let warn = dyn("DS.warn", light: NSColor(srgbRed: 0xE6 / 255.0, green: 0xA0 / 255.0, blue: 0x00 / 255.0, alpha: 1), dark: NSColor(srgbRed: 0xFF / 255.0, green: 0xD6 / 255.0, blue: 0x0A / 255.0, alpha: 1))

        static let error = dyn("DS.error", light: NSColor(srgbRed: 0xE0 / 255.0, green: 0x35 / 255.0, blue: 0x2B / 255.0, alpha: 1), dark: NSColor(srgbRed: 0xFF / 255.0, green: 0x45 / 255.0, blue: 0x3A / 255.0, alpha: 1))

        // Use these for text. The vivid status colors above are for dots, chart strokes
        // and fills; these variants clear WCAG 4.5:1 on white / card surfaces.
        static let okText = dyn("DS.okText", light: NSColor(srgbRed: 0x1B / 255.0, green: 0x7F / 255.0, blue: 0x2A / 255.0, alpha: 1), dark: NSColor(srgbRed: 0x4A / 255.0, green: 0xDE / 255.0, blue: 0x80 / 255.0, alpha: 1))
        static let warnText = dyn("DS.warnText", light: NSColor(srgbRed: 0x8A / 255.0, green: 0x5A / 255.0, blue: 0x00 / 255.0, alpha: 1), dark: NSColor(srgbRed: 0xFF / 255.0, green: 0xD6 / 255.0, blue: 0x0A / 255.0, alpha: 1))
        static let infoText = dyn("DS.infoText", light: NSColor(srgbRed: 0x00 / 255.0, green: 0x5F / 255.0, blue: 0xCC / 255.0, alpha: 1), dark: NSColor(srgbRed: 0x64 / 255.0, green: 0xD2 / 255.0, blue: 0xFF / 255.0, alpha: 1))
        static let downloadText = dyn("DS.downloadText", light: NSColor(srgbRed: 0x0B / 255.0, green: 0x6B / 255.0, blue: 0x45 / 255.0, alpha: 1), dark: NSColor(srgbRed: 0x30 / 255.0, green: 0xD1 / 255.0, blue: 0x98 / 255.0, alpha: 1))
        static let uploadText = dyn("DS.uploadText", light: NSColor(srgbRed: 0xB4 / 255.0, green: 0x23 / 255.0, blue: 0x18 / 255.0, alpha: 1), dark: NSColor(srgbRed: 0xFF / 255.0, green: 0x6B / 255.0, blue: 0x6B / 255.0, alpha: 1))
        static let errorText = dyn("DS.errorText", light: NSColor(srgbRed: 0xB4 / 255.0, green: 0x23 / 255.0, blue: 0x18 / 255.0, alpha: 1), dark: NSColor(srgbRed: 0xFF / 255.0, green: 0x6B / 255.0, blue: 0x6B / 255.0, alpha: 1))

        static let info = dyn("DS.info", light: NSColor(srgbRed: 0x00 / 255.0, green: 0x7A / 255.0, blue: 0xFF / 255.0, alpha: 1), dark: NSColor(srgbRed: 0x64 / 255.0, green: 0xD2 / 255.0, blue: 0xFF / 255.0, alpha: 1))

        static let upload = dyn("DS.upload", light: NSColor(srgbRed: 0xE0 / 255.0, green: 0x45 / 255.0, blue: 0x45 / 255.0, alpha: 1), dark: NSColor(srgbRed: 0xFF / 255.0, green: 0x6B / 255.0, blue: 0x6B / 255.0, alpha: 1))

        /// Data-viz color, independent of the brand accent so charts stay readable
        /// when the product theme changes.
        static let download = dyn("DS.download", light: NSColor(srgbRed: 0x16 / 255.0, green: 0xB3 / 255.0, blue: 0x72 / 255.0, alpha: 1), dark: NSColor(srgbRed: 0x30 / 255.0, green: 0xD1 / 255.0, blue: 0x98 / 255.0, alpha: 1))

        // MARK: Network role colors (拓扑)

        static let rolePhysical = dyn("DS.rolePhysical", light: NSColor(srgbRed: 0x00 / 255.0, green: 0x7A / 255.0, blue: 0xFF / 255.0, alpha: 1), dark: NSColor(srgbRed: 0x5A / 255.0, green: 0xC8 / 255.0, blue: 0xFA / 255.0, alpha: 1))

        static let roleTailscale = dyn("DS.roleTailscale", light: NSColor(srgbRed: 0x0A / 255.0, green: 0x84 / 255.0, blue: 0xFF / 255.0, alpha: 1), dark: NSColor(srgbRed: 0x64 / 255.0, green: 0xD2 / 255.0, blue: 0xFF / 255.0, alpha: 1))

        static let roleZerotier = dyn("DS.roleZerotier", light: NSColor(srgbRed: 0xF5 / 255.0, green: 0x8B / 255.0, blue: 0x00 / 255.0, alpha: 1), dark: NSColor(srgbRed: 0xFF / 255.0, green: 0x9F / 255.0, blue: 0x0A / 255.0, alpha: 1))

        static let roleOray = dyn("DS.roleOray", light: NSColor(srgbRed: 0xAF / 255.0, green: 0x52 / 255.0, blue: 0xDE / 255.0, alpha: 1), dark: NSColor(srgbRed: 0xBF / 255.0, green: 0x5A / 255.0, blue: 0xF2 / 255.0, alpha: 1))

        static let roleOther = dyn("DS.roleOther", light: NSColor(srgbRed: 0x8E / 255.0, green: 0x8E / 255.0, blue: 0x93 / 255.0, alpha: 1), dark: NSColor(srgbRed: 0x98 / 255.0, green: 0x98 / 255.0, blue: 0x9D / 255.0, alpha: 1))

        /// Use these for text. The graphic colors (`accent`, `info`, `roleZerotier`, …) fail
        /// 4.5:1 when used as text on a 14% tint of themselves.
        static let accentText = dyn("DS.accentText", light: NSColor(srgbRed: 0x5B / 255.0, green: 0x3A / 255.0, blue: 0x7D / 255.0, alpha: 1), dark: NSColor(srgbRed: 0xC9 / 255.0, green: 0xB4 / 255.0, blue: 0xEE / 255.0, alpha: 1))
        static let rolePhysicalText = infoText
        static let roleTailscaleText = infoText
        static let roleZerotierText = dyn("DS.roleZerotierText", light: NSColor(srgbRed: 0x9A / 255.0, green: 0x4E / 255.0, blue: 0x00 / 255.0, alpha: 1), dark: NSColor(srgbRed: 0xFF / 255.0, green: 0x9F / 255.0, blue: 0x0A / 255.0, alpha: 1))
        static let roleOrayText = dyn("DS.roleOrayText", light: NSColor(srgbRed: 0x7D / 255.0, green: 0x2C / 255.0, blue: 0xB5 / 255.0, alpha: 1), dark: NSColor(srgbRed: 0xD8 / 255.0, green: 0x84 / 255.0, blue: 0xFF / 255.0, alpha: 1))

        // MARK: Neutrals

        static let track     = Color.primary.opacity(0.06)
        static let fillFaint = Color.primary.opacity(0.04)
        static let fill      = Color.primary.opacity(0.07)
        static let hairline  = Color.primary.opacity(0.08)
        /// Deliberately soft: structure comes from shadow and surface lift as much as stroke.
        static let border = dyn("DS.border", light: NSColor(srgbRed: 0, green: 0, blue: 0, alpha: 0.06), dark: NSColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.10))
        static let controlBorder = dyn("DS.controlBorder", light: NSColor(srgbRed: 0, green: 0, blue: 0, alpha: 0.11), dark: NSColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.14))
        static let separator = dyn("DS.separator", light: NSColor(srgbRed: 0, green: 0, blue: 0, alpha: 0.05), dark: NSColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.08))

        static let cardShadow = dyn("DS.cardShadow", light: NSColor(srgbRed: 0x1F / 255.0, green: 0x1C / 255.0, blue: 0x17 / 255.0, alpha: 0.05), dark: NSColor(srgbRed: 0, green: 0, blue: 0, alpha: 0))

        static let cardShadowContact = dyn("DS.cardShadowContact", light: NSColor(srgbRed: 0, green: 0, blue: 0, alpha: 0.04), dark: NSColor(srgbRed: 0, green: 0, blue: 0, alpha: 0))

        /// Must be visible in both themes: Dark needs a real drop shadow because
        /// `cardShadow` is transparent there.
        static let overlayShadow = dyn("DS.overlayShadow", light: NSColor(white: 0, alpha: 0.12), dark: NSColor(white: 0, alpha: 0.45))

        static let overlayBorder = dyn("DS.overlayBorder", light: NSColor(white: 0, alpha: 0.12), dark: NSColor(white: 1, alpha: 0.18))
    }

    // MARK: Spacing — 8pt grid

    enum Spacing {
        static let xs:   CGFloat = 4
        static let s:    CGFloat = 8
        static let m:    CGFloat = 12
        static let l:    CGFloat = 16
        static let xl:   CGFloat = 20
        static let xxl:  CGFloat = 24
        static let xxxl: CGFloat = 32
    }

    // MARK: Corner radius

    enum Radius {
        static let chip:    CGFloat = 6
        static let control: CGFloat = 6
        static let bar:     CGFloat = 3
        static let card:    CGFloat = 10
        static let panel:   CGFloat = 12
    }

    // MARK: Motion
    // Spec: Docs/design.md §10. Deliberately no route / segmented tokens:
    // those stay system-default with no custom spring or large transitions.

    enum Motion {
        static let press = Animation.easeOut(duration: 0.12)
        static let toast = Animation.spring(duration: 0.3)
        static let micro = Animation.easeInOut(duration: 0.18)
        static let hover = Animation.easeOut(duration: 0.12)
        static let numeric = Animation.easeOut(duration: 0.16)
        static let chart = Animation.easeInOut(duration: 0.24)
        /// Data-driven topology flow; disabled when there is no real traffic.
        static let flow = Animation.linear(duration: 0.8)
        static let toastHold: TimeInterval = 2.4

        /// Returns `nil` (no animation) when the user has asked for reduced motion.
        /// Use at call sites via `.animation(DS.Motion.resolve(.toast, reduce: x), …)`.
        static func resolve(_ animation: Animation?, reduce: Bool) -> Animation? {
            reduce ? nil : animation
        }
    }

    // MARK: Progress

    enum Progress {
        static let miniScale: CGFloat = 0.7
    }

    // MARK: Icon sizes

    enum Icon {
        static let sm:   CGFloat = 14
        static let md:   CGFloat = 16
        static let lg:   CGFloat = 20
        static let xl:   CGFloat = 28
        static let hero: CGFloat = 48

        static func font(_ size: CGFloat, weight: Font.Weight = .regular) -> Font {
            .system(size: size, weight: weight)
        }
    }

    // MARK: Layout constants

    enum Layout {
        static let fieldTrailing: CGFloat = 160
        static let controlHeight: CGFloat = 32
        /// Shared by sidebar header and content toolbars so the bottom Divider stays aligned
        /// across columns.
        static let chromeHeight: CGFloat = Spacing.m + controlHeight + Spacing.m
        static let pageContentInset: CGFloat = Spacing.xl
        static let contentTopInset: CGFloat = Spacing.l
        static let contentBottomInset: CGFloat = Spacing.xl
        static let sidebarStatusRowHeight: CGFloat = 36
        static let statHeight:    CGFloat = 64
        static let cardRow:       CGFloat = 208
        static let profileCardMinHeight: CGFloat = 148
        static let sidebarMin:    CGFloat = 212
        static let sidebarIdeal:  CGFloat = 236
        static let sidebarMax:    CGFloat = 280
        static let sidebarRowVInset: CGFloat = Spacing.s
        static let navRowSpacing: CGFloat = 2
        static let sidebarSectionTop: CGFloat = Spacing.m
        static let menuBarPanelMaxHeight: CGFloat = 560
    }

    // MARK: Shapes

    enum Shape {
        static func chip(_ r: CGFloat = Radius.chip) -> RoundedRectangle {
            RoundedRectangle(cornerRadius: r, style: .continuous)
        }
        static func control(_ r: CGFloat = Radius.control) -> RoundedRectangle {
            RoundedRectangle(cornerRadius: r, style: .continuous)
        }
        static func card(_ r: CGFloat = Radius.card) -> RoundedRectangle {
            RoundedRectangle(cornerRadius: r, style: .continuous)
        }
        static func panel(_ r: CGFloat = Radius.panel) -> RoundedRectangle {
            RoundedRectangle(cornerRadius: r, style: .continuous)
        }
    }
}

// MARK: - Type scale

extension Color {
    /// The system selection row background does not invert explicitly colored text. Wrap any
    /// custom `foregroundColor` inside a selectable row with this so the text turns white
    /// when selected.
    func dsSelectable(_ selected: Bool) -> Color {
        selected ? DS.Palette.selectionText : self
    }
}

extension Font {
    static let dsPageTitle    = Font.system(size: 20, weight: .semibold)
    static let dsSection      = Font.system(size: 17, weight: .semibold)
    static let dsLabel        = Font.system(size: 13)
    static let dsCardLabel    = Font.system(size: 13, weight: .semibold)
    static let dsLabelBold    = Font.system(size: 13, weight: .bold)
    static let dsBody         = Font.system(size: 12)
    static let dsBodyMedium   = Font.system(size: 12, weight: .medium)
    static let dsBodySemibold = Font.system(size: 12, weight: .semibold)
    static let dsBodyBold     = Font.system(size: 12, weight: .bold)
    static let dsMono         = Font.system(size: 12, design: .monospaced)
    static let dsMonoBold     = Font.system(size: 12, weight: .bold, design: .monospaced)
    static let dsStatValue    = Font.system(size: 22, weight: .semibold)
    static let dsCaption      = Font.system(size: 11)
}

// MARK: - Controls

struct DSChoice<Value: Hashable>: Identifiable {
    let value: Value
    let title: String
    let systemImage: String?

    init(_ title: String, _ value: Value, systemImage: String? = nil) {
        self.value = value
        self.title = title
        self.systemImage = systemImage
    }

    var id: Value { value }
}

/// AppKit's segmented picker is deliberately not used: its bezel varies between
/// 24, 28 and 33pt across control sizes.
struct DSSegmentedControl<Value: Hashable>: View {
    @Binding var selection: Value
    let choices: [DSChoice<Value>]
    /// `.disabled()` only blocks hits; it does not dim custom `.plain` chrome.
    @Environment(\.isEnabled) private var isEnabled

    private let capsuleInset: CGFloat = 2

    var body: some View {
        Group {
        if choices.isEmpty {
            Text("暂无选项")
                .font(.dsCaption)
                .foregroundColor(.secondary)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
        HStack(spacing: 0) {
            ForEach(choices) { choice in
                let selected = selection == choice.value
                Button { if isEnabled { selection = choice.value } } label: {
                    HStack(spacing: DS.Spacing.xs) {
                        if let image = choice.systemImage {
                            Image(systemName: image)
                                .font(DS.Icon.font(DS.Icon.md, weight: .medium))
                                .symbolRenderingMode(.monochrome)
                        }
                        if !choice.title.isEmpty {
                            Text(choice.title)
                                .font(.dsBodyMedium)
                                .lineLimit(1)
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
                    .foregroundStyle(selected ? Color.primary : Color.primary.opacity(0.78))
                    .background(
                        DS.Shape.control()
                            .fill(selected ? DS.Palette.segSelected : Color.clear)
                            .shadow(color: selected ? Color.black.opacity(0.07) : Color.clear, radius: 2, x: 0, y: 1)
                    )
                    .contentShape(DS.Shape.control())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(selected ? .isSelected : [])
                .accessibilityLabel(choice.title.isEmpty ? (choice.systemImage ?? "") : choice.title)
            }
        }
        }
        }
        .padding(capsuleInset)
        .frame(height: DS.Layout.controlHeight)
        .background(DS.Shape.control().fill(DS.Palette.controlBg))
        .overlay(DS.Shape.control().stroke(DS.Palette.controlBorder, lineWidth: 1))
        .clipShape(DS.Shape.control())
        .opacity(isEnabled ? 1 : 0.45)
        .accessibilityElement(children: .contain)
    }
}

struct SettingsModifiedIndicator: View {
    var label: String = ""
    var isEnabled: Bool = true
    let isModified: Bool
    let onReset: () -> Void

    var body: some View {
        if isModified {
            HStack(spacing: DS.Spacing.xs) {
                Text("已修改")
                    .font(.dsCaption)
                    .foregroundColor(DS.Palette.infoText)
                    .padding(.horizontal, DS.Spacing.xs)
                    .padding(.vertical, 1)
                    .background(Capsule().fill(DS.Palette.info.opacity(0.12)))
                Button(action: onReset) {
                    Image(systemName: "arrow.counterclockwise")
                        .font(.dsCaption)
                }
                .buttonStyle(.borderless)
                .foregroundColor(DS.Palette.accent)
                .disabled(!isEnabled)
                .help(label.isEmpty ? "恢复默认值" : "将「\(label)」恢复为默认值")
                .accessibilityLabel(label.isEmpty ? "恢复默认值" : "恢复\(label)的默认值")
                .accessibilityHint("将此设置恢复为默认配置值")
            }
        }
    }
}

/// 紧凑开关（32×18pt）。不用系统 `Toggle(.switch)`：`NSSwitch` 固有尺寸是 54×24pt，
/// `controlSize` 对它无效，在侧栏 footer 里会高出整行文字。
///
/// 状态由调用方持有（非乐观 UI）：点击后等真实状态回来才动。
struct DSCompactSwitch: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let isOn: Bool
    /// nil = monochrome `ink` track with an `onInk` thumb (a white thumb would blend into the
    /// white Dark track). Semantic switches pass `ok` (Proxy) or `accent` (TUN) and get a
    /// white thumb.
    var onColor: Color? = nil
    var isEnabled: Bool = true
    var accessibilityText: String = ""
    let action: () -> Void

    private let width: CGFloat = 32
    private let height: CGFloat = 18
    private let inset: CGFloat = 2

    private var trackColor: Color {
        if !isEnabled { return isOn ? (onColor ?? DS.Palette.ink).opacity(0.4) : DS.Palette.switchOffDisabled }
        return isOn ? (onColor ?? DS.Palette.ink) : DS.Palette.switchOff
    }

    private var thumbColor: Color {
        (isOn && onColor == nil) ? DS.Palette.onInk : Color.white
    }

    var body: some View {
        Button(action: action) {
            ZStack(alignment: isOn ? .trailing : .leading) {
                // Dim only the track when disabled: dimming the whole ZStack makes the
                // thumb translucent and the switch position unreadable in Light mode.
                Capsule(style: .continuous)
                    .fill(trackColor)
                Circle()
                    .fill(thumbColor)
                    .shadow(color: Color.black.opacity(0.18), radius: 1, x: 0, y: 0.5)
                    .frame(width: height - inset * 2, height: height - inset * 2)
                    .padding(inset)
            }
            .frame(width: width, height: height)
            .animation(DS.Motion.resolve(DS.Motion.micro, reduce: reduceMotion), value: isOn)
            .contentShape(Capsule(style: .continuous))
        }
        .buttonStyle(.plain)
        .disabled(!isEnabled)
        .accessibilityElement()
        .accessibilityLabel(accessibilityText)
        .accessibilityValue(isOn ? "已开启" : "已关闭")
        .accessibilityAddTraits(.isToggle)
        .help(accessibilityText.isEmpty ? "" : (isOn ? "\(accessibilityText)：已开启" : "\(accessibilityText)：已关闭"))
    }
}

struct SettingsSwitchRow<LabelExtra: View>: View {
    let label: String
    let isOn: Bool
    var isEnabled: Bool = true
    var onColor: Color? = nil
    var accessibilityText: String = ""
    @ViewBuilder var labelExtra: () -> LabelExtra
    let action: () -> Void

    var body: some View {
        HStack(alignment: .center, spacing: DS.Spacing.s) {
            HStack(spacing: DS.Spacing.xs) {
                Text(label).font(.dsBody).lineLimit(1)
                labelExtra()
            }
            Spacer(minLength: DS.Spacing.s)
            DSCompactSwitch(isOn: isOn, onColor: onColor, isEnabled: isEnabled,
                            accessibilityText: accessibilityText.isEmpty ? label : accessibilityText, action: action)
        }
        .frame(maxWidth: .infinity, minHeight: DS.Layout.controlHeight, alignment: .center)
    }
}

extension SettingsSwitchRow where LabelExtra == EmptyView {
    init(_ label: String, isOn: Bool, isEnabled: Bool = true, onColor: Color? = nil,
         accessibilityText: String = "", action: @escaping () -> Void) {
        self.init(label: label, isOn: isOn, isEnabled: isEnabled, onColor: onColor,
                  accessibilityText: accessibilityText, labelExtra: { EmptyView() }, action: action)
    }
}

struct DSSearchField: View {
    let placeholder: String
    @Binding var text: String
    var maxWidth: CGFloat? = 280
    var focus: FocusState<Bool>.Binding? = nil

    init(_ placeholder: String, text: Binding<String>, maxWidth: CGFloat? = 280,
         focus: FocusState<Bool>.Binding? = nil) {
        self.placeholder = placeholder
        self._text = text
        self.maxWidth = maxWidth
        self.focus = focus
    }

    var body: some View {
        HStack(spacing: DS.Spacing.s) {
            Image(systemName: "magnifyingglass")
                .font(.dsBody)
                .foregroundColor(.secondary)
            if let focus {
                TextField(placeholder, text: $text)
                    .textFieldStyle(.plain)
                    .font(.dsBody)
                    .focused(focus)
            } else {
                TextField(placeholder, text: $text)
                    .textFieldStyle(.plain)
                    .font(.dsBody)
            }
            if !text.isEmpty {
                Button { text = "" } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.dsCaption)
                        .foregroundColor(.secondary)
                }
                .buttonStyle(.borderless)
                .accessibilityLabel("清空搜索")
            }
        }
        .dsSearchFieldChrome(maxWidth: maxWidth)
        .accessibilityLabel(placeholder)
    }
}

struct DSMenuPicker<Value: Hashable>: View {
    @Binding var selection: Value
    let choices: [DSChoice<Value>]
    var accessibilityLabel: String = ""
    /// `.disabled()` does not dim `.plain` chrome.
    @Environment(\.isEnabled) private var isEnabled
    @State private var isPresented = false

    private var current: DSChoice<Value>? {
        if let match = choices.first(where: { $0.value == selection }) { return match }
        // Show an out-of-list raw value (e.g. stale target) rather than "—".
        if let text = selection as? String, !text.isEmpty {
            return DSChoice(text, selection)
        }
        return nil
    }

    var body: some View {
        Button { isPresented = true } label: {
            HStack(spacing: DS.Spacing.s) {
                if let image = current?.systemImage {
                    Image(systemName: image)
                }
                Text(current?.title ?? "—")
                    .lineLimit(1)
                Spacer(minLength: DS.Spacing.s)
                Image(systemName: "chevron.up.chevron.down")
                    .font(.dsCaption)
                    .foregroundColor(.secondary)
            }
            .font(.dsBody)
            .padding(.horizontal, DS.Spacing.s)
            .frame(height: DS.Layout.controlHeight, alignment: .center)
            .background(DS.Shape.control().fill(DS.Palette.controlBg))
            .overlay(DS.Shape.control().stroke(DS.Palette.controlBorder, lineWidth: 1))
            .contentShape(DS.Shape.control())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(accessibilityLabel.isEmpty ? (current?.title ?? "选择") : accessibilityLabel)
        .accessibilityValue(current?.title ?? "未选择")
        .accessibilityHint(choices.isEmpty ? "暂无选项" : "点击展开选项列表")
        .accessibilityAddTraits(.isButton)
        .disabled(choices.isEmpty || !isEnabled)
        .opacity(isEnabled ? 1 : 0.45)
        .popover(isPresented: $isPresented, arrowEdge: .bottom) {
            Group {
                if choices.isEmpty {
                    Text("暂无选项").font(.dsBody).foregroundColor(.secondary)
                        .frame(maxWidth: .infinity, minHeight: 80)
                } else {
                    ScrollView {
                        VStack(alignment: .leading, spacing: DS.Spacing.xs) {
                            ForEach(Array(choices.enumerated()), id: \.offset) { _, choice in
                                Button {
                                    selection = choice.value
                                    isPresented = false
                                } label: {
                                    HStack(spacing: DS.Spacing.s) {
                                        if let image = choice.systemImage {
                                            Image(systemName: image)
                                                .frame(width: DS.Icon.sm)
                                        }
                                        Text(choice.title)
                                            .lineLimit(1)
                                        Spacer(minLength: DS.Spacing.s)
                                        if choice.value == selection {
                                            Image(systemName: "checkmark")
                                                .foregroundColor(DS.Palette.accent)
                                        }
                                }
                                    .font(.dsBody)
                                    .foregroundColor(.primary)
                                    .padding(.horizontal, DS.Spacing.s)
                                    .frame(height: DS.Layout.controlHeight, alignment: .leading)
                                    .contentShape(DS.Shape.control())
                                }
                                .buttonStyle(.plain)
                            }
                        }
                        .padding(DS.Spacing.s)
                    }
                }
            }
            .frame(minWidth: 180, maxWidth: 320, maxHeight: choices.isEmpty ? 80 : 200)
            .background(DS.Palette.overlayBg)
        }
    }
}

enum DSButtonVariant {
    case secondary
    case prominent
    case warning
    case destructive
    case plain
}

/// The default `Label` layout on macOS can leave the title optically off-center
/// inside a fixed 32pt chrome.
private struct DSButtonLabelStyle: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: DS.Spacing.xs) {
            configuration.icon
                .font(DS.Icon.font(DS.Icon.sm, weight: .medium))
                .frame(width: DS.Icon.md, height: DS.Icon.md, alignment: .center)
                .symbolRenderingMode(.monochrome)
            configuration.title
                .lineLimit(1)
        }
    }
}

struct DSButtonStyle: ButtonStyle {
    let variant: DSButtonVariant
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme

    init(_ variant: DSButtonVariant = .secondary) {
        self.variant = variant
    }

    private var foreground: Color {
        switch variant {
        case .secondary: return .primary
        case .prominent: return DS.Palette.onInk
        case .destructive: return .white
        case .warning: return DS.Palette.warnText
        case .plain: return DS.Palette.accentStrong
        }
    }

    private var strokeColor: Color {
        return stroke
    }

    private var fill: Color {
        switch variant {
        case .secondary: return DS.Palette.surfaceBg
        case .prominent: return DS.Palette.ink
        case .warning: return DS.Palette.warn.opacity(0.22)
        case .destructive: return DS.Palette.error
        case .plain: return .clear
        }
    }

    private var stroke: Color {
        switch variant {
        case .secondary: return DS.Palette.controlBorder
        case .prominent: return DS.Palette.ink.opacity(0.12)
        case .destructive: return DS.Palette.controlBorder
        case .warning: return DS.Palette.warn.opacity(0.55)
        default: return .clear
        }
    }

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .labelStyle(DSButtonLabelStyle())
            .font(.dsBodyMedium)
            .lineLimit(1)
            .foregroundStyle(foreground)
            .padding(.horizontal, DS.Spacing.m)
            .frame(height: DS.Layout.controlHeight, alignment: .center)
            .fixedSize(horizontal: true, vertical: false)
            .background(DS.Shape.control().fill(fill))
            // strokeBorder, not stroke(): clipShape would clip half of the 1pt line.
            .overlay(DS.Shape.control().strokeBorder(strokeColor, lineWidth: 1))
            .clipShape(DS.Shape.control())
            .contentShape(DS.Shape.control())
            .opacity(isEnabled ? 1 : 0.45)
            .scaleEffect(configuration.isPressed && !reduceMotion ? 0.98 : 1)
            .animation(DS.Motion.resolve(DS.Motion.press, reduce: reduceMotion), value: configuration.isPressed)
    }
}

// MARK: - Input Styles

struct DSTextFieldStyle: TextFieldStyle {
    func _body(configuration: TextField<Self._Label>) -> some View {
        configuration
            .textFieldStyle(.plain)
            .font(.dsBody)
            .padding(.horizontal, DS.Spacing.s)
            .frame(height: DS.Layout.controlHeight)
        .background(DS.Palette.controlBg)
            .clipShape(DS.Shape.control())
        .overlay(DS.Shape.control().stroke(DS.Palette.controlBorder, lineWidth: 1))
    }
}

/// `.disabled()` does not dim plain-style text fields.
private struct DSInputDisabledDim: ViewModifier {
    @Environment(\.isEnabled) private var isEnabled
    func body(content: Content) -> some View {
        content.opacity(isEnabled ? 1 : 0.45)
    }
}

extension View {
    func inputStyle() -> some View {
        self.textFieldStyle(DSTextFieldStyle())
            .modifier(DSInputDisabledDim())
    }

    @ViewBuilder
    func dsMiniProgress() -> some View {
        ProgressView()
            .controlSize(.mini)
            .scaleEffect(DS.Progress.miniScale)
    }

    func dsSearchFieldChrome(maxWidth: CGFloat? = 280) -> some View {
        self
            .padding(.horizontal, DS.Spacing.s)
            .frame(height: DS.Layout.controlHeight)
            .frame(maxWidth: maxWidth)
            .background(DS.Shape.control().fill(DS.Palette.controlBg))
            .overlay(DS.Shape.control().stroke(DS.Palette.controlBorder, lineWidth: 1))
    }

    /// Native Picker chrome is not dimensionally stable.
    @available(*, deprecated, message: "Use DSMenuPicker")
    func dsMenuControl() -> some View { self.frame(height: DS.Layout.controlHeight) }

    /// Native Picker chrome is not dimensionally stable.
    @available(*, deprecated, message: "Use DSSegmentedControl")
    func dsActionControl() -> some View { self.frame(height: DS.Layout.controlHeight) }

    func dsButton(_ variant: DSButtonVariant = .secondary) -> some View {
        self.buttonStyle(DSButtonStyle(variant))
    }

    /// Toolbar alias for segmented/menu controls. Buttons must use `dsButton()`.
    func dsToolbarControl() -> some View {
        self.frame(height: DS.Layout.controlHeight)
    }

    func dsCardChrome(radius: CGFloat = DS.Radius.card) -> some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        return self
            .background(shape.fill(DS.Palette.surfaceBg))
            .overlay(shape.stroke(DS.Palette.border, lineWidth: 1))
            .shadow(color: DS.Palette.cardShadowContact, radius: 2, x: 0, y: 1)
            .shadow(color: DS.Palette.cardShadow, radius: 16, x: 0, y: 6)
    }

    /// Nested inset surface inside a top-level card. For floating popovers / hover
    /// tooltips use `dsOverlayChrome()` instead.
    func dsInsetChrome(radius: CGFloat = DS.Radius.control) -> some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        return self
            .background(shape.fill(DS.Palette.insetBg))
            .overlay(shape.stroke(DS.Palette.border, lineWidth: 1))
    }

    /// Back-compat alias of `dsInsetChrome`. Prefer `dsInsetChrome` in new code.
    func dsControlChrome(radius: CGFloat = DS.Radius.control) -> some View {
        dsInsetChrome(radius: radius)
    }

    func dsOverlayChrome(radius: CGFloat = DS.Radius.control) -> some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        return self
            .background(shape.fill(DS.Palette.overlayBg))
            .overlay(shape.strokeBorder(DS.Palette.overlayBorder, lineWidth: 1))
            .clipShape(shape)
            .shadow(color: DS.Palette.overlayShadow, radius: 16, x: 0, y: 6)
    }

    /// Hides AppKit's default `List` / `Table` container colour, which clashes with `windowBg`.
    func dsTableSurface(topPadding: CGFloat = DS.Layout.contentTopInset) -> some View {
        self
            .scrollContentBackground(.hidden)
            .background(DS.Palette.surfaceBg)
            .clipShape(RoundedRectangle(cornerRadius: DS.Radius.card, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: DS.Radius.card, style: .continuous)
                    .stroke(DS.Palette.border, lineWidth: 1)
            )
            .padding(.horizontal, DS.Layout.pageContentInset)
            .padding(.top, topPadding)
            .padding(.bottom, DS.Layout.contentBottomInset)
    }

    func dsPageScrollInsets() -> some View {
        self
            .padding(.horizontal, DS.Layout.pageContentInset)
            .padding(.top, DS.Layout.contentTopInset)
            .padding(.bottom, DS.Layout.contentBottomInset)
    }
}

// MARK: - Shared material helper

struct VisualEffectView: NSViewRepresentable {
    var material: NSVisualEffectView.Material
    var blendingMode: NSVisualEffectView.BlendingMode = .withinWindow
    var state: NSVisualEffectView.State = .active

    func makeNSView(context: Context) -> NSVisualEffectView {
        let v = NSVisualEffectView()
        v.material = material
        v.blendingMode = blendingMode
        v.state = state
        return v
    }

    func updateNSView(_ nsView: NSVisualEffectView, context: Context) {
        nsView.material = material
        nsView.blendingMode = blendingMode
        nsView.state = state
    }
}

// MARK: - Token gallery

#Preview("Design Tokens") {
    ScrollView {
        VStack(alignment: .leading, spacing: DS.Spacing.l) {
            Group {
                Text("Type scale").font(.dsSection)
                Text("dsPageTitle 20").font(.dsPageTitle)
                Text("dsSection 17").font(.dsSection)
                Text("dsStatValue 22").font(.dsStatValue)
                Text("dsLabel / dsCardLabel 13").font(.dsLabel)
                Text("dsBody 12").font(.dsBody)
                Text("dsCaption 11").font(.dsCaption)
                Text("dsMono 0123456789 ms").font(.dsMono)
            }
            Divider()
            Text("Surfaces").font(.dsSection)
            HStack(spacing: DS.Spacing.s) {
                ForEach(Array([
                    ("window", DS.Palette.windowBg), ("sidebar", DS.Palette.sidebarBg),
                    ("surface", DS.Palette.surfaceBg), ("inset", DS.Palette.insetBg),
                    ("control", DS.Palette.controlBg),
                    ("chrome", DS.Palette.chromeBg)
                ].enumerated()), id: \.offset) { _, item in
                    swatch(item.0, item.1)
                }
            }
            Text("Status / Traffic").font(.dsSection)
            HStack(spacing: DS.Spacing.s) {
                ForEach(Array([
                    ("accent", DS.Palette.accent), ("ok", DS.Palette.ok),
                    ("warn", DS.Palette.warn), ("error", DS.Palette.error),
                    ("info", DS.Palette.info), ("upload", DS.Palette.upload)
                ].enumerated()), id: \.offset) { _, item in
                    swatch(item.0, item.1)
                }
            }
            Text("Roles").font(.dsSection)
            HStack(spacing: DS.Spacing.s) {
                ForEach(Array([
                    ("phys", DS.Palette.rolePhysical), ("ts", DS.Palette.roleTailscale),
                    ("zt", DS.Palette.roleZerotier), ("oray", DS.Palette.roleOray),
                    ("other", DS.Palette.roleOther)
                ].enumerated()), id: \.offset) { _, item in
                    swatch(item.0, item.1)
                }
            }
            Divider()
            Text("Icons sm/md/lg/xl/hero").font(.dsSection)
            HStack(spacing: DS.Spacing.l) {
                Image(systemName: "bolt.fill").font(DS.Icon.font(DS.Icon.sm))
                Image(systemName: "bolt.fill").font(DS.Icon.font(DS.Icon.md))
                Image(systemName: "bolt.fill").font(DS.Icon.font(DS.Icon.lg))
                Image(systemName: "bolt.fill").font(DS.Icon.font(DS.Icon.xl))
                Image(systemName: "bolt.fill").font(DS.Icon.font(DS.Icon.hero))
            }
        }
        .padding(DS.Spacing.xl)
    }
    .frame(width: 520, height: 680)
    .background(DS.Palette.windowBg)
}

@ViewBuilder
private func swatch(_ name: String, _ color: Color) -> some View {
    VStack(spacing: DS.Spacing.xs) {
        RoundedRectangle(cornerRadius: DS.Radius.control, style: .continuous)
            .fill(color)
            .frame(width: 56, height: 40)
            .overlay(
                RoundedRectangle(cornerRadius: DS.Radius.control, style: .continuous)
                    .stroke(DS.Palette.border)
            )
        Text(name).font(.dsMono)
    }
}
