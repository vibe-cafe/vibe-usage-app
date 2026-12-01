import AppKit
import WebKit

/// Run in a GUI login. Keep the window and its navigation delegate alive across orderOut.
@main @MainActor
private enum SkinMemoryMeasurement {
    static func main() {
        let args = Array(CommandLine.arguments.dropFirst())
        guard args.isEmpty || args == ["--smoke"] else { fail("usage: measure-skin-memory [--smoke]") }
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        Task { @MainActor in
            do {
                try await measure(smoke: !args.isEmpty)
                exit(0)
            } catch { fail(String(describing: error)) }
        }
        app.run()
    }

    static func measure(smoke: Bool) async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let host = SkinHost(store: { WKContentRuleListStore(url: directory) })
        report("Checking the fixture host")
        let surface = try await host.prepare()
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 360, height: 260), styleMask: [.titled],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.title = "Vibe Usage · Skin memory fixture"
        window.contentView = surface.webView
        window.center()
        window.orderFrontRegardless()
        defer {
            window.contentView = nil
            window.close()
            withExtendedLifetime(surface) {}
        }
        report("Waiting for the visible fixture")
        let html = """
            <style>body{background:#181818;color:white;font:24px system-ui}</style><p>Fixture · 42</p><canvas></canvas>
            <script>document.querySelector('canvas').getContext('2d').fillRect(0,0,240,32);
            document.title='ready';</script>
            """
        try surface.load(entry: "index.html", files: ["index.html": SkinResource(mimeType: "text/html", data: Data(html.utf8))])
        let deadline = ContinuousClock.now + .seconds(10)
        while surface.webView.title != "ready" && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(25))
        }
        guard surface.webView.title == "ready" else { throw MeasurementError("fixture did not render within 10 s") }
        try await Task.sleep(for: .seconds(5))
        guard window.isVisible, window.occlusionState.contains(.visible) else { throw MeasurementError("fixture window is not visible") }
        var previous: [String: pid_t] = [:]
        try record("visible", surface.webView, previous: &previous)
        window.orderOut(nil)
        guard !window.isVisible else { throw MeasurementError("fixture window did not hide") }
        try record("just-hidden", surface.webView, previous: &previous)
        try await Task.sleep(for: .seconds(smoke ? 1 : 3600))
        guard !window.isVisible else { throw MeasurementError("fixture window was reopened") }
        try record(smoke ? "hidden-1s-smoke" : "hidden-60min", surface.webView, previous: &previous)
    }

    static func record(_ phase: String, _ view: WKWebView, previous: inout [String: pid_t]) throws {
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

    static func mib(_ bytes: UInt64) -> String { String(format: "%.2f", Double(bytes) / 1_048_576) }
    static func report(_ line: String) { print(line); fflush(nil) }
    static func fail(_ reason: String) -> Never {
        FileHandle.standardError.write(Data("Skin memory measurement failed: \(reason)\n".utf8))
        exit(1)
    }

    struct MeasurementError: Error, CustomStringConvertible {
        let description: String
        init(_ description: String) { self.description = description }
    }
}
