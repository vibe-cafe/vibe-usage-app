import AppKit
import SwiftUI
import Observation

/// Pure geometry for placing the dashboard beneath its menu-bar item.
/// Kept separate from AppKit coordinate conversion so edge and multi-display
/// behavior can be covered without creating a real status item in tests.
enum MenuBarPanelGeometry {
    typealias Screen = (frame: NSRect, visibleFrame: NSRect)

    static func placement(
        buttonFrame: NSRect?, screens: [Screen], pointer: NSPoint
    ) -> (anchor: NSRect, visibleFrame: NSRect)? {
        if let buttonFrame, !buttonFrame.isEmpty {
            let center = NSPoint(x: buttonFrame.midX, y: buttonFrame.midY)
            if let screen = screens.first(where: { $0.frame.contains(center) }) {
                return (buttonFrame, screen.visibleFrame)
            }
        }
        // A reopen need not have a menu-bar button to click. Place the panel
        // just below the top right of the display where the user is working.
        guard let screen = screens.first(where: { $0.frame.contains(pointer) }) ?? screens.first else { return nil }
        let visible = screen.visibleFrame
        return (NSRect(x: visible.maxX, y: visible.maxY, width: 0, height: 0), visible)
    }

    static func topLeftPoint(
        anchorFrame: NSRect,
        panelSize: NSSize,
        visibleFrame: NSRect,
        topGap: CGFloat,
        edgeInset: CGFloat
    ) -> NSPoint {
        let minimumX = visibleFrame.minX + edgeInset
        let maximumX = visibleFrame.maxX - panelSize.width - edgeInset
        let targetX = anchorFrame.maxX - panelSize.width
        let x = maximumX >= minimumX
            ? max(minimumX, min(targetX, maximumX))
            : visibleFrame.minX

        let maximumTopY = visibleFrame.maxY
        let minimumTopY = visibleFrame.minY + panelSize.height
        let targetTopY = anchorFrame.minY - topGap
        let y = minimumTopY <= maximumTopY
            ? max(minimumTopY, min(targetTopY, maximumTopY))
            : visibleFrame.maxY

        return NSPoint(x: x, y: y)
    }

    /// The tallest a panel can be without its top moving: from the top
    /// `topLeftPoint` places it at down to `bottomInset` above the bottom of
    /// the visible frame (Dock excluded).
    static func maxHeight(
        anchorFrame: NSRect,
        visibleFrame: NSRect,
        topGap: CGFloat,
        bottomInset: CGFloat
    ) -> CGFloat {
        let top = min(anchorFrame.minY - topGap, visibleFrame.maxY)
        return max(0, top - visibleFrame.minY - bottomInset)
    }
}

/// The size the popover panel should have.
enum PopoverPanelSize {
    static let baseWidth: CGFloat = 520
    /// The classic dashboard's fixed height.
    static let classicHeight: CGFloat = 620

    /// A skin's own size while it owns the panel (its manifest's width; its
    /// height capped by the screen like the new panel's), else the base
    /// style's: classic 520 × 620 (the signed-out view at its own height,
    /// `classicSignedOutHeight`, #303), the new panel 520 wide at the height
    /// its content asked for.
    static func target(skin: CGSize?, style: InterfaceStyle, modernHeight: CGFloat,
                       classicSignedOutHeight: CGFloat? = nil, maxHeight: CGFloat) -> NSSize {
        if let skin { return NSSize(width: skin.width, height: min(skin.height, maxHeight)) }
        switch style {
        case .classic: return NSSize(width: baseWidth, height: classicSignedOutHeight ?? classicHeight)
        case .modern: return NSSize(width: baseWidth, height: min(modernHeight, maxHeight))
        }
    }
}

/// Frame changes of the popover panel. Kept apart from `MenuBarController`
/// so they can be checked on an off-screen panel.
@MainActor
enum PopoverPanelResize {
    /// Sets the panel's size and keeps its top-right corner (under the
    /// menu-bar icon), so it grows downward and to the left. A width change
    /// at the same height counts too (two skins of equal height). The
    /// open/close animation scales the content layer around its top-right
    /// corner; AppKit lays a resized layer out for its default anchor, so the
    /// resize happens with that anchor and ours is put back afterwards.
    static func resize(_ panel: NSWindow, width: CGFloat, height: CGFloat) {
        guard height > 0, width > 0,
              abs(panel.frame.height - height) > 0.5 || abs(panel.frame.width - width) > 0.5 else { return }
        let layer = panel.contentView?.layer
        let anchor = layer?.anchorPoint ?? .zero
        if let layer { setAnchorPoint(.zero, for: layer) }
        let frame = panel.frame
        panel.setFrame(NSRect(x: frame.maxX - width, y: frame.maxY - height, width: width, height: height), display: true)
        if let layer { setAnchorPoint(anchor, for: layer) }
        panel.invalidateShadow()
    }

    /// Adjust a layer's anchor point without visually shifting it.
    static func setAnchorPoint(_ anchor: CGPoint, for layer: CALayer) {
        let oldAnchor = layer.anchorPoint
        let bounds = layer.bounds

        let newPoint = CGPoint(x: bounds.width * anchor.x, y: bounds.height * anchor.y)
        let oldPoint = CGPoint(x: bounds.width * oldAnchor.x, y: bounds.height * oldAnchor.y)
        let position = layer.position
        layer.anchorPoint = anchor
        layer.position = CGPoint(x: position.x - oldPoint.x + newPoint.x,
                                  y: position.y - oldPoint.y + newPoint.y)
    }
}

/// Moves the new panel's window to a new height on the spring the cards use
/// for 「› 其余 N 个」 and 「› 详情」 (`ModernPanelMotion.disclosure`), from the
/// instant the disclosure was clicked. SwiftUI animates the cards; the window
/// used to take the final height on the next run-loop turn, so it jumped
/// while they moved (#255). Each display frame sets the window to the
/// spring's value for that frame's timestamp, which is the curve and the clock
/// SwiftUI uses, so the bottom edge and the cards stay together. The window
/// keeps its top edge and the content layer its anchor
/// (`PopoverPanelResize.resize`). A new height while moving continues from the
/// current height and speed, as SwiftUI's spring does. Other height changes
/// (a reading arriving, a banner closed, a skin, the open itself) are not
/// animated by SwiftUI either, and still apply at once. Closing freezes the
/// window at the frame on screen while it fades; the next open lays the panel
/// out at the latest reported size.
@MainActor
final class PanelHeightAnimator: NSObject {
    let spring: Spring
    private weak var panel: NSWindow?
    private var width: CGFloat = 0
    private var from: CGFloat = 0
    private var delta: CGFloat = 0
    private var velocity: Double = 0
    private var start: CFTimeInterval = 0
    private var cap: CGFloat = .infinity
    private var link: CADisplayLink?
    /// The timestamp of the frame last set. The display link stamps a frame
    /// ahead of `CACurrentMediaTime()`, so a new target continues from here,
    /// not from the earlier instant, which would pull the window back a frame.
    private var lastStepTime: CFTimeInterval = -.infinity
    /// The height being moved to; nil while still.
    private(set) var target: CGFloat?
    /// Between the close's start and the window being ordered out: height
    /// changes are not applied (the controller keeps the latest report).
    private(set) var isClosing = false
    /// A display link is driving the window.
    var isTicking: Bool { link != nil }

    init(spring: Spring = ModernPanelMotion.disclosure) {
        self.spring = spring
    }

    var isRunning: Bool { target != nil }

    /// Gives `panel` the size it should have now: moving on the spring when a
    /// disclosure started it (or it is already moving), at once otherwise.
    /// `canAnimate` is false while a skin owns the panel, the panel is hidden
    /// or opening or closing; a width change never animates.
    func apply(_ panel: NSWindow, size: NSSize, disclosureStart: CFTimeInterval?, canAnimate: Bool,
               cap: CGFloat, now: CFTimeInterval = CACurrentMediaTime(), drivesItself: Bool = true) {
        guard !isClosing else { return }
        let animates = canAnimate && abs(panel.frame.width - size.width) < 0.5
            && (disclosureStart != nil || isRunning)
        guard animates else {
            stop()
            PopoverPanelResize.resize(panel, width: size.width, height: size.height)
            return
        }
        if let target, self.panel === panel, abs(target - size.height) < 0.5 { return }
        if isRunning, self.panel === panel {
            // Carry the height on screen and its speed into the new target,
            // from the last frame set (it may be stamped ahead of `now`).
            let time = max(now, lastStepTime)
            let elapsed = max(0, time - start)
            let unclamped = from + CGFloat(spring.value(target: Double(delta), initialVelocity: velocity, time: elapsed))
            velocity = spring.velocity(target: Double(delta), initialVelocity: velocity, time: elapsed)
            from = min(self.cap, max(1, unclamped))
            // Held at the screen's limit, the window was not moving.
            if from != unclamped { velocity = 0 }
            start = time
        } else {
            from = panel.frame.height
            velocity = 0
            start = min(disclosureStart ?? now, now)
            lastStepTime = -.infinity
        }
        self.panel = panel
        width = size.width
        delta = size.height - from
        target = size.height
        self.cap = cap
        guard drivesItself else { return }
        if link == nil, let view = panel.contentView {
            let link = view.displayLink(target: self, selector: #selector(tick(_:)))
            link.add(to: .main, forMode: .common)
            self.link = link
        }
        step(at: max(now, start))
    }

    /// The window's height for a display frame at `time`.
    func height(at time: CFTimeInterval) -> CGFloat? {
        guard let target else { return nil }
        if hasArrived(at: time) { return target }
        let moved = CGFloat(spring.value(target: Double(delta), initialVelocity: velocity, time: max(0, time - start)))
        return min(cap, max(1, from + moved))
    }

    private func hasArrived(at time: CFTimeInterval) -> Bool {
        time - start >= spring.settlingDuration - 0.000_1
    }

    /// Sets the window for a frame at `time`; false once it has arrived.
    @discardableResult
    func step(at time: CFTimeInterval) -> Bool {
        guard let panel, let height = height(at: time) else {
            stop()
            return false
        }
        PopoverPanelResize.resize(panel, width: width, height: height)
        lastStepTime = time
        if hasArrived(at: time) {
            stop()
            return false
        }
        return true
    }

    /// The close starts: the window stays at the frame on screen while it
    /// fades (jumping to the target there moved the bottom edge by up to the
    /// whole disclosure, #262), and height changes wait for the next open.
    func panelWillClose() {
        stop()
        isClosing = true
    }

    /// The window is ordered out: height changes apply again (to the hidden
    /// window, as before; the next open sizes the panel anyway).
    func panelDidClose() {
        isClosing = false
    }

    /// An open: the panel takes `size` at once, whatever happened before.
    func panelWillOpen(_ panel: NSWindow, size: NSSize) {
        isClosing = false
        stop()
        PopoverPanelResize.resize(panel, width: size.width, height: size.height)
    }

    func stop() {
        link?.invalidate()
        link = nil
        target = nil
    }

    @objc private func tick(_ link: CADisplayLink) {
        step(at: link.targetTimestamp)
    }
}

/// The classic panel's window height (#303): 620 pt for the dashboard, the
/// signed-out view's own height while signed out, which `PopoverView`
/// reports (nil once the dashboard shows). `MenuBarController` owns one for
/// its window; `ClassicPanelChromeTests` drives the same object with an
/// off-screen window, so the open and the follow-up resizes are the shipped
/// code.
@MainActor
final class ClassicPanelSizing {
    weak var panel: NSWindow?
    weak var host: NSView?
    private let animator: PanelHeightAnimator
    private let isConfigured: @MainActor () -> Bool
    /// False while something else decides the window's size: a skin owns
    /// the panel, or the new panel shows.
    private let isInCharge: @MainActor () -> Bool
    private(set) var reportedSignedOutHeight: CGFloat?
    private var resizeScheduled = false

    init(animator: PanelHeightAnimator, isConfigured: @escaping @MainActor () -> Bool,
         isInCharge: @escaping @MainActor () -> Bool) {
        self.animator = animator
        self.isConfigured = isConfigured
        self.isInCharge = isInCharge
    }

    /// The signed-out height the window takes now: nil while signed in, so a
    /// report left from before a sign-in never shrinks the dashboard.
    var signedOutHeight: CGFloat? { isConfigured() ? nil : reportedSignedOutHeight }

    var size: NSSize {
        PopoverPanelSize.target(skin: nil, style: .classic, modernHeight: 0,
                                classicSignedOutHeight: signedOutHeight, maxHeight: .infinity)
    }

    /// Before an open: one synchronous pass lets the signed-out view report
    /// its height (the report only records it), so the panel opens at its
    /// final size.
    func sizeForOpen() -> NSSize {
        host?.layoutSubtreeIfNeeded()
        return size
    }

    /// `PopoverView`'s report. The window follows on the next run-loop turn,
    /// keeping its top edge: resizing it inside SwiftUI's update would
    /// re-enter its layout (see Popover Panel Sizing).
    func report(_ height: CGFloat?) {
        reportedSignedOutHeight = height
        guard !resizeScheduled else { return }
        resizeScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.resizeScheduled = false
            guard self.isInCharge(), let panel = self.panel else { return }
            self.animator.apply(panel, size: self.size, disclosureStart: nil, canAnimate: false, cap: .infinity)
        }
    }
}

/// The status item's layout: the icon, then nothing, one line or two stacked
/// lines of figures. The status item shows it as a template image drawn from
/// this view (`MenuBarStatusImage`); SwiftUI lays the lines out, which keeps
/// two lines vertically centered without hand-tuned text metrics.
///
/// Settings' 通用 page draws its menu-bar preview with this same view and
/// `lines(for:)`, so the preview cannot drift from the real status item.
struct MenuBarLabel: View {
    let icon: NSImage
    let lines: [String]
    /// `.primary` in the Settings preview. The status image draws it in
    /// opaque black: a template image only keeps the alpha, and `.primary`
    /// is 85 % opaque, which would leave the item fainter than its neighbors.
    var foreground: Color = .primary

    private static let iconSize = NSSize(width: 18, height: 18)

    /// The status item's template icon.
    static let statusIcon: NSImage = {
        if let url = Bundle.appResources.url(forResource: "menubar-icon", withExtension: "png"),
           let img = NSImage(contentsOf: url) {
            img.size = iconSize
            img.isTemplate = true
            return img
        }
        let fallback = NSImage(systemSymbolName: "chart.bar.fill", accessibilityDescription: nil)!
        fallback.size = iconSize
        fallback.isTemplate = true
        return fallback
    }()

    /// Show one line per enabled metric once its figures are available.
    static func lines(
        isConfigured: Bool,
        hasUsageFigures: Bool,
        showCost: Bool,
        showTokens: Bool,
        cost: () -> Double,
        tokens: () -> Int
    ) -> [String] {
        guard isConfigured, hasUsageFigures else { return [] }
        var lines: [String] = []
        if showCost { lines.append(Formatters.formatCost(cost())) }
        if showTokens { lines.append(Formatters.formatNumber(tokens())) }
        return lines
    }

    @MainActor
    static func lines(for appState: AppState) -> [String] {
        lines(
            isConfigured: appState.isConfigured,
            hasUsageFigures: appState.hasMenuBarUsageFigures,
            showCost: appState.showCostInMenuBar,
            showTokens: appState.showTokensInMenuBar,
            cost: { appState.menuBarCost },
            tokens: { appState.menuBarTokens }
        )
    }

    var body: some View {
        HStack(spacing: 7) {
            Image(nsImage: icon)
                .renderingMode(.template)

            if !lines.isEmpty {
                VStack(alignment: .leading, spacing: lines.count > 1 ? -2 : 0) {
                    ForEach(Array(lines.enumerated()), id: \.offset) { _, line in
                        Text(line)
                            .font(.system(size: lines.count == 1 ? 13 : 10, weight: .medium, design: .monospaced))
                    }
                }
                .fixedSize()
            }
        }
        .foregroundColor(foreground)
        .padding(.horizontal, 4)
        .fixedSize()
    }
}

/// The status item's picture: `MenuBarLabel` drawn into a template image and
/// set as the button's own `image` (issue #140). The system tints a template
/// image itself — white or black for the menu bar's appearance, dimmed with
/// the other items while the menu bar is inactive (the menu bar on a display
/// that is not the active one, as measured in #140), highlighted while pressed. The SwiftUI view that
/// used to be laid over the button was outside that drawing and stayed at
/// full brightness.
///
/// The image is as tall as the button, with the label centered in it the
/// way SwiftUI centered it in the button before, so the button draws it
/// where the label used to be, on whole pixels. It holds a 1x and a 2x
/// bitmap; AppKit picks the one for the screen it draws on, so moving the
/// item between displays keeps it sharp.
@MainActor
enum MenuBarStatusImage {
    static let scales: [CGFloat] = [1, 2]

    /// The picture's size in points: the label's width rounded up to whole
    /// points (the label starts at the left edge, as before), and `height`,
    /// the button's height, on the half-point grid of a Retina screen (some
    /// menu bars are a half point tall). A label taller than the button (two
    /// lines are 24 pt; the menu bar's own figure is 22) loses the same edge
    /// rows the button cut from the label laid over it.
    static func size(lines: [String], height: CGFloat) -> NSSize {
        let natural = NSHostingView(rootView: label(lines, color: .black)).fittingSize
        return NSSize(width: ceil(natural.width), height: max(1, (height * 2).rounded() / 2))
    }

    /// `darkMenuBar`: drawn for a dark menu bar, where macOS draws light text
    /// a little bolder than dark text on light — and drew the label laid
    /// over the button that way. The picture only holds coverage, so for a
    /// dark menu bar it is drawn white on black and its brightness becomes
    /// the coverage; drawn black on clear it would come out thinner there.
    static func image(lines: [String], height: CGFloat, darkMenuBar: Bool) -> NSImage {
        let size = size(lines: lines, height: height)
        let image = NSImage(size: size)
        for scale in scales {
            guard let coverage = coverage(lines: lines, size: size, scale: scale, darkMenuBar: darkMenuBar)
            else { continue }
            let rep = NSBitmapImageRep(cgImage: coverage)
            rep.size = size
            image.addRepresentation(rep)
        }
        image.isTemplate = true
        return image
    }

    /// The button's height, or the menu bar's before the button is laid out.
    static func height(of button: NSButton) -> CGFloat {
        button.bounds.height > 0 ? button.bounds.height : NSStatusBar.system.thickness
    }

    static func isDark(_ appearance: NSAppearance) -> Bool {
        appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
    }

    /// Shows `lines` on `button` and returns the picture's width, which is
    /// the status item's length.
    @discardableResult
    static func apply(lines: [String], to button: NSButton) -> CGFloat {
        let image = image(lines: lines, height: height(of: button),
                          darkMenuBar: isDark(button.effectiveAppearance))
        button.title = ""
        button.imagePosition = .imageOnly
        button.imageScaling = .scaleNone
        button.image = image
        button.setAccessibilityValue(lines.joined(separator: "，"))
        return image.size.width
    }

    private static func label(_ lines: [String], color: Color) -> MenuBarLabel {
        MenuBarLabel(icon: MenuBarLabel.statusIcon, lines: lines, foreground: color)
    }

    /// Black whose alpha is the label's coverage, `scale` pixels per point.
    private static func coverage(lines: [String], size: NSSize, scale: CGFloat, darkMenuBar: Bool) -> CGImage? {
        guard darkMenuBar else {
            let renderer = ImageRenderer(content: label(lines, color: .black)
                .frame(width: size.width, height: size.height, alignment: .leading))
            renderer.scale = scale
            return renderer.cgImage
        }
        let renderer = ImageRenderer(content: label(lines, color: .white)
            .frame(width: size.width, height: size.height, alignment: .leading)
            .background(Color.black))
        renderer.scale = scale
        renderer.isOpaque = true
        guard let drawn = renderer.cgImage else { return nil }
        let width = drawn.width, height = drawn.height
        guard let context = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
            space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ), let data = context.data else { return nil }
        context.draw(drawn, in: CGRect(x: 0, y: 0, width: width, height: height))
        let pixels = data.bindMemory(to: UInt8.self, capacity: width * height * 4)
        for pixel in stride(from: 0, to: width * height * 4, by: 4) {
            // White on black: every channel is the coverage.
            pixels[pixel + 3] = pixels[pixel]
            pixels[pixel] = 0
            pixels[pixel + 1] = 0
            pixels[pixel + 2] = 0
        }
        return context.makeImage()
    }
}

/// What a click on the status item does (#195; always since the year-end
/// review, maintainer 2026-12-09). The right button reaches the action too
/// (added to the button's own default), and a right or Control click opens
/// the native menu, leaving the panel as it is. Any other click on the left
/// button opens or closes the panel, as it always did.
enum StatusItemClick: Equatable {
    case togglePanel, showMenu

    /// The events the button acts on; `base` is the button's own default.
    static func mask(base: NSEvent.EventTypeMask) -> NSEvent.EventTypeMask {
        base.union(.rightMouseUp)
    }

    static func action(type: NSEvent.EventType?, modifiers: NSEvent.ModifierFlags) -> Self {
        type == .rightMouseUp || modifiers.contains(.control) ? .showMenu : .togglePanel
    }
}

/// Keys the open panel takes before anything in it sees them. Escape closes
/// the new panel's filter menu first, then the panel. While a skin owns the
/// panel, Escape closes it at once and ⌘, opens Settings: a page that hangs
/// or swallows keys keeps neither from the user (WebKit hands a key
/// equivalent to the page before the menu).
///
/// An input method composing in the page does not get the first Escape:
/// the app's event monitor runs before the window passes the key to the
/// text input system, so that Escape closes the panel and the composition
/// is not cancelled first — the same as the native panels' own fields.
enum PanelKey: Equatable {
    case pass, closeFilterMenu, closePanel, openSettings

    static let escape: UInt16 = 53

    static func action(keyCode: UInt16, characters: String?, modifiers: NSEvent.ModifierFlags,
                       filterMenuOpen: Bool, skinShown: Bool) -> Self {
        if keyCode == escape {
            return filterMenuOpen && !skinShown ? .closeFilterMenu : .closePanel
        }
        // Only the four modifier keys count: Caps Lock, the function key or
        // a keypad flag must not hand ⌘, back to the page.
        if skinShown, characters == ",", modifiers.intersection([.command, .shift, .option, .control]) == .command {
            return .openSettings
        }
        return .pass
    }
}

/// The status item's menu (#195), native, so it works whatever a skin's
/// page does, a hung one included. Always 「设置…」 and 「退出」; 「恢复原生面板」
/// while a skin is selected; 「2026 年终总结」 and a separator on top while
/// the server offers the year-end review to a linked account (the classic
/// panel's only way in: it gains no visible part), which opens the review in
/// the browser. 「恢复原生面板」 clears the choice (saved: the default panel
/// after a relaunch too), unlike the skin's own `useDefaultPanel`, which
/// only leaves this open.
@MainActor
final class StatusItemMenu: NSObject, NSMenuDelegate {
    static let titles = ["恢复原生面板", "设置…", "退出"]

    private let restoreDefault: () -> Void
    private let openSettings: () -> Void
    private let quit: () -> Void
    private let openYearReview: () -> Void
    private let didClose: () -> Void

    init(restoreDefault: @escaping () -> Void, openSettings: @escaping () -> Void,
         quit: @escaping () -> Void, openYearReview: @escaping () -> Void = {},
         didClose: @escaping () -> Void = {}) {
        self.restoreDefault = restoreDefault
        self.openSettings = openSettings
        self.quit = quit
        self.openYearReview = openYearReview
        self.didClose = didClose
    }

    func make(yearReview: YearReviewEntry?, skinSelected: Bool) -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        menu.delegate = self
        if let yearReview {
            menu.addItem(item(yearReview.title, #selector(openReview(_:))))
            menu.addItem(.separator())
        }
        if skinSelected {
            menu.addItem(item(Self.titles[0], #selector(restore(_:))))
        }
        menu.addItem(item(Self.titles[1], #selector(settings(_:)), key: ","))
        menu.addItem(.separator())
        menu.addItem(item(Self.titles[2], #selector(quitApp(_:)), key: "q"))
        return menu
    }

    private func item(_ title: String, _ action: Selector, key: String = "") -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
        item.target = self
        return item
    }

    @objc private func openReview(_ sender: Any?) { openYearReview() }
    @objc private func restore(_ sender: Any?) { restoreDefault() }
    @objc private func settings(_ sender: Any?) { openSettings() }
    @objc private func quitApp(_ sender: Any?) { quit() }

    func menuDidClose(_ menu: NSMenu) { didClose() }
}

/// Owns the menu-bar status item and the borderless popover panel.
/// Replaces SwiftUI MenuBarExtra so we can:
///   - show stacked text (cost over tokens) in the status item
///   - control the popover open/close animation (anchored to the icon)
@MainActor
final class MenuBarController: NSObject {
    private let appState: AppState
    private let updaterViewModel: UpdaterViewModel

    private let statusItem: NSStatusItem
    /// What the status item's picture was last drawn for; nothing is redrawn
    /// while these stay the same.
    private var statusImageInputs: (lines: [String], height: CGFloat, dark: Bool)?
    private var statusAppearanceObservation: NSKeyValueObservation?
    private var panel: PopoverPanel?
    private var globalEventMonitor: Any?
    private var localEventMonitor: Any?
    private var isAnimating = false

    /// Both surfaces want the panel lowered to `.normal` while they're up, and
    /// they can overlap (e.g. an update session started from Settings). Each
    /// callback flips its own flag; the panel level is derived from both, so
    /// one surface closing can't prematurely restore `.popUpMenu` for the other.
    private var editorWindowVisible = false
    private var updateSessionVisible = false

    private func reconcilePanelLevel() {
        panel?.level = (editorWindowVisible || updateSessionVisible) ? .normal : .popUpMenu
    }

    private static let panelWidth = PopoverPanelSize.baseWidth
    /// The classic panel's fixed height.
    private static let panelHeight = PopoverPanelSize.classicHeight
    private static let panelTopGap: CGFloat = 6
    private static let panelEdgeInset: CGFloat = 8
    private static let classicCornerRadius: CGFloat = 12
    private static let openDuration: CFTimeInterval = 0.22
    private static let closeDuration: CFTimeInterval = 0.14
    private static let openScale: CGFloat = 0.9
    private static let closeScale: CGFloat = 0.94
    /// Initial downward offset (in layer coords, positive = up in unflipped NSView).
    /// Creates a "falling out of the menu bar" feel when combined with scale.
    private static let openYOffset: CGFloat = 4

    /// The new panel follows its content: the view reports the height it
    /// wants (capped by `modernLayout.maxHeight`, set from the screen on every
    /// open) and the controller resizes the window, keeping its top edge.
    private let modernLayout = ModernPanelLayout()
    private var modernPreferredHeight: CGFloat?
    /// The panel's SwiftUI host, laid out synchronously before an open so
    /// the new panel appears at its final height.
    private var panelHost: NSView?
    private var modernResizeScheduled = false
    /// Moves the window with the cards when 「其余 N 个」 or 「详情」 opens or closes.
    private let heightAnimator = PanelHeightAnimator()
    /// The classic window's height: signed out, the content's own (#303).
    private lazy var classicSizing = ClassicPanelSizing(
        animator: heightAnimator,
        isConfigured: { [unowned self] in appState.isConfigured },
        isInCharge: { [unowned self] in skinPanel?.size == nil && appState.interfaceStyle.current == .classic }
    )
    /// The skin branch; nil while web skins are switched off (`SkinFeature`).
    private let skins: SkinFeature
    private var skinPanel: SkinPanel? { skins.panel }
    private var skinResizeScheduled = false
    private lazy var statusMenu = StatusItemMenu(
        restoreDefault: { [weak self] in self?.skinPanel?.select(nil) },
        openSettings: { [weak self] in self?.openSettings() },
        quit: { NSApp.terminate(nil) },
        openYearReview: { [weak self] in self?.appState.openYearReview() },
        didClose: { [weak self] in self?.statusItem.menu = nil }
    )
    /// A skin owns the panel choice (its menu offers 「恢复原生面板」).
    private var skinSelected: Bool { skinPanel != nil && appState.selectedSkinID != nil }

    init(appState: AppState, updaterViewModel: UpdaterViewModel, skins: SkinFeature = SkinFeature()) {
        self.appState = appState
        self.updaterViewModel = updaterViewModel
        self.skins = skins
        self.statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        super.init()

        configureStatusItem()
        observeStateChanges()
        observeInterfaceStyle()
        observeSkinSize()

        // Popup sits at .popUpMenu level (above everything) normally. Lower to
        // .normal while Settings is visible so clicking/dragging Settings can
        // bring it to the front through standard z-ordering.
        ActivationCoordinator.shared.onEditorVisibilityChange = { [weak self] visible in
            self?.editorWindowVisible = visible
            self?.reconcilePanelLevel()
        }

        // Sparkle's update UI is made of normal-level windows; while an update
        // session is active, lower our `.popUpMenu` panel to `.normal` so the
        // update dialog isn't buried under the still-open popover. Restore when
        // the session ends. Kept as a separate flag from Settings visibility so
        // closing one surface can't clobber the other's lowering request.
        ActivationCoordinator.shared.onUpdateModalVisibilityChange = { [weak self] showing in
            self?.updateSessionVisible = showing
            self?.reconcilePanelLevel()
        }

        // When macOS Screenshot.app (⌘⇧3/4/5) or any screen-capture UI activates,
        // close the popover. Our `.popUpMenu` panel sits above the screenshot
        // overlay, which (a) blocks the user from screenshotting whatever is
        // behind it and (b) prevents the interactive region/window selector
        // from targeting our window properly. Letting the popover dismiss
        // matches the "get out of the way" mental model users have when they
        // start a screenshot.
        NSWorkspace.shared.notificationCenter.addObserver(
            self,
            selector: #selector(handleAppActivation(_:)),
            name: NSWorkspace.didActivateApplicationNotification,
            object: nil
        )
    }

    @objc private func handleAppActivation(_ note: Notification) {
        guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
              let bundleID = app.bundleIdentifier else { return }
        // com.apple.screencaptureui covers ⌘⇧3/4/5 and the Screenshot.app menu;
        // com.apple.ScreenSaver.Engine is unrelated but cheap to ignore here.
        if bundleID == "com.apple.screencaptureui" {
            closePanel()
            return
        }
        // Focus moving to *another* app is the "user switched away" case the
        // popover must close for. Our own app activating, or the app merely
        // resigning active because its own window arrangement changed (closing
        // the Settings window flips the activation policy back when the Dock
        // icon is hidden, which deactivates the app), must not close it — those
        // internal transitions used to take the popover down with Settings.
        if Self.shouldDismissPopover(forActivatedBundleID: bundleID, ownBundleID: Bundle.main.bundleIdentifier) {
            dismissPanelForAppDeactivation()
        }
    }

    /// Whether the popover should close because focus landed on `activated`.
    /// Only a *different* application counts; our own activation is the
    /// "user came back" direction.
    nonisolated static func shouldDismissPopover(
        forActivatedBundleID activated: String?,
        ownBundleID: String?
    ) -> Bool {
        guard let activated else { return false }
        return activated != ownBundleID
    }

    // MARK: - Status item

    /// The button shows `MenuBarStatusImage`'s template picture as its own
    /// image, so the system tints, dims and highlights it like every other
    /// item (#140); clicks reach the button's action directly.
    private func configureStatusItem() {
        guard let button = statusItem.button else { return }
        button.target = self
        button.action = #selector(handleClick(_:))
        // The button's own default, plus the right button for the menu.
        let base = NSEvent.EventTypeMask(rawValue: UInt64(button.sendAction(on: .leftMouseUp)))
        button.sendAction(on: StatusItemClick.mask(base: base))
        button.setAccessibilityLabel("Vibe Usage")
        // The picture is drawn as tall as the button; a display with a
        // taller or shorter menu bar redraws it, so it stays on whole pixels.
        button.postsFrameChangedNotifications = true
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(statusButtonFrameDidChange(_:)),
            name: NSView.frameDidChangeNotification,
            object: button
        )
        // Light and dark menu bars get differently weighted pictures
        // (`MenuBarStatusImage.image`); the appearance flips with the system
        // setting and, since macOS 26, with the desktop picture under it.
        statusAppearanceObservation = button.observe(\.effectiveAppearance) { [weak self] _, _ in
            Task { @MainActor in self?.redrawStatusImage() }
        }
    }

    @objc private func statusButtonFrameDidChange(_ note: Notification) {
        redrawStatusImage()
    }

    private func redrawStatusImage() {
        guard let lines = statusImageInputs?.lines else { return }
        showStatusImage(lines: lines)
    }

    /// Tracks AppState reads inside `refreshStatusItem`; re-fires on any change,
    /// then re-registers (Observation only fires once per registration).
    private func observeStateChanges() {
        withObservationTracking {
            refreshStatusItem()
        } onChange: { [weak self] in
            Task { @MainActor in self?.observeStateChanges() }
        }
    }

    /// The panel's root view swaps by itself when the interface style changes;
    /// the window's corner radius and size follow here.
    private func observeInterfaceStyle() {
        withObservationTracking {
            _ = appState.interfaceStyle.current
        } onChange: { [weak self] in
            Task { @MainActor in
                self?.applyStyleChrome()
                self?.observeInterfaceStyle()
            }
        }
    }

    private func applyStyleChrome() {
        guard let panel else { return }
        switch appState.interfaceStyle.current {
        case .classic: panel.contentView?.layer?.cornerRadius = Self.classicCornerRadius
        case .modern: panel.contentView?.layer?.cornerRadius = ModernTheme.panelCornerRadius
        }
        resizePanel()
    }

    private var panelAppearance: NSAppearance? {
        let surface: AppearancePreference.Surface
        if appState.skinOwnsPanel {
            surface = .skin
        } else {
            surface = appState.interfaceStyle.current == .classic ? .classicPanel : .modernPanel
        }
        return appState.appearance.windowOverride(for: surface)?.appKit
    }

    private func followPanelAppearance() {
        withObservationTracking {
            panel?.appearance = panelAppearance
        } onChange: { [weak self] in
            Task { @MainActor in self?.followPanelAppearance() }
        }
    }

    /// A visible replacement mounts and swaps synchronously. Coalesce ordinary
    /// size changes and read the current size when applying them.
    private func observeSkinSize() {
        withObservationTracking {
            skinPanel?.layoutWindow = { [weak self] in
                if let self, let panel = self.panel { panel.appearance = self.panelAppearance }
                self?.resizePanel()
                self?.panelHost?.layoutSubtreeIfNeeded()
            }
            _ = skinPanel?.size
        } onChange: { [weak self] in
            Task { @MainActor in
                guard let self else { return }
                self.scheduleSkinResize()
                self.observeSkinSize()
            }
        }
    }

    private func scheduleSkinResize() {
        guard !skinResizeScheduled else { return }
        skinResizeScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.skinResizeScheduled = false
            self.resizePanel()
        }
    }

    private func refreshStatusItem() {
        showStatusImage(lines: MenuBarLabel.lines(for: appState))
    }

    /// Draws the picture again when the lines, the button's height or the
    /// menu bar's appearance changed, and sizes the status item to it.
    private func showStatusImage(lines: [String]) {
        guard let button = statusItem.button else { return }
        let height = MenuBarStatusImage.height(of: button)
        let dark = MenuBarStatusImage.isDark(button.effectiveAppearance)
        if let last = statusImageInputs, last.lines == lines, last.height == height, last.dark == dark { return }
        statusImageInputs = (lines, height, dark)
        let width = MenuBarStatusImage.apply(lines: lines, to: button)
        statusItem.length = width > 0 ? width : NSStatusItem.variableLength
    }

    // MARK: - Click handling

    @objc private func handleClick(_ sender: NSStatusBarButton) {
        let event = NSApp.currentEvent
        if StatusItemClick.action(type: event?.type, modifiers: event?.modifierFlags ?? []) == .showMenu {
            showStatusMenu()
            return
        }
        if panel?.isVisible == true {
            closePanel()
        } else {
            openPanel(activatesApplication: DashboardOpenRequest.statusItemClickRequiresActivation(
                dashboardIsUnobstructed: ActivationCoordinator.shared.dashboardIsUnobstructed
            ))
        }
    }

    /// The native menu under the icon, drawn by the status item itself; it
    /// is attached only while it shows, so the next left click still reaches
    /// `handleClick`.
    private func showStatusMenu() {
        statusItem.menu = statusMenu.make(yearReview: appState.yearReviewEntry, skinSelected: skinSelected)
        // Tracks the menu until it closes; detached right after (and in
        // `menuDidClose`), so a menu that did not open never stays attached
        // and turns the next left click into a menu.
        statusItem.button?.performClick(nil)
        statusItem.menu = nil
    }

    private func openSettings() {
        SettingsWindowController.shared.show(appState: appState, updaterViewModel: updaterViewModel)
    }

    // MARK: - Panel lifecycle

    func presentPanel(for request: DashboardOpenRequest) {
        guard !isAnimating, ActivationCoordinator.shared.canPresentDashboard(for: request) else { return }
        if let panel, panel.isVisible {
            positionPanel(panel)
            ActivationCoordinator.shared.popupDidOpen()
            NSApp.activate(ignoringOtherApps: true)
            panel.makeKeyAndOrderFront(nil)
            installEventMonitors()
            return
        }
        openPanel(activatesApplication: true)
    }

    /// Close the popover because focus left the app for another one. Called
    /// from the `NSWorkspace` activation observer — never from
    /// `applicationWillResignActive`, which also fires for our own window and
    /// policy transitions (closing Settings, for one).
    func dismissPanelForAppDeactivation() {
        guard ActivationCoordinator.shared.dashboardIsUnobstructed else { return }
        closePanel()
    }

    private func openPanel(activatesApplication: Bool) {
        guard !isAnimating else { return }

        let panel = ensurePanel()
        // A real open (not re-focusing a visible panel): the new panel goes
        // back to 概览, usage is fetched unless fresh, and selected quota
        // products are read on their usual per-provider interval. Before
        // positioning, so the new panel is sized for the reset content.
        appState.panelWillOpen()
        // Apply the skin's prepared height before positioning the panel.
        skinPanel?.panelWillOpen()
        positionPanel(panel)

        // Keep activation policy reconciliation centralized. The app is
        // Dock-regular by default, and this call records popup visibility.
        ActivationCoordinator.shared.popupDidOpen()
        if activatesApplication {
            NSApp.activate(ignoringOtherApps: true)
        }

        panel.alphaValue = 0
        panel.makeKeyAndOrderFront(nil)
        animateOpen(panel)
        installEventMonitors()
    }

    private func closePanel() {
        guard let panel, panel.isVisible, !isAnimating else { return }
        appState.rateLimitPanelVisibilityChanged(visible: false)
        let closingSkin = skinPanel
        closingSkin?.panelWillClose()
        // Freeze mid-disclosure; reports while fading are only recorded.
        heightAnimator.panelWillClose()
        animateClose(panel) { [weak self] in
            panel.orderOut(nil)
            self?.heightAnimator.panelDidClose()
            closingSkin?.panelDidClose()
            ActivationCoordinator.shared.popupDidClose()
            self?.removeEventMonitors()
        }
    }

    private func ensurePanel() -> PopoverPanel {
        if let panel { return panel }

        // NSHostingView as contentView's subview, pinned by autolayout.
        // Avoid NSHostingController.contentViewController here: its default intrinsic-size
        // bridge collapses the panel to 0×0 on Sequoia (pre-layout intrinsic is (0,0)),
        // and on Tahoe the same bridge feeds a reentrant layout loop that stack-overflows
        // SwiftUI's ViewGraph renderer. sizingOptions drops .intrinsicContentSize from
        // NSHostingView's default so it never probes SwiftUI with a 0×0 proposal either.
        //
        // The new panel's height is not read from SwiftUI's sizing either: the
        // view reports the height it wants through `onModernHeightChange`, and
        // `resizePanel` sets the window frame on the next run-loop turn. Its
        // root never imposes a minimum height, so the pinning constraints can
        // always follow the window.
        let rootView = AnyView(
            PanelRootView(layout: modernLayout, onModernHeightChange: { [weak self] height in
                self?.modernHeightDidChange(height)
            }, onClassicHeightChange: { [weak self] height in
                self?.classicSizing.report(height)
            })
            .modifier(SkinFeatureEnvironment(skins: skins))
            .environment(appState)
            .environmentObject(updaterViewModel)
        )
        let host = NSHostingView(rootView: rootView)
        host.translatesAutoresizingMaskIntoConstraints = false
        if #available(macOS 13, *) {
            host.sizingOptions = [.minSize, .maxSize]
        }
        panelHost = host
        classicSizing.host = host

        let isModern = appState.interfaceStyle.current == .modern
        let initialHeight = isModern ? (modernPreferredHeight ?? Self.panelHeight) : Self.panelHeight
        let panel = PopoverPanel(
            contentRect: NSRect(x: 0, y: 0, width: Self.panelWidth, height: initialHeight),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        // Honor any lowering request already in effect (e.g. panel first
        // created while Settings or an update session is up).
        panel.level = (editorWindowVisible || updateSessionVisible) ? .normal : .popUpMenu
        panel.hidesOnDeactivate = false
        panel.animationBehavior = .none
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]

        if let contentView = panel.contentView {
            contentView.addSubview(host)
            NSLayoutConstraint.activate([
                host.leadingAnchor.constraint(equalTo: contentView.leadingAnchor),
                host.trailingAnchor.constraint(equalTo: contentView.trailingAnchor),
                host.topAnchor.constraint(equalTo: contentView.topAnchor),
                host.bottomAnchor.constraint(equalTo: contentView.bottomAnchor),
            ])
            contentView.wantsLayer = true
            contentView.layer?.cornerRadius = isModern ? ModernTheme.panelCornerRadius : Self.classicCornerRadius
            contentView.layer?.masksToBounds = true
        }

        self.panel = panel
        classicSizing.panel = panel
        followPanelAppearance()
        return panel
    }

    private func positionPanel(_ panel: PopoverPanel) {
        guard let placement = MenuBarPanelGeometry.placement(
            buttonFrame: statusItemButtonScreenFrame(),
            screens: NSScreen.screens.map { ($0.frame, $0.visibleFrame) },
            pointer: NSEvent.mouseLocation
        ) else { return }

        // Use constants because the first SwiftUI layout pass can temporarily
        // report a zero or stale panel size. Clamp both axes to the selected
        // display's visible frame for notched menu bars and stacked displays.
        // The new panel is never taller than this screen allows, so its top
        // stays under the icon and anything taller scrolls inside it. The
        // limit is kept in either style, so a switch while open is capped too.
        modernLayout.maxHeight = MenuBarPanelGeometry.maxHeight(
            anchorFrame: placement.anchor,
            visibleFrame: placement.visibleFrame,
            topGap: Self.panelTopGap,
            bottomInset: Self.panelEdgeInset
        )
        let size: NSSize
        if skinPanel?.size == nil, appState.interfaceStyle.current == .classic {
            size = classicSizing.sizeForOpen()
        } else {
            if skinPanel?.size == nil {
                // A synchronous pass reports the current content's height (the
                // report only records it; nothing resizes inside the layout).
                panelHost?.layoutSubtreeIfNeeded()
            }
            size = panelSize(for: panel)
        }
        let topLeft = MenuBarPanelGeometry.topLeftPoint(
            anchorFrame: placement.anchor,
            panelSize: size,
            visibleFrame: placement.visibleFrame,
            topGap: Self.panelTopGap,
            edgeInset: Self.panelEdgeInset
        )
        heightAnimator.panelWillOpen(panel, size: size)
        panel.setFrameTopLeftPoint(topLeft)
    }

    /// The new panel's view asked for another height (content changed, a
    /// card expanded, the screen's limit moved). Applied on the next run-loop
    /// turn: resizing the window from inside SwiftUI's update would re-enter
    /// its layout — the loop the Popover Panel Sizing notes warn about.
    private func modernHeightDidChange(_ height: CGFloat) {
        modernPreferredHeight = height
        guard !modernResizeScheduled else { return }
        modernResizeScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.modernResizeScheduled = false
            // A skin owns the panel: its size, not this report, decides.
            guard self.skinPanel?.size == nil, self.appState.interfaceStyle.current == .modern,
                  self.modernPreferredHeight != nil else { return }
            // A disclosure's height change moves on the cards' spring, from the click.
            self.resizePanel(disclosureStart: self.appState.modernPanel.takeDisclosureStart(now: CACurrentMediaTime()))
        }
    }

    private func panelSize(for panel: NSWindow) -> NSSize {
        PopoverPanelSize.target(
            skin: skinPanel?.size, style: appState.interfaceStyle.current,
            modernHeight: modernPreferredHeight ?? panel.frame.height,
            classicSignedOutHeight: classicSizing.signedOutHeight,
            maxHeight: modernLayout.maxHeight
        )
    }

    /// Gives the panel the size it should have now, keeping its top-right
    /// corner where it is: on the cards' spring after a disclosure in the
    /// visible new panel (`PanelHeightAnimator`), at once otherwise.
    private func resizePanel(disclosureStart: CFTimeInterval? = nil) {
        guard let panel else { return }
        let size = panelSize(for: panel)
        let canAnimate = panel.isVisible && !isAnimating && skinPanel?.size == nil
            && appState.interfaceStyle.current == .modern
        heightAnimator.apply(panel, size: size, disclosureStart: disclosureStart, canAnimate: canAnimate,
                             cap: modernLayout.maxHeight)
    }

    private func statusItemButtonScreenFrame() -> NSRect? {
        guard let button = statusItem.button, let buttonWindow = button.window else { return nil }

        // A status item's window can be the shared, screen-wide menu-bar window
        // on newer macOS releases. Using `buttonWindow.frame` therefore anchors
        // every popover to the left edge of that screen. Convert the button's
        // own bounds through its window to obtain the actual icon rectangle.
        let buttonFrameInWindow = button.convert(button.bounds, to: nil)
        return buttonWindow.convertToScreen(buttonFrameInWindow)
    }

    // MARK: - Animation

    /// Combined scale + Y-translation transform, so the panel appears to "fall out"
    /// of the menu-bar icon (icon sits at the panel's top-right).
    private static func popTransform(scale: CGFloat, yOffset: CGFloat) -> CATransform3D {
        var t = CATransform3DIdentity
        t = CATransform3DTranslate(t, 0, yOffset, 0)
        t = CATransform3DScale(t, scale, scale, 1)
        return t
    }

    // Snappy ease-out (mimics Apple's "easeOutQuint") — content moves fast at the start,
    // decelerates smoothly at the end. Matches Apple-native popover feel without bounce.
    private static let easeOut = CAMediaTimingFunction(controlPoints: 0.22, 1, 0.36, 1)
    private static let easeIn = CAMediaTimingFunction(controlPoints: 0.5, 0, 0.9, 0.4)

    private func animateOpen(_ panel: PopoverPanel) {
        guard let layer = panel.contentView?.layer else {
            panel.alphaValue = 1
            return
        }
        isAnimating = true

        // Anchor at top-right so scale and translation both appear to originate at
        // the menu-bar icon (the panel is right-aligned to the icon).
        setAnchorPoint(CGPoint(x: 1.0, y: 1.0), for: layer)

        let startTransform = Self.popTransform(scale: Self.openScale, yOffset: Self.openYOffset)

        layer.opacity = 0
        layer.transform = startTransform

        CATransaction.begin()
        CATransaction.setCompletionBlock { [weak self] in
            self?.isAnimating = false
        }

        let transformAnim = CABasicAnimation(keyPath: "transform")
        transformAnim.fromValue = NSValue(caTransform3D: startTransform)
        transformAnim.toValue = NSValue(caTransform3D: CATransform3DIdentity)
        transformAnim.duration = Self.openDuration
        transformAnim.timingFunction = Self.easeOut
        layer.add(transformAnim, forKey: "openTransform")

        // Fade shorter than transform so content becomes readable before settle.
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = 0
        fade.toValue = 1
        fade.duration = Self.openDuration * 0.7
        fade.timingFunction = Self.easeOut
        layer.add(fade, forKey: "openFade")

        layer.opacity = 1
        layer.transform = CATransform3DIdentity
        CATransaction.commit()

        // Panel alphaValue drives the window shadow — match the content fade so the
        // shadow doesn't linger a frame ahead of the visible card.
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = Self.openDuration * 0.7
            ctx.timingFunction = Self.easeOut
            panel.animator().alphaValue = 1
        }
    }

    private func animateClose(_ panel: PopoverPanel, completion: @escaping () -> Void) {
        guard let layer = panel.contentView?.layer else {
            completion()
            return
        }
        isAnimating = true

        let endTransform = Self.popTransform(scale: Self.closeScale, yOffset: Self.openYOffset * 0.6)

        CATransaction.begin()
        CATransaction.setCompletionBlock { [weak self] in
            self?.isAnimating = false
            completion()
        }

        let transformAnim = CABasicAnimation(keyPath: "transform")
        transformAnim.fromValue = NSValue(caTransform3D: CATransform3DIdentity)
        transformAnim.toValue = NSValue(caTransform3D: endTransform)
        transformAnim.duration = Self.closeDuration
        transformAnim.timingFunction = Self.easeIn
        layer.add(transformAnim, forKey: "closeTransform")

        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = 1
        fade.toValue = 0
        fade.duration = Self.closeDuration
        fade.timingFunction = Self.easeIn
        layer.add(fade, forKey: "closeFade")

        layer.opacity = 0
        layer.transform = endTransform
        CATransaction.commit()

        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = Self.closeDuration
            ctx.timingFunction = Self.easeIn
            panel.animator().alphaValue = 0
        }
    }

    private func setAnchorPoint(_ anchor: CGPoint, for layer: CALayer) {
        PopoverPanelResize.setAnchorPoint(anchor, for: layer)
    }

    // MARK: - Outside-click & ESC dismissal

    private func installEventMonitors() {
        removeEventMonitors()

        globalEventMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                // Ignore clicks on our own status-bar button — `button.action` runs on
                // mouse-up and will toggle the panel itself. If we close here on
                // mouse-down, the subsequent mouse-up reopens it.
                if let buttonFrame = self.statusItemButtonScreenFrame(),
                   buttonFrame.contains(NSEvent.mouseLocation) {
                    return
                }
                self.closePanel()
            }
        }

        localEventMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown]) { [weak self] event in
            // Escape stays native (the page never sees it); see `PanelKey`.
            let action = MainActor.assumeIsolated { () -> PanelKey in
                guard let self else { return .pass }
                return PanelKey.action(
                    keyCode: event.keyCode, characters: event.charactersIgnoringModifiers,
                    modifiers: event.modifierFlags, filterMenuOpen: self.appState.modernPanel.filterMenu.isOpen,
                    skinShown: (self.skinPanel?.phase ?? .base) != .base
                )
            }
            guard action != .pass else { return event }
            Task { @MainActor in
                guard let self else { return }
                switch action {
                case .closeFilterMenu: self.appState.modernPanel.filterMenu.close()
                case .closePanel: self.closePanel()
                case .openSettings: self.openSettings()
                case .pass: break
                }
            }
            return nil
        }
    }

    private func removeEventMonitors() {
        if let monitor = globalEventMonitor { NSEvent.removeMonitor(monitor) }
        if let monitor = localEventMonitor { NSEvent.removeMonitor(monitor) }
        globalEventMonitor = nil
        localEventMonitor = nil
    }
}
