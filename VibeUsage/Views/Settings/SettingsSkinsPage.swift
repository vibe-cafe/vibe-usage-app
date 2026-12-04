import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// 皮肤 (#192, only while web skins are switched on): the default panel,
/// named after the current base style, then every listed skin with its
/// author and version. A click takes effect at once and is remembered. A
/// skin that fell back or does not load says why under its name; after a
/// failed host check the header says so and no skin can be chosen this run.
/// One secondary line under the list names the way back that always works
/// (#195).
///
/// Management (#196): 「导入…」 and a folder or ZIP dropped on the page
/// take the same path; each skin's ⋯ menu shows the installed copy in
/// Finder, copies it or deletes it (a built-in skin is only copied);
/// 「新建皮肤」 copies the template and shows it in Finder. A same-id import
/// asks 「替换」 / 「另存为新皮肤」 / 「取消」; a failure is one red line.
struct SettingsSkinsPage: View {
    @Environment(AppState.self) private var appState
    @Environment(\.skinPanel) private var skinPanel
    @Environment(\.settingsTheme) private var theme
    @State private var dropTargeted = false
    /// The guide's copy: `true` copied, `false` failed, shown on the button for a moment.
    @State private var guideCopied: Bool?
    @State private var guideCopies = 0

    var body: some View {
        let unsupported = skinPanel?.unsupported == true
        SettingsPageScroll {
            SettingsPageHeader(title: SettingsPage.skins.title) {
                if unsupported {
                    Text("这个系统版本暂不支持皮肤")
                        .font(theme.isModern ? theme.caption : theme.body)
                        .foregroundStyle(theme.secondaryText)
                }
            } trailing: {
                HStack(spacing: 8) {
                    Button("导入…", action: chooseImport)
                        .buttonStyle(.settings)
                    Button("新建皮肤") {
                        let skinPanel = skinPanel
                        Task { await skinPanel?.createSkin() }
                    }
                    .buttonStyle(.settings)
                }
            }
            SettingsCard {
                SettingsSkinRow(
                    title: "默认面板（\(appState.interfaceStyle.current.displayName)）",
                    isSelected: appState.selectedSkinID == nil
                ) { skinPanel?.select(nil) }
                ForEach(skinPanel?.skins ?? [], id: \.id) { skin in
                    let problem = skinPanel?.problems[skin.id] ?? skinPanel?.loadErrors[skin.id]
                    SettingsSeparator()
                    SettingsSkinRow(
                        title: skin.name, caption: problem ?? "\(skin.author) · \(skin.version)",
                        captionColor: problem == nil ? nil : theme.amber,
                        isSelected: appState.selectedSkinID == skin.id, selectable: !unsupported,
                        menu: skinPanel?.menuItems(for: skin.id) ?? [],
                        choose: { item in perform(item, on: skin.id) }
                    ) { skinPanel?.select(skin.id) }
                }
            }
            .overlay {
                if dropTargeted {
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .strokeBorder(theme.text.opacity(0.5), lineWidth: 2)
                }
            }
            if let error = skinPanel?.manageError {
                Text(error)
                    .font(theme.caption)
                    .foregroundStyle(theme.red)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, theme.cardPadding.leading + theme.rowLeading)
                    .padding(.top, 8)
            }
            if skinPanel?.showsFirstDropNotice == true {
                Text("一次只导入一个。")
                    .font(theme.caption)
                    .foregroundStyle(theme.secondaryText)
                    .padding(.horizontal, theme.cardPadding.leading + theme.rowLeading)
            }
            HStack(spacing: 8) {
                Text("右键菜单栏图标可恢复默认面板")
                Spacer(minLength: 0)
                Button {
                    guideCopied = SkinAuthorGuide.copy()
                    guideCopies += 1
                    let copy = guideCopies
                    Task {
                        try? await Task.sleep(for: .seconds(2))
                        if guideCopies == copy { guideCopied = nil }
                    }
                } label: {
                    switch guideCopied {
                    case true?:
                        HStack(spacing: 5) {
                            SettingsCheckMark()
                            Text("已复制")
                        }
                    case false?: Text("复制失败")
                    case nil: Text("复制给 AI 的说明")
                    }
                }
                .buttonStyle(.settings)
            }
            .font(theme.caption)
            .foregroundStyle(theme.secondaryText)
            .padding(.horizontal, theme.cardPadding.leading + theme.rowLeading)
            .padding(.top, 8)
        }
        .dropDestination(for: URL.self) { urls, _ in
            guard !urls.isEmpty, let skinPanel else { return false }
            Task { await skinPanel.importDroppedSkins(urls) }
            return true
        } isTargeted: { dropTargeted = $0 }
        // Files edited in Finder since: the reasons under the skins.
        .onAppear { skinPanel?.skinPickerVisible(true) }
        .onDisappear { skinPanel?.skinPickerVisible(false) }
        .task { await skinPanel?.refreshList() }
        .alert(
            "要替换已安装的“\(skinPanel?.pendingConflict?.installedName ?? "")”吗？",
            isPresented: Binding(get: { skinPanel?.pendingConflict != nil },
                                 set: { if !$0 { skinPanel?.pendingConflict = nil } }),
            presenting: skinPanel?.pendingConflict
        ) { conflict in
            Button("替换") { resolve(conflict, .replace) }
            Button("另存为新皮肤") { resolve(conflict, .saveAsNew) }
            Button("取消", role: .cancel) { resolve(conflict, .cancel) }
        } message: { _ in
            Text("原来那份会移到废纸篓。")
        }
    }

    private func chooseImport() {
        guard let skinPanel else { return }
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [.folder, .zip]
        panel.prompt = "导入"
        panel.begin { response in
            guard response == .OK, let url = panel.url else { return }
            Task { @MainActor in await skinPanel.importSkin(at: url) }
        }
    }

    private func perform(_ item: SkinMenuItem, on id: String) {
        guard let skinPanel else { return }
        Task {
            switch item {
            case .preview:
                if let skin = skinPanel.skins.first(where: { $0.id == id }) { skinPanel.preview(skin)?.showWindow() }
            case .showInFinder: await skinPanel.showInFinder(id)
            case .duplicate: await skinPanel.duplicateSkin(id)
            case .delete: await skinPanel.deleteSkin(id)
            }
        }
    }

    private func resolve(_ conflict: SkinConflict, _ choice: SkinPanel.ConflictChoice) {
        guard let skinPanel else { return }
        Task { await skinPanel.resolveConflict(conflict, as: choice) }
    }
}

/// One choice: the row is the button, lightening under the pointer like the
/// 关于 page's links; a check mark ends the chosen one. A skin's row ends
/// with its ⋯ menu; the default panel's keeps that place empty, so the check
/// marks line up.
struct SettingsSkinRow: View {
    let title: String
    var caption: String?
    var captionColor: Color?
    let isSelected: Bool
    var selectable = true
    /// Nil for the default panel, which has no menu.
    var menu: [SkinMenuItem]?
    var choose: (SkinMenuItem) -> Void = { _ in }
    let select: () -> Void
    @State private var isHovered = false
    @Environment(\.settingsTheme) private var theme

    var body: some View {
        row(buttonStyle: SkinRowButtonStyle(isHovered: isHovered))
    }

    func row(buttonStyle: some ButtonStyle) -> some View {
        Button(action: select) {
            SettingsRow(tall: caption != nil) {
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
            if let menu {
                SkinMenuButton(items: menu, choose: choose)
                    .padding(.trailing, theme.rowTrailing)
                    .padding(.top, theme.isModern ? 1 : 0)
            }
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
                    .fill(Color.white.opacity(backgroundOpacity(isPressed: configuration.isPressed)))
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
