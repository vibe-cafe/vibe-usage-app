import AppKit
import SwiftUI

/// The panel while a skin owns it: the native window background, which
/// follows the skin's light or dark appearance, and over it the skin's web
/// view, hidden until its entry page has loaded so nothing flashes white.
/// The page paints its own background once shown.
///
/// While a subscription's quota read is paused for a network reason, the
/// bottom line is the app's own (`SkinPauseLine`): the web view gives up that
/// height, so the panel keeps its size and the page's own bottom bar moves
/// up, still clickable. The page cannot cover it.
struct SkinPanelView: View {
    let skin: SkinPanel
    var maxHeight: CGFloat = .infinity
    @Environment(AppState.self) private var appState

    var body: some View {
        let pause = QuotaStatusText.networkPauseLine(appState.rateLimits, enabled: appState.quotaCardProviders)
        VStack(spacing: 0) {
            ZStack {
                Color(nsColor: .windowBackgroundColor)
                GeometryReader { bounds in
                    ZStack(alignment: .topTrailing) {
                        ForEach(skin.mountedViews, id: \.self) { view in
                            let current = view === skin.surface?.view
                            let staged = current ? nil : skin.stagedSize
                            let shown = current && skin.phase == .ready
                            let stagedHeight = staged.map { min($0.height, maxHeight) - (pause == nil ? 0 : SkinPauseLine.height) }
                            SkinWebViewHost(view: view)
                                .frame(width: staged?.width ?? bounds.size.width,
                                       height: max(0, stagedHeight ?? bounds.size.height))
                                // Keep the staged WKWebView drawable behind the opaque outgoing panel.
                                .background(Color(nsColor: .windowBackgroundColor))
                                .opacity(shown || staged != nil ? 1 : 0)
                                .allowsHitTesting(shown && skin.acceptsPageInput)
                                .accessibilityHidden(!shown)
                        }
                    }
                    .frame(width: bounds.size.width, height: bounds.size.height, alignment: .topTrailing)
                }
                .clipped()
            }
            if let pause { SkinPauseLine(text: pause) }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .transformEnvironment(\.colorScheme) { scheme in
            if let appearance = appState.appearance.windowOverride(for: .skin) {
                scheme = appearance == .light ? .light : .dark
            }
        }
    }
}

/// Puts the surface's own web view on screen; the surface keeps owning it.
struct SkinWebViewHost: NSViewRepresentable {
    let view: NSView

    func makeNSView(context: Context) -> NSView { view }
    func updateNSView(_ nsView: NSView, context: Context) {}
}

/// The skin panel's native bottom line while quota reads are paused (#195):
/// the shared reason (the egress region appears only here, never in the
/// skin's data) or 「已暂停读取 N 个订阅」. Centered like a Finder status
/// bar, in the system's colors, which follow its appearance.
struct SkinPauseLine: View {
    static let height: CGFloat = 28
    let text: String

    var body: some View {
        VStack(spacing: 0) {
            Divider()
            Text(text)
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
                .padding(.horizontal, 12)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(height: Self.height)
        .background(Color(nsColor: .windowBackgroundColor))
        .accessibilityElement(children: .combine)
    }
}

/// The base panel's first line after the selected skin failed (#195):
/// 「皮肤出错，已切回默认面板」 and 「重试」. Content, like the style banners:
/// the classic panel keeps its 620 pt and the rest moves down; the new panel
/// grows by the line and the card spacing. The reason is on the 皮肤 page.
struct SkinFailureNotice: View {
    static let message = "皮肤出错，已切回默认面板"
    static let retryTitle = "重试"
    /// The new panel's line (its switch-back banner's height).
    static let modernHeight: CGFloat = 36

    let style: InterfaceStyle
    let retry: () -> Void
    @Environment(AppState.self) private var appState

    func usesLightPalette(_ appearance: AppearancePreference) -> Bool {
        let surface: AppearancePreference.Surface = style == .classic ? .classicPanel : .modernPanel
        return appearance.windowOverride(for: surface) == .light
    }

    var body: some View {
        let light = usesLightPalette(appState.appearance)
        switch style {
        case .classic: classic(light: light)
        case .modern: modern(light: light)
        }
    }

    /// The classic custom-date bar's container (`ClassicStyleReminderBanner`).
    private func classic(light: Bool) -> some View {
        HStack(spacing: 4) {
            Text(Self.message)
                .font(.system(size: 12))
                .foregroundStyle(Color(white: light ? 0.18 : 0.82))
                .lineLimit(1)
            Spacer(minLength: 8)
            Button(action: retry) {
                Text(Self.retryTitle)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(light ? Color.white : .black)
                    .padding(.horizontal, 10)
                    .frame(height: 24)
                    .background(light ? Color.black : .white)
                    .clipShape(Capsule())
            }
            .buttonStyle(.plain)
        }
        .padding(.leading, 11)
        .padding(.trailing, 7)
        .padding(.vertical, 7)
        .background(Color(white: light ? 0.92 : 0.08))
        .clipShape(RoundedRectangle(cornerRadius: 4))
        .overlay(RoundedRectangle(cornerRadius: 4).stroke(Color(white: light ? 0.86 : 0.14), lineWidth: 1))
    }

    /// The switch-back banner's container, with the quota card's 「重试」 chip.
    private func modern(light: Bool) -> some View {
        HStack(spacing: 8) {
            Text(Self.message)
                .font(ModernTheme.text(13))
                .foregroundStyle(light ? Color.black.opacity(0.72) : ModernTheme.secondaryText)
                .lineLimit(1)
            Spacer(minLength: 0)
            Button(action: retry) {
                Text(Self.retryTitle)
                    .font(ModernTheme.text(11, .medium))
                    .foregroundStyle(light ? Color.black : ModernTheme.text)
                    .padding(.horizontal, 11)
                    .frame(height: 22)
                    .background(Capsule().fill(light ? Color.black.opacity(0.08) : ModernTheme.chip))
                    .contentShape(Capsule())
            }
            .buttonStyle(.plain)
        }
        .padding(.leading, ModernTheme.textInset - ModernTheme.cardInset)
        .padding(.trailing, 7)
        .frame(height: Self.modernHeight)
        .background(
            RoundedRectangle(cornerRadius: ModernTheme.cardCornerRadius, style: .continuous)
                .fill(light ? Color(white: 0.94) : ModernTheme.text.opacity(0.06))
        )
    }
}
