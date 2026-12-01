import AppKit
import SwiftUI

/// The panel while a skin owns it: the native window background, which
/// follows the system's light or dark appearance, and over it the skin's web
/// view, hidden until its entry page has loaded so nothing flashes white.
/// The page paints its own background once shown.
struct SkinPanelView: View {
    let skin: SkinPanel

    var body: some View {
        ZStack {
            Color(nsColor: .windowBackgroundColor)
            if let surface = skin.surface {
                SkinWebViewHost(view: surface.view)
                    .opacity(skin.phase == .ready ? 1 : 0)
                    .allowsHitTesting(skin.phase == .ready)
                    // A new view is a new page: never reuse the old host.
                    .id(ObjectIdentifier(surface))
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// Puts the surface's own web view on screen; the surface keeps owning it.
private struct SkinWebViewHost: NSViewRepresentable {
    let view: NSView

    func makeNSView(context: Context) -> NSView { view }
    func updateNSView(_ nsView: NSView, context: Context) {}
}
