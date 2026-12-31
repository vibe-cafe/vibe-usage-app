import Foundation
import Testing
@testable import VibeUsage

/// How the new 订阅配额 card writes numbers and times. The values come from
/// `QuotaPanelDisplay` (tested in `QuotaPanelDisplayTests`); this is only
/// their wording.
@MainActor
struct ModernQuotaFormatTests {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private let hours: TimeInterval = 3_600

    @Test func aSliverLeftIsNeverWrittenAsZero() {
        #expect(ModernQuotaFormat.percent(0, mode: .remaining) == "0")
        #expect(ModernQuotaFormat.percent(0.4, mode: .remaining) == "<1")
        #expect(ModernQuotaFormat.percent(0.99, mode: .remaining) == "<1")
        #expect(ModernQuotaFormat.percent(1, mode: .remaining) == "1")
        #expect(ModernQuotaFormat.percent(12.4, mode: .remaining) == "12")
        #expect(ModernQuotaFormat.percent(99.6, mode: .remaining) == "100")
    }

    @Test func aNearlyExhaustedAllowanceIsNeverWrittenAsFullyUsed() {
        #expect(ModernQuotaFormat.percent(99.49, mode: .used) == "99")
        #expect(ModernQuotaFormat.percent(99.5, mode: .used) == ">99")
        #expect(ModernQuotaFormat.percent(99.99, mode: .used) == ">99")
        #expect(ModernQuotaFormat.percent(100, mode: .used) == "100")
    }

    @Test func shortNamesFitTheRowAndLeaveFullNamesAvailable() {
        #expect(ProviderRateLimit.Provider.antigravity.rowName == "Antigravity")
        #expect(ProviderRateLimit.Provider.antigravity.displayName == "Antigravity / AGY")
        #expect(ProviderRateLimit.Provider.opencodeGo.rowName == "OpenCode")
        #expect(ProviderRateLimit.Provider.opencodeGo.displayName == "OpenCode Go")
        for provider in ProviderRateLimit.Provider.allCases where provider != .antigravity && provider != .opencodeGo {
            #expect(provider.rowName == provider.displayName)
        }
    }

    @Test func forecastsRoundToMinutesHoursOrDays() {
        #expect(ModernQuotaFormat.roughly(20) == "1 分钟")
        #expect(ModernQuotaFormat.roughly(30 * 60) == "30 分钟")
        #expect(ModernQuotaFormat.roughly(3 * hours) == "3 小时")
        #expect(ModernQuotaFormat.roughly(23.7 * hours) == "1 天")
        #expect(ModernQuotaFormat.roughly(46 * hours) == "2 天")
    }

    private func meter(_ window: RateLimitWindow, label: String = "7d") -> QuotaPanelMeter {
        let snapshot = ProviderRateLimit(provider: .codex, meters: [.init(id: "m", label: label, window: window)],
                                         status: .ok, fetchedAt: now)
        let display = QuotaPanelDisplay(snapshots: [snapshot], enabled: [.codex], selected: nil, now: now)
        return display.detail!.rows[0]
    }

    @Test func resetIsAClockTimeWithinADayAndDaysAfterThat() throws {
        let soon = meter(.init(utilization: 50, resetsAt: now.addingTimeInterval(2 * hours), windowDuration: 5 * hours))
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm"
        #expect(ModernQuotaRow.resetText(soon, usedUp: false) == formatter.string(from: now.addingTimeInterval(2 * hours)) + " 重置")
        let later = meter(.init(utilization: 50, resetsAt: now.addingTimeInterval(89 * hours), windowDuration: 168 * hours))
        #expect(ModernQuotaRow.resetText(later, usedUp: true) == "4 天后恢复")
        let unknown = meter(.init(utilization: 50))
        #expect(ModernQuotaRow.resetText(unknown, usedUp: false) == nil)
    }

    /// The Cursor sample `QuotaCLIBridgeTests` decodes: Month 48% with its
    /// own/third-party split, resetting 2026-11-01.
    private func cursorWithSplit() throws -> ProviderRateLimit {
        let envelope = try QuotaCLIBridge.decode("""
        {"schemaVersion":1,"products":[{"id":"cursor","status":"ok","fetchedAt":"2026-10-23T00:00:00Z","source":"live",
          "meters":[
            {"id":"plan","label":"Month","utilization":48,"resetsAt":"2026-11-01T00:00:00Z","windowSeconds":2678400,
             "breakdown":[{"id":"auto","label":"Cursor models","utilization":4},{"id":"api","label":"Third-party models","utilization":88}]},
            {"id":"on-demand","label":"On-demand","utilization":25}]}]}
        """)
        return try #require(QuotaCLIBridge.snapshots(from: envelope).first)
    }

    @Test func expiredMetersHaveNoCurrentPercentage() throws {
        let cursor = try cursorWithSplit()
        func month(at instant: String) throws -> QuotaPanelMeter {
            let now = try #require(Formatters.dateFromISO8601(instant))
            let display = QuotaPanelDisplay(snapshots: [cursor], enabled: [.cursor], selected: nil, now: now)
            return try #require(display.detail?.rows.first { $0.id == "plan" })
        }
        let current = try month(at: "2026-10-23T00:00:00Z")
        #expect(current.breakdown.map(\.utilization) == [4, 88])
        let expired = try month(at: "2026-11-02T00:00:00Z")
        #expect(expired.message == "已重置，等下次读取")
        #expect(expired.percent(in: .used) == nil)
        #expect(ModernQuotaRowPopoverContent.breakdownLines(for: expired).isEmpty)
    }

    @Test(arguments: QuotaDisplayMode.allCases)
    func tooltipBreakdownsKeepTheirUsedPercentInBothStyles(mode: QuotaDisplayMode) throws {
        let parts: [RateLimitMeter.Part] = [
            .init(label: "Cursor models", utilization: 40),
            .init(label: "Third-party models", utilization: 20),
        ]
        let cursor = ProviderRateLimit(provider: .cursor, meters: [
            .init(id: "plan", label: "Month", window: .init(utilization: 60), breakdown: parts),
        ], status: .ok)
        let display = QuotaPanelDisplay(snapshots: [cursor], enabled: [.cursor], selected: nil, now: now, mode: mode)
        let meter = try #require(display.detail?.rows.first)
        #expect(meter.breakdown.map(\.utilization) == [40, 20])
        #expect(mode.classicPercentText(used: 60) == (mode == .used ? "60%" : "40%"))
        #expect(parts.map { mode.classicBreakdownPercentText(used: $0.utilization) }
                == (mode == .used ? ["40%", "20%"] : ["已使用 40%", "已使用 20%"]))
    }

    @Test(arguments: QuotaDisplayMode.allCases)
    func popoverBreakdownsAlwaysShowUsedPercent(mode: QuotaDisplayMode) throws {
        let snapshot = ProviderRateLimit(provider: .codex, meters: [
            .init(id: "weekly", label: "7d", window: .init(utilization: 60), breakdown: [
                .init(label: "自家模型", utilization: 40),
                .init(label: "第三方模型", utilization: 20),
            ]),
            .init(id: "on-demand", label: "On-demand", window: .init(utilization: 55), breakdown: [
                .init(label: "其他用量", utilization: 0.4),
            ]),
        ], status: .ok)
        let display = QuotaPanelDisplay(snapshots: [snapshot], enabled: [.codex], selected: nil, now: now, mode: mode)
        let row = try #require(display.detail)
        let weekly = try #require(row.rows.first { $0.id == "weekly" })
        let extra = try #require(row.rows.first { $0.id == "on-demand" })
        #expect(weekly.percent(in: row.mode) == (mode == .used ? 60 : 40))
        #expect(ModernQuotaRowPopoverContent.breakdownLines(for: weekly) == ["自家模型 已用 40%", "第三方模型 已用 20%"])
        #expect(ModernQuotaRowPopoverContent.breakdownLines(for: extra) == ["其他用量 已用 0.4%"])
        let label = ModernQuotaRow.accessibilityLabel(for: row)
        #expect(label.contains("其中 自家模型 已用 40%，其中 第三方模型 已用 20%"))
        #expect(label.contains("额外，其中 其他用量 已用 0.4%"))
    }

    private func overviewRow(_ snapshot: ProviderRateLimit, models: [RateLimitMeter] = []) throws -> QuotaSubscriptionDisplay {
        let display = QuotaPanelDisplay(snapshots: [snapshot], enabled: [snapshot.provider], selected: nil, now: now,
                                       modelMeters: [snapshot.provider: models])
        return try #require(display.overview.rows.first { $0.provider == snapshot.provider })
    }

    private func window(_ remaining: Double, _ duration: TimeInterval, due: Double) -> RateLimitWindow {
        RateLimitWindow(utilization: 100 - remaining, resetsAt: now.addingTimeInterval(duration * due / 100),
                        windowDuration: duration)
    }

    @Test func aLoneAlertingTeamPoolIsWrittenOnce() throws {
        func team(_ remaining: Double) -> ProviderRateLimit {
            ProviderRateLimit(provider: .cursor, meters: [
                .init(id: "team", label: "Team", window: window(remaining, 720 * hours, due: 33)),
            ], status: .ok, fetchedAt: now)
        }
        for remaining in [5.0, 70.0] {
            let row = try overviewRow(team(remaining))
            let windows = ModernQuotaWindows.split(row)
            #expect(windows.short == nil && windows.long?.id == "team")
            #expect(windows.long?.percent(in: .remaining) == remaining)
        }
    }

    @Test func modelAlertsStayInThePopoverAlongsideTheTwoTimeWindows() throws {
        let claude = ProviderRateLimit(provider: .claudeCode, fiveHour: window(36, 5 * hours, due: 16),
                                       sevenDay: window(53, 168 * hours, due: 39), status: .ok, fetchedAt: now)
        let fable = RateLimitMeter(id: "fable", label: "Fable", window: window(9, 168 * hours, due: 61))
        let row = try overviewRow(claude, models: [fable])
        let windows = ModernQuotaWindows.split(row)
        #expect(windows.short?.label == "5h" && windows.long?.label == "7d")
        #expect(row.additionalAlert?.label == "Fable")
        #expect(ModernQuotaRow.popoverItems(row).alerts.contains { $0.title.contains("Fable") })
        let weeklyOnly = ProviderRateLimit(provider: .claudeCode, sevenDay: window(62, 168 * hours, due: 55),
                                           status: .ok, fetchedAt: now)
        let single = ModernQuotaWindows.split(try overviewRow(weeklyOnly))
        #expect(single.short == nil && single.long?.label == "7d")
    }

    @Test func recoveryButtonsMatchTheReadOutcome() throws {
        let examples: [(PanelQuotas, ProviderRateLimit.Provider, QuotaSubscriptionDisplay.Recovery?)] = [
            (.cursorSignIn, .cursor, .login), (.cursorSignInExpired, .cursor, .login),
            (.special, .claudeCode, nil),
            (.cursorReadFailed, .cursor, .retry), (.kimiIncompatible, .kimiCode, .retry),
            (.claudeNonSubscription, .claudeCode, .settings), (.claudePolicy, .claudeCode, nil),
            (.codexPausedEmpty, .codex, nil), (.normal, .codex, nil),
        ]
        for (fixture, provider, expected) in examples {
            let snapshot = try #require(fixture.snapshots(now: now).first { $0.provider == provider })
            #expect(try overviewRow(snapshot).recovery == expected)
        }
    }

    /// A sign-in in the vendor's own app says where, with no button; Cursor
    /// keeps 「去登录」 and ZCode 「去设置」 (#287, the Windows app's words).
    @Test func vendorSignInsSayWhereWithoutAButton() throws {
        typealias Recovery = QuotaSubscriptionDisplay.Recovery
        let cases: [(ProviderRateLimit.Provider, ProviderRateLimit.Status, ProviderRateLimit.LiveFailure, String, Recovery?)] = [
            (.claudeCode, .unauthorized, .credentialsNotFound, "在 Claude Code 里登录", nil),
            (.claudeCode, .unauthorized, .credentialsRejected, "在 Claude Code 里重新登录", nil),
            (.codex, .unauthorized, .credentialsRejected, "在 Codex 里重新登录", nil),
            (.kimiCode, .unauthorized, .credentialsNotFound, "在 Kimi Code 里登录", nil),
            (.antigravity, .unauthorized, .credentialsRejected, "在 Antigravity 里登录", nil),
            (.grok, .noData, .credentialsNotFound, "运行 grok login 登录", nil),
            (.grok, .unauthorized, .credentialsRejected, "运行 grok login 重新登录", nil),
            (.opencodeGo, .noData, .credentialsNotFound, "在 OpenCode 里登录", nil),
            (.opencodeGo, .unauthorized, .credentialsRejected, "在 OpenCode 里重新登录", nil),
            // An expired OpenCode sign-in renews when OpenCode opens.
            (.opencodeGo, .noData, .credentialsExpired, "打开 OpenCode 后自动显示", nil),
            (.cursor, .noData, .signInRequired, "需登录", .login),
            (.cursor, .noData, .signInExpired, "登录已失效", .login),
            (.cursor, .unauthorized, .credentialsNotFound, "需登录", .login),
            (.zCode, .unauthorized, .credentialsNotFound, "需 Key", .settings),
            (.zCode, .unauthorized, .credentialsRejected, "Key 无效", .settings),
        ]
        for (provider, status, failure, message, recovery) in cases {
            let row = try overviewRow(ProviderRateLimit(provider: provider, status: status, fetchedAt: now,
                                                        liveFailure: failure))
            #expect(row.emptyRowMessage == message, "\(provider) \(failure)")
            #expect(row.recovery == recovery, "\(provider) \(failure)")
            // VoiceOver speaks where to sign in; Cursor and ZCode keep the full reason beside their button.
            let spoken = ModernQuotaRow.accessibilityLabel(for: row)
            #expect(spoken == "\(provider.displayName)，\(recovery == nil ? message : row.stateTitle ?? "")",
                    "\(provider) \(failure)")
        }
    }

    @Test func badgesDistinguishUrgencyFromPausedAndOlderReadings() throws {
        let examples: [(PanelQuotas, ProviderRateLimit.Provider, ModernQuotaRow.Attention?)] = [
            (.design, .codex, .alert), (.design, .claudeCode, .alert), (.normal, .codex, nil),
            (.codexPausedKept, .codex, .paused), (.codexPausedEmpty, .codex, .paused),
            (.claudePolicyKept, .claudeCode, .stale), (.claudePolicy, .claudeCode, nil),
            (.cursorReadFailed, .cursor, nil),
        ]
        for (fixture, provider, expected) in examples {
            let snapshot = try #require(fixture.snapshots(now: now).first { $0.provider == provider })
            #expect(try ModernQuotaRow.attention(for: overviewRow(snapshot)) == expected)
        }
        let cold = QuotaPanelDisplay(snapshots: [], enabled: [.cursor], selected: nil, now: now, refreshing: [.cursor])
        let row = try #require(cold.detail)
        #expect(row.showsSkeleton && ModernQuotaRow.attention(for: row) == nil)
        // The row icon drops the badge when the row has no figures: the full reason sits where the gauges go.
        let tiles: [(PanelQuotas, ProviderRateLimit.Provider, ModernQuotaRow.Attention?)] = [
            (.codexPausedEmpty, .codex, nil), (.codexPausedKept, .codex, .paused), (.design, .codex, .alert),
        ]
        for (fixture, provider, expected) in tiles {
            let snapshot = try #require(fixture.snapshots(now: now).first { $0.provider == provider })
            #expect(try ModernQuotaRow.tileAttention(for: overviewRow(snapshot)) == expected)
        }
        // VoiceOver: a paused row that kept figures reads its reason once, then the source.
        let kept = try #require(PanelQuotas.codexPausedKept.snapshots(now: now).first { $0.provider == .codex })
        let label = try ModernQuotaRow.accessibilityLabel(for: overviewRow(kept))
        #expect(label.components(separatedBy: "网络出口在中国大陆，已暂停读取").count == 2)
        #expect(label.hasSuffix("来源：缓存"))
    }

    /// A failed read that leaves numbers of half an hour ago or more marks the
    /// row, gray (maintainer, 2026-12-31); a pace alert and a pause come first.
    @Test func aFailedReadMarksNumbersThatAreAtLeastHalfAnHourOld() throws {
        func reading(_ provider: ProviderRateLimit.Provider = .grok, used: Double = 20, resetsIn: TimeInterval = 100 * hours,
                     source: ProviderRateLimit.Source = .cache, minutesAgo: Double?,
                     failure: ProviderRateLimit.LiveFailure? = .programNoAnswer) -> ProviderRateLimit {
            ProviderRateLimit(provider: provider, sevenDay: .init(utilization: used, resetsAt: now.addingTimeInterval(resetsIn),
                                                                  windowDuration: 168 * hours),
                              status: .ok, fetchedAt: now, dataAsOf: minutesAgo.map { now.addingTimeInterval(-$0 * 60) },
                              source: source, liveFailure: failure)
        }
        let examples: [(ProviderRateLimit, ModernQuotaRow.Attention?)] = [
            (reading(minutesAgo: 29), nil), (reading(minutesAgo: 30), .stale),
            (reading(source: .live, minutesAgo: 120), .stale),
            (reading(source: .localLog, minutesAgo: 29), nil), (reading(source: .localLog, minutesAgo: 120), .stale),
            (reading(.claudeCode, source: .desktopRecord, minutesAgo: 5), nil),
            (reading(.claudeCode, source: .desktopRecord, minutesAgo: 120), .stale),
            // Nothing failed, or the age is not known.
            (reading(source: .live, minutesAgo: 0, failure: nil), nil), (reading(minutesAgo: 120, failure: nil), nil),
            (reading(minutesAgo: nil), nil),
            // Every window has reset: no number is left to mistake for a current one.
            (reading(resetsIn: -60, minutesAgo: 120), nil),
            (reading(used: 95, minutesAgo: 120), .alert), (reading(used: 100, minutesAgo: 120), .alert),
            (reading(minutesAgo: 120, failure: .egressUnconfirmed), .paused),
            (reading(.claudeCode, source: .desktopRecord, minutesAgo: 120, failure: .claudeBlockedByPolicy), .stale),
        ]
        for (index, (snapshot, expected)) in examples.enumerated() {
            let row = try overviewRow(snapshot)
            #expect(ModernQuotaRow.attention(for: row) == expected, "example \(index)")
            #expect(ModernQuotaRow.tileAttention(for: row) == expected, "example \(index)")
            #expect(ModernQuotaRow.accessibilityLabel(for: row).contains("显示上次读取的额度")
                    == (expected == .stale), "example \(index)")
        }
        let own = ModernQuotaRow.popoverItems(try overviewRow(reading(minutesAgo: 120)))
        #expect(own.alerts.isEmpty && own.sourceNote == "2 小时前读取 · 没有返回额度")

        // Folded: 「其余 N 个」 carries the badge and its popover names the row and the age.
        for (used, badge, title): (Double, ModernQuotaRow.Attention, String?) in [(20, .stale, nil), (100, .alert, "Kimi Code 7d 额度已用完")] {
            let kimi = reading(.kimiCode, used: used, source: .live, minutesAgo: 0, failure: nil)
            let panel = QuotaPanelDisplay(snapshots: [reading(minutesAgo: 120), kimi],
                                          enabled: [.claudeCode, .codex, .cursor, .grok, .kimiCode], selected: nil, now: now)
            let remainder = try #require(panel.overview.remainder)
            #expect(ModernQuotaRemainder(remainder: remainder).badgeAttention == badge)
            #expect(ModernQuotaRemainder.accessibilityLabel(for: remainder).contains("其中有显示上次读取额度的"))
            let alerts = remainder.hiddenRows.flatMap { ModernQuotaRow.popoverAlerts($0, named: true) }
            #expect(alerts.map(\.title) == ["Grok", title].compactMap { $0 })
            #expect(alerts.first?.detail == "2 小时前读取 · 没有返回额度")
        }
        // Both on one folded row: yellow, and the popover names the age after the alert.
        let both = try overviewRow(reading(used: 95, minutesAgo: 120))
        let alerts = ModernQuotaRow.popoverAlerts(both, named: true)
        #expect(ModernQuotaRow.attention(for: both) == .alert)
        #expect(alerts.map(\.title) == ["Grok 7d 额度快用完了", "Grok"])
        #expect(alerts.last?.detail == "2 小时前读取 · 没有返回额度")
        #expect(ModernQuotaRow.popoverAlerts(both).count == 1)
    }

    @Test @MainActor func foldedBadgeAndVoiceOverReflectAlertsAfterAPausedRow() throws {
        let paused = ProviderRateLimit(provider: .codex, status: .noData, liveFailure: .egressUnconfirmed)
        let order: [ProviderRateLimit.Provider] = [.cursor, .grok, .kimiCode, .codex, .claudeCode]

        for exhausted in [true, false] {
            let claude = ProviderRateLimit(provider: .claudeCode, fiveHour: .init(utilization: exhausted ? 100 : 0),
                                          status: .ok)
            let panel = QuotaPanelDisplay(snapshots: [paused, claude], enabled: order, selected: nil, now: now)
            let remainder = try #require(panel.overview.remainder)
            #expect(remainder.providers == [.codex, .claudeCode])
            #expect(ModernQuotaRemainder(remainder: remainder).badgeAttention == (exhausted ? .alert : .paused))
            let label = ModernQuotaRemainder.accessibilityLabel(for: remainder)
            #expect(label.contains("其中有读取已暂停的"))
            #expect(label.contains("其中有需要留意的") == exhausted)
        }
    }

    @Test(arguments: [true, false])
    func foldedAlertTakesPriorityOverPausedRedFigures(pausedFirst: Bool) throws {
        let paused = try #require(PanelQuotas.codexPausedKept.snapshots(now: now).first { $0.provider == .codex })
        let hidden: [ProviderRateLimit.Provider] = pausedFirst ? [.codex, .claudeCode] : [.claudeCode, .codex]
        let readings: [(RateLimitWindow, QuotaPaceTone)] = [
            (.init(utilization: 0), .neutral),
            (window(45, 168 * hours, due: 60), .amber),
            (.init(utilization: 100), .red),
        ]
        for (allowance, tone) in readings {
            let live = ProviderRateLimit(provider: .claudeCode, sevenDay: allowance, status: .ok, source: .live)
            let panel = QuotaPanelDisplay(snapshots: [paused, live], enabled: [.cursor, .grok, .kimiCode] + hidden,
                                          selected: nil, now: now)
            let remainder = try #require(panel.overview.remainder)
            #expect(remainder.hiddenRows.map(\.tone) == (pausedFirst ? [.red, tone] : [tone, .red]))
            #expect(ModernQuotaRemainder(remainder: remainder).badgeAttention == (tone == .neutral ? .paused : .alert))
            let label = ModernQuotaRemainder.accessibilityLabel(for: remainder)
            #expect(label.contains("其中有读取已暂停的"))
            #expect(label.contains("其中有需要留意的") == (tone != .neutral))
        }
    }

    @Test(arguments: [true, false])
    func foldedBadgeUsesSettingsOrderForPausedAndStaleReadings(pausedFirst: Bool) throws {
        let paused = try #require(PanelQuotas.codexPausedKept.snapshots(now: now).first { $0.provider == .codex })
        let stale = try #require(PanelQuotas.claudePolicyKept.snapshots(now: now).first { $0.provider == .claudeCode })
        let hidden: [ProviderRateLimit.Provider] = pausedFirst ? [.codex, .claudeCode] : [.claudeCode, .codex]
        let panel = QuotaPanelDisplay(snapshots: [paused, stale], enabled: [.cursor, .grok, .kimiCode] + hidden,
                                      selected: nil, now: now)
        let remainder = try #require(panel.overview.remainder)
        #expect(ModernQuotaRemainder(remainder: remainder).badgeAttention == (pausedFirst ? .paused : .stale))
    }

    @Test func popoversSeparateFailureDetailsAndSources() throws {
        let examples: [(PanelQuotas, ProviderRateLimit.Provider, String, String?, String?)] = [
            (.codexPausedKept, .codex, "网络出口在中国大陆，已暂停读取", nil, "来源：缓存"),
            (.claudePolicyKept, .claudeCode, "组织策略关闭了 Claude Code 非必要流量", nil, "来源：Claude 桌面端记录"),
            (.codexPausedEmpty, .codex, "网络出口在中国大陆，已暂停读取", nil, nil),
            (.claudePolicy, .claudeCode, QuotaStatusText.policyBlocksReading, nil, nil),
            (.cursorReadFailed, .cursor, "暂时读不到额度", "读取超时", nil),
            (.kimiIncompatible, .kimiCode, "暂时读不到额度", "配额 CLI 版本不兼容", nil),
        ]
        for (fixture, provider, title, detail, source) in examples {
            let snapshot = try #require(fixture.snapshots(now: now).first { $0.provider == provider })
            let row = try overviewRow(snapshot)
            let items = ModernQuotaRow.popoverItems(row)
            #expect(items.alerts.map(\.title) == [title])
            #expect(items.alerts.first?.detail == detail)
            #expect(items.sourceNote == source)
            if row.rows.isEmpty && row.recovery == nil { #expect(row.emptyRowMessage == title) }
        }
    }

    @Test func rowAccessibilitySpeaksTheDisplayedWindowsStatusAndFullReasons() throws {
        var quota = ProviderRateLimit(provider: .opencodeGo,
                                     fiveHour: .init(utilization: 98, resetsAt: now.addingTimeInterval(hours)),
                                     sevenDay: .init(utilization: 41, resetsAt: now.addingTimeInterval(4 * 24 * hours)),
                                     planLabel: "Pro", status: .ok)
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm"
        let reset = formatter.string(from: now.addingTimeInterval(hours))
        for mode in QuotaDisplayMode.allCases {
            let panel = QuotaPanelDisplay(snapshots: [quota], enabled: [.opencodeGo], selected: nil, now: now, mode: mode)
            let row = try #require(panel.detail)
            let used = mode == .used
            let expected = "OpenCode Go，Pro，5h \(used ? "已用 98" : "剩余 2")%，\(reset) 重置，7d \(used ? "已用 41" : "剩余 59")%，4 天后重置，需要留意"
            #expect(ModernQuotaRow.accessibilityLabel(for: row) == expected)
        }
        quota.liveFailure = .egressRegionUnsupported("CN")
        let pausedLabel = try ModernQuotaRow.accessibilityLabel(for: overviewRow(quota))
        #expect(pausedLabel.components(separatedBy: "网络出口在中国大陆，已暂停读取").count == 2)
        quota.status = .noData
        #expect(try ModernQuotaRow.accessibilityLabel(for: overviewRow(quota)) == "OpenCode Go，Pro，网络出口在中国大陆，已暂停读取")
        quota.status = .retryableError
        quota.liveFailure = .endpointTimedOut
        #expect(try ModernQuotaRow.accessibilityLabel(for: overviewRow(quota)) == "OpenCode Go，Pro，暂时读不到额度，读取超时")
    }

    @Test(arguments: QuotaDisplayMode.allCases)
    func quotasUseTheSelectedScaleAndKeepTheirUrgency(mode: QuotaDisplayMode) throws {
        let snapshot = ProviderRateLimit(provider: .codex, fiveHour: window(77, 5 * hours, due: 60),
                                        sevenDay: window(92, 168 * hours, due: 60), status: .ok)
        let exhausted = ProviderRateLimit(provider: .claudeCode, fiveHour: .init(utilization: 100), status: .ok)
        let panel = QuotaPanelDisplay(snapshots: [snapshot, exhausted], enabled: [.codex, .claudeCode],
                                     selected: .codex, now: now, mode: mode)
        let detail = try #require(panel.detail)
        let center = try #require(detail.ringCenter)
        let percent: Double = mode == .used ? 23 : 77
        #expect(center.label == "5h")
        #expect(center.percent(in: mode) == percent)
        #expect(detail.buttonPercent == percent)
        let windows = ModernQuotaWindows.split(detail)
        #expect(windows.short?.percent(in: mode) == percent)
        #expect(windows.long?.percent(in: mode) == (mode == .used ? 8 : 92))
        let gauge = try #require(ModernGaugeValue(detail.inner, mode: mode))
        #expect(gauge.fraction == percent / 100)
        #expect(gauge.expected == (mode == .used ? 0.4 : 0.6))
        #expect(panel.overview.rows.map(\.provider) == [.codex, .claudeCode])
        let exhaustedRow = try #require(panel.overview.rows.last)
        #expect(exhaustedRow.tone == .red)
        #expect(exhaustedRow.buttonStatus == "已用完" && exhaustedRow.comment == "已用完")
        #expect(exhaustedRow.buttonPercent == (mode == .used ? 100 : 0))
        #expect(mode.classicPercentText(used: 23) == (mode == .used ? "23%" : "77%"))
        #expect(mode.classicPercentText(used: 100) == (mode == .used ? "100%" : "0%"))
        // Not used up: never 「100%」 used or 「0%」 left; breakdowns keep one decimal.
        #expect(mode.classicPercentText(used: 99.7) == (mode == .used ? ">99%" : "0.3%"))
        #expect(mode.classicPercentText(used: 99.97) == (mode == .used ? ">99%" : "<0.1%"))
        #expect(mode.classicBreakdownPercentText(used: 0.36) == (mode == .used ? "0.4%" : "已使用 0.4%"))
    }
}
