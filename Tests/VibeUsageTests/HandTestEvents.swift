import AppKit
import XCTest

/// XCTest does not run NSApplication's event loop. Dispatch real input while
/// leaving WebKit replies and other main-actor work a turn between events.
@MainActor
enum HandTestEvents {
    enum WaitError: Error { case timedOut }

    static func wait(for duration: Duration, file: StaticString = #filePath, line: UInt = #line,
                     until condition: (() -> Bool)? = nil) async throws {
        let deadline = ContinuousClock.now + duration
        while ContinuousClock.now < deadline {
            try Task.checkCancellation()
            if condition?() == true { return }
            // AppKit handles native menu tracking inside its own event loop.
            if let event = NSApp.nextEvent(matching: .any, until: Date(timeIntervalSinceNow: 0.02),
                                           inMode: .default, dequeue: true) {
                NSApp.sendEvent(event)
            }
            NSApp.updateWindows()
            await Task.yield()
        }
        if let condition, !condition() {
            XCTFail("Timed out waiting for the person's step", file: file, line: line)
            throw WaitError.timedOut
        }
    }
}
