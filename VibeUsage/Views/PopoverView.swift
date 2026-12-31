import SwiftUI

/// Main popover container — full dashboard view
struct PopoverView: View {
    @Environment(\.classicPalette) private var palette
    @Environment(AppState.self) private var appState
    @EnvironmentObject var updaterViewModel: UpdaterViewModel
    @Environment(\.skinPanel) private var skinPanel
    /// Initial interaction states for off-screen renders.
    var initiallyOpenFilter: FilterDimension?
    var initiallyHoveredBar: Int?
    /// The signed-out content's own height while it shows, nil once the
    /// dashboard (620 pt) does: the window takes this height (#303).
    var onSignedOutHeightChange: (CGFloat?) -> Void = { _ in }

    var body: some View {
        VStack(spacing: 0) {
            if !appState.isConfigured {
                unconfiguredView
                    // The login code temporarily increases the panel's height.
                    // Keep this content at its ideal height so the quota cards
                    // cannot absorb that space after the flow is cancelled.
                    .fixedSize(horizontal: false, vertical: true)
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { onSignedOutHeightChange($0) }
            } else {
                dashboardView
                    .onAppear { onSignedOutHeightChange(nil) }
            }
        }
        .frame(width: 520)
        .background(palette.panel)
        // Against the window's top edge, under the menu-bar icon, whatever
        // height the window has for the turn before it follows a new one:
        // taller, the empty part is below; shorter (the code appearing, a
        // sign-in landing), the content is cut at the bottom, never centered
        // with its header out of sight. As the new panel's root.
        .frame(minHeight: 0, maxHeight: .infinity, alignment: .top)
        // The quota tooltip is drawn here — the panel's topmost layer — because
        // the card that opens it sits inside the horizontal card scroller and
        // this popover's vertical `ScrollView`, both of which clip their
        // content. As a root overlay the tooltip is above every scroller, card
        // and following section, so nothing can crop or paint over it.
        .overlayPreferenceValue(QuotaTooltipPreferenceKey.self) { payload in
            GeometryReader { geo in
                if let payload {
                    QuotaTooltipOverlay(
                        payload: payload,
                        rowRect: geo[payload.anchor],
                        containerSize: geo.size
                    )
                    .transition(.opacity)
                }
            }
            .animation(.easeOut(duration: 0.12), value: payload?.key)
        }
    }

    // MARK: - Unconfigured State

    private var unconfiguredView: some View {
        // The sign-in is shared with the new panel (`AppState.deviceLink`).
        let link = appState.deviceLink
        return VStack(alignment: .leading, spacing: 0) {
            // Quota monitoring is local and does not require a Vibe account.
            // Keep the normal header (including Settings) available so an
            // unlinked user can also configure ZCode or export diagnostics.
            headerBar
                .padding(.horizontal, 16)
                .frame(height: Self.headerHeight)

            Divider()
                .background(palette.rule)

            VStack(alignment: .leading, spacing: 14) {
                skinFailureNotice
                classicStyleReminder
                rateLimitSection

                VStack(alignment: .leading, spacing: 12) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("用量同步（可选）")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(palette.signInTitle)
                        Text(appState.showQuotaSection ? "登录 Vibe Usage 后可同步 Token 与查看统计；不影响上方订阅配额。" : "登录 Vibe Usage 后可同步 Token 与查看统计。")
                            .font(.system(size: 11))
                            .foregroundStyle(palette.signInDetail)
                    }

                    if let pendingUserCode = link.userCode {
                        HStack(alignment: .top, spacing: 8) {
                            Image(systemName: "info.circle")
                                .font(.system(size: 12))
                                .foregroundStyle(palette.secondaryText)
                            Text("请确认浏览器中显示的验证码与下方一致")
                                .font(.system(size: 12))
                                .foregroundStyle(palette.signInInstruction)
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 8)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(palette.signInWell)
                        .overlay(RoundedRectangle(cornerRadius: 4).stroke(palette.rule, lineWidth: 1))
                        .cornerRadius(4)

                        VStack(alignment: .leading, spacing: 6) {
                            Text("验证码")
                                .font(.system(size: 10, weight: .medium))
                                .foregroundStyle(palette.secondaryText)
                                .textCase(.uppercase)
                            Text(pendingUserCode)
                                .font(.system(size: 22, weight: .semibold, design: .monospaced))
                                .foregroundStyle(palette.text)
                                .tracking(3)
                        }
                    }

                    if let setupError = link.failureReason {
                        Text(setupError)
                            .font(.system(size: 12))
                            .foregroundStyle(palette.error)
                    }

                    ClassicSignInButton(link: link)

                    if link.isRunning {
                        Button {
                            link.cancel()
                        } label: {
                            Text("取消，重新开始")
                                .font(.system(size: 12, weight: .medium))
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 6)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .foregroundStyle(palette.actionLabel)
                    }
                }
            }
            .padding(16)

            footerBar
        }
    }

    // MARK: - Dashboard

    private var dashboardView: some View {
        VStack(spacing: 0) {
            // Header
            headerBar
                .padding(.horizontal, 16)
                .frame(height: Self.headerHeight)

            Divider()
                .background(palette.rule)

            // Scrollable content
            ScrollView(.vertical, showsIndicators: false) {
                VStack(alignment: .leading, spacing: 14) {
                    // An upgraded user's one-time banner and the notice
                    // after a skin fell back: content, so the panel keeps
                    // its 620 pt and the rest moves down.
                    skinFailureNotice
                    classicStyleReminder
                    if appState.isInitialDataLoad || (!appState.hasLoadedUsageData && appState.buckets.isEmpty) {
                        rateLimitSection
                        FilterTagsView()
                        loadingDashboardView
                    } else if !appState.hasAnyData {
                        rateLimitSection
                        emptyStateView
                    } else {
                        dashboardContent
                    }
                }
                .padding(16)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            // The scroll view takes what the header and footer leave of the
            // window, so the whole stack is exactly the window's height.
            .frame(maxHeight: .infinity)

            footerBar
        }
        // The window's own height. Until 2026-12-11 the scroll view was a
        // fixed 560 pt and the stack came to 635 pt: with a skin panel in
        // the environment (every build since 0.10.0) the root takes the
        // window's 620 pt and the window cut 7.5 pt off the header's top and
        // the footer's bottom; without one the window grew to 635 pt.
        .frame(height: PopoverPanelSize.classicHeight)
    }

    /// The header's and footer's bands: their content is centered in them,
    /// with equal space above and below.
    static let headerHeight: CGFloat = 42
    static let footerHeight: CGFloat = 31

    private var dashboardContent: some View {
        ZStack(alignment: .top) {
            VStack(alignment: .leading, spacing: 14) {
                // Rate-limit row gets its own block separated from the usage
                // dashboard by a divider so quota and consumption stats stay distinct.
                rateLimitSection
                FilterTagsView(initiallyOpen: initiallyOpenFilter)
                    .zIndex(10)
                SummaryCardsView()
                BarChartView(initialHoveredIndex: initiallyHoveredBar)
                DistributionChartsView()
            }
            .opacity(appState.isRefreshingData ? 0.72 : 1)
            .animation(.easeInOut(duration: 0.2), value: appState.isRefreshingData)

            if appState.isRefreshingData {
                refreshOverlay
                    .transition(.opacity)
                    .zIndex(30)
            }
        }
        .animation(.easeInOut(duration: 0.2), value: appState.isRefreshingData)
    }

    /// The selected skin failed (#195): 「皮肤出错，已切回原生面板」 and 「重试」.
    @ViewBuilder
    private var skinFailureNotice: some View {
        if let skinPanel, skinPanel.showsFailureNotice {
            SkinFailureNotice(style: .classic) { skinPanel.retry() }
        }
    }

    /// The upgraded user's banner (#113, `InterfaceStylePreference.showsClassicReminder`).
    @ViewBuilder
    private var classicStyleReminder: some View {
        if AppConfig.showsNewStyleReminder, appState.interfaceStyle.showsClassicReminder {
            ClassicStyleReminderBanner {
                appState.acceptClassicStyleReminder()
            } notNow: {
                appState.interfaceStyle.dismissClassicReminder()
            }
        }
    }

    @ViewBuilder
    private var rateLimitSection: some View {
        if appState.showQuotaSection {
            RateLimitCardView()
            Divider()
                .background(palette.rule)
                .padding(.vertical, 2)
        }
    }

    // MARK: - Header

    private var headerBar: some View {
        HStack(spacing: 6) {
            HStack(spacing: 6) {
                Text(AppConfig.displayName)
                    .font(.system(size: 15, weight: .bold))
                    .foregroundStyle(palette.text)
                if AppConfig.isDev {
                    Text("DEBUG")
                        .font(.system(size: 10, weight: .bold, design: .monospaced))
                        .foregroundStyle(palette.debugBadge)
                        .padding(.horizontal, 4)
                        .padding(.vertical, 1)
                        .background(palette.debugBadgeFill)
                        .cornerRadius(3)
                }

                // Keep the persistent update affordance beside the app title,
                // where it remains visible without competing with footer actions.
                if updaterViewModel.availableUpdate != nil {
                    Button {
                        updaterViewModel.checkForUpdates()
                    } label: {
                        HStack(spacing: 3) {
                            Image(systemName: "arrow.up.circle.fill")
                                .font(.system(size: 10))
                            Text("发现更新")
                                .font(.system(size: 10, weight: .medium))
                        }
                        .foregroundStyle(palette.updateBadge)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(palette.updateBadgeFill)
                        .cornerRadius(3)
                    }
                    .buttonStyle(.plain)
                    .help("发现新版本，点击更新")
                }
            }

            Spacer()

            headerLinkButton(title: "详情", url: appState.usageServer.url(for: "usage"))
            headerLinkButton(title: "排行榜", url: appState.usageServer.url(for: "rank"))

            // Settings — NSWindow directly (SwiftUI scenes don't work in LSUIElement MenuBarExtra)
            Button {
                SettingsWindowController.shared.show(appState: appState, updaterViewModel: updaterViewModel)
            } label: {
                Text("设置")
                    .font(.system(size: 11))
                    .foregroundStyle(palette.secondaryText)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(palette.headerButton)
                    .cornerRadius(4)
                    .overlay(RoundedRectangle(cornerRadius: 4).stroke(palette.headerButtonBorder, lineWidth: 0.5))
            }
            .buttonStyle(.plain)
        }
    }

    private func headerLinkButton(title: String, url: URL?) -> some View {
        Button {
            if let url {
                NSWorkspace.shared.open(url)
            }
        } label: {
            HStack(spacing: 3) {
                Text(title)
                    .font(.system(size: 11))
                Image(systemName: "arrow.up.right")
                    .font(.system(size: 9, weight: .medium))
            }
            .foregroundStyle(palette.secondaryText)
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(palette.headerButton)
            .cornerRadius(4)
            .overlay(RoundedRectangle(cornerRadius: 4).stroke(palette.headerButtonBorder, lineWidth: 0.5))
        }
        .buttonStyle(.plain)
    }

    // MARK: - Footer

    @ViewBuilder
    private var syncStatus: some View {
        if appState.isConfigured {
            HStack(spacing: 6) {
                switch appState.syncStatus {
                case .idle:
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 11))
                        .foregroundStyle(palette.success)
                case .syncing:
                    ProgressView()
                        .controlSize(.mini)
                case .success:
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 11))
                        .foregroundStyle(palette.success)
                case .error:
                    Image(systemName: "exclamationmark.circle.fill")
                        .font(.system(size: 11))
                        .foregroundStyle(palette.error)
                case .paused:
                    Image(systemName: "exclamationmark.circle.fill")
                        .font(.system(size: 11))
                        .foregroundStyle(palette.quotaWarning)
                }

                if appState.syncStatus == .syncing {
                    Text("同步中...")
                        .font(.system(size: 11))
                        .foregroundStyle(palette.caption)
                } else if let msg = appState.syncStatus.message {
                    Text(msg)
                        .font(.system(size: 11))
                        .foregroundStyle(palette.caption)
                        .lineLimit(1)
                } else if let lastSync = appState.lastSyncTime {
                    Text("上次同步: \(Formatters.formatRelativeTime(lastSync))")
                        .font(.system(size: 11))
                        .foregroundStyle(palette.caption)
                } else {
                    Text("就绪")
                        .font(.system(size: 11))
                        .foregroundStyle(palette.caption)
                }
            }
        }
    }

    @ViewBuilder
    private var footerBar: some View {
        Divider()
            .background(palette.rule)

        HStack(spacing: 0) {
            syncStatus
            Spacer()

            // Refresh button
            Button {
                Task { await appState.updatePanelData() }
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 12))
                    Text("更新数据")
                        .font(.system(size: 11))
                }
                .foregroundStyle(palette.secondaryText)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            // Signed out it only reads quotas: hidden ones leave it nothing to do.
            .disabled(appState.isConfigured ? appState.syncStatus == .syncing : !appState.panelShowsQuotas)

            // Quit button
            Button {
                NSApplication.shared.terminate(nil)
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "power")
                        .font(.system(size: 12))
                    Text("关闭")
                        .font(.system(size: 11))
                }
                .foregroundStyle(palette.secondaryText)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .padding(.leading, 12)
        }
        .padding(.horizontal, 16)
        .frame(height: Self.footerHeight)
    }

    // MARK: - States

    private var loadingDashboardView: some View {
        ZStack(alignment: .top) {
            VStack(alignment: .leading, spacing: 14) {
                SkeletonSummaryCards()
                SkeletonBlock(height: 238)
                SkeletonDistributionGrid()
            }
            .redacted(reason: .placeholder)
            .opacity(0.78)

            refreshOverlay
                .padding(.top, 90)
        }
        .frame(maxWidth: .infinity, alignment: .top)
    }

    private var refreshOverlay: some View {
        HStack(spacing: 8) {
            ProgressView()
                .controlSize(.small)
            Text("加载中")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(palette.loadingLabel)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(palette.loadingMaterial)
        .clipShape(Capsule())
        .overlay(Capsule().stroke(palette.loadingBorder, lineWidth: 1))
        .shadow(color: palette.loadingShadow, radius: 10, y: 5)
        .allowsHitTesting(false)
    }

    private var emptyStateView: some View {
        VStack(spacing: 12) {
            Image(systemName: "tray")
                .font(.system(size: 32))
                .foregroundStyle(palette.emptyIcon)
            Text("暂无数据")
                .font(.system(size: 15, weight: .medium))
                .foregroundStyle(palette.secondaryText)
            Text("使用 AI 编程工具后数据将自动同步")
                .font(.system(size: 13))
                .foregroundStyle(palette.caption)
        }
        .frame(maxWidth: .infinity)
        .frame(height: 200)
    }
}

private struct SkeletonSummaryCards: View {
    var body: some View {
        HStack(spacing: 8) {
            ForEach(0..<4, id: \.self) { _ in
                SkeletonBlock(height: 70)
                    .frame(minWidth: 0, maxWidth: .infinity)
            }
        }
    }
}

private struct SkeletonDistributionGrid: View {
    private let columns = [
        GridItem(.flexible(minimum: 0), spacing: 10),
        GridItem(.flexible(minimum: 0), spacing: 10),
    ]

    var body: some View {
        LazyVGrid(columns: columns, spacing: 10) {
            ForEach(0..<4, id: \.self) { _ in
                SkeletonBlock(height: 190)
            }
        }
    }
}

private struct SkeletonBlock: View {
    @Environment(\.classicPalette) private var palette
    let height: CGFloat

    var body: some View {
        RoundedRectangle(cornerRadius: 4)
            .fill(palette.card)
            .overlay(RoundedRectangle(cornerRadius: 4).stroke(palette.rule, lineWidth: 1))
            .frame(maxWidth: .infinity)
            .frame(height: height)
    }
}

/// 「登录并链接数据」 on the unlinked classic panel (`AppState.deviceLink`).
/// The system's prominent style draws its fill from the window's state: the
/// palette's tint while the panel is key or active, its own gray while the
/// panel is inactive, as it is behind the browser during a sign-in (#273).
struct ClassicSignInButton: View {
    @Environment(\.classicPalette) private var palette
    @Environment(\.controlActiveState) private var windowState
    let link: DeviceLinkFlow

    var body: some View {
        Button {
            link.start()
        } label: {
            label
        }
        .buttonStyle(.borderedProminent)
        .tint(palette.prominentFill)
        .foregroundColor(palette.signInLabel(windowState))
        // It does nothing while it waits (`start()` ignores it). Disabled, the
        // system draws the label at about a quarter, which on an inactive
        // window's gray cannot be read; there it only stops taking clicks.
        .disabled(link.isRunning && windowState != .inactive)
        .allowsHitTesting(!link.isRunning)
        // Assistive technologies still meet a disabled button while it waits,
        // whatever the window's state.
        .accessibilityRepresentation {
            Button {
                link.start()
            } label: {
                label
            }
            .disabled(link.isRunning)
        }
    }

    private var label: some View {
        HStack(spacing: 6) {
            if link.isRunning {
                ProgressView()
                    .controlSize(.small)
                    .tint(palette.signInLabel(windowState))
            }
            Text(link.isRunning ? "等待浏览器确认…" : "登录并链接数据")
                .font(.system(size: 13, weight: .medium))
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 8)
    }
}
