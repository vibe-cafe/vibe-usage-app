import AppKit

/// A skin's `vibeUsage.action(name, args)` call (#194), checked again on the
/// app's side. These are v1's first actions; the rest follow in #197, each
/// joining `SkinInterface.current.capabilities` when it ships.
enum SkinAction: Equatable {
    case resizeHeight(CGFloat)
    case useDefaultPanel
    case openWeb(SkinWebPage)
    /// `vibeUsage.storage.get(key)` (#196).
    case storageGet(key: String)
    /// `vibeUsage.storage.set(key, value)`: the value as JSON text, nil
    /// (JSON `null`) to remove the key.
    case storageSet(key: String, json: String?)

    enum Name: String, CaseIterable {
        case resizeHeight, useDefaultPanel, openWeb
        case storageGet = "storage.get", storageSet = "storage.set"

        /// Opens, starts or asks for something outside the panel, so it runs
        /// only after a fresh user input in the skin (`SkinActivations`). The
        /// others may be called at any time, also while the page loads and
        /// inside an update callback.
        var reachesOutside: Bool { self == .openWeb }

        /// What `capabilities` lists: the two storage calls are one, `storage`.
        var capability: String {
            switch self {
            case .storageGet, .storageSet: "storage"
            default: rawValue
            }
        }
    }

    var name: Name {
        switch self {
        case .resizeHeight: .resizeHeight
        case .useDefaultPanel: .useDefaultPanel
        case .openWeb: .openWeb
        case .storageGet: .storageGet
        case .storageSet: .storageSet
        }
    }

    /// The bridge posts `{name, args}`; `args` is an object or null.
    static func parse(_ body: Any) -> Result<SkinAction, SkinActionReceipt.Reason> {
        guard let body = body as? [String: Any], let raw = body["name"] as? String, let name = Name(rawValue: raw) else {
            return .failure(.unknownAction)
        }
        let args = body["args"].flatMap { $0 is NSNull ? nil : $0 }
        let fields = args as? [String: Any]
        switch name {
        case .resizeHeight:
            guard let height = number(fields?["height"]) else { return .failure(.invalidArgs) }
            return .success(.resizeHeight(CGFloat(height)))
        case .useDefaultPanel:
            guard args == nil || fields?.isEmpty == true else { return .failure(.invalidArgs) }
            return .success(.useDefaultPanel)
        case .openWeb:
            guard let id = fields?["id"] as? String, let page = SkinWebPage(rawValue: id) else { return .failure(.invalidArgs) }
            return .success(.openWeb(page))
        case .storageGet:
            guard let key = fields?["key"] as? String else { return .failure(.invalidArgs) }
            return .success(.storageGet(key: key))
        case .storageSet:
            // The bridge sends `JSON.stringify(value)`; anything else posted
            // to the channel must still be JSON.
            guard let key = fields?["key"] as? String, let json = fields?["value"] as? String,
                  let value = try? JSONSerialization.jsonObject(with: Data(json.utf8), options: .fragmentsAllowed)
            else { return .failure(.invalidArgs) }
            return .success(.storageSet(key: key, json: value is NSNull ? nil : json))
        }
    }

    /// A finite number; WebKit hands JavaScript booleans over as numbers too.
    private static func number(_ value: Any?) -> Double? {
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
              number.doubleValue.isFinite else { return nil }
        return number.doubleValue
    }
}

/// What `openWeb` opens: the configured server's page behind the panel's
/// 「网页版」 / 「排行榜」, never an address the skin gives.
enum SkinWebPage: String {
    case dashboard, leaderboard

    var path: String {
        switch self {
        case .dashboard: "usage"
        case .leaderboard: "rank"
        }
    }
}

/// What the page's promise resolves to: `{ok: true}` (accepted) or
/// `{ok: false, reason}`; `storage.get` answers `{ok: true, value}`.
enum SkinActionReceipt: Equatable {
    case ok
    /// A stored value as JSON text, nil for a missing key (the bridge parses it).
    case value(String?)
    case rejected(Reason)

    enum Reason: String, CaseIterable, Error {
        case needsUserActivation, cooldown, invalidArgs, unknownAction, unavailable
        /// `storage.set` would take the skin's store over its limit.
        case storageFull
    }

    var reply: [String: Any] {
        switch self {
        case .ok: ["ok": true]
        case .value(let json): json.map { ["ok": true, "value": $0] } ?? ["ok": true]
        case .rejected(let reason): ["ok": false, "reason": reason.rawValue]
        }
    }
}

/// The user inputs that let an action reach outside the panel: a press the
/// app saw in the skin's view (`SkinInputMonitor`) counts for one second,
/// and for each action once, so a combined button can run two different
/// actions on one click but never the same one twice. The same click's
/// mouse-up, or a held key, starts the second again without a new press.
struct SkinActivations {
    static let lifetime: Duration = .seconds(1)

    private var last: ContinuousClock.Instant?
    private var used: Set<SkinAction.Name> = []

    mutating func press(at instant: ContinuousClock.Instant) {
        last = instant
        used = []
    }

    mutating func hold(at instant: ContinuousClock.Instant) {
        if last != nil { last = instant }
    }

    mutating func reset() {
        last = nil
        used = []
    }

    func allows(_ name: SkinAction.Name, at instant: ContinuousClock.Instant) -> Bool {
        guard let last, instant - last <= Self.lifetime else { return false }
        return !used.contains(name)
    }

    /// After `allows`: this press has been used for `name`.
    mutating func use(_ name: SkinAction.Name) {
        used.insert(name)
    }
}

/// What the user did in a skin's view.
enum SkinUserInput: Equatable {
    /// A mouse button or key went down in the view, or the user chose an
    /// item in a native menu the view opened.
    case pressed
    /// The mouse-up of a click that went down in the view, or a held key repeating.
    case held
}

/// Reports what the user does in a view: `SkinInputMonitor` in the app, a
/// stand-in in tests.
@MainActor
protocol SkinInputSource: AnyObject {
    func watch(_ view: NSView, report: @escaping @MainActor (SkinUserInput) -> Void)
    func stop()
}

/// The app's own record of the user's inputs in a skin's view, never the
/// page's word. Script-made events never reach AppKit. What counts:
/// - a mouse button going down in the view's window over the view, or a key
///   going down there while the view has focus (not Escape, which closes the
///   panel, and not Command shortcuts, which are the app's);
/// - a click in a window the view opened over its own (WebKit's date picker,
///   `WKDateTimePickerWindow`, is a child window of the panel);
/// - a choice in a native menu the view opened (`<select>`, the context menu)
///   within a second of a press in the view. The menu tracks its own mouse
///   and key events, which never reach a local monitor, however long it
///   stays open; AppKit posts `didSendAction` for the chosen item after
///   tracking ends and before the page sees `change`. Cancelling sends no
///   action, so it does not count (measured with WebKit's popup menu on
///   macOS 27, 2026-12-02).
@MainActor
final class SkinInputMonitor: SkinInputSource {
    private weak var view: NSView?
    private var report: (@MainActor (SkinUserInput) -> Void)?
    private var monitor: Any?
    private var observers: [NSObjectProtocol] = []
    private var lastPressInView: ContinuousClock.Instant?
    private var buttonDownInView = false
    private weak var openedMenu: NSMenu?

    func watch(_ view: NSView, report: @escaping @MainActor (SkinUserInput) -> Void) {
        stop()
        self.view = view
        self.report = report
        let events: NSEvent.EventTypeMask = [.leftMouseDown, .rightMouseDown, .otherMouseDown,
                                              .leftMouseUp, .rightMouseUp, .otherMouseUp, .keyDown]
        monitor = NSEvent.addLocalMonitorForEvents(matching: events) { [weak self] event in
            MainActor.assumeIsolated { self?.observe(event) }
            return event
        }
        let center = NotificationCenter.default
        // Delivered on the posting (main) thread, before the page hears of the choice.
        observers = [
            center.addObserver(forName: NSMenu.didBeginTrackingNotification, object: nil, queue: nil) { [weak self] note in
                nonisolated(unsafe) let menu = note.object as? NSMenu
                MainActor.assumeIsolated { self?.menuBegan(menu) }
            },
            center.addObserver(forName: NSMenu.didSendActionNotification, object: nil, queue: nil) { [weak self] note in
                nonisolated(unsafe) let menu = note.object as? NSMenu
                MainActor.assumeIsolated { self?.menuChose(menu) }
            },
        ]
    }

    func stop() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
        observers = []
        view = nil
        report = nil
        lastPressInView = nil
        buttonDownInView = false
        openedMenu = nil
    }

    private func observe(_ event: NSEvent) {
        guard let view, let window = view.window else { return }
        switch event.type {
        case .leftMouseDown, .rightMouseDown, .otherMouseDown:
            buttonDownInView = event.window === window ? Self.lands(event, in: view) : event.window?.parent === window
            pressed(inView: buttonDownInView)
        case .leftMouseUp, .rightMouseUp, .otherMouseUp:
            if buttonDownInView { report?(.held) }
            buttonDownInView = false
        case .keyDown:
            let focused = event.window === window && (window.firstResponder as? NSView)?.isDescendant(of: view) == true
            let counts = focused && event.keyCode != 53 && !event.modifierFlags.contains(.command)
            if event.isARepeat {
                if counts { report?(.held) }
            } else {
                pressed(inView: counts)
            }
        default:
            break
        }
    }

    private func pressed(inView: Bool) {
        lastPressInView = inView ? .now : nil
        if inView { report?(.pressed) }
    }

    private static func lands(_ event: NSEvent, in view: NSView) -> Bool {
        guard let superview = view.superview else { return false }
        return view.hitTest(superview.convert(event.locationInWindow, from: nil)) != nil
    }

    private func menuBegan(_ menu: NSMenu?) {
        // Opened by the press that just landed in the view.
        let opened = lastPressInView.map { ContinuousClock.now - $0 <= SkinActivations.lifetime } ?? false
        openedMenu = opened ? menu : nil
    }

    private func menuChose(_ menu: NSMenu?) {
        guard let menu, menu === openedMenu else { return }
        openedMenu = nil
        report?(.pressed)
    }
}
