import WebKit
import XCTest
@testable import VibeUsage

@MainActor
final class SkinHostTests: XCTestCase {
    func testMissingPrivateSetterOrGetterRefusesConfiguration() {
        final class MissingMethods: WKPreferences {
            let unavailable: Set<String>
            init(_ unavailable: Set<String>) {
                self.unavailable = unavailable
                super.init()
            }
            required init?(coder: NSCoder) { return nil }
            override func responds(to selector: Selector!) -> Bool {
                !unavailable.contains(NSStringFromSelector(selector)) && super.responds(to: selector)
            }
        }
        for missing: Set<String> in [["_setPeerConnectionEnabled:"], ["_peerConnectionEnabled", "_isPeerConnectionEnabled"]] {
            let prefs = MissingMethods(missing)
            XCTAssertThrowsError(try SkinSurface.disablePeerConnection(in: prefs)) { XCTAssertEqual($0 as? SkinHostError, .peerPreference) }
        }
    }

    func testEveryEngineAndPageReceiptMustBePresentAndAffirmative() throws {
        let engine = ["main": true, "child": true]
        try SkinProbe.validateEngine(engine)
        for (key, reason) in [("main", SkinHostError.engineMain), ("child", .engineChild)] {
            for value: Bool? in [nil, false] {
                var damaged = engine
                damaged[key] = value
                XCTAssertThrowsError(try SkinProbe.validateEngine(damaged)) { XCTAssertEqual($0 as? SkinHostError, reason) }
            }
        }
        let entries = ["RTCPeerConnection", "webkitRTCPeerConnection", "WebTransport", "sendBeacon",
                       "serviceWorker", "mediaDevices", "register"]
        var reasons = Dictionary(uniqueKeysWithValues: entries.map { ($0, SkinHostError.pageEntry($0)) })
        reasons["control"] = .controlResource
        reasons["rule"] = .ruleProbe
        reasons["request"] = .requestReceipt
        let page = reasons.mapValues { _ in true }
        try SkinProbe.validatePage(page)
        for (key, reason) in reasons {
            for value: Bool? in [nil, false] {
                var damaged = page
                damaged[key] = value
                XCTAssertThrowsError(try SkinProbe.validatePage(damaged)) { XCTAssertEqual($0 as? SkinHostError, reason) }
            }
        }
    }

    func testOnlyCurrentMainFrameEntryGETIsNavigable() throws {
        let resources = SkinResources()
        func allows(_ url: URL, main: Bool = true, download: Bool = false, method: String = "GET") -> Bool {
            var request = URLRequest(url: url)
            request.httpMethod = method
            return resources.allowsNavigation(request, mainFrame: main, download: download)
        }
        XCTAssertTrue(allows(SkinResources.probe))
        let html = SkinResource(mimeType: "text/html", data: Data())
        let files = ["一 张.html": html, "other.html": html]
        let first = try resources.install(entry: "一 张.html", files: files)
        XCTAssertFalse(allows(SkinResources.probe))
        XCTAssertTrue(allows(first))
        XCTAssertFalse(allows(first, main: false))
        XCTAssertFalse(allows(first, download: true))
        XCTAssertFalse(allows(first, method: "POST"))
        for url in [first.absoluteString + "?q", first.absoluteString + "#x", "shortcuts:fixture", "mailto:fixture",
                    "file:///fixture", "about:blank", "https://example.invalid", SkinResources.blockedPath] {
            XCTAssertFalse(allows(try XCTUnwrap(URL(string: url))))
        }
        XCTAssertFalse(allows(first.deletingLastPathComponent().appendingPathComponent("other.html")))
        let next = try resources.install(entry: "一 张.html", files: files)
        XCTAssertFalse(allows(first))
        XCTAssertTrue(allows(next))
    }

    func testFailedIdleCheckIsTerminalForLaterOpens() async {
        var attempts = 0
        let host = SkinHost(store: { attempts += 1; return nil })
        for _ in 0..<2 {
            do { try await host.preflightWhenIdle(); XCTFail("Expected unavailable rules") }
            catch { XCTAssertEqual(error as? SkinHostError, .rules) }
        }
        XCTAssertEqual(attempts, 1)
        XCTAssertEqual(host.failure, .rules)
    }

    func testListenerCountsAConnectionWithoutAnHTTPRequest() async throws {
        let target = try SkinLoopbackPort(listening: true)
        try Self.connectToLoopback(target.port)
        try await Task.sleep(for: .seconds(1))
        XCTAssertThrowsError(try target.requireSilence()) { XCTAssertEqual($0 as? SkinHostError, .connectionReceived) }
    }

    func testDeadProxyRefusesConnectionsAndKeepsPortReserved() throws {
        let dead = try SkinLoopbackPort(listening: false)
        let other = socket(AF_INET, SOCK_STREAM, 0)
        XCTAssertGreaterThanOrEqual(other, 0)
        defer { close(other) }
        var address = Self.address(dead.port)
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(other, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        XCTAssertEqual(bound, -1)
        XCTAssertEqual(errno, EADDRINUSE)
        XCTAssertThrowsError(try Self.connectToLoopback(dead.port))
        withExtendedLifetime(dead) {}
    }

    private static func address(_ port: UInt16) -> sockaddr_in {
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = port.bigEndian
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        return address
    }

    static func connectToLoopback(_ port: UInt16) throws {
        let client = socket(AF_INET, SOCK_STREAM, 0)
        guard client >= 0 else { throw POSIXError(.ENOTSOCK) }
        defer { close(client) }
        var limit = timeval(tv_sec: 1, tv_usec: 0)
        guard setsockopt(client, SOL_SOCKET, SO_SNDTIMEO, &limit, socklen_t(MemoryLayout.size(ofValue: limit))) == 0 else {
            throw POSIXError(.EINVAL)
        }
        var address = address(port)
        let connected = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(client, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        guard connected == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .ECONNREFUSED) }
    }
}
