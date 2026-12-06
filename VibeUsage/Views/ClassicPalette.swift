import SwiftUI

extension EnvironmentValues {
    @Entry var classicPalette: ClassicPalette = .dark
}

/// Only the classic dashboard's paints. The window and native controls keep
/// their own appearance. A light design can override individual roles here.
struct ClassicPalette: Sendable {
    static let dark = Self()
    static let light = dark

    static var dashboard: Self {
        #if DEBUG
        if ProcessInfo.processInfo.environment["VIBE_USAGE_FORCE_CLASSIC_PALETTE"] == "light" { return .light }
        #endif
        return .dark
    }

    // MARK: Surfaces and controls

    var panel = Color(white: 0.04)
    var card = Color(white: 0.09)
    var rule = Color(white: 0.16)
    var inset = Color(white: 0.08)
    var insetBorder = Color(white: 0.14)
    var headerButton = Color(white: 0.12)
    var headerButtonBorder = Color(white: 0.18)
    var chip = Color(white: 0.16)
    var selectedSegment = Color(white: 0.28)
    var prominentFill = Color.white
    var prominentLabel = Color.black
    var loadingMaterial = Material.ultraThinMaterial
    var loadingBorder = Color.white.opacity(0.10)
    var loadingShadow = Color.black.opacity(0.28)

    // MARK: Text and status

    var text = Color.white
    var sectionTitle = Color(white: 0.63)
    var secondaryText = Color(white: 0.5)
    var caption = Color(white: 0.38)
    var hint = Color(white: 0.45)
    var actionLabel = Color(white: 0.6)
    var noticeText = Color(white: 0.82)
    var signInTitle = Color(white: 0.72)
    var signInDetail = Color(white: 0.42)
    var signInInstruction = Color(white: 0.7)
    var signInWell = Color(white: 0.06)
    var loadingLabel = Color(white: 0.66)
    var emptyIcon = Color(white: 0.3)
    var success = Color(red: 0.2, green: 0.8, blue: 0.5)
    var error = Color.red
    var debugBadge = Color.orange
    var debugBadgeFill: Color { debugBadge.opacity(0.15) }
    var updateBadge = Color(red: 0.4, green: 0.7, blue: 1.0)
    var updateBadgeFill: Color { updateBadge.opacity(0.15) }

    // MARK: Subscription tabs, cards and meters

    var providerIcon = Color(settingsHex: 0xE9E9E9)
    var selectedTab = Color(white: 0.17)
    var selectedTabBorder = Color(white: 0.34)
    var quotaSettingsIcon = Color(white: 0.62)
    var planLabel = Color(white: 0.55)
    var resetCredit = Color(red: 0.95, green: 0.72, blue: 0.25)
    var resetCreditFill: Color { resetCredit.opacity(0.12) }
    var retryLabel = Color(white: 0.78)
    var windowLabel = Color(white: 0.6)
    var emptyWindowLabel = Color(white: 0.4)
    var quotaNormal = Color(white: 0.85)
    var quotaWarning = Color(red: 0.96, green: 0.62, blue: 0.04)
    var quotaCritical = Color(red: 0.94, green: 0.27, blue: 0.27)
    var quotaTrack = Color(white: 0.18)
    var elapsed = Color(white: 0.42)
    var elapsedTrack = Color(white: 0.14)

    func quotaColor(for utilization: Double) -> Color {
        switch utilization {
        case ..<70: return quotaNormal
        case 70..<90: return quotaWarning
        default: return quotaCritical
        }
    }

    // MARK: Filter controls and menu

    var clearFilters = Color(red: 1.0, green: 0.42, blue: 0.42)
    var periodStrip = Color(white: 0.10)
    var selectedPeriod = Color(white: 0.20)
    var periodLabel = Color(white: 0.54)
    var filterIcon = Color(white: 0.58)
    var filterLabel = Color(white: 0.66)
    var filterSummary = Color(white: 0.42)
    var activeFilterSummary = Color(white: 0.86)
    var filterBorder = Color(white: 0.15)
    var activeFilterBorder = Color(white: 0.26)
    var menu = Color(white: 0.06)
    var menuBorder = Color(white: 0.18)
    var menuShadow = Color.black.opacity(0.35)
    var menuLabel = Color(white: 0.62)
    var selectedMenuRow = Color(white: 0.10)
    var checkboxBorder = Color(white: 0.38)

    // MARK: Trends, distributions and tooltips

    var cost = Color(red: 0.2, green: 0.8, blue: 0.5)
    var activeTime = Color(red: 0.38, green: 0.6, blue: 1.0)
    var inputBar = Color(white: 0.5)
    var outputBar = Color.white.opacity(0.9)
    var cachedBar = Color(white: 0.24)
    var distribution = [
        Color(red: 0.23, green: 0.51, blue: 0.96),
        Color(red: 0.06, green: 0.73, blue: 0.51),
        Color(red: 0.96, green: 0.62, blue: 0.04),
        Color(red: 0.94, green: 0.27, blue: 0.27),
        Color(red: 0.55, green: 0.36, blue: 0.96),
        Color(red: 0.93, green: 0.30, blue: 0.60),
    ]
    var otherSlice = Color(white: 0.32)
    var legendLabel = Color(white: 0.7)
    var legendValue = Color(white: 0.55)
    var tooltip = Color.black
    var tooltipShadow = Color.black.opacity(0.5)
    var chartTooltipBorder = Color(white: 0.2)
    var chartTooltipValue = Color(white: 0.8)
    var quotaTooltipBorder = Color(white: 0.22)
    var quotaTooltipLabel = Color(white: 0.55)
    var quotaTooltipValue = Color(white: 0.82)
    var breakdownDot = Color(white: 0.3)
}
