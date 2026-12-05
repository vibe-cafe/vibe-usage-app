import SwiftUI

extension EnvironmentValues {
    @Entry var modernTheme: ModernTheme = .dark
}

/// Each native panel owns its palette. Both appearances share metrics and typefaces.
enum ModernTheme {
    case dark, light

    var colorScheme: ColorScheme { self == .light ? .light : .dark }

    // MARK: Panel

    static let panelWidth: CGFloat = 520
    static let panelCornerRadius: CGFloat = 16
    /// Cards sit 12 pt from the panel edge and pad 16 pt, so every text edge
    /// lines up at 28 pt.
    static let cardInset: CGFloat = 12
    static let cardPadding: CGFloat = 16
    static let textInset: CGFloat = 28
    static let cardSpacing: CGFloat = 8
    static let cardCornerRadius: CGFloat = 10
    /// Height of the sign-in area and of the chart including its axis.
    static let cardBodyHeight: CGFloat = 148

    // MARK: Surfaces

    var panel: Color { Color(settingsHex: self == .light ? 0xE4E6E9 : 0x131619) }
    var cardTop: Color { Color(settingsHex: self == .light ? 0xF4F5F7 : 0x1E2227) }
    var cardBottom: Color { Color(settingsHex: self == .light ? 0xEFF1F3 : 0x181B1F) }
    /// The card's middle tone, the ring that cuts a corner badge out of its icon tile.
    /// Keep it between `cardTop` and `cardBottom`.
    var badgeRing: Color { Color(settingsHex: self == .light ? 0xF2F3F5 : 0x1C1F24) }
    /// The filter menu's selection lamp.
    var well: Color { Color(settingsHex: self == .light ? 0xD5D8DD : 0x0D1013) }
    var lampOn: Color { Color(settingsHex: self == .light ? 0x171B1E : 0xEEF0F2) }
    var lampOff: Color { Color(settingsHex: self == .light ? 0xECEEF0 : 0x2B3036) }

    // MARK: Text

    var text: Color { Color(settingsHex: self == .light ? 0x171B1E : 0xE7EBEE) }
    /// Names that sit just below primary (the error label, row icons).
    var strongText: Color { text.opacity(0.86) }
    var secondaryText: Color { text.opacity(self == .light ? 0.68 : 0.62) }
    /// Units and small icons.
    var tertiaryText: Color { text.opacity(self == .light ? 0.56 : 0.5) }
    var mutedFigure: Color { text.opacity(self == .light ? 0.46 : 0.3) }
    /// Vertical separators in the header and footer.
    var separator: Color { text.opacity(0.14) }
    var hairline: Color { text.opacity(0.1) }
    /// Fill of a chip (「发现更新」, the selected period).
    var chip: Color { text.opacity(0.1) }
    /// A loading block where a number will be (134).
    var placeholder: Color { text.opacity(0.07) }
    /// Label of the one prominent button, on a `text`-colored capsule.
    var prominentLabel: Color { self == .light ? .white : Color(settingsHex: 0x16191C) }

    // MARK: Accents

    var attention: Color { Color(settingsHex: self == .light ? 0xAA691B : 0xD2BC8A) }
    var red: Color { Color(settingsHex: self == .light ? 0xB63B32 : 0xE8796C) }
    var ink: Color { Color(settingsHex: self == .light ? 0x2C3136 : 0xEDE9E1) }
    var inkOff: Color { self == .light ? text.opacity(0.16) : ink.opacity(0.13) }

    // MARK: Type

    /// Schibsted Grotesk; Chinese falls back to PingFang SC (see `mediumText`).
    static func text(_ size: CGFloat, _ weight: Font.Weight = .regular) -> Font {
        switch weight {
        case .semibold, .bold, .heavy, .black: .custom("SchibstedGrotesk-SemiBold", fixedSize: size)
        case .medium: face(mediumText, size)
        default: .custom("SchibstedGrotesk-Regular", fixedSize: size)
        }
    }

    func figure(_ size: CGFloat) -> Font { .custom(figureFace, fixedSize: size) }
    static let figureTracking: CGFloat = -0.06
    var figureFace: String { self == .light ? "JetBrainsMono-Regular" : "JetBrainsMono-Light" }
    /// A big number's unit and currency sign (#257): one weight above the
    /// digits, so at six tenths of their size the strokes match.
    var figureUnitFace: String { self == .light ? "JetBrainsMono-Medium" : "JetBrainsMono-Regular" }

    /// JetBrains Mono, for every number.
    static func mono(_ size: CGFloat, _ weight: Font.Weight = .regular) -> Font {
        switch weight {
        case .ultraLight, .thin, .light: .custom("JetBrainsMono-Light", fixedSize: size)
        case .medium, .semibold, .bold, .heavy, .black: face(mediumMono, size)
        default: .custom("JetBrainsMono-Regular", fixedSize: size)
        }
    }

    /// Neither typeface has Chinese, so CoreText draws it in PingFang SC at
    /// the weight nearest the face's own. For the medium (500) faces that is
    /// PingFang Medium, a step heavier than the design, which the browser drew
    /// with PingFang Regular. The medium faces therefore take the regular
    /// face's fallback list (cascade list): the same fonts in the same order,
    /// a step lighter, so only the fallback changes and Latin letters, digits
    /// and the faces' own symbols keep the medium glyphs. The regular (400)
    /// and semibold (600) faces already land on the design's PingFang weight.
    ///
    /// Font descriptors are immutable and safe to share across threads
    /// (CoreText), hence `nonisolated(unsafe)`.
    private nonisolated(unsafe) static let mediumText =
        mediumFace("SchibstedGrotesk-Medium", fallbackLike: "SchibstedGrotesk-Regular")
    private nonisolated(unsafe) static let mediumMono =
        mediumFace("JetBrainsMono-Medium", fallbackLike: "JetBrainsMono-Regular")

    private static func mediumFace(_ name: String, fallbackLike regular: String) -> CTFontDescriptor {
        let regularFont = CTFontCreateWithName(regular as CFString, 13, nil)
        let fallback = CTFontCopyDefaultCascadeListForLanguages(regularFont, Locale.preferredLanguages as CFArray)
        var attributes: [CFString: Any] = [kCTFontNameAttribute: name]
        if let fallback { attributes[kCTFontCascadeListAttribute] = fallback }
        return CTFontDescriptorCreateWithAttributes(attributes as CFDictionary)
    }

    private static func face(_ descriptor: CTFontDescriptor, _ size: CGFloat) -> Font {
        Font(CTFontCreateWithFontDescriptor(descriptor, size, nil))
    }
}

/// The card surface: a top-to-bottom gradient, a 7% white highlight along the
/// top edge and a tight drop shadow (design §4).
struct ModernCardBackground: View {
    @Environment(\.modernTheme) private var theme
    var body: some View {
        let shape = RoundedRectangle(cornerRadius: ModernTheme.cardCornerRadius, style: .continuous)
        if theme == .light {
            shape.fill(theme.cardBottom)
                .overlay(alignment: .top) {
                    LinearGradient(colors: [theme.cardTop, theme.cardBottom], startPoint: .top, endPoint: .bottom)
                        .frame(height: 260)
                }
                .clipShape(shape)
                // The 260 pt gradient hangs below a shorter card; the clip
                // hides it but clicks still landed on it. 订阅配额 sits above
                // 近期消耗 (zIndex 1), so in light every control in 近期消耗's
                // title row was dead (#255). Clicks stop at the card's edge.
                .contentShape(shape)
                .shadow(color: theme.text.opacity(0.1), radius: 1, y: 1)
        } else {
            darkCard(shape)
        }
    }

    private func darkCard(_ shape: RoundedRectangle) -> some View {
        shape
            .fill(LinearGradient(colors: [theme.cardTop, theme.cardBottom],
                                 startPoint: .top, endPoint: .bottom))
            .overlay {
                // `inset 0 1px 0 rgba(255,255,255,.07)`: a one-point line along
                // the top edge that thins out down the corners.
                shape
                    .strokeBorder(Color.white.opacity(0.07), lineWidth: 1)
                    .mask(alignment: .top) {
                        LinearGradient(colors: [.white, .clear], startPoint: .top, endPoint: .bottom)
                            .frame(height: ModernTheme.cardCornerRadius)
                    }
            }
            .shadow(color: .black.opacity(0.45), radius: 1, x: 0, y: 1)
    }
}
