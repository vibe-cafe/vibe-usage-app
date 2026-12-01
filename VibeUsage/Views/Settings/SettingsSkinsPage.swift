import SwiftUI

/// 皮肤 (#192, only while web skins are switched on): the default panel,
/// named after the current base style, then every listed skin with its
/// author and version. A click takes effect at once and is remembered. A
/// skin that fell back says why under its name; after a failed host check
/// the header says so and no skin can be chosen this run. One secondary
/// line under the list names the way back that always works (#195).
struct SettingsSkinsPage: View {
    @Environment(AppState.self) private var appState
    @Environment(\.skinPanel) private var skinPanel
    @Environment(\.settingsTheme) private var theme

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
                EmptyView()
            }
            SettingsCard {
                SettingsSkinRow(
                    title: "默认面板（\(appState.interfaceStyle.current.displayName)）",
                    isSelected: appState.selectedSkinID == nil
                ) { skinPanel?.select(nil) }
                ForEach(skinPanel?.skins ?? [], id: \.id) { skin in
                    let problem = skinPanel?.problems[skin.id]
                    SettingsSeparator()
                    SettingsSkinRow(
                        title: skin.name, caption: problem ?? "\(skin.author) · \(skin.version)",
                        captionColor: problem == nil ? nil : theme.amber,
                        isSelected: appState.selectedSkinID == skin.id
                    ) { skinPanel?.select(skin.id) }
                    .disabled(unsupported)
                    .opacity(unsupported ? 0.45 : 1)
                }
            }
            Text("右键菜单栏图标可恢复默认面板")
                .font(theme.caption)
                .foregroundStyle(theme.secondaryText)
                .padding(.horizontal, theme.cardPadding.leading + theme.rowLeading)
                .padding(.top, 8)
        }
    }
}

/// One choice: the whole row is the button, lightening under the pointer
/// like the 关于 page's links; a check mark ends the chosen one.
private struct SettingsSkinRow: View {
    let title: String
    var caption: String?
    var captionColor: Color?
    let isSelected: Bool
    let select: () -> Void
    @State private var isHovered = false
    @Environment(\.settingsTheme) private var theme

    var body: some View {
        Button(action: select) {
            SettingsRow(tall: caption != nil) {
                SettingsRowLabel(title: title, caption: caption, captionColor: captionColor)
                Spacer(minLength: 8)
                if isSelected { SettingsCheckMark() }
            }
            .background {
                RoundedRectangle(cornerRadius: theme.isModern ? 6 : 0, style: .continuous)
                    .fill(Color.white.opacity(isHovered ? (theme.isModern ? 0.05 : 0.04) : 0))
                    .padding(.horizontal, theme.isModern ? -8 : 0)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}
