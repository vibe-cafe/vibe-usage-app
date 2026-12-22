import SwiftUI

/// 用量来源: read-only view of every usage source the CLI can detect locally,
/// separate from 订阅配额 (`vibe-usage-app#282`). Detected sources come first;
/// the remaining catalog sits under 「未检测到」. No switches or drag handles:
/// sync automatically collects every detected source.
struct SettingsUsageSourcesPage: View {
    @Environment(SettingsModel.self) private var model
    @Environment(\.settingsTheme) private var theme

    var body: some View {
        SettingsPageScroll(bottomInset: 8) {
            SettingsPageHeader(title: SettingsPage.sources.title) {
                if case .loaded(let sources) = model.usageSourcesState {
                    let detectedCount = sources.filter(\.detected).count
                    SettingsNumberText.text(
                        "\(detectedCount) / \(sources.count) 已检测到",
                        font: theme.isModern ? theme.caption : theme.body,
                        numberFont: theme.numberFont?(.regular)
                    )
                    .monospacedDigit()
                    .foregroundStyle(theme.secondaryText)
                }
            } trailing: {
                UsageSourcesActions()
            }

            content
        }
        // The window owns discovery, so leaving the page does not cancel it.
        .onAppear { Task { await model.loadUsageSourcesIfNeeded() } }
    }

    @ViewBuilder
    private var content: some View {
        switch model.usageSourcesState {
        case .idle, .loading:
            SettingsCard {
                SettingsRow {
                    SettingsSpinner()
                    Text("正在检测…")
                        .font(theme.body)
                        .foregroundStyle(theme.secondaryText)
                    Spacer(minLength: 0)
                }
            }
        case .failed(let failure):
            SettingsCard {
                SettingsRow {
                    SettingsStatusDot(kind: failure.isWarning ? .warning : .error)
                    Text(failure.displayText)
                        .font(theme.body)
                        .foregroundStyle(failure.isWarning ? theme.amber : theme.red)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                }
            }
        case .loaded(let sources):
            if sources.isEmpty {
                SettingsCard {
                    SettingsRow {
                        Text("暂无可检测的用量来源")
                            .font(theme.body)
                            .foregroundStyle(theme.secondaryText)
                        Spacer(minLength: 0)
                    }
                }
            } else {
                sourcesTable(sources)
            }
        }
    }

    private func sourcesTable(_ sources: [UsageSourceCLIBridge.Source]) -> some View {
        let detected = sources.filter(\.detected)
        let undetected = sources.filter { !$0.detected }
        let nameByID = Dictionary(sources.map { ($0.id, $0.name) }, uniquingKeysWith: { first, _ in first })

        return SettingsCard(padding: theme.isModern ? EdgeInsets(top: 2, leading: 16, bottom: 6, trailing: 16) : nil) {
            UsageSourcesTableHeader()
            sourceRows(detected, nameByID: nameByID)
            if !undetected.isEmpty {
                if !detected.isEmpty {
                    Text("未检测到")
                        .font(theme.caption)
                        .foregroundStyle(theme.secondaryText)
                        .padding(.horizontal, theme.isModern ? 0 : 14)
                        .frame(maxWidth: .infinity, minHeight: 26, alignment: .leading)
                        .background { Rectangle().fill(theme.band) }
                        .overlay(alignment: .top) {
                            if theme.isModern { theme.line.frame(height: 1) }
                        }
                }
                sourceRows(undetected, nameByID: nameByID)
            }
        }
        .padding(theme.isModern ? 24 : 0)
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .padding(theme.isModern ? -24 : 0)
    }

    private func sourceRows(
        _ group: [UsageSourceCLIBridge.Source],
        nameByID: [String: String]
    ) -> some View {
        ForEach(Array(group.enumerated()), id: \.element.id) { index, source in
            if index > 0 { SettingsSeparator() }
            UsageSourceRow(source: source, mergedTargetNames: mergedNames(for: source, nameByID: nameByID))
        }
    }

    private func mergedNames(
        for source: UsageSourceCLIBridge.Source,
        nameByID: [String: String]
    ) -> String? {
        guard let targets = source.mergedInto, !targets.isEmpty else { return nil }
        return targets.map { nameByID[$0] ?? $0 }.joined(separator: " / ")
    }
}

// MARK: - Page buttons

/// 「反馈问题」 works in every state of the page, a failed or unfinished
/// detection included.
struct UsageSourcesActions: View {
    @Environment(SettingsModel.self) private var model

    var body: some View {
        HStack(spacing: 14) {
            Button {
                model.feedbackTask = Task { await model.openUsageSourceFeedback() }
            } label: {
                SettingsIconLabel(title: "反馈问题", systemImage: "exclamationmark.bubble",
                                  isBusy: model.isPreparingFeedback)
            }
            .disabled(model.isPreparingFeedback)
            .help("去 GitHub 反馈，检测结果已填好")
            Button {
                Task { await model.rediscoverUsageSources() }
            } label: {
                SettingsIconLabel(title: "重新检测", systemImage: "arrow.2.circlepath", isBusy: isRediscovering)
            }
            .disabled(model.isDiscoveringUsageSources)
            .help("重新检测本机用量来源")
        }
        .buttonStyle(.settingsHeader)
    }

    /// With a list on screen; without one the card says 「正在检测…」.
    private var isRediscovering: Bool {
        guard model.isDiscoveringUsageSources, case .loaded = model.usageSourcesState else { return false }
        return true
    }
}

// MARK: - Table header & row

private struct UsageSourcesTableHeader: View {
    @Environment(\.settingsTheme) private var theme

    var body: some View {
        HStack(spacing: 10) {
            Text("来源")
                .frame(maxWidth: .infinity, alignment: .leading)
            Text("ID")
                .frame(width: UsageSourceRow.idWidth(theme), alignment: .leading)
            Text("本机数据")
                .frame(width: UsageSourceRow.statusWidth(theme), alignment: .leading)
        }
        .font(theme.caption)
        .foregroundStyle(theme.secondaryText)
        .padding(.leading, theme.isModern ? 0 : 14)
        .padding(.trailing, theme.isModern ? 0 : 12)
        .frame(height: 28)
        .overlay(alignment: .bottom) { theme.line.frame(height: 1) }
    }
}

struct UsageSourceRow: View {
    static func idWidth(_ theme: SettingsTheme) -> CGFloat { theme.isModern ? 132 : 144 }
    static func statusWidth(_ theme: SettingsTheme) -> CGFloat { theme.isModern ? 84 : 96 }
    static func rowHeight(_ theme: SettingsTheme) -> CGFloat { theme.isModern ? 36 : 40 }

    let source: UsageSourceCLIBridge.Source
    let mergedTargetNames: String?
    @Environment(\.settingsTheme) private var theme

    var body: some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: theme.isModern ? 2 : 1) {
                Text(source.name)
                    .font(theme.label)
                    .foregroundStyle(source.detected ? theme.text : theme.secondaryText)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(source.name)
                if let mergedTargetNames {
                    Text("并入 \(mergedTargetNames)")
                        .font(theme.caption)
                        .foregroundStyle(theme.tertiaryText)
                        .lineLimit(1)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            Text(source.id)
                .font(theme.mono)
                .foregroundStyle(source.detected ? theme.secondaryText : theme.tertiaryText)
                .lineLimit(1)
                .truncationMode(.middle)
                .help(source.id)
                .frame(width: Self.idWidth(theme), alignment: .leading)

            HStack(spacing: 7) {
                SettingsStatusDot(kind: source.detected ? .ok : .none, dimmed: !source.detected)
                Text(source.detected ? "已检测到" : "未检测到")
                    .font(theme.status)
                    .foregroundStyle(source.detected && !theme.isModern ? theme.text : theme.secondaryText)
                    .lineLimit(1)
            }
            .frame(width: Self.statusWidth(theme), alignment: .leading)
        }
        .padding(.leading, theme.isModern ? 0 : 14)
        .padding(.trailing, theme.isModern ? 0 : 12)
        .frame(minHeight: mergedTargetNames != nil ? (theme.isModern ? 46 : 50) : Self.rowHeight(theme))
        .padding(.top, theme.isModern ? 1 : 0)
    }
}
