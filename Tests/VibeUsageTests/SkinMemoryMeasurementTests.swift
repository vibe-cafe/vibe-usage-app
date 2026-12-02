import AppKit
import Darwin
import WebKit
import XCTest
@testable import VibeUsage

@MainActor
final class SkinMemoryMeasurementTests: XCTestCase {
    func testMeasureSkinMemory() async throws {
        guard let value = ProcessInfo.processInfo.environment["VIBE_USAGE_TEST_SKIN_MEMORY"] else {
            throw XCTSkip("Set VIBE_USAGE_TEST_SKIN_MEMORY to the number of hidden seconds in a GUI login.")
        }
        guard let hiddenSeconds = Int(value), hiddenSeconds > 0 else {
            throw MeasurementError("VIBE_USAGE_TEST_SKIN_MEMORY must be a positive integer.")
        }

        let app = NSApplication.shared
        let previousPolicy = app.activationPolicy()
        app.setActivationPolicy(.accessory)
        defer { app.setActivationPolicy(previousPolicy) }

        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("skin-memory-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let host = SkinHost(store: { WKContentRuleListStore(url: directory) })
        report("Checking the fixture host")
        let surface = try await host.prepare()
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 360, height: 260), styleMask: [.titled],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.title = "Vibe Usage · Skin memory fixture"
        let view = surface.webView
        window.contentView = view
        window.center()
        window.orderFrontRegardless()
        defer {
            window.contentView = nil
            window.close()
            withExtendedLifetime(surface) {}
        }

        report("Waiting for the visible fixture")
        // Load into a window WebKit already sees as visible, as the panel does.
        guard windowVisible(window, within: .seconds(5)) else {
            throw MeasurementError("Fixture window is not visible. Run the measurement in a GUI login.")
        }
        let html = """
            <style>body{background:#181818;color:white;font:24px system-ui}</style><p>Fixture · 42</p><canvas></canvas>
            <script>document.querySelector('canvas').getContext('2d').fillRect(0,0,240,32);
            document.title='ready';</script>
            """
        try surface.load(entry: "index.html", files: ["index.html": SkinResource(mimeType: "text/html", data: Data(html.utf8))])
        try await SkinWebKitFixture.waitForTitle("ready", in: view)
        try await Task.sleep(for: .seconds(5))
        // Deliver the events queued while settling and confirm the window stayed visible.
        guard windowVisible(window, within: .zero) else {
            throw MeasurementError("Fixture window stopped being visible while settling.")
        }

        var previous: [String: pid_t] = [:]
        try record("visible", view, previous: &previous)
        window.orderOut(nil)
        let clock = ContinuousClock()
        let hiddenSince = clock.now
        guard !window.isVisible else { throw MeasurementError("Fixture window did not hide.") }
        try record("just-hidden", view, previous: &previous)

        var elapsed = 0
        while elapsed < hiddenSeconds {
            elapsed += min(600, hiddenSeconds - elapsed)
            try await clock.sleep(until: hiddenSince + .seconds(elapsed))
            guard !window.isVisible else { throw MeasurementError("Fixture window was reopened.") }
            let phase = switch elapsed {
            case 1: "hidden-1s-smoke"
            case 3600: "hidden-60min"
            default: "hidden-\(elapsed)s"
            }
            try record(phase, view, previous: &previous)
        }
    }

    /// XCTest does not dequeue the AppKit events that carry occlusion changes.
    private func windowVisible(_ window: NSWindow, within limit: Duration) -> Bool {
        let end = ContinuousClock.now + limit
        repeat {
            while let event = NSApp.nextEvent(matching: .any, until: Date(timeIntervalSinceNow: 0.05), inMode: .default,
                                             dequeue: true) {
                NSApp.sendEvent(event)
            }
            if window.isVisible, window.occlusionState.contains(.visible) { return true }
        } while ContinuousClock.now < end
        return false
    }

    private func record(_ phase: String, _ view: WKWebView, previous: inout [String: pid_t]) throws {
        let roles = [("WebContent", "_webProcessIdentifier"), ("Networking", "_networkProcessIdentifier"),
                     ("GPU", "_gpuProcessIdentifier")]
        var rss: UInt64 = 0
        var footprint: UInt64 = 0
        var fields: [String] = []
        for (role, name) in roles {
            let selector = NSSelectorFromString(name)
            guard view.responds(to: selector) else { throw MeasurementError("\(phase) \(role): missing PID selector") }
            typealias GetPID = @convention(c) (AnyObject, Selector) -> pid_t
            let pid = unsafeBitCast(view.method(for: selector), to: GetPID.self)(view, selector)
            if pid == 0, let last = previous[role], kill(last, 0) == -1, errno == ESRCH {
                fields.append("\(role) (exited) rss=0.00 phys_footprint=0.00")
                continue
            }
            guard pid > 0 else { throw MeasurementError("\(phase) \(role): cannot identify process") }
            var usage = rusage_info_v0()
            let result = withUnsafeMutablePointer(to: &usage) {
                $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(pid, RUSAGE_INFO_V0, $0) }
            }
            guard result == 0 else { throw MeasurementError("\(phase) \(role)[\(pid)]: proc_pid_rusage errno \(errno)") }
            previous[role] = pid
            rss += usage.ri_resident_size
            footprint += usage.ri_phys_footprint
            fields.append("\(role)[\(pid)] rss=\(mib(usage.ri_resident_size)) phys_footprint=\(mib(usage.ri_phys_footprint))")
        }
        report("\(phase) MiB | \(fields.joined(separator: " | ")) | total rss=\(mib(rss)) phys_footprint=\(mib(footprint))")
    }

    private func mib(_ bytes: UInt64) -> String { String(format: "%.2f", Double(bytes) / 1_048_576) }

    private func report(_ line: String) {
        print(line)
        fflush(nil)
    }

    private struct MeasurementError: Error, CustomStringConvertible {
        let description: String
        init(_ description: String) { self.description = description }
    }
}
