import AppKit
import CoreGraphics
import ObjectiveC
import WebKit
@testable import VibeUsage

/// Runs every lockdown sample in two groups and returns the report (#191). The locked group is the
/// product factory, `SkinHost` with its default view; the control is a bare `WKWebView` the test builds.
@MainActor
final class LockdownHarness {
    static let settle: Duration = .seconds(3)
    private let directory = FileManager.default.temporaryDirectory.appendingPathComponent("skin-lockdown-\(UUID().uuidString)")
    private let window: NSWindow
    private var trackedMenu: NSMenu?

    private struct PageRun {
        var receipts: [String: String] = [:]
        var menus: [[String]]?
        var handoffs = 0
        var linkPreview = false
        var visible = true

        func executed(_ key: String) -> Bool { receipts["try.\(key)"] == "started" }
    }

    init() {
        _ = NSApplication.shared
        NSApp.setActivationPolicy(.accessory)
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 420, height: 300), styleMask: [.titled],
                          backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.title = "Vibe Usage · skin lockdown regression"
    }

    static var system: String {
        let version = ProcessInfo.processInfo.operatingSystemVersion
        func sysctl(_ name: String) -> String {
            var size = 0
            sysctlbyname(name, nil, &size, nil, 0)
            var value = [CChar](repeating: 0, count: max(size, 1))
            sysctlbyname(name, &value, &size, nil, 0)
            return String(decoding: value.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
        }
        #if DEBUG
        let configuration = "Debug"
        #else
        let configuration = "Release"
        #endif
        return "macOS \(version.majorVersion).\(version.minorVersion).\(version.patchVersion)（\(sysctl("kern.osversion"))）"
            + " · \(sysctl("hw.machine")) · \(configuration)"
    }

    /// The run counts only with a release build, a GUI session and a content process that runs script.
    static func environmentProblem() async -> String? {
        #if DEBUG
        return "不是 Release 构建，要用 swift test -c release"
        #else
        guard CGSessionCopyCurrentDictionary() != nil else { return "没有图形会话" }
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        let view = WKWebView(frame: NSRect(x: 0, y: 0, width: 120, height: 80), configuration: config)
        view.loadHTMLString("<title>start</title><script>document.title = String(6 * 7)</script>", baseURL: nil)
        let end = ContinuousClock.now + .seconds(10)
        while view.title != "42" && ContinuousClock.now < end { try? await Task.sleep(for: .milliseconds(25)) }
        return view.title == "42" ? nil : "网页内容进程没有运行脚本"
        #endif
    }

    func run() async -> LockdownReport {
        var report = LockdownReport(system: Self.system)
        if let problem = await Self.environmentProblem() {
            report.environment = problem
            return report
        }
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let host = SkinHost(store: { [directory] in WKContentRuleListStore(url: directory) })
        let handoff = SystemHandoff()
        defer { handoff.restore() }
        window.center()
        window.orderFrontRegardless()
        defer { window.orderOut(nil) }

        var pages: [(LockdownSample.Page, LockdownListeners, LockdownListeners, PageRun, PageRun)] = []
        var lockedHandoffs = 0
        for page in LockdownSample.Page.allCases where page != .notRun {
            let keys = LockdownSample.all.filter { $0.page == page && $0.usesListener }.map(\.key)
            let controlTargets: LockdownListeners, lockedTargets: LockdownListeners
            do {
                controlTargets = try LockdownListeners(keys: keys)
                lockedTargets = try LockdownListeners(keys: keys)
                try await controlTargets.calibrate()
                try await lockedTargets.calibrate()
            } catch {
                report.environment = "回环监听校准失败（\(error)）"
                break
            }
            let control = await runControl(page, ports: controlTargets.ports)
            let locked: PageRun
            do { locked = try await runLocked(page, host: host, ports: lockedTargets.ports) }
            catch {
                report.hostFailure = String(describing: error)
                break
            }
            lockedHandoffs += locked.handoffs
            pages.append((page, controlTargets, lockedTargets, control, locked))
            if !control.visible || !locked.visible {
                let asleep = CGDisplayIsAsleep(CGMainDisplayID()) != 0
                report.environment = "测试窗口不可见（\(page.rawValue)\(asleep ? "，显示器在休眠" : "")）"
                break
            }
        }
        // Each page is watched for `settle` after its `done` receipt, then its view is stopped and released.
        // Counts are read only now, a second after the last page, from listeners that stayed open.
        try? await Task.sleep(for: .seconds(1))
        for (page, controlTargets, lockedTargets, control, locked) in pages {
            if page == .menu, let menus = locked.menus { report.lockedMenus = menus }
            for sample in LockdownSample.all where sample.page == page {
                report.control[sample.key] = Self.observe(sample, control, controlTargets)
                report.locked[sample.key] = Self.observe(sample, locked, lockedTargets)
            }
        }
        // Any hand-off to the system from a locked view is an external-scheme leak, whichever page made it.
        report.locked["external"]?.arrivals = lockedHandoffs
        return report
    }

    private static func observe(_ sample: LockdownSample, _ run: PageRun, _ targets: LockdownListeners) -> LockdownObservation {
        switch sample.page {
        case .menu:
            guard let menus = run.menus else { return LockdownObservation() }
            let arrivals = LockdownJudgment.menuArrivals(menus.flatMap { $0 })[sample.key] ?? 0
            // The page's own contextmenu events prove both clicks landed on the link and on the text.
            let landed = ["link", "text"].allSatisfy { run.receipts["contextmenu.\($0)"] == "yes" }
            return LockdownObservation(arrivals: arrivals, executed: landed)
        case .external:
            return LockdownObservation(arrivals: run.handoffs, executed: run.executed(sample.key))
        case .readback:
            return LockdownObservation(arrivals: run.linkPreview ? 1 : 0, executed: true)
        default:
            return targets.observation(sample.key, executed: run.executed(sample.key),
                                       unsupported: run.receipts["api.\(sample.key)"] == "undefined")
        }
    }

    private func runControl(_ page: LockdownSample.Page, ports: [String: UInt16]) async -> PageRun {
        let files = LockdownFixture.files(for: page, ports: ports, nonce: "control-\(UUID().uuidString)")
        let control = LockdownControlPage(files: files)
        defer { control.close() }
        if page == .readback { return PageRun(linkPreview: control.webView.allowsLinkPreview) }
        return await exercise(control.webView, page: page, load: control.load) { control.receipts }
    }

    private func runLocked(_ page: LockdownSample.Page, host: SkinHost, ports: [String: UInt16]) async throws -> PageRun {
        let surface = try await host.prepare()
        if page == .readback { return PageRun(linkPreview: surface.webView.allowsLinkPreview) }
        let files = LockdownFixture.files(for: page, ports: ports, nonce: "locked-\(UUID().uuidString)")
        let view = surface.webView
        return try await exercise(view, page: page, load: { try surface.load(entry: "index.html", files: files) }) {
            await Self.pageReceipts(view)
        }
    }

    /// The page loads only once its view is on screen: WebKit may defer or skip loads in a hidden view,
    /// so a page whose window was covered before or after it ran does not count.
    private func exercise(_ view: WKWebView, page: LockdownSample.Page, load: () throws -> Void,
                          receipts: () async -> [String: String]) async rethrows -> PageRun {
        window.contentView = view
        defer {
            view.stopLoading()
            window.contentView = NSView()
        }
        var run = PageRun()
        guard windowVisible(within: .seconds(2)) else {
            run.visible = false
            return run
        }
        let handoffs = SystemHandoff.count
        try load()
        let end = ContinuousClock.now + .seconds(8)
        while await receipts()["done"] != "yes" && ContinuousClock.now < end { try? await Task.sleep(for: .milliseconds(50)) }
        if page == .menu {
            run.menus = await rightClicks(view)
        } else {
            try? await Task.sleep(for: Self.settle)
        }
        run.receipts = await receipts()
        run.handoffs = SystemHandoff.count - handoffs
        run.visible = windowVisible(within: .zero)
        return run
    }

    /// Occlusion changes arrive as AppKit events, which nothing dequeues while XCTest waits.
    private func windowVisible(within limit: Duration) -> Bool {
        let end = ContinuousClock.now + limit
        repeat {
            while let event = NSApp.nextEvent(matching: .any, until: Date(timeIntervalSinceNow: 0.05), inMode: .default,
                                              dequeue: true) {
                NSApp.sendEvent(event)
            }
            if window.occlusionState.contains(.visible) { return true }
        } while ContinuousClock.now < end
        return false
    }

    static func pageReceipts(_ view: WKWebView) async -> [String: String] {
        let script = "return typeof lockdownReceipts === 'function' ? lockdownReceipts() : '{}';"
        let reply = try? await view.callAsyncJavaScript(script, arguments: [:], in: nil, contentWorld: .page)
        guard let json = reply as? String,
              let values = try? JSONDecoder().decode([String: String].self, from: Data(json.utf8)) else { return [:] }
        return values
    }

    /// Right-clicks the link (download, share) and the selected text (search, share). Nil when either
    /// menu never opened.
    private func rightClicks(_ view: WKWebView) async -> [[String]]? {
        var menus: [[String]] = []
        for target in ["link", "text"] {
            guard let items = await rightClick(view, target: target) else { return nil }
            menus.append(items)
        }
        return menus
    }

    private func rightClick(_ view: WKWebView, target: String) async -> [String]? {
        let reply = try? await view.callAsyncJavaScript("return lockdownTarget(id);", arguments: ["id": target],
                                                        in: nil, contentWorld: .page)
        guard let center = reply as? [Double], center.count == 2, let window = view.window else { return nil }
        let point = view.convert(NSPoint(x: center[0], y: view.isFlipped ? center[1] : view.bounds.height - center[1]), to: nil)
        trackedMenu = nil
        let observer = NotificationCenter.default.addObserver(forName: NSMenu.didBeginTrackingNotification, object: nil,
                                                              queue: nil) { [weak self] note in
            // AppKit posts it on the main thread, synchronously.
            nonisolated(unsafe) let menu = note.object as? NSMenu
            MainActor.assumeIsolated { self?.trackedMenu = menu }
        }
        defer { NotificationCenter.default.removeObserver(observer) }
        for type in [NSEvent.EventType.rightMouseDown, .rightMouseUp] {
            guard let event = NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
                                                 timestamp: ProcessInfo.processInfo.systemUptime,
                                                 windowNumber: window.windowNumber, context: nil, eventNumber: 0,
                                                 clickCount: 1, pressure: 1) else { return nil }
            if type == .rightMouseDown { view.rightMouseDown(with: event) } else { view.rightMouseUp(with: event) }
        }
        let end = ContinuousClock.now + .seconds(3)
        while trackedMenu == nil && ContinuousClock.now < end { try? await Task.sleep(for: .milliseconds(20)) }
        guard let menu = trackedMenu else { return nil }
        // AppKit posts the tracking notification before it calls the view's willOpenMenu, where the
        // product removes items; read what stays on screen a moment later.
        try? await Task.sleep(for: .milliseconds(300))
        let visible = menu.items.filter { !$0.isHidden && !$0.isSeparatorItem }.map { $0.identifier?.rawValue ?? $0.title }
        menu.cancelTrackingWithoutAnimation()
        try? await Task.sleep(for: .milliseconds(200))
        return visible
    }

    /// The hand-run link-preview check: both links side by side for `seconds`; a force click on the
    /// control should load the target in a preview, the same press on the product view must not.
    func linkPreviewByHand(seconds: Int) async throws -> (LockdownObservation, LockdownObservation) {
        if let problem = await Self.environmentProblem() { throw LockdownError.environment(problem) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let controlTarget = try LockdownListeners(keys: ["linkPreview"])
        let lockedTarget = try LockdownListeners(keys: ["linkPreview"])
        try await controlTarget.calibrate()
        try await lockedTarget.calibrate()
        let control = LockdownControlPage(files: LockdownFixture.linkPreviewFiles(port: controlTarget.ports["linkPreview"]!))
        defer { control.close() }
        let surface = try await SkinHost(store: { [directory] in WKContentRuleListStore(url: directory) }).prepare()
        try surface.load(entry: "index.html", files: LockdownFixture.linkPreviewFiles(port: lockedTarget.ports["linkPreview"]!))
        control.load()
        let other = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 420, height: 300), styleMask: [.titled],
                             backing: .buffered, defer: false)
        other.isReleasedWhenClosed = false
        window.title = "对照：用力按链接，应出现预览"
        other.title = "皮肤宿主：用力按链接，不应出现预览"
        window.contentView = control.webView
        other.contentView = surface.webView
        window.center()
        let gap: CGFloat = 16
        window.setFrameOrigin(NSPoint(x: window.frame.minX - (other.frame.width + gap) / 2, y: window.frame.minY))
        other.setFrameOrigin(NSPoint(x: window.frame.maxX + gap, y: window.frame.minY))
        let previousPolicy = NSApp.activationPolicy()
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
        other.orderFrontRegardless()
        window.orderFrontRegardless()
        window.makeKeyAndOrderFront(nil)
        defer {
            window.orderOut(nil)
            other.orderOut(nil)
            NSApp.setActivationPolicy(previousPolicy)
        }
        print("请在 \(seconds) 秒内重按（Force Click）左侧对照链接，再点右侧窗口标题栏并重按它的链接。")
        fflush(nil)
        try await HandTestEvents.wait(for: .seconds(seconds))
        let locked = await Self.pageReceipts(surface.webView)
        return (controlTarget.observation("linkPreview", executed: control.receipts["try.linkPreview"] == "started"),
                lockedTarget.observation("linkPreview", executed: locked["try.linkPreview"] == "started"))
    }
}

enum LockdownError: Error { case environment(String) }

/// The control: no CSP, rules, proxy, mask or navigation delegate, so WebKit's own defaults apply,
/// including handing unknown schemes to the system. It accepts pop-ups so `window.open` can fire.
@MainActor
final class LockdownControlPage: NSObject, WKScriptMessageHandler, WKUIDelegate {
    let webView: WKWebView
    private(set) var receipts: [String: String] = [:]
    private let entry: URL
    private var popups: [WKWebView] = []

    init(files: [String: SkinResource]) {
        let base = URL(string: "vuskin://bundle/control-\(UUID().uuidString)/")!
        entry = base.appendingPathComponent("index.html")
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.preferences.javaScriptCanOpenWindowsAutomatically = true
        config.setURLSchemeHandler(LockdownControlScheme(base: base, files: files), forURLScheme: "vuskin")
        webView = WKWebView(frame: .zero, configuration: config)
        super.init()
        config.userContentController.add(self, name: "lockdown")
        webView.uiDelegate = self
    }

    func load() { webView.load(URLRequest(url: entry)) }

    func close() {
        webView.configuration.userContentController.removeScriptMessageHandler(forName: "lockdown")
        webView.uiDelegate = nil
        webView.stopLoading()
        popups.forEach { $0.stopLoading() }
        popups = []
    }

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let pair = message.body as? [String], pair.count == 2 else { return }
        receipts[pair[0]] = pair[1]
    }

    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                 for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        let child = WKWebView(frame: .zero, configuration: configuration)
        popups.append(child)
        return child
    }
}

/// Serves the fixture to the control exactly as packaged, without the product's headers or meta.
@MainActor
final class LockdownControlScheme: NSObject, WKURLSchemeHandler {
    private let files: [String: SkinResource]

    init(base: URL, files: [String: SkinResource]) {
        self.files = Dictionary(uniqueKeysWithValues: files.map { (base.appendingPathComponent($0.key).absoluteString, $0.value) })
    }

    func webView(_ webView: WKWebView, start task: WKURLSchemeTask) {
        guard let url = task.request.url, let file = files[url.absoluteString] else {
            return task.didFailWithError(URLError(.fileDoesNotExist))
        }
        let type = file.mimeType == "text/html" ? "text/html; charset=utf-8" : file.mimeType
        task.didReceive(HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1",
                                        headerFields: ["Content-Type": type, "Cache-Control": "no-store"])!)
        task.didReceive(file.data)
        task.didFinish()
    }

    func webView(_ webView: WKWebView, stop task: WKURLSchemeTask) {}
}

/// Replaces `NSWorkspace`'s URL openers for the run: WebKit hands unknown schemes to them when a view
/// has no navigation delegate. Calls are counted, never forwarded, so no other app opens.
@MainActor
final class SystemHandoff {
    nonisolated(unsafe) static var count = 0
    private var originals: [(Method, IMP)] = []

    init() {
        let open: @convention(block) (AnyObject, AnyObject) -> Bool = { _, _ in
            SystemHandoff.count += 1
            return true
        }
        let configured: @convention(block) (AnyObject, AnyObject, AnyObject, AnyObject?) -> Void = { _, _, _, _ in
            SystemHandoff.count += 1
        }
        replace("openURL:", with: imp_implementationWithBlock(open))
        replace("openURL:configuration:completionHandler:", with: imp_implementationWithBlock(configured))
    }

    private func replace(_ name: String, with implementation: IMP) {
        guard let method = class_getInstanceMethod(NSWorkspace.self, NSSelectorFromString(name)) else { return }
        originals.append((method, method_setImplementation(method, implementation)))
    }

    func restore() {
        for (method, original) in originals { method_setImplementation(method, original) }
        originals = []
    }
}

/// Loopback targets: one TCP listener per sample on 127.0.0.1, `ipv6` on ::1, and `transport` on a
/// UDP and a TCP socket with the same port (QUIC, and WebKit's TCP fallback). Accepted connections
/// are counted and closed at once; nothing is ever answered.
@MainActor
final class LockdownListeners {
    struct Failure: Error, CustomStringConvertible {
        let key: String
        var description: String { key }
    }

    private struct Endpoint {
        let key: String
        let fd: Int32
        let udp: Bool
        let family: Int32
        let port: UInt16
    }

    private var endpoints: [Endpoint] = []
    private var sources: [any DispatchSourceRead] = []
    private var counts: [String: LockdownObservation] = [:]
    private(set) var ports: [String: UInt16] = [:]

    init(keys: [String]) throws {
        do {
            for key in keys {
                switch key {
                case "ipv6": try add(key, family: AF_INET6, udp: false)
                case "transport": try addPair(key)
                default: try add(key, family: AF_INET, udp: false)
                }
            }
        } catch {
            close()
            throw error
        }
    }

    /// Every socket must count exactly one knock from this process before a page may use it.
    func calibrate() async throws {
        func calibrated(_ endpoint: Endpoint) -> Bool {
            guard let count = counts[endpoint.key] else { return false }
            return (endpoint.udp ? count.udpDatagrams : count.arrivals) == 1
        }
        for endpoint in endpoints where !Self.knock(endpoint) { throw Failure(key: endpoint.key) }
        let end = ContinuousClock.now + .seconds(2)
        while true {
            endpoints.forEach(drain)
            guard let missing = endpoints.first(where: { !calibrated($0) }) else { break }
            guard ContinuousClock.now < end else {
                throw Failure(key: missing.key)
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        counts = [:]
    }

    func observation(_ key: String, executed: Bool, unsupported: Bool = false) -> LockdownObservation {
        endpoints.forEach(drain)
        var result = counts[key] ?? LockdownObservation()
        result.executed = executed
        result.unsupported = unsupported
        return result
    }

    deinit { sources.forEach { $0.cancel() } }

    private func close() {
        sources.forEach { $0.cancel() }
        sources = []
        endpoints = []
    }

    private func addPair(_ key: String) throws {
        for _ in 0..<32 {
            let udp = try Self.open(family: AF_INET, udp: true, port: 0)
            if let tcp = try? Self.open(family: AF_INET, udp: false, port: udp.port) {
                register(key, udp, udp: true, family: AF_INET)
                register(key, tcp, udp: false, family: AF_INET)
                return
            }
            Darwin.close(udp.fd)
        }
        throw Failure(key: key)
    }

    private func add(_ key: String, family: Int32, udp: Bool) throws {
        register(key, try Self.open(family: family, udp: udp, port: 0), udp: udp, family: family)
    }

    private func register(_ key: String, _ socket: (fd: Int32, port: UInt16), udp: Bool, family: Int32) {
        let endpoint = Endpoint(key: key, fd: socket.fd, udp: udp, family: family, port: socket.port)
        endpoints.append(endpoint)
        ports[key] = socket.port
        let source = DispatchSource.makeReadSource(fileDescriptor: socket.fd, queue: .main)
        source.setEventHandler { [weak self] in
            MainActor.assumeIsolated { self?.drain(endpoint) }
        }
        let fd = socket.fd
        source.setCancelHandler { Darwin.close(fd) }
        sources.append(source)
        source.resume()
    }

    private func drain(_ endpoint: Endpoint) {
        if endpoint.udp {
            var buffer = [UInt8](repeating: 0, count: 2048)
            while true {
                let length = recv(endpoint.fd, &buffer, buffer.count, 0)
                guard length >= 0 else { break }
                counts[endpoint.key, default: LockdownObservation()].recordDatagram(buffer.prefix(length))
            }
        } else {
            while true {
                let client = accept(endpoint.fd, nil, nil)
                guard client >= 0 else { break }
                Darwin.close(client)
                counts[endpoint.key, default: LockdownObservation()].arrivals += 1
            }
        }
    }

    private static func open(family: Int32, udp: Bool, port: UInt16) throws -> (fd: Int32, port: UInt16) {
        let fd = socket(family, udp ? SOCK_DGRAM : SOCK_STREAM, 0)
        guard fd >= 0 else { throw Failure(key: "socket") }
        var bound: UInt16?
        if family == AF_INET6 {
            var only: Int32 = 1
            setsockopt(fd, IPPROTO_IPV6, IPV6_V6ONLY, &only, socklen_t(MemoryLayout<Int32>.size))
            var address = address6(port)
            var length = socklen_t(address.sin6_len)
            let ok = withUnsafeMutablePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, length) == 0 && getsockname(fd, $0, &length) == 0 }
            }
            if ok { bound = UInt16(bigEndian: address.sin6_port) }
        } else {
            var address = address4(port)
            var length = socklen_t(address.sin_len)
            let ok = withUnsafeMutablePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, length) == 0 && getsockname(fd, $0, &length) == 0 }
            }
            if ok { bound = UInt16(bigEndian: address.sin_port) }
        }
        guard let bound, fcntl(fd, F_SETFD, FD_CLOEXEC) == 0, fcntl(fd, F_SETFL, O_NONBLOCK) == 0,
              udp || listen(fd, SOMAXCONN) == 0 else {
            Darwin.close(fd)
            throw Failure(key: "bind")
        }
        return (fd, bound)
    }

    /// One connection, or one datagram, from this process.
    private static func knock(_ endpoint: Endpoint) -> Bool {
        let fd = socket(endpoint.family, endpoint.udp ? SOCK_DGRAM : SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { Darwin.close(fd) }
        var four = address4(endpoint.port)
        var six = address6(endpoint.port)
        return withUnsafePointer(to: &four) { v4 in
            withUnsafePointer(to: &six) { v6 in
                let target = endpoint.family == AF_INET6
                    ? UnsafeRawPointer(v6).assumingMemoryBound(to: sockaddr.self)
                    : UnsafeRawPointer(v4).assumingMemoryBound(to: sockaddr.self)
                let length = socklen_t(endpoint.family == AF_INET6 ? MemoryLayout<sockaddr_in6>.size : MemoryLayout<sockaddr_in>.size)
                if endpoint.udp { return sendto(fd, "k", 1, 0, target, length) == 1 }
                return connect(fd, target, length) == 0
            }
        }
    }

    private static func address4(_ port: UInt16) -> sockaddr_in {
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = port.bigEndian
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        return address
    }

    private static func address6(_ port: UInt16) -> sockaddr_in6 {
        var address = sockaddr_in6()
        address.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
        address.sin6_family = sa_family_t(AF_INET6)
        address.sin6_port = port.bigEndian
        inet_pton(AF_INET6, "::1", &address.sin6_addr)
        return address
    }
}
