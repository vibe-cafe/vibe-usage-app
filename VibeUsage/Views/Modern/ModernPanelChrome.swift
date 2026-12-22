import SwiftUI

// MARK: - Header (136a, 136b)

/// 「Vibe Usage」 (with 「发现更新」 when Sparkle found one, then 「2026 年终总结 ↗」
/// while the server offers the year-end review) on the left; 「网页版 ↗」「排行榜 ↗」
/// (they open the website) and 「设置」 on the right.
struct ModernHeaderBar: View {
    @Environment(\.modernTheme) private var theme
    @Environment(AppState.self) private var appState
    let hasUpdate: Bool
    let checkForUpdates: () -> Void
    let openSettings: () -> Void

    var body: some View {
        HStack(spacing: 0) {
            Text(AppConfig.displayName)
                .font(ModernTheme.text(13, .semibold))
                .tracking(-0.13)
                .foregroundStyle(theme.text)
            if hasUpdate {
                Button(action: checkForUpdates) {
                    HStack(spacing: 4) {
                        Image(systemName: "arrow.up")
                            .font(.system(size: 8, weight: .bold))
                        Text("发现更新")
                            .font(ModernTheme.text(11, .medium))
                    }
                    .foregroundStyle(theme.text)
                    .padding(.leading, 6)
                    .padding(.trailing, 8)
                    .frame(height: 18)
                    .background(Capsule().fill(theme.chip))
                    .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .padding(.leading, 8)
            }
            if let entry = appState.yearReviewEntry {
                Button { appState.openYearReview() } label: {
                    HStack(spacing: 3) {
                        Text(entry.title)
                            .font(ModernTheme.text(11, .medium))
                        Image(systemName: "arrow.up.right")
                            .font(.system(size: 7, weight: .bold))
                            .opacity(0.8)
                    }
                    .foregroundStyle(theme.text)
                    .padding(.horizontal, 8)
                    .frame(height: 18)
                    .background(Capsule().fill(theme.chip))
                    .contentShape(Capsule())
                    .fixedSize()
                }
                .buttonStyle(.plain)
                .padding(.leading, 8)
                .accessibilityHint("在浏览器中打开")
            }
            Spacer(minLength: 12)
            HStack(spacing: 16) {
                webLink("网页版", path: "usage")
                webLink("排行榜", path: "rank")
                Button(action: openSettings) {
                    Text("设置").modernHitArea()
                }
                .buttonStyle(ModernTextButtonStyle(color: theme.secondaryText))
            }
            .font(ModernTheme.text(13))
        }
        .frame(height: 20)
        .padding(.top, 12)
        .padding(.bottom, 8)
        .padding(.horizontal, ModernTheme.textInset)
    }

    private func webLink(_ title: String, path: String) -> some View {
        Button {
            if let url = appState.usageServer.url(for: path) { NSWorkspace.shared.open(url) }
        } label: {
            HStack(spacing: 3) {
                Text(title)
                Image(systemName: "arrow.up.right")
                    .font(.system(size: 7, weight: .bold))
                    .opacity(0.8)
            }
            .modernHitArea()
        }
        .buttonStyle(ModernTextButtonStyle(color: theme.secondaryText))
    }
}

// MARK: - Filter menu lamp

struct ModernLamp: View {
    @Environment(\.modernTheme) private var theme
    let isOn: Bool

    var body: some View {
        ZStack {
            Circle()
                .fill(theme.well)
                .overlay(
                    // `inset 0 1px 2px rgba(0,0,0,.8)`
                    Circle()
                        .stroke(theme == .light ? theme.text.opacity(0.22) : .black.opacity(0.8), lineWidth: 2)
                        .blur(radius: 1)
                        .offset(y: 1)
                        .clipShape(Circle())
                )
                .shadow(color: .white.opacity(theme == .light ? 0.9 : 0.06), radius: 0, x: 0, y: 1)
            Circle()
                .fill(isOn ? theme.lampOn : theme.lampOff)
                .frame(width: 6, height: 6)
                .shadow(color: isOn && theme == .dark ? theme.text.opacity(0.75) : .clear, radius: 2.5)
        }
        .frame(width: 12, height: 12)
    }
}

// MARK: - Footer (136c–136j)
struct ModernFooterBar: View {
    @Environment(\.modernTheme) private var theme
    @Environment(AppState.self) private var appState

    var body: some View {
        HStack(spacing: 0) {
            if appState.isConfigured {
                ModernSyncStatus()
            }
            Spacer(minLength: 12)
            if appState.isConfigured {
                Button {
                    Task { await appState.updatePanelData() }
                } label: {
                    actionLabel(updateTitle, icon: "arrow.clockwise")
                }
                .disabled(appState.syncStatus == .syncing)
                .opacity(appState.syncStatus == .syncing ? 0.48 : 1)
                Rectangle()
                    .fill(theme.separator)
                    .frame(width: 1, height: 12)
                    .padding(.horizontal, 10)
                    .accessibilityHidden(true)
            }

            Button {
                NSApplication.shared.terminate(nil)
            } label: {
                actionLabel("退出", icon: "power")
            }
            .help("退出 \(AppConfig.displayName)")
            .accessibilityLabel("退出 \(AppConfig.displayName)")
        }
        .buttonStyle(ModernTextButtonStyle(color: theme.strongText))
        .font(ModernTheme.text(11))
        .foregroundStyle(theme.secondaryText)
        .frame(height: 18)
        .padding(.vertical, 10)
        .padding(.horizontal, ModernTheme.textInset)
    }

    private var updateTitle: String {
        if case .error = appState.syncStatus { return "重试更新" }
        return "更新数据"
    }

    private func actionLabel(_ title: String, icon: String) -> some View {
        HStack(spacing: 4) {
            Image(systemName: icon)
                .font(.system(size: 10, weight: .medium))
                .frame(width: 12)
                .accessibilityHidden(true)
            Text(title)
        }
        .fixedSize()
        .modernHitArea()
    }
}

enum ModernSyncLabel: Equatable {
    case syncing(lastSuccess: String?)
    case failed(reason: String, detail: String)
    case paused(String)
    case synced(String)
    case never

    static func make(status: SyncStatus, lastSuccess: Date?, now: Date) -> Self {
        let relative = lastSuccess.map { Formatters.formatRelativeTime($0, relativeTo: now) }
        switch status {
        case .syncing:
            return .syncing(lastSuccess: relative)
        case .error(let message):
            var reason = message
            if reason.hasPrefix("同步失败: ") { reason.removeFirst("同步失败: ".count) }
            reason = reason.split(whereSeparator: \.isNewline).first.map(String.init) ?? ""
            return .failed(reason: reason.trimmingCharacters(in: .whitespaces), detail: message)
        case .paused(let message):
            return .paused(message)
        case .idle, .success:
            return relative.map(Self.synced) ?? .never
        }
    }
}

struct ModernSyncStatus: View {
    @Environment(\.modernTheme) private var theme
    @Environment(AppState.self) private var appState

    var body: some View {
        // Re-read the relative time while the panel is up. Periodic from now
        // rather than `.everyMinute`, whose dates sit on the minute boundary
        // and would read a minute short.
        TimelineView(.periodic(from: .now, by: 30)) { context in
            let label = ModernSyncLabel.make(
                status: appState.syncStatus, lastSuccess: appState.lastSuccessfulSyncAt, now: context.date
            )
            content(label)
                .lineLimit(1)
                .accessibilityElement(children: .combine)
        }
    }

    @ViewBuilder
    private func content(_ label: ModernSyncLabel) -> some View {
        HStack(spacing: 6) {
            switch label {
            case .syncing(let lastSuccess):
                ModernSpinner(size: 12).accessibilityHidden(true)
                Text(lastSuccess.map { "同步中 · 上次同步 \($0)" } ?? "同步中")
            case .failed(let reason, let detail):
                HStack(spacing: 6) {
                    attentionIcon
                    Text("同步出错").foregroundStyle(theme.strongText).fixedSize()
                    if !reason.isEmpty { Text(reason) }
                }
                .help(detail)
            case .paused(let text):
                HStack(spacing: 6) {
                    attentionIcon
                    Text(text).foregroundStyle(theme.strongText)
                }
                .help(text)
            case .synced(let relative):
                clockIcon
                Text("上次同步 \(relative)")
            case .never:
                clockIcon
                Text("还没同步过")
            }
        }
    }

    private var attentionIcon: some View {
        Image(systemName: "exclamationmark.circle.fill")
            .symbolRenderingMode(.palette)
            .foregroundStyle(
                theme == .light ? .white : Color(settingsHex: 0x413A2C),
                theme == .light ? theme.attention : Color(settingsHex: 0xD9C28B)
            )
            .font(.system(size: 11))
            .frame(width: 12)
            .accessibilityHidden(true)
    }

    private var clockIcon: some View {
        Image(systemName: "clock")
            .font(.system(size: 10, weight: .medium))
            .frame(width: 12, height: 12)
            .accessibilityHidden(true)
    }
}

// MARK: - Small parts

/// The design's spinner: a faint ring with a bright quarter arc, turning.
/// The angle comes from the clock, not from a repeating implicit animation,
/// which would also animate the spinner's position when it appears.
struct ModernSpinner: View {
    @Environment(\.modernTheme) private var theme
    @Environment(AppState.self) private var appState
    var size: CGFloat
    @State private var start = Date()

    var body: some View {
        let lineWidth = size * 2.4 / 24
        let inset = size * 3.5 / 24
        TimelineView(appState.panelSpinnerSchedule) { context in
            let turns = context.date.timeIntervalSince(start) / 0.9
            ZStack {
                Circle().stroke(theme.text.opacity(0.18), lineWidth: lineWidth)
                Circle()
                    .trim(from: 0, to: 0.25)
                    .stroke(theme.text, style: StrokeStyle(lineWidth: lineWidth, lineCap: .round))
                    .rotationEffect(.degrees(-90 + turns.truncatingRemainder(dividingBy: 1) * 360))
            }
            .padding(inset)
        }
        .frame(width: size, height: size)
    }
}

/// Text buttons brighten to the primary color under the pointer.
struct ModernTextButtonStyle: ButtonStyle {
    var color: Color

    func makeBody(configuration: Configuration) -> some View {
        ModernHoverLabel(configuration: configuration, color: color)
    }
}

/// Icon-only buttons: same hover rule.
typealias ModernIconButtonStyle = ModernTextButtonStyle

/// The one button that matters on its card (「登录并链接数据」, 「重新登录」):
/// dark 13 pt label on a 26 pt capsule in the text color.
struct ModernPrimaryButtonStyle: ButtonStyle {
    @Environment(\.modernTheme) private var theme
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(ModernTheme.text(13, .semibold))
            .foregroundStyle(theme.prominentLabel)
            .padding(.horizontal, 13)
            .frame(height: 26)
            .background(Capsule().fill(theme.text))
            .contentShape(Capsule())
            .opacity(configuration.isPressed ? 0.8 : 1)
    }
}

private struct ModernHoverLabel: View {
    @Environment(\.modernTheme) private var theme
    let configuration: ButtonStyleConfiguration
    let color: Color
    @Environment(\.isEnabled) private var isEnabled
    @State private var isHovered = false

    var body: some View {
        configuration.label
            .foregroundStyle(isHovered && isEnabled ? theme.text : color)
            .opacity(configuration.isPressed ? 0.7 : 1)
            .onHover { isHovered = $0 }
    }
}

extension View {
    /// A few points of extra click target around small text and icons,
    /// without moving them.
    func modernHitArea() -> some View {
        padding(4).contentShape(Rectangle()).padding(-4)
    }
}
