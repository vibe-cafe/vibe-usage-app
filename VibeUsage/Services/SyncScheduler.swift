import Foundation

/// Schedules periodic sync at a fixed interval (default 30 minutes)
final class SyncScheduler: Sendable {
    private let interval: TimeInterval
    private let action: @Sendable () async -> Void
    private let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .utility))
    private nonisolated(unsafe) var started = false

    /// - Parameters:
    ///   - interval: Seconds between syncs (default 1800 = 30 minutes)
    ///   - action: Async closure to execute on each tick
    init(interval: TimeInterval = 1800, action: @escaping @Sendable () async -> Void) {
        self.interval = interval
        self.action = action
    }

    func start() {
        guard !started else { return }
        started = true

        // 10 s of leeway for the 30-minute interval; never more than a tenth of
        // the interval, or a short one (tests) may fire seconds late.
        timer.schedule(
            deadline: .now() + interval,
            repeating: interval,
            leeway: .milliseconds(Int(min(10, interval / 10) * 1000))
        )
        timer.setEventHandler { [action] in
            Task {
                await action()
            }
        }
        timer.resume()
    }

    func stop() {
        guard started else { return }
        started = false
        timer.cancel()
    }

    deinit {
        if started {
            timer.cancel()
        }
    }
}
