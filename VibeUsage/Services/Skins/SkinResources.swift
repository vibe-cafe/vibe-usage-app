import WebKit

struct SkinResource {
    let mimeType: String
    let data: Data
}

/// The host receives an already validated in-memory package. It has no filesystem resolver.
@MainActor
final class SkinResources: NSObject, WKURLSchemeHandler {
    static let probe = URL(string: "vuskin://bundle/probe/index.html")!
    static let blockedPath = "vuskin://bundle/probe/blocked.txt"
    static let policy = """
        default-src 'none'; script-src 'self' vuskin://bundle 'unsafe-inline' 'unsafe-eval'; \
        style-src 'self' vuskin://bundle 'unsafe-inline'; img-src 'self' vuskin://bundle data: blob:; \
        font-src 'self' vuskin://bundle data:; media-src 'self' vuskin://bundle data: blob:; \
        connect-src 'self' vuskin://bundle; frame-src 'none'; child-src 'none'; \
        worker-src 'none'; object-src 'none'; form-action 'none'; base-uri 'none'
        """

    private static let permissions = [
        "camera",                   // Video input
        "microphone",               // Audio input
        "display-capture",          // Screen capture
        "speaker-selection",        // Audio output selection
        "geolocation",              // Device location
        "accelerometer",            // Acceleration sensor
        "gyroscope",                // Angular velocity sensor
        "magnetometer",             // Magnetic field sensor
        "ambient-light-sensor",     // Light sensor
        "xr-spatial-tracking",      // XR pose tracking
        "bluetooth",                // Bluetooth peripherals
        "usb",                      // USB peripherals
        "serial",                   // Serial ports
        "hid",                      // Human interface devices
        "midi",                     // MIDI devices
        "local-fonts",              // Installed font enumeration
        "captured-surface-control", // Control of a captured tab
        "gamepad",                  // Game controllers
        "screen-wake-lock",         // Display power control
        "battery",                  // Battery status
        "idle-detection"            // Device idle status
    ].map { "\($0)=()" }.joined(separator: ", ")

    private(set) var entry: URL? = probe
    private(set) var servedBlockedProbe = false
    /// Diagnostic locations come only from the validated package's own index.
    private var paths: [String: String] = [:]
    private var lineCounts: [String: Int] = [:]

    func location(source: String?, line: Int?) -> (path: String?, line: Int?) {
        guard let source, let path = paths[source], let resource = resources[source] else { return (nil, nil) }
        guard let line, line > 0, resource.mimeType.hasPrefix("text/") else { return (path, nil) }
        // Count source lines only for files that actually report a diagnostic.
        let lines = lineCounts[source] ?? (1 + String(decoding: resource.data, as: UTF8.self).count(where: \.isNewline))
        lineCounts[source] = lines
        return (path, line <= lines ? line : nil)
    }
    private var resources: [String: SkinResource] = [
        probe.absoluteString: SkinResource(mimeType: "text/html", data: Data("<title>Probe</title>".utf8)),
        "vuskin://bundle/probe/control.txt": SkinResource(mimeType: "text/plain", data: Data("control".utf8)),
        blockedPath: SkinResource(mimeType: "text/plain", data: Data("blocked".utf8))
    ]

    func discard() {
        entry = nil
        resources.removeAll()
        paths.removeAll()
        lineCounts.removeAll()
    }

    func install(entry path: String, files: [String: SkinResource]) throws -> URL {
        let base = URL(string: "vuskin://bundle/\(UUID().uuidString)/")!
        guard files[path]?.mimeType == "text/html" else { throw SkinHostError.entry }
        var indexed: [String: SkinResource] = [:]
        var paths: [String: String] = [:]
        for (name, file) in files {
            let parts = name.components(separatedBy: "/")
            guard parts.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }) else {
                throw SkinHostError.entry
            }
            let address = base.appendingPathComponent(name).absoluteString
            indexed[address] = file
            paths[address] = name
        }
        let url = base.appendingPathComponent(path)
        resources = indexed
        self.paths = paths
        lineCounts.removeAll()
        entry = url
        return url
    }

    func allowsNavigation(_ request: URLRequest, mainFrame: Bool, download: Bool) -> Bool {
        mainFrame && !download && request.httpMethod == "GET"
            && entry != nil && request.url?.absoluteString == entry?.absoluteString
    }

    func webView(_ webView: WKWebView, start task: WKURLSchemeTask) {
        guard let url = task.request.url, task.request.httpMethod == "GET",
              let resource = resources[url.absoluteString] else {
            task.didFailWithError(URLError(.noPermissionsToReadFile))
            return
        }
        if url.absoluteString == Self.blockedPath { servedBlockedProbe = true }
        let html = resource.mimeType == "text/html"
        let headers = [
            "Content-Type": html ? "text/html; charset=utf-8" : resource.mimeType,
            "Content-Security-Policy": Self.policy, "X-DNS-Prefetch-Control": "off",
            "Permissions-Policy": Self.permissions, "Cache-Control": "no-store",
            "X-Content-Type-Options": "nosniff"
        ]
        task.didReceive(HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: headers)!)
        if html {
            let prefix = """
                <!doctype html><meta charset="utf-8"><meta http-equiv="Content-Security-Policy" content="\(Self.policy)">\
                <meta http-equiv="X-DNS-Prefetch-Control" content="off">
                """
            task.didReceive(Data(prefix.utf8))
        }
        task.didReceive(resource.data)
        task.didFinish()
    }

    func webView(_ webView: WKWebView, stop task: WKURLSchemeTask) {}
}
