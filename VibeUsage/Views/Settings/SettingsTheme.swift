import SwiftUI
import AppKit

extension InterfaceStylePreference {
    var settingsTheme: SettingsTheme {
        SettingsTheme.of(current, appearance: appearance.windowOverride(for: .settings) ?? .dark)
    }
}

/// Per-window colors, type and layout. Each base style has a dark and a light
/// theme; the two of a style share every metric and font and differ only in
/// color (classic light: the light classic panel's silver gray and system
/// blue, #274).
struct SettingsTheme: Sendable {
    let style: InterfaceStyle
    let appearance: ResolvedAppearance
    var isModern: Bool { style == .modern }
    var isLight: Bool { appearance == .light }
    var colorScheme: ColorScheme { isLight ? .light : .dark }
    var hoverInk: Color { isLight ? text : .white }

    /// The base style picks the layout, the appearance its colors.
    static func of(_ style: InterfaceStyle, appearance: ResolvedAppearance = .dark) -> SettingsTheme {
        switch (style, appearance) {
        case (.classic, .dark): .classic
        case (.classic, .light): .classicLight
        case (.modern, .dark): .modern
        case (.modern, .light): .modernLight
        }
    }

    // MARK: Window

    static let windowSize = CGSize(width: 700, height: 460)
    /// Includes the 1 pt divider on its right.
    let sidebarWidth: CGFloat
    /// Where the window's traffic lights are centered (from the top left).
    let windowButtonCenter: CGPoint
    /// The page column: top, sides (the cards' outer edge) and bottom.
    let pageTopInset: CGFloat
    let pageHorizontalInset: CGFloat
    let pageBottomInset: CGFloat
    /// Space between two cards (or a card and the line under it).
    let cardGap: CGFloat

    // MARK: Surfaces

    let background: Color
    let sidebarBackground: Color
    let cardTop: Color
    let cardBottom: Color
    /// Inside a card: classic rows carry their own inset, modern cards pad.
    let cardPadding: EdgeInsets
    let rowLeading: CGFloat
    let rowTrailing: CGFloat
    let rowHeight: CGFloat
    let tallRowHeight: CGFloat
    /// A drag preview and the egress menu: one step above the card.
    let raised: Color
    /// Classic only: the rounded block an expanded row opens into.
    let configBlock: Color
    /// Text fields and path lines.
    let inset: Color
    /// Classic only: the 「未开启」 band.
    let band: Color
    let line: Color
    let strongLine: Color
    let selection: Color

    // MARK: Text

    let text: Color
    let secondaryText: Color
    let tertiaryText: Color

    // MARK: Accents
    // Classic: green is "on", red is error / expiry / reset, amber is "needs X"
    // (classic light: switches and other controls are system blue; green
    // stays for detected and done).
    // Modern: no green; "on" and "fine" are lit (uncolored), amber means
    // "needs you", red only an error.

    /// A detected product's dot, check marks, the saved line's mark.
    let ok: Color
    /// The 「已保存，正在同步」 line under 额外 Codex Home.
    let success: Color
    let amber: Color
    let red: Color
    /// A dragged row's drop line.
    let dropLine: Color
    /// Accent for system-drawn bits (spinner, caret, selection).
    let tint: Color

    // MARK: Type

    let pageTitle: Font
    let pageTitleTracking: CGFloat
    let label: Font
    let body: Font
    /// Keys, paths, a code: a monospaced value inside a row.
    let mono: Font
    let caption: Font
    let tag: Font
    /// Group titles above their cards (更新, 诊断, 隐私保护 …).
    let sectionTitle: Font
    /// Short state words: the 状态 column, the 同步 line, the code line.
    let status: Font
    let fieldText: Font
    let fieldPrompt: Font
    /// Digits inside text (versions, counts, 「26 分钟前」); nil keeps the run's font.
    let numberFont: (@Sendable (Font.Weight) -> Font)?

    // MARK: Classic controls
    // The classic switch, buttons, segments and field clear button. The
    // defaults are classic dark's own; modern draws its controls from its
    // panel palette and never reads these.

    var switchOn = Color(settingsHex: 0x3CCB7F)
    var switchOff = Color.white.opacity(0.17)
    var switchKnob = Color(settingsHex: 0xF4F4F4)
    var buttonFill = Color.white.opacity(0.10)
    var buttonBorder = Color.white.opacity(0.10)
    /// 「链接」 while unlinked. Classic dark: its text color on its background.
    var primaryFill = Color(settingsHex: 0xE9E9E9)
    var primaryLabel = Color(settingsHex: 0x1E1E1E)
    var segmentTrack = Color.white.opacity(0.07)
    var segmentSelected = Color(settingsHex: 0x505050)
    var clearButton = Color.white.opacity(0.17)

    var contentNSColor: NSColor { NSColor(background) }

    // MARK: Values

    static let classic = SettingsTheme(
        style: .classic,
        appearance: .dark,
        sidebarWidth: 168,
        windowButtonCenter: CGPoint(x: 22, y: 24),
        pageTopInset: 20,
        pageHorizontalInset: 22,
        pageBottomInset: 22,
        cardGap: 16,
        background: Color(settingsHex: 0x1E1E1E),
        sidebarBackground: Color(settingsHex: 0x181818),
        cardTop: Color(settingsHex: 0x292929),
        cardBottom: Color(settingsHex: 0x292929),
        cardPadding: EdgeInsets(),
        rowLeading: 14,
        rowTrailing: 12,
        rowHeight: 44,
        tallRowHeight: 52,
        raised: Color(settingsHex: 0x383838),
        configBlock: Color(settingsHex: 0x323232),
        inset: Color(settingsHex: 0x1B1B1B),
        band: Color(settingsHex: 0x222222),
        line: Color.white.opacity(0.075),
        strongLine: Color.white.opacity(0.14),
        selection: Color.white.opacity(0.11),
        text: Color(settingsHex: 0xE9E9E9),
        secondaryText: Color(settingsHex: 0x9C9C9C),
        tertiaryText: Color(settingsHex: 0x6A6A6A),
        ok: Color(settingsHex: 0x3CCB7F),
        success: Color(settingsHex: 0x3CCB7F),
        amber: Color(settingsHex: 0xE5A43B),
        red: Color(settingsHex: 0xF0645D),
        dropLine: Color(settingsHex: 0x3CCB7F),
        tint: Color(settingsHex: 0x3CCB7F),
        pageTitle: .system(size: 15, weight: .semibold),
        pageTitleTracking: 0,
        label: .system(size: 13, weight: .medium),
        body: .system(size: 13),
        mono: .system(size: 12, design: .monospaced),
        caption: .system(size: 11),
        tag: .system(size: 10, weight: .medium),
        sectionTitle: .system(size: 12, weight: .semibold),
        status: .system(size: 13),
        fieldText: .system(size: 12, design: .monospaced),
        fieldPrompt: .system(size: 13),
        numberFont: nil
    )

    /// Classic light (#274): classic's layout, type and controls, every metric
    /// and font taken from `classic`; the colors are the light classic panel's
    /// (`ClassicPalette.light`: silver gray surfaces, system blue controls,
    /// its green, orange and red for state). The text colors hold 4.5:1 on
    /// the page, the cards and the expanded block.
    static let classicLight: SettingsTheme = {
        let panel = ClassicPalette.light
        let base = classic
        return SettingsTheme(
            style: .classic,
            appearance: .light,
            sidebarWidth: base.sidebarWidth,
            windowButtonCenter: base.windowButtonCenter,
            pageTopInset: base.pageTopInset,
            pageHorizontalInset: base.pageHorizontalInset,
            pageBottomInset: base.pageBottomInset,
            cardGap: base.cardGap,
            background: panel.panel,
            // A step darker than the page, as classic dark's sidebar is.
            sidebarBackground: panel.inset,
            cardTop: panel.card,
            cardBottom: panel.card,
            cardPadding: base.cardPadding,
            rowLeading: base.rowLeading,
            rowTrailing: base.rowTrailing,
            rowHeight: base.rowHeight,
            tallRowHeight: base.tallRowHeight,
            raised: panel.menu,
            configBlock: panel.signInWell,
            inset: panel.selectedSegment,
            band: panel.elapsedTrack,
            line: panel.rule,
            strongLine: panel.insetBorder,
            // Classic dark's white 11 %, in ink.
            selection: Color.black.opacity(0.08),
            text: panel.text,
            secondaryText: panel.secondaryText,
            tertiaryText: panel.emptyWindowLabel,
            ok: panel.success,
            success: panel.success,
            amber: panel.resetCredit,
            red: panel.error,
            dropLine: panel.prominentFill,
            tint: panel.prominentFill,
            pageTitle: base.pageTitle,
            pageTitleTracking: base.pageTitleTracking,
            label: base.label,
            body: base.body,
            mono: base.mono,
            caption: base.caption,
            tag: base.tag,
            sectionTitle: base.sectionTitle,
            status: base.status,
            fieldText: base.fieldText,
            fieldPrompt: base.fieldPrompt,
            numberFont: base.numberFont,
            switchOn: panel.prominentFill,
            switchOff: panel.rule,
            switchKnob: panel.prominentLabel,
            buttonFill: panel.headerButton,
            buttonBorder: panel.headerButtonBorder,
            primaryFill: panel.prominentFill,
            primaryLabel: panel.prominentLabel,
            segmentTrack: panel.chip,
            segmentSelected: panel.selectedSegment,
            clearButton: panel.inputBar
        )
    }()

    static let modern = modernPalette(.dark)
    static let modernLight = modernPalette(.light)

    private static func modernPalette(_ panel: ModernTheme) -> SettingsTheme {
        let light = panel == .light
        let ink = panel.text
        return SettingsTheme(
            style: .modern,
            appearance: light ? .light : .dark,
            sidebarWidth: 180,
            windowButtonCenter: CGPoint(x: 26, y: 22),
            pageTopInset: 0,
            pageHorizontalInset: 12,
            pageBottomInset: 14,
            cardGap: 8,
            background: panel.panel,
            sidebarBackground: panel.panel,
            cardTop: panel.cardTop,
            cardBottom: panel.cardBottom,
            cardPadding: EdgeInsets(top: 6, leading: 16, bottom: 6, trailing: 16),
            rowLeading: 0,
            rowTrailing: 0,
            rowHeight: 36,
            tallRowHeight: 48,
            raised: light ? .white : Color(settingsHex: 0x2A2E34),
            configBlock: .clear,
            inset: ink.opacity(light ? 0.06 : 0.08),
            band: .clear,
            line: ink.opacity(light ? 0.09 : 0.08),
            strongLine: ink.opacity(0.45),
            selection: ink.opacity(light ? 0.09 : 0.10),
            text: ink,
            secondaryText: panel.secondaryText,
            tertiaryText: panel.tertiaryText,
            ok: panel.strongText,
            success: panel.secondaryText,
            amber: light ? panel.attention : Color(settingsHex: 0xE7B369),
            red: panel.red,
            dropLine: panel.lampOn,
            tint: ink,
            pageTitle: SettingsFont.text(13, .semibold),
            pageTitleTracking: -0.13,
            label: SettingsFont.text(13, .medium),
            body: SettingsFont.text(13),
            mono: SettingsFont.number(11),
            caption: SettingsFont.text(11),
            tag: SettingsFont.text(11, .medium),
            sectionTitle: SettingsFont.text(13, .semibold),
            status: SettingsFont.text(11),
            fieldText: SettingsFont.number(11),
            fieldPrompt: SettingsFont.text(11),
            numberFont: { SettingsFont.number(11, $0) }
        )
    }
}

/// The modern style's two typefaces, the new panel's own (`ModernTheme`,
/// bundled in `Resources/Fonts` and registered by `AppFonts`): Schibsted
/// Grotesk for text, JetBrains Mono for digits, versions, paths and keys.
/// Chinese falls back to PingFang SC. Classic keeps the system font.
enum SettingsFont {
    static func text(_ size: CGFloat, _ weight: Font.Weight = .regular) -> Font {
        ModernTheme.text(size, weight)
    }

    static func number(_ size: CGFloat, _ weight: Font.Weight = .regular) -> Font {
        ModernTheme.mono(size, weight)
    }
}

extension EnvironmentValues {
    @Entry var settingsTheme: SettingsTheme = .classic
}

extension Color {
    /// `0xRRGGBB`, sRGB.
    init(settingsHex hex: UInt32) {
        self.init(
            .sRGB,
            red: Double((hex >> 16) & 0xFF) / 255,
            green: Double((hex >> 8) & 0xFF) / 255,
            blue: Double(hex & 0xFF) / 255
        )
    }
}

// MARK: - Text with digits

/// A line whose digit runs use the theme's number face (modern: 「26」 in
/// 「正常 · 26 分钟前」, versions, counts); classic draws it as plain text.
struct SettingsNumberText: View {
    let string: String
    var font: Font
    var numberSize: CGFloat = 11
    var weight: Font.Weight = .regular
    @Environment(\.settingsTheme) private var theme

    init(_ string: String, font: Font, numberSize: CGFloat = 11, weight: Font.Weight = .regular) {
        self.string = string
        self.font = font
        self.numberSize = numberSize
        self.weight = weight
    }

    var body: some View {
        Self.text(string, font: font, numberFont: theme.isModern ? SettingsFont.number(numberSize, weight) : nil)
    }

    /// Number runs in `numberFont`, the rest in `font` (see `runs`).
    static func text(_ string: String, font: Font, numberFont: Font?) -> Text {
        guard let numberFont else { return Text(string).font(font) }
        return runs(string).reduce(Text("")) { result, run in
            result + Text(run.text).font(run.isNumber ? numberFont : font)
        }
    }

    /// `string` cut into number and text runs. A number is digits and dots,
    /// with a following 「 (47)」 build number, so 「0.8.1 (47)」 is one run.
    static func runs(_ string: String) -> [(text: String, isNumber: Bool)] {
        let source = string as NSString
        var result: [(text: String, isNumber: Bool)] = []
        var location = 0
        for match in numberRuns.matches(in: string, range: NSRange(location: 0, length: source.length)) {
            if match.range.location > location {
                result.append((source.substring(with: NSRange(location: location, length: match.range.location - location)), false))
            }
            result.append((source.substring(with: match.range), true))
            location = match.range.location + match.range.length
        }
        if location < source.length {
            result.append((source.substring(from: location), false))
        }
        return result
    }

    private static let numberRuns = try! NSRegularExpression(pattern: "[0-9][0-9.]*(?: \\([0-9]+\\))?")
}

// MARK: - Cards and rows

/// A card. Classic: flat, no border, radius 10; rows carry their own inset.
/// Modern: the panel's card — a top-to-bottom gradient with a hairline top
/// highlight and a small shadow, 16 pt side padding.
struct SettingsCard<Content: View>: View {
    var padding: EdgeInsets?
    @ViewBuilder var content: Content
    @Environment(\.settingsTheme) private var theme

    var body: some View {
        VStack(alignment: .leading, spacing: 0) { content }
            .padding(padding ?? theme.cardPadding)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background { SettingsCardBackground() }
    }
}

struct SettingsCardBackground: View {
    @Environment(\.settingsTheme) private var theme

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 10, style: .continuous)
        if !theme.isModern {
            shape.fill(theme.cardTop)
        } else if theme.isLight {
            ModernCardBackground().environment(\.modernTheme, .light)
        } else {
            shape
                .fill(LinearGradient(colors: [theme.cardTop, theme.cardBottom], startPoint: .top, endPoint: .bottom))
                .overlay {
                    // `inset 0 1px 0 rgba(255,255,255,.07)`: a hairline along
                    // the top edge that follows the corners and fades out.
                    shape.strokeBorder(Color.white.opacity(0.07), lineWidth: 1)
                        .mask(LinearGradient(
                            stops: [.init(color: .white, location: 0), .init(color: .clear, location: 0.06)],
                            startPoint: .top, endPoint: .bottom
                        ))
                }
                .shadow(color: .black.opacity(0.45), radius: 1, y: 1)
        }
    }
}

/// The modern menu and the lifted quota row sit one level above the cards.
struct SettingsRaisedBackground: View {
    let cornerRadius: CGFloat
    let highlightEnd: CGFloat
    @Environment(\.settingsTheme) private var theme

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        if theme.isLight {
            shape.fill(theme.raised)
                .shadow(color: .black.opacity(0.18), radius: 11, y: 8)
                .overlay { shape.inset(by: -1).strokeBorder(Color.black.opacity(0.10), lineWidth: 1) }
        } else {
            shape.fill(LinearGradient(colors: [theme.raised, Color(settingsHex: 0x22262B)],
                                      startPoint: .top, endPoint: .bottom))
                .overlay {
                    shape.strokeBorder(Color.white.opacity(0.08), lineWidth: 1)
                        .mask(LinearGradient(
                            stops: [.init(color: .white, location: 0), .init(color: .clear, location: highlightEnd)],
                            startPoint: .top, endPoint: .bottom
                        ))
                }
                .shadow(color: .black.opacity(0.5), radius: 11, y: 8)
                .overlay { shape.inset(by: -1).strokeBorder(Color.black.opacity(0.45), lineWidth: 1) }
        }
    }
}

/// One card row. Classic: 44 pt (52 with a caption), 14 pt in from the left,
/// 12 from the right. Modern: 36 pt (48 with a caption) under a 1 pt rule
/// slot — the panel's 37 pt row — with the card's padding for its sides.
struct SettingsRow<Content: View>: View {
    var tall = false
    var spacing: CGFloat = 10
    @ViewBuilder var content: Content
    @Environment(\.settingsTheme) private var theme

    var body: some View {
        HStack(spacing: spacing) { content }
            .padding(.leading, theme.rowLeading)
            .padding(.trailing, theme.rowTrailing)
            .frame(minHeight: tall ? theme.tallRowHeight : theme.rowHeight)
            .padding(.top, theme.isModern ? 1 : 0)
    }
}

/// The hairline between rows. Classic: from the rows' text inset to the
/// card's edge. Modern: across the card's padded width.
///
/// Takes no height: like the design's `::before` / `border-top` rule it is
/// drawn over the top pixel of the row below, so rows keep their exact pitch.
struct SettingsSeparator: View {
    var leading: CGFloat?
    @Environment(\.settingsTheme) private var theme

    var body: some View {
        Color.clear
            .frame(height: 0)
            .overlay(alignment: .top) {
                theme.line
                    .frame(height: 1)
                    .padding(.leading, leading ?? (theme.isModern ? 0 : 14))
            }
            .zIndex(1)
    }
}

/// A row's label with an optional caption line.
struct SettingsRowLabel: View {
    let title: String
    var caption: String?
    var captionColor: Color?
    @Environment(\.settingsTheme) private var theme

    var body: some View {
        VStack(alignment: .leading, spacing: theme.isModern ? 2 : 1) {
            SettingsNumberText.text(
                title, font: theme.label,
                numberFont: theme.isModern ? SettingsFont.number(13) : nil
            )
            .foregroundStyle(theme.text)
            if let caption {
                Text(caption)
                    .font(theme.caption)
                    .foregroundStyle(captionColor ?? theme.secondaryText)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

/// Page title row: title, optional dim detail and optional trailing actions
/// (`.settingsHeader` buttons), all on one baseline. Modern: the panel's 44 pt
/// title bar, text at 28.
struct SettingsPageHeader<Detail: View, Trailing: View>: View {
    let title: String
    var advanced = false
    @ViewBuilder var detail: Detail
    @ViewBuilder var trailing: Trailing
    @Environment(\.settingsTheme) private var theme

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            HStack(spacing: theme.isModern ? 8 : 6) {
                Text(title)
                    .font(theme.pageTitle)
                    .tracking(theme.pageTitleTracking)
                    .foregroundStyle(theme.text)
                if advanced { SettingsAdvancedTag().offset(y: theme.isModern ? 0 : -1) }
            }
            detail
            Spacer(minLength: 0)
            trailing
        }
        .padding(.top, theme.isModern ? 0 : 1)
        // Modern: a fixed 20 pt line.
        .frame(height: theme.isModern ? 20 : nil)
        .padding(.horizontal, theme.isModern ? 16 : 2)
        .padding(.top, theme.isModern ? 12 : 0)
        .padding(.bottom, theme.isModern ? 12 : 10)
    }
}

extension SettingsPageHeader where Detail == EmptyView, Trailing == EmptyView {
    init(title: String, advanced: Bool = false) {
        self.init(title: title, advanced: advanced, detail: { EmptyView() }, trailing: { EmptyView() })
    }
}

/// A titled group of rows: the title above its card in both styles, the way
/// System Settings titles its grouped boxes. Every use follows a card, so the
/// title carries the space between the two cards itself.
struct SettingsSection<Content: View>: View {
    let title: String
    @ViewBuilder var content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            SettingsSectionTitle(title: title)
            SettingsCard { content }
        }
    }
}

/// A group title above its card.
///
/// Classic: one step smaller than the card's text, semibold, secondary color
/// (the About page Hogan liked, 2026-11-20).
///
/// Modern: System Settings' grouped header (2026-11-28; until then it was the
/// card's first line in secondary color, design hand-off §10, which read as
/// one more dimmed row). Same size as the rows, heavier, in the text color,
/// left-aligned with the card's text (28 pt). Measured on a native grouped
/// `Form` (macOS 27, dark): header text the rows' color, bold 13 pt, about
/// 32 pt from the box above and 11.5 pt from its own box (glyph edges), with
/// untitled boxes 12 pt apart. Here, at this window's 8 pt card gap: 16 pt
/// over the 20 pt line and 4 pt under it, so the glyphs sit about 20 pt
/// under the card above and 7 pt over their own card, and the two cards are
/// 40 pt apart.
struct SettingsSectionTitle: View {
    let title: String
    @Environment(\.settingsTheme) private var theme

    var body: some View {
        Text(title)
            .font(theme.sectionTitle)
            .foregroundStyle(theme.isModern ? theme.text : theme.secondaryText)
            .frame(height: theme.isModern ? 20 : nil)
            .padding(.horizontal, theme.isModern ? 16 : 2)
            .padding(.top, theme.isModern ? 16 : 18)
            .padding(.bottom, theme.isModern ? 4 : 7)
    }
}

/// A small chip after a title: 「高级」 after 数据目录, 「测试版」 after 导出诊断日志.
/// Classic: grey 「高级」, amber 「测试版」. Modern: both uncolored (amber means
/// "needs you" there), the panel's 18 pt pill.
struct SettingsTag: View {
    enum Kind { case advanced, testBuild }
    let kind: Kind
    @Environment(\.settingsTheme) private var theme

    var body: some View {
        let title = kind == .advanced ? "高级" : "测试版"
        if theme.isModern {
            Text(title)
                .font(theme.tag)
                .foregroundStyle(theme.secondaryText)
                .padding(.horizontal, 7)
                .frame(height: 18)
                .background { Capsule().fill(theme.inset) }
        } else if kind == .advanced {
            Text(title)
                .font(theme.tag)
                .foregroundStyle(theme.secondaryText)
                .padding(.horizontal, 4)
                .frame(height: 15)
                .background(theme.selection, in: RoundedRectangle(cornerRadius: 4, style: .continuous))
        } else {
            Text(title)
                .font(theme.tag)
                .foregroundStyle(theme.amber)
                .padding(.horizontal, 5)
                .frame(height: 16)
                .background(theme.amber.opacity(0.14), in: RoundedRectangle(cornerRadius: 4, style: .continuous))
        }
    }
}

struct SettingsAdvancedTag: View {
    var body: some View { SettingsTag(kind: .advanced) }
}

struct SettingsTestBuildTag: View {
    var body: some View { SettingsTag(kind: .testBuild) }
}

// MARK: - Status

enum SettingsStatusKind: Equatable {
    case ok, warning, error, none
}

/// 6 pt dot: ok / amber / red, or a hollow ring for "nothing found". Classic
/// ok is green; modern ok is a lit, uncolored dot.
struct SettingsStatusDot: View {
    let kind: SettingsStatusKind
    var dimmed = false
    @Environment(\.settingsTheme) private var theme

    var body: some View {
        Group {
            switch kind {
            case .ok: Circle().fill(theme.ok).opacity(dimmed ? (theme.isModern ? 0.45 : 0.6) : 1)
            case .warning: Circle().fill(theme.amber).opacity(dimmed && theme.isModern ? 0.45 : 1)
            case .error: Circle().fill(theme.red)
            case .none:
                Circle().strokeBorder(
                    theme.isModern ? theme.text.opacity(0.38) : theme.tertiaryText,
                    lineWidth: theme.isModern ? 1.5 : 1.2
                )
            }
        }
        .frame(width: 6, height: 6)
    }
}

struct SettingsSpinner: View {
    var body: some View {
        ProgressView()
            .controlSize(.mini)
            .frame(width: 12, height: 12)
    }
}

/// A check mark before a done state (「Key 已保存」, 「已复制」, the signed-in
/// email, 「已保存，正在同步」).
struct SettingsCheckMark: View {
    var size: CGFloat = 11
    @Environment(\.settingsTheme) private var theme

    var body: some View {
        Image(systemName: "checkmark")
            .font(.system(size: size, weight: .bold))
            .foregroundStyle(theme.ok)
    }
}

// MARK: - Switch

/// 30 × 18 switch, drawn here rather than the system switch so its size and
/// color match the design in every window state. Classic: the panel's green
/// (light: the light panel's system blue on a silver groove).
/// Modern: no green — on is a lit groove and a glowing knob, off a dark
/// groove and a dim knob.
struct SettingsSwitchStyle: ToggleStyle {
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.settingsTheme) private var theme

    func makeBody(configuration: Configuration) -> some View {
        Button {
            configuration.isOn.toggle()
        } label: {
            SettingsSwitchTrack(isOn: configuration.isOn)
                .contentShape(Capsule())
                .animation(.easeOut(duration: 0.12), value: configuration.isOn)
        }
        .buttonStyle(.plain)
        .opacity(isEnabled ? 1 : (theme.isModern ? 0.4 : 0.45))
        // VoiceOver hears a standard switch with the Toggle's label.
        .accessibilityRepresentation {
            Toggle(isOn: configuration.$isOn) { configuration.label }
        }
    }
}

/// The switch's drawing, also used by a dragged row's preview.
struct SettingsSwitchTrack: View {
    let isOn: Bool
    @Environment(\.settingsTheme) private var theme

    var body: some View {
        ZStack(alignment: isOn ? .trailing : .leading) {
            if !theme.isModern {
                Capsule()
                    .fill(isOn ? theme.switchOn : theme.switchOff)
                Circle()
                    .fill(theme.switchKnob)
                    .shadow(color: .black.opacity(0.3), radius: 0.75, y: 0.5)
                    .frame(width: 14, height: 14)
                    .padding(2)
            } else if theme.isLight {
                Capsule()
                    .fill(isOn
                        ? AnyShapeStyle(LinearGradient(
                            colors: [Color(settingsHex: 0x23282C), Color(settingsHex: 0x343A40)],
                            startPoint: .top, endPoint: .bottom))
                        : AnyShapeStyle(Color(settingsHex: 0xD6DADF)))
                    .overlay {
                        Capsule()
                            .strokeBorder(Color.black.opacity(isOn ? 0.35 : 0.12), lineWidth: 1)
                            .blur(radius: 1)
                            .offset(y: 1)
                            .clipShape(Capsule())
                    }
                Circle()
                    .fill(Color.white)
                    .shadow(color: .black.opacity(0.28), radius: 1, y: 1)
                    .frame(width: 14, height: 14)
                    .padding(2)
            } else {
                Capsule()
                    .fill(isOn
                        ? AnyShapeStyle(LinearGradient(
                            colors: [Color(settingsHex: 0x59616A), Color(settingsHex: 0x767F88)],
                            startPoint: .top, endPoint: .bottom))
                        : AnyShapeStyle(Color(settingsHex: 0x0D1013)))
                    .overlay {
                        // `inset 0 1px 2px` and the 1 pt lower lip.
                        Capsule()
                            .strokeBorder(Color.black.opacity(isOn ? 0.5 : 0.8), lineWidth: 1)
                            .blur(radius: 1)
                            .offset(y: 1)
                            .clipShape(Capsule())
                    }
                    .background {
                        Capsule().fill(Color.white.opacity(0.06)).offset(y: 1)
                    }
                Circle()
                    .fill(isOn
                        ? AnyShapeStyle(Color(settingsHex: 0xEEF0F2))
                        : AnyShapeStyle(LinearGradient(
                            colors: [Color(settingsHex: 0x3B4148), Color(settingsHex: 0x2A2F35)],
                            startPoint: .top, endPoint: .bottom)))
                    .overlay {
                        if !isOn {
                            Circle().strokeBorder(Color.white.opacity(0.12), lineWidth: 1)
                                .mask(LinearGradient(colors: [.white, .clear], startPoint: .top, endPoint: .center))
                        }
                    }
                    .shadow(color: .black.opacity(isOn ? 0.45 : 0.6), radius: 1, y: 1)
                    .shadow(color: isOn ? theme.text.opacity(0.45) : .clear, radius: 2.5)
                    .frame(width: 14, height: 14)
                    .padding(2)
            }
        }
        .frame(width: 30, height: 18)
    }
}

extension ToggleStyle where Self == SettingsSwitchStyle {
    static var settingsSwitch: SettingsSwitchStyle { SettingsSwitchStyle() }
}

// MARK: - Buttons

/// 24 pt button. Classic: faint fill and hairline, radius 6, 13 pt text; the
/// destructive ones in red. Modern: the panel's pill — 10 % ink, fully round,
/// 13 pt medium; no red (the system confirmation that follows says it); the
/// one button that matters most (「链接」 while unlinked) white on dark.
struct SettingsButtonStyle: ButtonStyle {
    enum Kind { case normal, danger, primary }
    var kind: Kind = .normal
    var square = false

    func makeBody(configuration: Configuration) -> some View {
        SettingsButtonBody(configuration: configuration, kind: kind, square: square)
    }
}

private struct SettingsButtonBody: View {
    let configuration: ButtonStyleConfiguration
    let kind: SettingsButtonStyle.Kind
    let square: Bool
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.settingsTheme) private var theme

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: theme.isModern ? 12 : 6, style: .continuous)
        configuration.label
            .font(font)
            .foregroundStyle(foreground)
            .lineLimit(1)
            .fixedSize()
            .padding(.horizontal, square ? 0 : (theme.isModern ? 11 : 10))
            .frame(width: square ? 24 : nil, height: 24)
            .background(background, in: shape)
            .overlay {
                if kind != .primary, !theme.isModern {
                    shape.strokeBorder(theme.buttonBorder, lineWidth: 1)
                }
            }
            .opacity(isEnabled ? (configuration.isPressed ? 0.75 : 1) : (theme.isModern ? 0.4 : 0.45))
            .contentShape(shape)
    }

    private var font: Font {
        if theme.isModern { return SettingsFont.text(13, kind == .primary ? .semibold : .medium) }
        return theme.body.weight(kind == .primary ? .medium : .regular)
    }

    private var foreground: Color {
        switch kind {
        case .normal: theme.text
        case .danger: theme.isModern ? theme.text : theme.red
        case .primary:
            if !theme.isModern { theme.primaryLabel } else { theme.isLight ? .white : Color(settingsHex: 0x16191C) }
        }
    }

    private var background: Color {
        guard theme.isModern else { return kind == .primary ? theme.primaryFill : theme.buttonFill }
        return kind == .primary ? theme.text : theme.text.opacity(0.10)
    }
}

extension ButtonStyle where Self == SettingsButtonStyle {
    static var settings: SettingsButtonStyle { SettingsButtonStyle() }
    static var settingsDanger: SettingsButtonStyle { SettingsButtonStyle(kind: .danger) }
    static var settingsPrimary: SettingsButtonStyle { SettingsButtonStyle(kind: .primary) }
    static var settingsSquare: SettingsButtonStyle { SettingsButtonStyle(square: true) }
}

/// Actions in a page's title row: small secondary text without a fill, like
/// 「更新数据」 and 「退出」 in the panel's footer, so they stay quieter than the
/// title. They brighten under the pointer.
struct SettingsHeaderButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        SettingsHeaderButtonBody(configuration: configuration)
    }
}

private struct SettingsHeaderButtonBody: View {
    let configuration: ButtonStyleConfiguration
    @State private var isHovered = false
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.settingsTheme) private var theme

    var body: some View {
        configuration.label
            .font(theme.caption)
            .foregroundStyle(isHovered && isEnabled ? theme.text : theme.secondaryText)
            .lineLimit(1)
            .fixedSize()
            .modernHitArea()
            .opacity(isEnabled ? (configuration.isPressed ? 0.6 : 1) : 0.45)
            .onHover { isHovered = $0 }
    }
}

extension ButtonStyle where Self == SettingsHeaderButtonStyle {
    static var settingsHeader: SettingsHeaderButtonStyle { SettingsHeaderButtonStyle() }
}

/// A button label with a leading symbol, or a spinner in its place while busy.
struct SettingsIconLabel: View {
    let title: String
    let systemImage: String
    var isBusy = false
    @Environment(\.settingsTheme) private var theme

    var body: some View {
        HStack(spacing: 5) {
            Image(systemName: systemImage)
                .font(.system(size: theme.isModern ? 10 : 11, weight: theme.isModern ? .semibold : .medium))
                .opacity(isBusy ? 0 : 1)
                // Hidden from VoiceOver, or the button reads as a busy indicator.
                .overlay { if isBusy { SettingsSpinner().accessibilityHidden(true) } }
            Text(title)
        }
    }
}

/// ＋ / － on the 数据目录 page. Classic: a borderless 22 pt icon in the
/// secondary color. Modern: a 22 pt round button like the panel's.
struct SettingsIconButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        SettingsIconButtonBody(configuration: configuration)
    }
}

private struct SettingsIconButtonBody: View {
    let configuration: ButtonStyleConfiguration
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.settingsTheme) private var theme

    var body: some View {
        configuration.label
            .font(.system(size: theme.isModern ? 10 : 12, weight: theme.isModern ? .semibold : .medium))
            .foregroundStyle(theme.isModern ? theme.text : theme.secondaryText)
            .frame(width: 22, height: 22)
            .background { Circle().fill(theme.isModern ? theme.text.opacity(0.10) : .clear) }
            .contentShape(Rectangle())
            .opacity(configuration.isPressed ? 0.6 : (theme.isModern && !isEnabled ? 0.4 : 1))
    }
}

// MARK: - Segmented control

/// A two-way choice (the ZCode region, the interface style). Classic: equal
/// pill segments on a faint track, the selected one raised. Modern: the
/// panel's period chips — 20 pt pills, the selected one lit.
struct SettingsSegmented<Value: Hashable>: View {
    let options: [(value: Value, title: String)]
    @Binding var selection: Value
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.settingsTheme) private var theme

    var body: some View {
        HStack(spacing: theme.isModern ? 2 : 0) {
            ForEach(options, id: \.value) { option in
                let isOn = option.value == selection
                Button {
                    selection = option.value
                } label: {
                    Text(option.title)
                        .font(theme.isModern ? SettingsFont.text(11, isOn ? .medium : .regular) : theme.body)
                        .foregroundStyle(theme.isModern && !isOn ? theme.secondaryText : theme.text)
                        .lineLimit(1)
                        .fixedSize()
                        .padding(.horizontal, theme.isModern ? 8 : 11)
                        .frame(height: theme.isModern ? 20 : 22)
                        .background {
                            if isOn {
                                if theme.isModern {
                                    Capsule().fill(theme.text.opacity(0.10))
                                } else {
                                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                                        .fill(theme.segmentSelected)
                                        .shadow(color: .black.opacity(0.14), radius: 1, y: 1)
                                        .overlay(
                                            RoundedRectangle(cornerRadius: 5, style: .continuous)
                                                .strokeBorder(theme.strongLine, lineWidth: 0.5)
                                        )
                                }
                            }
                        }
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(isOn ? .isSelected : [])
            }
        }
        .padding(theme.isModern ? 0 : 2)
        .background {
            if !theme.isModern {
                RoundedRectangle(cornerRadius: 7, style: .continuous).fill(theme.segmentTrack)
            }
        }
        .opacity(isEnabled ? 1 : 0.6)
        .fixedSize()
    }
}

// MARK: - Text field

/// An inset text field with a prompt while empty and an optional clear
/// button. Classic: 26 pt, dark fill, hairline, 12 pt mono text, 13 pt
/// prompt. Modern: the panel's date field — 24 pt, 8 % ink, radius 6, 11 pt,
/// a lit ring while editing.
struct SettingsTextField: View {
    let prompt: String
    @Binding var text: String
    var secure = false
    var showsClearButton = false
    var focus: FocusState<Bool>.Binding?
    @FocusState private var ownFocus: Bool
    @Environment(\.settingsTheme) private var theme

    private var isFocused: Bool { focus?.wrappedValue ?? ownFocus }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 6, style: .continuous)
        HStack(spacing: 6) {
            ZStack(alignment: .leading) {
                if text.isEmpty {
                    Text(prompt)
                        .font(theme.fieldPrompt)
                        .foregroundStyle(theme.tertiaryText)
                        .lineLimit(1)
                        .allowsHitTesting(false)
                }
                field
                    .textFieldStyle(.plain)
                    .font(theme.fieldText)
                    .foregroundStyle(theme.text)
            }
            if showsClearButton, !text.isEmpty {
                Button {
                    text = ""
                } label: {
                    if theme.isModern {
                        Image(systemName: "xmark")
                            .font(.system(size: 7, weight: .heavy))
                            .foregroundStyle(theme.background)
                            .frame(width: 14, height: 14)
                            .background { Circle().fill(theme.text.opacity(0.16)) }
                            .contentShape(Circle())
                    } else {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 13))
                            .foregroundStyle(theme.clearButton)
                            .contentShape(Circle())
                    }
                }
                .buttonStyle(.plain)
                .help("清空")
                .accessibilityLabel("清空")
            }
        }
        .padding(.leading, theme.isModern ? 8 : 9)
        .padding(.trailing, showsClearButton && !text.isEmpty ? (theme.isModern ? 5 : 6) : (theme.isModern ? 8 : 9))
        .frame(height: theme.isModern ? 24 : 26)
        .background(theme.inset, in: shape)
        .overlay {
            if theme.isModern {
                if isFocused { shape.inset(by: -1.5).strokeBorder(theme.strongLine, lineWidth: 1.5) }
            } else {
                shape.strokeBorder(theme.strongLine, lineWidth: 1)
            }
        }
    }

    @ViewBuilder
    private var field: some View {
        if let focus {
            if secure {
                SecureField("", text: $text).focused(focus)
            } else {
                TextField("", text: $text).focused(focus)
            }
        } else if secure {
            SecureField("", text: $text).focused($ownFocus)
        } else {
            TextField("", text: $text).focused($ownFocus)
        }
    }
}
