import SwiftUI

/// The selection button spans the row, with a separate native menu at its trailing edge.
struct SettingsSkinRow: View {
    let title: String
    let caption: String
    var captionColor: Color?
    let isSelected: Bool
    var selectable = true
    let menu: [SkinMenuItem]
    let choose: (SkinMenuItem) -> Void
    let select: () -> Void
    @State private var isHovered = false
    @Environment(\.settingsTheme) private var theme

    var body: some View {
        row(buttonStyle: SkinRowButtonStyle(isHovered: isHovered))
    }

    func row(buttonStyle: some ButtonStyle) -> some View {
        Button(action: select) {
            SettingsRow(tall: true) {
                HStack(spacing: 10) {
                    SettingsRowLabel(title: title, caption: caption, captionColor: captionColor)
                    Spacer(minLength: 8)
                    SettingsCheckMark()
                        .opacity(isSelected ? 1 : 0)
                        .accessibilityHidden(true)
                }
                Color.clear.frame(width: 22, height: 22)
            }
        }
        .buttonStyle(buttonStyle)
        .disabled(!selectable)
        .opacity(selectable ? 1 : 0.45)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .overlay(alignment: .trailing) {
            SkinMenuButton(items: menu, choose: choose)
                .padding(.trailing, theme.rowTrailing)
                .padding(.top, theme.isModern ? 1 : 0)
        }
        .onHover { isHovered = $0 }
    }
}

private struct SkinRowButtonStyle: ButtonStyle {
    let isHovered: Bool
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.settingsTheme) private var theme

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .background {
                RoundedRectangle(cornerRadius: theme.isModern ? 6 : 0, style: .continuous)
                    .fill(theme.hoverInk.opacity(backgroundOpacity(isPressed: configuration.isPressed)))
                    .padding(.horizontal, theme.isModern ? -8 : 0)
                    .animation(.easeOut(duration: 0.12), value: configuration.isPressed)
            }
            // Match the plain button's dimming in addition to the row's 0.45 opacity.
            .opacity(isEnabled ? 1 : 0.5)
            .contentShape(Rectangle())
    }

    private func backgroundOpacity(isPressed: Bool) -> Double {
        guard isEnabled else { return 0 }
        let hoverOpacity = theme.isModern ? 0.05 : 0.04
        if isPressed { return hoverOpacity + 0.04 }
        return isHovered ? hoverOpacity : 0
    }
}

/// A skin's ⋯ button: the native menu, opened under the button.
private struct SkinMenuButton: View {
    let items: [SkinMenuItem]
    let choose: (SkinMenuItem) -> Void
    @State private var anchor = SkinMenuAnchor.Box()

    var body: some View {
        Button {
            anchor.popUp(items, choose: choose)
        } label: {
            Image(systemName: "ellipsis")
        }
        .buttonStyle(SettingsIconButtonStyle())
        .background(SkinMenuAnchor(box: anchor).allowsHitTesting(false))
        .help("更多")
        .accessibilityLabel("更多")
    }
}

/// The view the menu opens under.
private struct SkinMenuAnchor: NSViewRepresentable {
    @MainActor
    final class Box: NSObject {
        weak var view: NSView?
        private var choose: ((SkinMenuItem) -> Void)?
        private var items: [SkinMenuItem] = []

        func popUp(_ items: [SkinMenuItem], choose: @escaping (SkinMenuItem) -> Void) {
            guard let view else { return }
            self.items = items
            self.choose = choose
            let menu = NSMenu()
            menu.appearance = view.effectiveAppearance
            menu.autoenablesItems = false
            for (index, item) in items.enumerated() {
                if item == .delete, index > 0 { menu.addItem(.separator()) }
                let entry = NSMenuItem(title: item.title, action: #selector(chosen(_:)), keyEquivalent: "")
                entry.target = self
                entry.tag = index
                menu.addItem(entry)
            }
            // Returns once the menu closes; a choice has run by then.
            menu.popUp(positioning: nil, at: NSPoint(x: 0, y: view.isFlipped ? view.bounds.maxY + 4 : -4), in: view)
            self.choose = nil
        }

        @objc private func chosen(_ sender: NSMenuItem) {
            choose?(items[sender.tag])
        }
    }

    let box: Box

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        box.view = view
        return view
    }

    func updateNSView(_ view: NSView, context: Context) {
        box.view = view
    }
}
