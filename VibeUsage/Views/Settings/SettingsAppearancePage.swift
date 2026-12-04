import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct SettingsAppearancePage: View {
    @Environment(AppState.self) private var appState
    @Environment(\.skinPanel) private var skinPanel
    @Environment(\.settingsTheme) private var theme
    @State private var dropTargeted = false
    @State private var guideCopied: Bool?
    @State private var guideCopies = 0

    var body: some View {
        SettingsPageScroll {
            SettingsPageHeader(title: SettingsPage.appearance.title)
            if appState.appearance.appliesToWindows {
                appearanceChoices
            }
            SettingsSectionTitle(title: "面板")
            if let skinPanel {
                previewPanelSettings(skinPanel)
            } else {
                SettingsCard { nativeRows }
            }
        }
        .dropDestination(for: URL.self) { urls, _ in
            guard let skinPanel, skinPanel.appearanceTab == .skins, !urls.isEmpty else { return false }
            Task { await skinPanel.importDroppedSkins(urls) }
            return true
        } isTargeted: { targeted in
            dropTargeted = targeted && skinPanel?.appearanceTab == .skins
        }
    }

    private var appearanceChoices: some View {
        let panelStyle: InterfaceStyle = appState.selectedSkinID == nil ? appState.interfaceStyle.current : .modern
        return SettingsCard {
            AppearanceChoices(preference: appState.appearance, panelStyle: panelStyle)
                .id(panelStyle)
                .padding(.top, theme.isModern ? 8 : 14)
                .padding(.bottom, theme.isModern ? 6 : 12)
                .padding(.horizontal, theme.isModern ? 0 : 14)
            if panelStyle == .classic {
                Text("经典面板只有深色")
                    .font(theme.caption)
                    .foregroundStyle(theme.secondaryText)
                    .frame(maxWidth: .infinity)
                    .padding(.bottom, theme.isModern ? 6 : 12)
            }
        }
    }

    private func previewPanelSettings(_ panel: SkinPanel) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            SettingsCard { quotaModeRow }
                .padding(.bottom, theme.cardGap)
            SettingsCard {
                SettingsRow {
                    SettingsPanelTabs(panel: panel)
                    Spacer(minLength: 8)
                    if panel.appearanceTab == .skins {
                        Button("导入…") { chooseImport(into: panel) }
                            .buttonStyle(.settings)
                        Button("新建皮肤") {
                            Task { await panel.createSkin() }
                        }
                        .buttonStyle(.settings)
                    }
                }
                SettingsSeparator()
                if panel.appearanceTab == .native {
                    nativeRows
                } else {
                    skinRows(panel)
                        .onAppear { panel.skinPickerVisible(true) }
                        .onDisappear { panel.skinPickerVisible(false) }
                        .task { await panel.refreshList() }
                }
            }
            .overlay {
                if dropTargeted {
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .strokeBorder(theme.text.opacity(0.5), lineWidth: 2)
                }
            }
            if panel.appearanceTab == .skins { skinNotices(panel) }
        }
        .alert(
            "要替换已安装的“\(panel.pendingConflict?.installedName ?? "")”吗？",
            isPresented: Binding(get: { panel.pendingConflict != nil },
                                 set: { if !$0 { panel.pendingConflict = nil } }),
            presenting: panel.pendingConflict
        ) { conflict in
            Button("替换") { resolve(conflict, .replace, in: panel) }
            Button("另存为新皮肤") { resolve(conflict, .saveAsNew, in: panel) }
            Button("取消", role: .cancel) { resolve(conflict, .cancel, in: panel) }
        } message: { _ in
            Text("原来那份会移到废纸篓。")
        }
    }

    // MARK: 原生面板

    @ViewBuilder private var nativeRows: some View {
        if appState.interfaceStyle.canSelect {
            SettingsRow {
                SettingsRowLabel(title: "样式")
                Spacer(minLength: 8)
                SettingsSegmented(
                    options: [(InterfaceStyle.modern, InterfaceStyle.modern.displayName),
                              (.classic, InterfaceStyle.classic.displayName)],
                    selection: Binding(
                        get: { appState.interfaceStyle.current },
                        set: { appState.selectInterfaceStyle($0) }
                    )
                )
                .accessibilityLabel("样式")
            }
            SettingsSeparator()
        }
        if skinPanel == nil {
            quotaModeRow
            SettingsSeparator()
        }
        SettingsRow {
            SettingsRowLabel(title: "显示订阅配额")
            Spacer(minLength: 8)
            Toggle("显示订阅配额", isOn: Binding(
                get: { appState.showQuotaSection },
                set: { appState.showQuotaSection = $0 }
            ))
            .toggleStyle(.settingsSwitch)
        }
    }

    private var quotaModeRow: some View {
        SettingsRow {
            SettingsRowLabel(title: "订阅额度显示")
            Spacer(minLength: 8)
            SettingsSegmented(
                options: QuotaDisplayMode.allCases.map { ($0, $0.title) },
                selection: Binding(
                    get: { appState.interfaceStyle.quotaDisplayMode },
                    set: { appState.interfaceStyle.quotaDisplayMode = $0 }
                )
            )
            .accessibilityLabel("订阅额度显示")
        }
    }

    // MARK: 自定义皮肤

    private func skinRows(_ panel: SkinPanel) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            let unsupported = panel.unsupported
            if unsupported {
                SettingsRow {
                    Text("这个系统版本暂不支持皮肤")
                        .font(theme.caption)
                        .foregroundStyle(theme.secondaryText)
                }
                SettingsSeparator()
            }
            ForEach(panel.skins, id: \.id) { skin in
                let problem = panel.problems[skin.id] ?? panel.loadErrors[skin.id]
                SettingsSkinRow(
                    title: skin.name, caption: problem ?? "\(skin.author) · \(skin.version)",
                    captionColor: problem == nil ? nil : theme.amber,
                    isSelected: appState.selectedSkinID == skin.id, selectable: !unsupported,
                    menu: panel.menuItems(for: skin.id),
                    choose: { item in perform(item, on: skin.id, in: panel) }
                ) { panel.select(skin.id) }
                SettingsSeparator()
            }
            SettingsRow {
                Text("右键菜单栏图标可恢复原生面板")
                    .font(theme.caption)
                    .foregroundStyle(theme.secondaryText)
                Spacer(minLength: 8)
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
        }
    }

    @ViewBuilder private func skinNotices(_ panel: SkinPanel) -> some View {
        if let error = panel.manageError {
            Text(error)
                .font(theme.caption)
                .foregroundStyle(theme.red)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, theme.cardPadding.leading + theme.rowLeading)
                .padding(.top, 8)
        }
        if panel.showsFirstDropNotice {
            Text("一次只导入一个。")
                .font(theme.caption)
                .foregroundStyle(theme.secondaryText)
                .padding(.horizontal, theme.cardPadding.leading + theme.rowLeading)
        }
    }

    private func chooseImport(into skinPanel: SkinPanel) {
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

    private func perform(_ item: SkinMenuItem, on id: String, in skinPanel: SkinPanel) {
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

    private func resolve(_ conflict: SkinConflict, _ choice: SkinPanel.ConflictChoice, in skinPanel: SkinPanel) {
        Task { await skinPanel.resolveConflict(conflict, as: choice) }
    }
}

struct AppearanceChoices: View {
    let preference: AppearancePreference
    let panelStyle: InterfaceStyle
    @Environment(\.settingsTheme) private var theme
    @State private var thumbnails: AppearancePanelThumbnails?

    static let gap: CGFloat = 12
    static let height: CGFloat = 78
    private static let lightField = Color(settingsHex: 0xECEEF0)
    private static let darkField = Color(settingsHex: 0x131619)

    var body: some View {
        HStack(alignment: .top, spacing: Self.gap) {
            ForEach([AppearanceMode.light, .dark, .system], id: \.self) { option in
                let isOn = option == preference.mode
                Button {
                    preference.select(option)
                } label: {
                    VStack(spacing: 5) {
                        picture(option)
                            .allowsHitTesting(false)
                            .accessibilityHidden(true)
                            .frame(height: Self.height)
                            .frame(maxWidth: .infinity)
                            .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                            .overlay {
                                RoundedRectangle(cornerRadius: 7, style: .continuous)
                                    .strokeBorder(theme.text.opacity(0.12), lineWidth: 1)
                            }
                            .padding(3)
                            .overlay {
                                if isOn {
                                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                                        .strokeBorder(theme.text, lineWidth: 2)
                                }
                            }
                        Text(option.title)
                            .font(theme.isModern ? SettingsFont.text(11, isOn ? .semibold : .regular)
                                  : .system(size: 11, weight: isOn ? .semibold : .regular))
                            .foregroundStyle(theme.text)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(option.title)
                .accessibilityAddTraits(isOn ? .isSelected : [])
            }
        }
        .task {
            let result = await AppearancePanelThumbnails.render(style: panelStyle)
            if !Task.isCancelled { thumbnails = result }
        }
    }

    @ViewBuilder private func picture(_ option: AppearanceMode) -> some View {
        if panelStyle == .classic {
            ZStack(alignment: .top) {
                field(option)
                panel(thumbnails?.dark)
                    .clipShape(UnevenRoundedRectangle(topLeadingRadius: 5, topTrailingRadius: 5))
                    .shadow(color: .black.opacity(0.25), radius: 3, y: 1)
                    .padding(.horizontal, 22)
                    .padding(.top, 10)
            }
        } else {
            GeometryReader { proxy in
                ZStack {
                    field(option)
                    if option != .light { panel(thumbnails?.dark) }
                    if option != .dark {
                        panel(thumbnails?.light)
                            .mask(alignment: .leading) {
                                Rectangle().frame(width: option == .system ? proxy.size.width / 2 : proxy.size.width)
                            }
                    }
                }
            }
        }
    }

    private func panel(_ bitmap: CGImage?) -> some View {
        GeometryReader { proxy in
            if let bitmap {
                Image(decorative: bitmap, scale: 1)
                    .resizable()
                    .interpolation(.high)
                    .aspectRatio(contentMode: .fill)
                    .frame(width: proxy.size.width, height: proxy.size.height, alignment: .top)
                    .clipped()
            }
        }
    }

    @ViewBuilder private func field(_ option: AppearanceMode) -> some View {
        switch option {
        case .light: Self.lightField
        case .dark: Self.darkField
        case .system:
            HStack(spacing: 0) {
                Self.lightField
                Self.darkField
            }
        }
    }
}

private extension AppearanceMode {
    var title: String {
        switch self {
        case .light: "浅色"
        case .dark: "深色"
        case .system: "跟随系统"
        }
    }
}

/// The classic theme uses its standard segmented control. Modern uses the larger tab strip.
struct SettingsPanelTabs: View {
    let panel: SkinPanel
    private let options: [(value: SkinPanel.AppearanceTab, title: String)] = [(.native, "原生面板"), (.skins, "自定义皮肤")]
    @Environment(\.settingsTheme) private var theme

    var body: some View {
        if !theme.isModern {
            SettingsSegmented(options: options, selection: Binding(
                get: { panel.appearanceTab }, set: { panel.selectAppearanceTab($0) }
            ))
        } else {
            HStack(spacing: 2) {
                ForEach(options, id: \.value) { option in
                    let isOn = option.value == panel.appearanceTab
                    Button {
                        panel.selectAppearanceTab(option.value)
                    } label: {
                        Text(option.title)
                            .font(SettingsFont.text(13, isOn ? .semibold : .medium))
                            .foregroundStyle(isOn ? theme.text : theme.secondaryText)
                            .lineLimit(1)
                            .fixedSize()
                            .padding(.horizontal, 11)
                            .frame(height: 22)
                            .background {
                                if isOn {
                                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                                        .fill(theme.isLight ? Color.white : theme.text.opacity(0.16))
                                        .shadow(color: .black.opacity(theme.isLight ? 0.16 : 0.3), radius: 1, y: 0.5)
                                }
                            }
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(option.title)
                    .accessibilityAddTraits(isOn ? .isSelected : [])
                }
            }
            .padding(2)
            .background {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(theme.isLight ? theme.text.opacity(0.07) : Color.black.opacity(0.28))
            }
            .fixedSize()
        }
    }
}
