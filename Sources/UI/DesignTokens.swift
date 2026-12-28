import SwiftUI
import AppKit

// MARK: - Design Tokens
//
// Single source of truth for the ClashHalo design system.
// Spec: Docs/design.md
// Theme: system Light / Dark via dynamic NSColor providers. No page-level scheme lock.
// Brand: single PANTONE Medium Purple U accent (#65428A digital approx).

enum DS {

    // MARK: Colors

    enum Palette {
        /// Build a Light/Dark dynamic color from two `NSColor`s. Single factory
        /// for every themed token below — collapses the repeated
        /// `bestMatch(from:[.darkAqua,.aqua]) == .darkAqua ? … : …` boilerplate
        /// into one place so the dark/light branch logic can never drift per color.
        static func dyn(_ name: String, light: NSColor, dark: NSColor) -> Color {
            Color(nsColor: NSColor(name: name, dynamicProvider: { appearance in
                appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? dark : light
            }))
        }

        // MARK: Brand

        /// Brand accent — PANTONE Medium Purple U (#65428A). Primary actions, selection, TUN-on.
        /// Light uses the uncoated digital approx; Dark lifts value for contrast on dark surfaces.
        static let accent = dyn("DS.accent", light: NSColor(srgbRed: 0x65 / 255.0, green: 0x42 / 255.0, blue: 0x8A / 255.0, alpha: 1), dark: NSColor(srgbRed: 0xB3 / 255.0, green: 0x96 / 255.0, blue: 0xE0 / 255.0, alpha: 1))

        /// Selected list / chip fill over accent.
        static let accentSoft = dyn("DS.accentSoft", light: NSColor(srgbRed: 0x65 / 255.0, green: 0x42 / 255.0, blue: 0x8A / 255.0, alpha: 0.14), dark: NSColor(srgbRed: 0xB3 / 255.0, green: 0x96 / 255.0, blue: 0xE0 / 255.0, alpha: 0.20))

        /// Strong accent for emphasis strokes / text on light fills.
        static let accentStrong = dyn("DS.accentStrong", light: NSColor(srgbRed: 0x4A / 255.0, green: 0x2F / 255.0, blue: 0x6B / 255.0, alpha: 1), dark: NSColor(srgbRed: 0xC9 / 255.0, green: 0xB4 / 255.0, blue: 0xEE / 255.0, alpha: 1))

        // MARK: Surfaces — relative roles (canvas / chrome / sidebar / surface / inset / control)
        //
        // Invariant: sidebar and chrome are NEVER brighter than canvas; a surface
        // is always brighter than canvas; inset and control wells are always
        // darker than the parent surface they sit on. Docs/design.md §2.

        /// Canvas (`windowBg`) — main content floor. Neutral cool grey.
        static let windowBg = dyn("DS.windowBg", light: NSColor(srgbRed: 0xF4 / 255.0, green: 0xF3 / 255.0, blue: 0xF0 / 255.0, alpha: 1), dark: NSColor(srgbRed: 0x19 / 255.0, green: 0x19 / 255.0, blue: 0x19 / 255.0, alpha: 1))

        /// Sidebar — always half a step darker than canvas in both Light and Dark.
        static let sidebarBg = dyn("DS.sidebarBg", light: NSColor(srgbRed: 0xEA / 255.0, green: 0xE9 / 255.0, blue: 0xE4 / 255.0, alpha: 1), dark: NSColor(srgbRed: 0x13 / 255.0, green: 0x13 / 255.0, blue: 0x13 / 255.0, alpha: 1))

        /// Top toolbar / filter strip — same fill as canvas so there is no third
        /// bright band between window title bar and content; separated by `separator`.
        static let chromeBg = dyn("DS.chromeBg", light: NSColor(srgbRed: 0xF4 / 255.0, green: 0xF3 / 255.0, blue: 0xF0 / 255.0, alpha: 1), dark: NSColor(srgbRed: 0x19 / 255.0, green: 0x19 / 255.0, blue: 0x19 / 255.0, alpha: 1))

        /// Surface — elevated card / panel / sheet background. Only for top-level surfaces
        /// or topology node glyphs, never for nested wells inside a card (use `insetBg`).
        static let surfaceBg = dyn("DS.surfaceBg", light: NSColor.white, dark: NSColor(srgbRed: 0x21 / 255.0, green: 0x21 / 255.0, blue: 0x21 / 255.0, alpha: 1))
        /// Back-compat alias for `surfaceBg`. New code must use `surfaceBg` (design-audit enforces it outside DesignTokens.swift).
        static let cardBg = surfaceBg

        /// Inset well (`insetBg`) — grouped / nested surface INSIDE a card.
        /// Always slightly darker than `cardBg` so nested rows never float white-on-white.
        static let insetBg = dyn("DS.insetBg", light: NSColor(srgbRed: 0xF6 / 255.0, green: 0xF5 / 255.0, blue: 0xF2 / 255.0, alpha: 1), dark: NSColor(srgbRed: 0x1B / 255.0, green: 0x1B / 255.0, blue: 0x1B / 255.0, alpha: 1))

        /// Input well (`controlBg`) — text fields, menu picker wells, segmented tracks.
        /// Light: recessed darker than both `windowBg` and `cardBg`. Dark: lifted to
        /// `3A3A3C` (one step brighter than `cardBg`) + `controlBorder` so fields
        /// separate from dark cards without muddy blacks. Never equals `cardBg`.
        static let controlBg = dyn("DS.controlBg", light: NSColor(srgbRed: 0xEE / 255.0, green: 0xED / 255.0, blue: 0xE8 / 255.0, alpha: 1), dark: NSColor(srgbRed: 0x2D / 255.0, green: 0x2D / 255.0, blue: 0x2B / 255.0, alpha: 1))

        /// Overlay — floating popovers / tooltips / toasts (paired with material or shadow).
        static let overlayBg = dyn("DS.overlayBg", light: NSColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.96), dark: NSColor(srgbRed: 0x2A / 255.0, green: 0x2A / 255.0, blue: 0x28 / 255.0, alpha: 0.96))
        /// Ink — high-contrast monochrome primary CTA (Cursor-like discipline).
        static let ink = dyn("DS.ink", light: NSColor(srgbRed: 0x1F / 255.0, green: 0x1F / 255.0, blue: 0x1D / 255.0, alpha: 1), dark: NSColor(srgbRed: 0xF2 / 255.0, green: 0xF1 / 255.0, blue: 0xEC / 255.0, alpha: 1))
        static let onInk = dyn("DS.onInk", light: NSColor.white, dark: NSColor(srgbRed: 0x1F / 255.0, green: 0x1F / 255.0, blue: 0x1D / 255.0, alpha: 1))
        /// Off-state switch track: clearly legible against both light cards and dark `surfaceBg`
        /// (old `secondary.opacity(0.22)` washed out in Dark mode).
        static let switchOff = dyn("DS.switchOff", light: NSColor(white: 0, alpha: 0.16), dark: NSColor(white: 1, alpha: 0.22))
        /// Disabled switch track (off): fixed mid-grey fill (never opacity-stacked)
        /// so the opaque white thumb stays legible against it on white cards.
        static let switchOffDisabled = dyn("DS.switchOffDisabled", light: NSColor(white: 0, alpha: 0.28), dark: NSColor(white: 1, alpha: 0.28))
        /// Neutral badge capsule fill (count / type tags). Slightly stronger than `hairline`
        /// so a capsule reads as a chip rather than a faint smudge.
        static let neutralBadge = dyn("DS.neutralBadge", light: NSColor(white: 0, alpha: 0.09), dark: NSColor(white: 1, alpha: 0.12))
        /// Text color on a focused system Table/List selection row (always white in both themes).
        static let selectionText = dyn("DS.selectionText", light: NSColor.white, dark: NSColor.white)
        /// Badge capsule fill on a selection row (22% white over the blue highlight).
        static let selectionBadge = dyn("DS.selectionBadge", light: NSColor(white: 1, alpha: 0.22), dark: NSColor(white: 1, alpha: 0.22))
        /// Secondary-toned text that stays legible ON a badge fill (plain `.secondary` on
        /// `neutralBadge` measures ~3.8:1 — below WCAG 4.5:1). Use with `neutralBadge` or
        /// `accentSoft` capsules.
        static let badgeText = dyn("DS.badgeText", light: NSColor(white: 0, alpha: 0.72), dark: NSColor(white: 1, alpha: 0.78))
        /// Selected neutral pill fill for segmented controls.
        static let segSelected = dyn("DS.segSelected", light: NSColor.white, dark: NSColor(srgbRed: 0x3A / 255.0, green: 0x39 / 255.0, blue: 0x36 / 255.0, alpha: 1))

        // MARK: Status

        static let ok = dyn("DS.ok", light: NSColor(srgbRed: 0x28 / 255.0, green: 0xC8 / 255.0, blue: 0x40 / 255.0, alpha: 1), dark: NSColor(srgbRed: 0x32 / 255.0, green: 0xD7 / 255.0, blue: 0x4B / 255.0, alpha: 1))

        static let warn = dyn("DS.warn", light: NSColor(srgbRed: 0xE6 / 255.0, green: 0xA0 / 255.0, blue: 0x00 / 255.0, alpha: 1), dark: NSColor(srgbRed: 0xFF / 255.0, green: 0xD6 / 255.0, blue: 0x0A / 255.0, alpha: 1))

        static let error = dyn("DS.error", light: NSColor(srgbRed: 0xE0 / 255.0, green: 0x35 / 255.0, blue: 0x2B / 255.0, alpha: 1), dark: NSColor(srgbRed: 0xFF / 255.0, green: 0x45 / 255.0, blue: 0x3A / 255.0, alpha: 1))

        // Text-safe semantic variants. The vivid status colors above stay for
        // dots, chart strokes and fills; body-sized text uses these darker Light
        // variants to clear WCAG 4.5:1 on white / card surfaces.
        static let okText = dyn("DS.okText", light: NSColor(srgbRed: 0x1B / 255.0, green: 0x7F / 255.0, blue: 0x2A / 255.0, alpha: 1), dark: NSColor(srgbRed: 0x4A / 255.0, green: 0xDE / 255.0, blue: 0x80 / 255.0, alpha: 1))
        static let warnText = dyn("DS.warnText", light: NSColor(srgbRed: 0x8A / 255.0, green: 0x5A / 255.0, blue: 0x00 / 255.0, alpha: 1), dark: NSColor(srgbRed: 0xFF / 255.0, green: 0xD6 / 255.0, blue: 0x0A / 255.0, alpha: 1))
        static let infoText = dyn("DS.infoText", light: NSColor(srgbRed: 0x00 / 255.0, green: 0x5F / 255.0, blue: 0xCC / 255.0, alpha: 1), dark: NSColor(srgbRed: 0x64 / 255.0, green: 0xD2 / 255.0, blue: 0xFF / 255.0, alpha: 1))
        static let downloadText = dyn("DS.downloadText", light: NSColor(srgbRed: 0x0B / 255.0, green: 0x6B / 255.0, blue: 0x45 / 255.0, alpha: 1), dark: NSColor(srgbRed: 0x30 / 255.0, green: 0xD1 / 255.0, blue: 0x98 / 255.0, alpha: 1))
        static let uploadText = dyn("DS.uploadText", light: NSColor(srgbRed: 0xB4 / 255.0, green: 0x23 / 255.0, blue: 0x18 / 255.0, alpha: 1), dark: NSColor(srgbRed: 0xFF / 255.0, green: 0x6B / 255.0, blue: 0x6B / 255.0, alpha: 1))
        static let errorText = dyn("DS.errorText", light: NSColor(srgbRed: 0xB4 / 255.0, green: 0x23 / 255.0, blue: 0x18 / 255.0, alpha: 1), dark: NSColor(srgbRed: 0xFF / 255.0, green: 0x6B / 255.0, blue: 0x6B / 255.0, alpha: 1))

        static let info = dyn("DS.info", light: NSColor(srgbRed: 0x00 / 255.0, green: 0x7A / 255.0, blue: 0xFF / 255.0, alpha: 1), dark: NSColor(srgbRed: 0x64 / 255.0, green: 0xD2 / 255.0, blue: 0xFF / 255.0, alpha: 1))

        /// Upload traffic series / labels.
        static let upload = dyn("DS.upload", light: NSColor(srgbRed: 0xE0 / 255.0, green: 0x45 / 255.0, blue: 0x45 / 255.0, alpha: 1), dark: NSColor(srgbRed: 0xFF / 255.0, green: 0x6B / 255.0, blue: 0x6B / 255.0, alpha: 1))

        /// Download traffic series / labels.
        /// Data-viz color — independent of brand accent so charts stay readable
        /// when the product theme changes (e.g. Medium Purple U).
        static let download = dyn("DS.download", light: NSColor(srgbRed: 0x16 / 255.0, green: 0xB3 / 255.0, blue: 0x72 / 255.0, alpha: 1), dark: NSColor(srgbRed: 0x30 / 255.0, green: 0xD1 / 255.0, blue: 0x98 / 255.0, alpha: 1))

        // MARK: Network role colors (拓扑)

        static let rolePhysical = dyn("DS.rolePhysical", light: NSColor(srgbRed: 0x00 / 255.0, green: 0x7A / 255.0, blue: 0xFF / 255.0, alpha: 1), dark: NSColor(srgbRed: 0x5A / 255.0, green: 0xC8 / 255.0, blue: 0xFA / 255.0, alpha: 1))

        static let roleTailscale = dyn("DS.roleTailscale", light: NSColor(srgbRed: 0x0A / 255.0, green: 0x84 / 255.0, blue: 0xFF / 255.0, alpha: 1), dark: NSColor(srgbRed: 0x64 / 255.0, green: 0xD2 / 255.0, blue: 0xFF / 255.0, alpha: 1))

        static let roleZerotier = dyn("DS.roleZerotier", light: NSColor(srgbRed: 0xF5 / 255.0, green: 0x8B / 255.0, blue: 0x00 / 255.0, alpha: 1), dark: NSColor(srgbRed: 0xFF / 255.0, green: 0x9F / 255.0, blue: 0x0A / 255.0, alpha: 1))

        static let roleOray = dyn("DS.roleOray", light: NSColor(srgbRed: 0xAF / 255.0, green: 0x52 / 255.0, blue: 0xDE / 255.0, alpha: 1), dark: NSColor(srgbRed: 0xBF / 255.0, green: 0x5A / 255.0, blue: 0xF2 / 255.0, alpha: 1))

        static let roleOther = dyn("DS.roleOther", light: NSColor(srgbRed: 0x8E / 255.0, green: 0x8E / 255.0, blue: 0x93 / 255.0, alpha: 1), dark: NSColor(srgbRed: 0x98 / 255.0, green: 0x98 / 255.0, blue: 0x9D / 255.0, alpha: 1))

        /// Text-safe counterparts for tinted badges / labels. Role and brand graphic
        /// colors (`accent`, `info`, `roleZerotier`, …) are tuned for strokes/dots and
        /// fail 4.5:1 when used as text on a 14% tint of themselves.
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
        /// Card / control outline. Light keeps a soft edge (not a hard wireframe);
        /// structure comes from shadow + surface lift as much as stroke.
        static let border = dyn("DS.border", light: NSColor(srgbRed: 0, green: 0, blue: 0, alpha: 0.06), dark: NSColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.10))
        /// Crisper hairline for controls (buttons, inputs, pickers) than card `border`.
        static let controlBorder = dyn("DS.controlBorder", light: NSColor(srgbRed: 0, green: 0, blue: 0, alpha: 0.11), dark: NSColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.14))
        static let separator = dyn("DS.separator", light: NSColor(srgbRed: 0, green: 0, blue: 0, alpha: 0.05), dark: NSColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.08))

        /// Ambient card shadow (outer soft lift) — light only; dark relies on surface lift.
        static let cardShadow = dyn("DS.cardShadow", light: NSColor(srgbRed: 0x1F / 255.0, green: 0x1C / 255.0, blue: 0x17 / 255.0, alpha: 0.05), dark: NSColor(srgbRed: 0, green: 0, blue: 0, alpha: 0))

        /// Tight contact shadow under cards — light only; pairs with `cardShadow`.
        static let cardShadowContact = dyn("DS.cardShadowContact", light: NSColor(srgbRed: 0, green: 0, blue: 0, alpha: 0.04), dark: NSColor(srgbRed: 0, green: 0, blue: 0, alpha: 0))

        /// Floating overlay shadow (`dsOverlayChrome`): visible in BOTH themes —
        /// Light needs lift to separate from white `surfaceBg`; Dark needs real
        /// drop shadow since `cardShadow` is transparent there.
        static let overlayShadow = dyn("DS.overlayShadow", light: NSColor(white: 0, alpha: 0.12), dark: NSColor(white: 0, alpha: 0.45))

        /// Stronger stroke for floating overlays (1pt `strokeBorder`, never clipped).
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
    // Spec: Docs/design.md §10. Deliberately no route / segmented tokens —
    // those stay system-default with no custom spring or large transitions.

    enum Motion {
        /// Button press scale settle.
        static let press = Animation.easeOut(duration: 0.12)
        /// Toast enter / leave.
        static let toast = Animation.spring(duration: 0.3)
        /// Small UI micro-interactions (e.g. proxy group collapse).
        static let micro = Animation.easeInOut(duration: 0.18)
        /// List row hover / focus ring settle.
        static let hover = Animation.easeOut(duration: 0.12)
        /// Numeric text value change (paired with `.contentTransition(.numericText())`).
        static let numeric = Animation.easeOut(duration: 0.16)
        /// Chart data refresh interpolation.
        static let chart = Animation.easeInOut(duration: 0.24)
        /// Data-driven topology flow; disabled when there is no real traffic.
        static let flow = Animation.linear(duration: 0.8)
        /// How long a toast stays visible before auto-dismiss.
        static let toastHold: TimeInterval = 2.4

        /// Honor the system "Reduce Motion" accessibility setting: returns `nil`
        /// (no animation — SwiftUI applies the state change instantly) when the
        /// user has asked for reduced motion, otherwise the given animation.
        /// Use at call sites via `.animation(DS.Motion.resolve(.toast, reduce: x), …)`.
        static func resolve(_ animation: Animation?, reduce: Bool) -> Animation? {
            reduce ? nil : animation
        }
    }

    // MARK: Progress
    // Keep ProgressView sizes consistent across chrome (sidebar/menu) and forms.

    enum Progress {
        /// Scale applied on top of `.controlSize(.mini)` for dense chrome rows.
        static let miniScale: CGFloat = 0.7
    }

    // MARK: Icon sizes

    enum Icon {
        static let sm:   CGFloat = 14
        static let md:   CGFloat = 16
        static let lg:   CGFloat = 20
        static let xl:   CGFloat = 28
        static let hero: CGFloat = 48

        /// Prefer this over raw `.font(.system(size: DS.Icon.x))` at call sites.
        static func font(_ size: CGFloat, weight: Font.Weight = .regular) -> Font {
            .system(size: size, weight: weight)
        }
    }

    // MARK: Layout constants

    enum Layout {
        static let fieldTrailing: CGFloat = 160
        /// Shared height for text fields, menu pickers, tabs, and toolbar controls.
        static let controlHeight: CGFloat = 32
        /// Top chrome band height shared by sidebar header and content toolbars.
        /// `m + controlHeight + m` — keeps the bottom Divider aligned across columns.
        static let chromeHeight: CGFloat = Spacing.m + controlHeight + Spacing.m
        /// Horizontal inset shared by toolbar strips, table/list content, and sidebar header/footer.
        static let pageContentInset: CGFloat = Spacing.xl
        /// Unified vertical inset between top chrome bottom divider and first content row (16pt).
        static let contentTopInset: CGFloat = Spacing.l
        /// Unified bottom padding below all page content / lists / tables (20pt).
        static let contentBottomInset: CGFloat = Spacing.xl
        /// Fixed height of each status row in the sidebar bottom status footer (matches nav row height: 20 + 8×2 = 36pt).
        static let sidebarStatusRowHeight: CGFloat = 36
        static let statHeight:    CGFloat = 64
        static let cardRow:       CGFloat = 208
        /// Config profile cards share a fixed min height so active/inactive CTAs don't change size.
        static let profileCardMinHeight: CGFloat = 148
        /// Sidebar column width — roomier than 200/220 so labels and section headers breathe.
        static let sidebarMin:    CGFloat = 212
        static let sidebarIdeal:  CGFloat = 236
        static let sidebarMax:    CGFloat = 280
        /// Sidebar nav row vertical inset (each side) — 8pt grid.
        static let sidebarRowVInset: CGFloat = Spacing.s
        /// Shared vertical spacing between navigation rows in sidebar & settings rail.
        static let navRowSpacing: CGFloat = 2
        /// Extra gap under app header before the first section ("监控").
        static let sidebarSectionTop: CGFloat = Spacing.m
        /// Menu-bar panel scroll-area cap (UI-12): with 20 groups + 10 profiles
        /// the middle scrolls while header / bottom action row stay reachable.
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
//
// 22 page title · 17 section · 13 label · 12 body · 11 caption · 20 stat.

extension Color {
    /// On a focused system Table/List selection row the background is the system
    /// accent blue, which does NOT invert explicitly colored text. Wrap any custom
    /// `foregroundColor` inside a selectable row with `.dsSelectable(selected:)` so
    /// the text switches to `selectionText` (white) when selected. For graphic or
    /// status text on unselected rows prefer the `*Text` variants anyway.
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

/// One option shared by the fixed-height segmented and menu controls.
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

/// Capsule-slider segmented control (Docs/design.md §6.8).
/// Track + inset selected capsule; equal-width segments; 32pt / radius 6.
/// We deliberately do not use AppKit's segmented picker: its visual bezel
/// varies between 24, 28 and 33pt across control sizes.
struct DSSegmentedControl<Value: Hashable>: View {
    @Binding var selection: Value
    let choices: [DSChoice<Value>]
    /// `.disabled()` only blocks hits — it does NOT dim custom `.plain` chrome.
    /// Read the environment here so the five-state contract (§5.6, opacity 0.45)
    /// also holds for segmented controls rendered outside DSButtonStyle.
    @Environment(\.isEnabled) private var isEnabled

    /// Inset between track edge and selected capsule (all sides).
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

/// A small inline "已修改" badge + per-row restore-default action.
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

/// 紧凑开关（32×18pt）。
///
/// 为什么不用系统 `Toggle(.switch)`：当前 macOS 的 `NSSwitch` 固有尺寸是
/// **54×24pt**（2026-10-20 用原生 NSSwitch 离屏渲染实测，`intrinsicContentSize`
/// 也是 54×24），滑块本身是扁胶囊。放进 236pt 宽的侧栏 footer、旁边只有 12pt
/// 文字时，它比整行文字高出一大截，视觉上压过内容——这不是尺寸设置错误，
/// 系统开关没有可调尺寸（`controlSize` 对它无效）。
///
/// 语义仍是「开关」：点击切换、开态填充 `onColor`、关态灰轨、禁用降透明。
/// 状态由调用方持有（非乐观 UI：点完等真实状态回来才动），所以这里只要一个 action。
struct DSCompactSwitch: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let isOn: Bool
    /// Quiet Precision: nil = generic business switch using monochrome `ink` track
    /// paired with `onInk` thumb (Light: dark track + light thumb; Dark: light track
    /// + dark thumb — previously hardcoded white thumb blended into the white Dark
    /// track). Semantic switches pass `ok` (Proxy) or `accent` (TUN) and get a white
    /// thumb on the colored track.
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
                // Dim ONLY the track when disabled — dimming the whole ZStack made
                // the white thumb translucent over a light track, so a disabled
                // switch in Light mode looked like a solid grey blob (position unreadable).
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

/// 设置页标准开关行：左侧 `dsBody` 标签（可带「已修改」徽标），右侧开关槽固定在
/// `DS.Layout.fieldTrailing` 宽并垂直居中。外层 HStack 显式 `height: 34`（18pt 开关
/// + 上下 8pt）并默认 `alignment: .center`，避免 `SettingsModifiedIndicator` 的
/// borderless 按钮把行撑高后导致文字与开关中心错位。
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

/// Fixed 32pt menu selector. A popover list is used instead of SwiftUI `Menu`,
/// whose AppKit button cell adds variable 24–33pt native chrome.
/// Unified 32pt search field: magnifier + plain field + optional clear button.
/// Replaces page-local search chrome stacks.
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
    /// Same as DSSegmentedControl: `.disabled()` does not dim `.plain` chrome.
    @Environment(\.isEnabled) private var isEnabled
    @State private var isPresented = false

    private var current: DSChoice<Value>? {
        if let match = choices.first(where: { $0.value == selection }) { return match }
        // Preserve an out-of-list raw value (e.g. stale target) rather than "—".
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

/// Visual variants for standard 32pt text actions.
enum DSButtonVariant {
    case secondary
    case prominent
    case warning
    case destructive
    case plain
}

/// Forces icon+title into a single centered HStack. Default `Label` layout on
/// macOS can leave the title optically off-center inside a fixed 32pt chrome
/// (especially with SF Symbols of uneven advance).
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

/// The actual button chrome, not just an outer layout frame.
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
            // Center the label group in both axes inside the 32pt chrome; hug
            // content width so toolbar buttons don't stretch after Spacer.
            .frame(height: DS.Layout.controlHeight, alignment: .center)
            .fixedSize(horizontal: true, vertical: false)
            .background(DS.Shape.control().fill(fill))
            // strokeBorder keeps the full 1pt inside the 32pt bounds (stroke() was
            // half-clipped by clipShape, leaving secondary buttons at 0.5pt).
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

/// `.disabled()` does not dim plain-style text fields. Applied by `inputStyle()`
/// so every input well honors the §5.6 disabled contract (opacity 0.45) in both themes.
private struct DSInputDisabledDim: ViewModifier {
    @Environment(\.isEnabled) private var isEnabled
    func body(content: Content) -> some View {
        content.opacity(isEnabled ? 1 : 0.45)
    }
}

extension View {
    /// Apply standard input field styling (fixed height, matches menu pickers).
    func inputStyle() -> some View {
        self.textFieldStyle(DSTextFieldStyle())
            .modifier(DSInputDisabledDim())
    }

    /// Dense chrome spinner (sidebar / menu-bar busy rows). Prefer this over
    /// ad-hoc `scaleEffect(0.7)` so all busy indicators match.
    @ViewBuilder
    func dsMiniProgress() -> some View {
        ProgressView()
            .controlSize(.mini)
            .scaleEffect(DS.Progress.miniScale)
    }

    /// Toolbar / filter search field chrome (plain field + control surface).
    /// Fixed to `DS.Layout.controlHeight` (32) to match tabs / buttons / inputs.
    func dsSearchFieldChrome(maxWidth: CGFloat? = 280) -> some View {
        self
            .padding(.horizontal, DS.Spacing.s)
            .frame(height: DS.Layout.controlHeight)
            .frame(maxWidth: maxWidth)
            .background(DS.Shape.control().fill(DS.Palette.controlBg))
            .overlay(DS.Shape.control().stroke(DS.Palette.controlBorder, lineWidth: 1))
    }

    /// Deprecated: native Picker chrome is not dimensionally stable. Use
    /// `DSMenuPicker` or `DSSegmentedControl` instead.
    @available(*, deprecated, message: "Use DSMenuPicker")
    func dsMenuControl() -> some View { self.frame(height: DS.Layout.controlHeight) }

    /// Deprecated: native Picker chrome is not dimensionally stable. Use
    /// `DSSegmentedControl` instead.
    @available(*, deprecated, message: "Use DSSegmentedControl")
    func dsActionControl() -> some View { self.frame(height: DS.Layout.controlHeight) }

    /// A standard text action with actual 32pt button chrome.
    func dsButton(_ variant: DSButtonVariant = .secondary) -> some View {
        self.buttonStyle(DSButtonStyle(variant))
    }

    /// Toolbar alias for segmented/menu controls. Buttons must use `dsButton()`.
    func dsToolbarControl() -> some View {
        self.frame(height: DS.Layout.controlHeight)
    }

    /// Top-level card chrome (design.md §5): fill + soft edge + dual light-only shadow.
    /// Default radius is `DS.Radius.card` (10). Use for page-grid sibling cards
    /// (`Card`, dashboard BarStat/MiniStat, profile cards). Nested surfaces
    /// inside a card must step down to `control` (6) — see nested-radius cascade.
    ///
    /// Light: weak stroke + ambient/contact shadows → boundary without wireframe.
    /// Dark: stroke only (shadows are transparent).
    func dsCardChrome(radius: CGFloat = DS.Radius.card) -> some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        return self
            .background(shape.fill(DS.Palette.surfaceBg))
            .overlay(shape.stroke(DS.Palette.border, lineWidth: 1))
            .shadow(color: DS.Palette.cardShadowContact, radius: 2, x: 0, y: 1)
            .shadow(color: DS.Palette.cardShadow, radius: 16, x: 0, y: 6)
    }

    /// Nested inset surface INSIDE a top-level card — uses `insetBg` (slightly
    /// darker than `cardBg`) + `border` + `Radius.control` (6), no ambient shadow.
    /// Do **not** fill nested wells with `cardBg` (white-on-white). For floating
    /// popovers / hover tooltips use `overlayBg` via `dsOverlayChrome()` instead.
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

    /// Floating overlay / tooltip / popover card — `overlayBg` + border + soft lift.
    func dsOverlayChrome(radius: CGFloat = DS.Radius.control) -> some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        return self
            .background(shape.fill(DS.Palette.overlayBg))
            .overlay(shape.strokeBorder(DS.Palette.overlayBorder, lineWidth: 1))
            .clipShape(shape)
            .shadow(color: DS.Palette.overlayShadow, radius: 16, x: 0, y: 6)
    }

    /// Wrap native `List` / `Table` into a top-level `surface` container with a
    /// single defined background instead of letting AppKit's default container
    /// colour clash with `windowBg`.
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

    /// Standard outer padding for ScrollView content blocks on page grids:
    /// horizontal `pageContentInset` (20), top `contentTopInset` (16), bottom `contentBottomInset` (20).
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
