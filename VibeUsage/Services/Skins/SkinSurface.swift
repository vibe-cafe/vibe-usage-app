import Network
import WebKit

@MainActor
class SkinWebView: WKWebView {
    override func willOpenMenu(_ menu: NSMenu, with event: NSEvent) {
        super.willOpenMenu(menu, with: event)
        menu.allowsContextMenuPlugIns = false
        menu.items = menu.items.filter { $0.identifier?.rawValue == "WKMenuItemIdentifierCopy" }
    }

    override func quickLook(with event: NSEvent) {}
    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation { [] }
    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation { [] }
    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool { false }
}

/// What the skin's own entry page did: a new document committed (the first
/// load or the page's own reload; `ready` follows once it finished), finished
/// loading, failed, or lost its content process.
enum SkinPageEvent: Equatable {
    case loading, ready, failed, terminated
    case issue(SkinPageIssue)
}

struct SkinPageIssue: Equatable {
    enum Kind: String { case script = "脚本错误", policy = "CSP 拦截", navigation = "导航被拦截"
        case timeout = "加载超时", load = "加载失败", crash = "页面崩溃", action = "动作不可用"
    }
    let kind: Kind
    let detail: String
    var path: String? = nil
    var line: Int? = nil

    var location: String? { path.map { $0 + (line.map { " · 第 \($0) 行" } ?? "") } }
    /// Free text, blocked URLs and action arguments never enter the pasteboard.
    var copyText: String { [kind.rawValue, location].compactMap { $0 }.joined(separator: "　") }
}

@MainActor
final class SkinSurface: NSObject, WKNavigationDelegate, WKUIDelegate, Sendable {
    let webView: WKWebView
    private let resources: SkinResources
    private var verification: Result<Void, SkinHostError>?
    var onProbeNavigation: ((Result<Void, SkinHostError>) -> Void)?
    /// The skin page's navigation outcome and content-process exits, after preflight.
    var onPageEvent: ((SkinPageEvent) -> Void)?
    /// The page's action calls (`SkinBridge.channel`) that come from the
    /// current entry document of this view's main frame; the rest are
    /// refused before they get here.
    var onAction: ((Any) -> SkinActionReceipt)?
    /// Between a navigation's start and its commit only the outgoing document can post.
    private var navigating = false
    var servedBlockedProbe: Bool { resources.servedBlockedProbe }
    /// Passed preflight and not revoked since. Check before handing the page any data.
    var isVerified: Bool {
        if case .success = verification { return true }
        return false
    }

    static func disablePeerConnection(in prefs: WKPreferences) throws -> Selector {
        let setter = NSSelectorFromString("_setPeerConnectionEnabled:")
        guard prefs.responds(to: setter),
              let getter = ["_peerConnectionEnabled", "_isPeerConnectionEnabled"].map(NSSelectorFromString)
                .first(where: { prefs.responds(to: $0) }) else { throw SkinHostError.peerPreference }
        typealias SetBool = @convention(c) (AnyObject, Selector, ObjCBool) -> Void
        unsafeBitCast(prefs.method(for: setter), to: SetBool.self)(prefs, setter, false)
        return getter
    }

    init(proxyPort: UInt16, rules: WKContentRuleList,
         makeView: (WKWebViewConfiguration) -> SkinWebView) throws {
        let config = WKWebViewConfiguration()
        let prefs = config.preferences
        let getter = try Self.disablePeerConnection(in: prefs)
        prefs.javaScriptCanOpenWindowsAutomatically = false
        config.defaultWebpagePreferences.allowsContentJavaScript = true
        prefs.isFraudulentWebsiteWarningEnabled = false
        prefs.isElementFullscreenEnabled = false
        config.allowsAirPlayForMediaPlayback = false
        config.allowsInlinePredictions = false
        config.mediaTypesRequiringUserActionForPlayback = .all
        // Some SDKs hide the WebKit property when the deployment target is macOS 14.
        let writingTools = "writingToolsBehavior"
        let getterForWritingTools = NSSelectorFromString(writingTools)
        let supportsWritingTools = config.responds(to: NSSelectorFromString("setWritingToolsBehavior:"))
            && config.responds(to: getterForWritingTools)
        if #available(macOS 15, *), supportsWritingTools {
            config.setValue(NSWritingToolsBehavior.none.rawValue, forKey: writingTools)
        }
        let store = WKWebsiteDataStore.nonPersistent()
        var proxy = ProxyConfiguration(httpCONNECTProxy: .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: proxyPort)!))
        proxy.allowFailover = false
        store.proxyConfigurations = [proxy]
        config.websiteDataStore = store
        resources = SkinResources()
        config.setURLSchemeHandler(resources, forURLScheme: "vuskin")
        let content = config.userContentController
        content.add(rules)
        Self.installPageMask(in: content)
        webView = makeView(config)
        super.init()
        webView.navigationDelegate = self
        webView.uiDelegate = self
        webView.allowsLinkPreview = false
        webView.isInspectable = false

        let actual = webView.configuration
        let proxies = actual.websiteDataStore.proxyConfigurations
        guard actual.websiteDataStore === store, !store.isPersistent,
              proxies.count == 1, let installed = proxies.first, installed._nw === proxy._nw, !installed.allowFailover,
              installed.matchDomains.isEmpty, installed.excludedDomains.isEmpty else { throw SkinHostError.proxy }
        typealias GetBool = @convention(c) (AnyObject, Selector) -> ObjCBool
        guard actual.preferences.responds(to: getter),
              !unsafeBitCast(actual.preferences.method(for: getter), to: GetBool.self)(actual.preferences, getter).boolValue
        else { throw SkinHostError.peerPreference }
        guard webView.navigationDelegate === self, webView.uiDelegate === self,
              actual.userContentController === content,
              actual.mediaTypesRequiringUserActionForPlayback.contains([.audio, .video]),
              !webView.allowsLinkPreview, !webView.isInspectable, actual.defaultWebpagePreferences.allowsContentJavaScript,
              actual.urlSchemeHandler(forURLScheme: "vuskin") === resources,
              !actual.preferences.javaScriptCanOpenWindowsAutomatically, !actual.preferences.isElementFullscreenEnabled,
              !actual.preferences.isFraudulentWebsiteWarningEnabled, !actual.allowsAirPlayForMediaPlayback,
              !actual.allowsInlinePredictions else { throw SkinHostError.configuration }
        if #available(macOS 15, *), supportsWritingTools {
            guard actual.responds(to: getterForWritingTools),
                  (actual.value(forKey: writingTools) as? NSNumber)?.intValue == NSWritingToolsBehavior.none.rawValue
            else { throw SkinHostError.configuration }
        }
    }

    static func installPageMask(in content: WKUserContentController) {
        content.addUserScript(WKUserScript(source: mask, injectionTime: .atDocumentStart,
                                           forMainFrameOnly: false, in: .page))
    }

    private static let mask = """
        (() => {
          function hide(object, key) {
            try {
              while (object && !Object.hasOwn(object, key)) object = Object.getPrototypeOf(object);
              if (object) Object.defineProperty(object, key, {value: undefined, writable: false, configurable: false});
            } catch {} // Check every entry even if an earlier descriptor could not be changed.
          }
          for (const key of ['RTCPeerConnection', 'webkitRTCPeerConnection', 'WebTransport']) hide(window, key);
          hide(window.ServiceWorkerContainer?.prototype, 'register');
          for (const key of ['sendBeacon', 'serviceWorker', 'mediaDevices']) hide(navigator, key);
        })();
        """

    func enableSkinContent() throws(SkinHostError) {
        if let verification { return try verification.get() }
        guard webView.configuration.userContentController.userScripts.contains(where: {
            $0.injectionTime == .atDocumentStart && !$0.isForMainFrameOnly && $0.source == Self.mask
        }) else { throw SkinHostError.configuration }
        resources.discard()
        verification = .success(())
    }

    func revoke(_ reason: SkinHostError) {
        verification = .failure(reason)
        resources.discard()
        webView.stopLoading()
    }

    /// Lets the page call actions; installed before its entry loads.
    func installActionChannel() {
        webView.configuration.userContentController.addScriptMessageHandler(
            SkinActionChannel(surface: self), contentWorld: .page, name: SkinBridge.channel)
    }

    func installDiagnostics() {
        let controller = webView.configuration.userContentController
        let channel = SkinDiagnosticChannel(surface: self)
        controller.add(channel, contentWorld: .page, name: "skinDiagnostic")
        controller.addUserScript(WKUserScript(source: """
            (() => {
              const handler = window.webkit.messageHandlers.skinDiagnostic;
              const post = handler.postMessage.bind(handler);
              const short = value => typeof value === 'string' ? value.slice(0, 4096) : '';
              addEventListener('error', e => {
                if (e.isTrusted && e instanceof ErrorEvent)
                  post({kind:'script', detail:short(e.message), source:short(e.filename), line:e.lineno});
              });
              addEventListener('securitypolicyviolation', e => {
                if (e.isTrusted) post({kind:'policy', detail:short(e.effectiveDirective) + ' · ' + short(e.blockedURI),
                                       source:short(e.sourceFile), line:e.lineNumber});
              });
            })();
            """, injectionTime: .atDocumentStart, forMainFrameOnly: true, in: .page))
    }

    fileprivate func diagnostic(_ message: WKScriptMessage) {
        guard accepts(message), let body = message.body as? [String: Any],
              let raw = body["kind"] as? String, raw == "script" || raw == "policy" else { return }
        let location = resources.location(source: body["source"] as? String, line: body["line"] as? Int)
        onPageEvent?(.issue(.init(kind: raw == "script" ? .script : .policy,
                                  detail: String((body["detail"] as? String ?? "").prefix(4096)),
                                  path: location.path, line: location.line)))
    }

    /// Only the view's own main frame, on the entry page, in the document
    /// that committed last, while the view is still verified, may act. The
    /// fragment does not matter: changing it stays in the same document.
    static func acceptsAction(sameView: Bool, mainFrame: Bool, url: URL?, entry: URL?,
                              navigating: Bool, verified: Bool) -> Bool {
        sameView && mainFrame && verified && !navigating && matchesEntry(url, entry: entry)
    }

    private static func matchesEntry(_ url: URL?, entry: URL?) -> Bool {
        guard let entry = withoutFragment(entry) else { return false }
        return withoutFragment(url) == entry
    }

    private static func withoutFragment(_ url: URL?) -> String? {
        guard let url, var parts = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return nil }
        parts.fragment = nil
        return parts.string
    }

    private func accepts(_ message: WKScriptMessage) -> Bool {
        Self.acceptsAction(sameView: message.webView === webView, mainFrame: message.frameInfo.isMainFrame,
                                 url: message.frameInfo.request.url, entry: resources.entry,
                                 navigating: navigating, verified: isVerified)
    }

    fileprivate func receive(_ message: WKScriptMessage) -> SkinActionReceipt {
        guard accepts(message), let onAction else { return .rejected(.unavailable) }
        return onAction(message.body)
    }

    @discardableResult
    func load(entry: String, files: [String: SkinResource]) throws -> WKNavigation {
        guard let verification else { throw SkinHostError.configuration }
        try verification.get()
        let url = try resources.install(entry: entry, files: files)
        guard let navigation = webView.load(URLRequest(url: url)) else { throw SkinHostError.entry }
        return navigation
    }

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                 decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void) {
        let allowed = resources.allowsNavigation(action.request, mainFrame: action.targetFrame?.isMainFrame == true,
                                                 download: action.shouldPerformDownload)
        decisionHandler(allowed ? .allow : .cancel)
        if !allowed, isVerified {
            onPageEvent?(.issue(.init(kind: .navigation, detail: String((action.request.url?.absoluteString ?? "").prefix(4096)))))
        }
    }

    func webView(_ webView: WKWebView, decidePolicyFor response: WKNavigationResponse,
                 decisionHandler: @escaping @MainActor (WKNavigationResponsePolicy) -> Void) {
        let allowed = response.isForMainFrame && response.canShowMIMEType && response.response.mimeType == "text/html"
            && response.response.url?.absoluteString == resources.entry?.absoluteString
        decisionHandler(allowed ? .allow : .cancel)
    }

    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                 for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? { nil }

    func webView(_ webView: WKWebView, runOpenPanelWith parameters: WKOpenPanelParameters,
                 initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping @MainActor ([URL]?) -> Void) { completionHandler(nil) }

    func webView(_ webView: WKWebView, requestMediaCapturePermissionFor origin: WKSecurityOrigin,
                 initiatedByFrame frame: WKFrameInfo, type: WKMediaCaptureType,
                 decisionHandler: @escaping @MainActor (WKPermissionDecision) -> Void) { decisionHandler(.deny) }

    @available(macOS 27.0, *)
    @objc(webView:requestGeolocationPermissionForOrigin:initiatedByFrame:decisionHandler:)
    func webView(_ webView: WKWebView, requestGeolocationPermissionFor origin: WKSecurityOrigin,
                 initiatedByFrame frame: WKFrameInfo,
                 decisionHandler: @escaping @MainActor (WKPermissionDecision) -> Void) { decisionHandler(.deny) }

    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        navigating = true
    }

    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
        navigating = false
        if Self.matchesEntry(webView.url, entry: resources.entry) { onPageEvent?(.loading) }
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        if webView.url == SkinResources.probe {
            onProbeNavigation?(.success(()))
        } else if Self.matchesEntry(webView.url, entry: resources.entry) {
            onPageEvent?(.ready)
        }
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        onProbeNavigation?(.failure(.webContent))
        onPageEvent?(.terminated)
    }
    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        onProbeNavigation?(.failure(.navigation))
        onPageEvent?(.failed)
    }
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        navigating = false
        onProbeNavigation?(.failure(.navigation))
        onPageEvent?(.failed)
    }
}

@MainActor
private final class SkinDiagnosticChannel: NSObject, WKScriptMessageHandler {
    weak var surface: SkinSurface?
    init(surface: SkinSurface) { self.surface = surface }
    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        surface?.diagnostic(message)
    }
}

/// Answers the page's action calls with a receipt. Holds the surface weakly:
/// the content controller keeps its handlers for as long as the view lives.
@MainActor
private final class SkinActionChannel: NSObject, WKScriptMessageHandlerWithReply {
    weak var surface: SkinSurface?

    init(surface: SkinSurface) { self.surface = surface }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage,
                               replyHandler: @escaping @MainActor (Any?, String?) -> Void) {
        replyHandler((surface?.receive(message) ?? .rejected(.unavailable)).reply, nil)
    }
}
