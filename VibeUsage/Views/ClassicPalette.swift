import SwiftUI

extension EnvironmentValues {
    @Entry var classicPalette: ClassicPalette = .dark
}

/// The classic dashboard's paints, selected to match the panel window.
struct ClassicPalette: Sendable {
    static let dark = Self()
    static let light = Self(
        // Surfaces and controls
        panel: Color(settingsHex: 0xE8E8ED),
        card: Color(settingsHex: 0xF6F6F8),
        rule: Color(settingsHex: 0xD1D1D6),
        inset: Color(settingsHex: 0xDFDFE6),
        insetBorder: Color(settingsHex: 0xC8C8D0),
        headerButton: Color(settingsHex: 0xF2F2F6),
        headerButtonBorder: Color(settingsHex: 0xC7C7CF),
        chip: Color(settingsHex: 0xDCDCE3),
        selectedSegment: Color(settingsHex: 0xFAFAFC),
        prominentFill: Color(settingsHex: 0x0066D6),
        prominentLabel: Color(settingsHex: 0xFFFFFF),
        loadingMaterial: .regularMaterial,
        loadingBorder: Color.black.opacity(0.10),
        loadingShadow: Color.black.opacity(0.12),

        // Text and status
        text: Color(settingsHex: 0x1D1D1F),
        sectionTitle: Color(settingsHex: 0x48484D),
        secondaryText: Color(settingsHex: 0x525258),
        caption: Color(settingsHex: 0x5D5D64),
        hint: Color(settingsHex: 0x5F5F66),
        actionLabel: Color(settingsHex: 0x4B4B52),
        noticeText: Color(settingsHex: 0x242428),
        signInTitle: Color(settingsHex: 0x28282C),
        signInDetail: Color(settingsHex: 0x57575E),
        signInInstruction: Color(settingsHex: 0x2C2C30),
        signInWell: Color(settingsHex: 0xF1F1F5),
        nativeSignInLabel: nil,
        inactiveSignInLabel: nil,
        loadingLabel: Color(settingsHex: 0x333338),
        emptyIcon: Color(settingsHex: 0x7E7E85),
        success: Color(settingsHex: 0x0B783B),
        error: Color(settingsHex: 0xC21F28),
        debugBadge: Color(settingsHex: 0x914300),
        updateBadge: Color(settingsHex: 0x0054B2),

        // Subscription tabs, cards and meters
        providerIcon: Color(settingsHex: 0x1D1D1F),
        selectedTab: Color(settingsHex: 0xE1ECFA),
        selectedTabBorder: Color(settingsHex: 0x6BA1E6),
        quotaSettingsIcon: Color(settingsHex: 0x58585F),
        planLabel: Color(settingsHex: 0x4E4E55),
        resetCredit: Color(settingsHex: 0x995000),
        retryLabel: Color(settingsHex: 0x0058BD),
        windowLabel: Color(settingsHex: 0x4E4E55),
        emptyWindowLabel: Color(settingsHex: 0x616168),
        quotaNormal: Color(settingsHex: 0x3A3A40),
        quotaWarning: Color(settingsHex: 0xAD5700),
        quotaCritical: Color(settingsHex: 0xC8232C),
        quotaTrack: Color(settingsHex: 0xDCDCE3),
        elapsed: Color(settingsHex: 0x7B7B83),
        elapsedTrack: Color(settingsHex: 0xE6E6EC),

        // Filter controls and menu
        clearFilters: Color(settingsHex: 0xC21F28),
        periodStrip: Color(settingsHex: 0xD8D8E0),
        selectedPeriod: Color(settingsHex: 0xF9F9FB),
        periodLabel: Color(settingsHex: 0x4E4E55),
        filterIcon: Color(settingsHex: 0x54545B),
        filterLabel: Color(settingsHex: 0x38383E),
        filterSummary: Color(settingsHex: 0x5E5E65),
        activeFilterSummary: Color(settingsHex: 0x0058BD),
        filterBorder: Color(settingsHex: 0xCFCFD6),
        activeFilterBorder: Color(settingsHex: 0x5A94DB),
        menu: Color(settingsHex: 0xF9F9FB),
        menuBorder: Color(settingsHex: 0xC7C7CC),
        menuShadow: Color.black.opacity(0.16),
        menuLabel: Color(settingsHex: 0x3C3C42),
        selectedMenuRow: Color(settingsHex: 0xE3EEFC),
        checkboxBorder: Color(settingsHex: 0x82828A),

        // Trends, distributions and tooltips
        cost: Color(settingsHex: 0x0B783B),
        activeTime: Color(settingsHex: 0x0066CC),
        inputBar: Color(settingsHex: 0xBBBBC2),
        outputBar: Color(settingsHex: 0x242429),
        cachedBar: Color(settingsHex: 0x6E6E75),
        distribution: [
            Color(settingsHex: 0x0070E0),
            Color(settingsHex: 0x188C54),
            Color(settingsHex: 0xC96800),
            Color(settingsHex: 0xD43138),
            Color(settingsHex: 0x7B4CE0),
            Color(settingsHex: 0xCE2E7B),
        ],
        otherSlice: Color(settingsHex: 0x8A8A92),
        legendLabel: Color(settingsHex: 0x2C2C30),
        legendValue: Color(settingsHex: 0x505057),
        tooltip: Color(settingsHex: 0xFAFAFC),
        tooltipShadow: Color.black.opacity(0.16),
        chartTooltipBorder: Color(settingsHex: 0xC7C7CC),
        chartTooltipValue: Color(settingsHex: 0x2A2A2E),
        quotaTooltipBorder: Color(settingsHex: 0xC7C7CC),
        quotaTooltipLabel: Color(settingsHex: 0x5A5A61),
        quotaTooltipValue: Color(settingsHex: 0x242428),
        breakdownDot: Color(settingsHex: 0x8A8A92)
    )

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
    // 「登录并链接数据」 (`ClassicSignInButton`) is the system's prominent
    // style, which draws the tint as its fill while the window is key or
    // active and its own gray while it is inactive. nil leaves the label to
    // the system; read them through `signInLabel(_:)`.
    /// Key or active: black on the dark palette's white fill.
    var nativeSignInLabel: Color? = .black
    /// Inactive: white on the system's dark gray, where black could not be
    /// read (#273).
    var inactiveSignInLabel: Color? = .white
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

    /// The sign-in button's label in the window state it is drawn in.
    func signInLabel(_ state: ControlActiveState) -> Color? {
        state == .inactive ? inactiveSignInLabel : nativeSignInLabel
    }
}
