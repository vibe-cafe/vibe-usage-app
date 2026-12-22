import Foundation

/// Waits for a held route to become followable again, then runs `onReady`
/// once (#146). It runs only while something is held: started when a read or
/// an update check was not sent, or a sync failed (#312), because its route
/// could not be followed (`SystemProxy.followableRoutes`), ended by `onReady`
/// or `stop()`.
///
/// The first check is 2 s after the start, then every 2 s for about half a
/// minute (a proxy client starting up), then each wait doubles up to one a
/// minute. A change of the system proxy settings checks at once. A start
/// while it waits changes nothing, so several held reads make one recovery.
@MainActor
final class RouteRecovery {
    struct Timing {
        /// One wait between checks; returns early when cancelled.
        var sleep: @Sendable (TimeInterval) async -> Void
        /// Reports the next change of the system proxy settings.
        var watchProxy: ProxyChangeWatch

        @MainActor static var live: Timing {
            Timing(
                sleep: { try? await Task.sleep(nanoseconds: UInt64($0 * 1_000_000_000)) },
                watchProxy: SystemProxyWatch.start
            )
        }
    }

    /// The wait before check `round + 1` (the first check is round 0).
    nonisolated static func interval(afterRound round: Int) -> TimeInterval {
        round < 15 ? 2 : min(60, 2 * pow(2, Double(round - 14)))
    }

    private let timing: Timing
    private let isReady: @MainActor () async -> Bool
    private let onReady: @MainActor () -> Void
    private var task: Task<Void, Never>?

    init(timing: Timing, isReady: @escaping @MainActor () async -> Bool, onReady: @escaping @MainActor () -> Void) {
        self.timing = timing
        self.isReady = isReady
        self.onReady = onReady
    }

    var isWaiting: Bool { task != nil }

    func start() {
        guard task == nil else { return }
        task = Task { await self.run() }
    }

    func stop() {
        task?.cancel()
        task = nil
    }

    private func run() async {
        var round = 0
        while !Task.isCancelled {
            await pause(Self.interval(afterRound: round))
            guard !Task.isCancelled else { return }
            let ready = await isReady()
            // Stopped (and maybe started again) during the check.
            guard !Task.isCancelled else { return }
            if ready {
                task = nil
                onReady()
                return
            }
            round += 1
        }
    }

    /// The interval, or less when the proxy settings change or this is cancelled.
    private func pause(_ seconds: TimeInterval) async {
        let wakeup = Wakeup()
        let sleep = timing.sleep
        let sleeper = Task.detached {
            await sleep(seconds)
            wakeup.fire()
        }
        let stopWatching = timing.watchProxy { wakeup.fire() }
        await withTaskCancellationHandler {
            await wakeup.wait()
        } onCancel: {
            wakeup.fire()
        }
        sleeper.cancel()
        stopWatching()
    }
}

/// Resumes one waiter once, whichever comes first.
private final class Wakeup: @unchecked Sendable {
    private let lock = NSLock()
    private var fired = false
    private var waiter: CheckedContinuation<Void, Never>?

    func wait() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let resumeNow = lock.withLock {
                if fired { return true }
                waiter = continuation
                return false
            }
            if resumeNow { continuation.resume() }
        }
    }

    func fire() {
        let waiter: CheckedContinuation<Void, Never>? = lock.withLock {
            fired = true
            defer { self.waiter = nil }
            return self.waiter
        }
        waiter?.resume()
    }
}
