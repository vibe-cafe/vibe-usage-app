import Foundation

/// The health of the skin page that owns the panel (#195), as a pure state
/// machine: `SkinPanel` reports what happened and when, and is told what to
/// do. No timer, view or WebKit lives here, so every rule is checked with
/// chosen instants.
///
/// - **Loading.** The entry page must load within `loadTimeout` of its
///   content being handed over.
/// - **Heartbeat.** While the page is ready and the panel shows, the panel
///   sends one every `beatInterval`. Two beats in a row that were really sent
///   and reached their due time unanswered mean the page hangs. A beat whose
///   due time passed while the host itself was busy (its tick came late) is
///   not counted, its answer may be waiting behind that work, and the beats
///   the host missed are not made up. An answer from an older page never
///   counts.
/// - **Content process.** An exit while the panel shows fails the page; while
///   it is hidden the view is only dropped, and the next open rebuilds it.
/// - **Sleep and closing** cancel the heartbeat; after a wake it waits
///   `wakeGrace` (so does a page still loading).
/// - **Script errors** once the page is ready are recorded, never a failure:
///   a skin written by an AI often throws something harmless on empty data.
/// - **Counting.** Failures count per skin id, once per page. Visible and
///   healthy for `healthyTime` (added up over the page's opens), choosing the
///   skin again (「重试」 included), a change to its files or a relaunch
///   clears the count; `failuresToStop` in a row stop automatic attempts for
///   this run. A failure within `fileChangeGrace` of a change to the skin's
///   files (a half-saved skin) does not count. A page prepared while the
///   panel is closed that fails is dropped without counting; the next open
///   tries again under these rules.
struct SkinHealth {
    typealias Instant = ContinuousClock.Instant

    struct Rules {
        var loadTimeout: Duration = .seconds(3)
        var beatInterval: Duration = .seconds(1)
        var missesToHang = 2
        var wakeGrace: Duration = .seconds(5)
        var healthyTime: Duration = .seconds(30)
        var failuresToStop = 3
        var fileChangeGrace: Duration = .seconds(2)
        /// A heartbeat tick this much later than due means the host was busy.
        var lateTick: Duration = .milliseconds(500)
    }

    /// Why a skin went back to the base panel. Only the host check says the
    /// system cannot run skins (`SkinPanel.unsupported`); these are the
    /// skin's own, temporary reasons.
    enum Failure: Equatable {
        case loadTimedOut, loadFailed, unresponsive, crashed
        /// The package failed validation when loaded (its own short reason).
        case package(String)

        /// What the 皮肤 page shows under the skin.
        var text: String {
            switch self {
            case .loadTimedOut: "加载超时"
            case .loadFailed: "加载失败"
            case .unresponsive: "页面无响应"
            case .crashed: "页面崩溃"
            case .package(let reason): reason
            }
        }
    }

    enum Event {
        /// The panel started preparing the skin before a real open.
        case preparingForOpen
        /// The skin's content was handed to a new page.
        case delivered(skin: String, generation: Int)
        /// The load timer fired.
        case loadDeadline(generation: Int)
        /// The entry page's navigation failed.
        case loadFailed(generation: Int)
        /// The package could not be loaded at all (no page was made).
        case packageFailed(skin: String, reason: String)
        case ready(generation: Int)
        case shown, hidden
        /// The heartbeat timer fired.
        case beatDue
        case answered(generation: Int, beat: Int)
        case terminated(generation: Int)
        case scriptError(generation: Int)
        case willSleep, didWake
        /// The page was destroyed (switch, clear, account change, a failure).
        case discarded
        case filesChanged(skin: String)
        /// The user chose the skin again, or pressed 「重试」.
        case chosen(skin: String)
    }

    enum Action: Equatable {
        case none
        case sendBeat(Int)
        /// Show the base panel for this open.
        case fallBack(Failure)
        /// Release the view silently. The next open can try again.
        case dropView
    }

    let rules: Rules
    private var failures: [String: Int] = [:]
    private var filesChanged: [String: Instant] = [:]
    private var page: Page?
    private var visible = false
    private var preparingForOpen = false
    private var asleep = false
    private var graceUntil: Instant?

    private struct Page {
        let skin: String
        let generation: Int
        var deadline: Instant
        var ready = false
        var failed = false
        /// The last beat sent, the one still unanswered, unanswered in a row.
        var beat = 0
        var unanswered: Int?
        var misses = 0
        var lastTick: Instant?
        /// Visible and answering: banked time, and the current stretch.
        var healthy: Duration = .zero
        var healthySince: Instant?
    }

    init(rules: Rules = Rules()) {
        self.rules = rules
    }

    /// Failed `failuresToStop` times in a row: no automatic attempt this run.
    func isStopped(_ skin: String) -> Bool {
        failures[skin, default: 0] >= rules.failuresToStop
    }

    func failureCount(_ skin: String) -> Int { failures[skin, default: 0] }

    /// When the loading page times out; nil when nothing is loading or the
    /// Mac sleeps (a wake moves it).
    var loadDeadline: Instant? {
        guard let page, !page.ready, !page.failed, !asleep else { return nil }
        return max(page.deadline, graceUntil ?? page.deadline)
    }

    /// Whether the heartbeat should run now.
    var beats: Bool {
        guard let page else { return false }
        return page.ready && !page.failed && visible && !asleep
    }

    mutating func handle(_ event: Event, at now: Instant) -> Action {
        switch event {
        case .preparingForOpen:
            preparingForOpen = true
        case let .delivered(skin, generation):
            page = Page(skin: skin, generation: generation, deadline: now + rules.loadTimeout)
        case let .loadDeadline(generation):
            guard page?.generation == generation, let deadline = loadDeadline, now >= deadline else { break }
            return fail(.loadTimedOut, at: now)
        case let .loadFailed(generation):
            guard let current = page, current.generation == generation, !current.ready, !current.failed else { break }
            return fail(.loadFailed, at: now)
        case let .packageFailed(skin, reason):
            if preparingForOpen { return .dropView }
            count(skin, at: now)
            return .fallBack(.package(reason))
        case let .ready(generation):
            guard page?.generation == generation else { break }
            page?.ready = true
        case .shown:
            preparingForOpen = false
            visible = true
            resetBeat()
        case .hidden:
            bankHealthy(at: now)
            visible = false
            resetBeat()
        case .beatDue:
            return beat(at: now)
        case let .answered(generation, beat):
            answered(generation: generation, beat: beat, at: now)
        case let .terminated(generation):
            guard let current = page, current.generation == generation, !current.failed else { break }
            // Hidden, a process the system reclaimed is no failure.
            guard visible else {
                page = nil
                return .dropView
            }
            return fail(.crashed, at: now)
        case .scriptError:
            // Recorded by the caller; the page keeps the panel.
            break
        case .willSleep:
            bankHealthy(at: now)
            asleep = true
            resetBeat()
        case .didWake:
            asleep = false
            graceUntil = now + rules.wakeGrace
            resetBeat()
        case .discarded:
            page = nil
            preparingForOpen = false
        case let .filesChanged(skin):
            filesChanged[skin] = now
            failures[skin] = nil
        case let .chosen(skin):
            failures[skin] = nil
        }
        return .none
    }

    // MARK: - Heartbeat

    private mutating func beat(at now: Instant) -> Action {
        guard beats, var current = page else { return .none }
        if let graceUntil, now < graceUntil { return .none }
        let late = current.lastTick.map { now - $0 > rules.beatInterval + rules.lateTick } ?? false
        current.lastTick = now
        if current.unanswered != nil {
            if late {
                // The host could not run for a while: the answer may be
                // queued behind that work. Look again at the next tick.
                page = current
                return .none
            }
            current.unanswered = nil
            current.misses += 1
            current.healthy = .zero
            current.healthySince = nil
            if current.misses >= rules.missesToHang {
                page = current
                return fail(.unresponsive, at: now)
            }
        }
        current.beat += 1
        current.unanswered = current.beat
        page = current
        return .sendBeat(current.beat)
    }

    private mutating func answered(generation: Int, beat: Int, at now: Instant) {
        guard var current = page, current.generation == generation, !current.failed, beat <= current.beat else { return }
        current.misses = 0
        if current.unanswered == beat { current.unanswered = nil }
        if visible, !asleep {
            if let since = current.healthySince {
                if current.healthy + (now - since) >= rules.healthyTime { failures[current.skin] = nil }
            } else {
                current.healthySince = now
            }
        }
        page = current
    }

    /// A new stretch: nothing outstanding, nothing missed.
    private mutating func resetBeat() {
        page?.unanswered = nil
        page?.misses = 0
        page?.lastTick = nil
    }

    private mutating func bankHealthy(at now: Instant) {
        guard var current = page, let since = current.healthySince else { return }
        current.healthy += now - since
        current.healthySince = nil
        if current.healthy >= rules.healthyTime { failures[current.skin] = nil }
        page = current
    }

    // MARK: - Failures

    /// The current page failed: counted once, the base panel for this open.
    private mutating func fail(_ failure: Failure, at now: Instant) -> Action {
        guard let skin = page?.skin else { return .none }
        page?.failed = true
        // Speculative loads get the same deadline, but only a real open
        // spends a failure. Drop the page and retry on demand.
        if preparingForOpen { return .dropView }
        count(skin, at: now)
        return .fallBack(failure)
    }

    private mutating func count(_ skin: String, at now: Instant) {
        // A half-saved skin right after a change to its files is not its fault.
        if let changed = filesChanged[skin], now - changed < rules.fileChangeGrace { return }
        failures[skin, default: 0] += 1
    }
}
