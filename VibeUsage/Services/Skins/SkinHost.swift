import Observation
import WebKit

enum SkinHostError: Error, Equatable {
    case loopback, rules, proxy, configuration, peerPreference
    case navigation, webContent, engineMain, engineChild, pageEntry(String)
    case controlResource, ruleProbe, requestReceipt, connectionReceived, timeout, entry
}

@MainActor
@Observable
final class SkinHost {
    static let shared = SkinHost(store: { .default() })
    private static let deadProxy = Result { try SkinLoopbackPort(listening: false) }

    private let store: () -> WKContentRuleListStore?
    private let makeView: (WKWebViewConfiguration) -> SkinWebView
    private let deadline: Duration
    private(set) var failure: SkinHostError?
    private let surfaces = NSHashTable<SkinSurface>.weakObjects()
    @ObservationIgnored private var rules: WKContentRuleList?
    @ObservationIgnored private var first = FirstSurface.pending

    private enum FirstSurface {
        case pending, checking(Task<Void, Error>), ready(SkinSurface), claimed
    }

    init(store: @escaping () -> WKContentRuleListStore?,
         deadline: Duration = .seconds(10),
         makeView: @escaping (WKWebViewConfiguration) -> SkinWebView = { SkinWebView(frame: .zero, configuration: $0) }) {
        self.store = store
        self.deadline = deadline
        self.makeView = makeView
    }

    func preflightWhenIdle() async throws {
        if let failure { throw failure }
        switch first {
        case .pending:
            let check = Task { first = .ready(try await verifyNewSurface()) }
            first = .checking(check)
            try await check.value
        case .checking(let check):
            try await check.value
        case .ready, .claimed:
            break
        }
        if let failure { throw failure }
    }

    /// Drops the verified surface `preflightWhenIdle()` keeps for the first
    /// `prepare()`, so no view stays alive for nothing. The panel no longer
    /// preflights on its own (it prepares the selected skin's page); tests use this.
    func releaseIdleSurface() {
        if case .ready = first { first = .pending }
    }

    func prepare() async throws -> SkinSurface {
        try await preflightWhenIdle()
        if let failure { throw failure }
        if case .ready(let surface) = first {
            first = .claimed
            return surface
        }
        return try await verifyNewSurface()
    }

    private func verifyNewSurface() async throws -> SkinSurface {
        if let failure { throw failure }
        let surface: SkinSurface = try await withCheckedThrowingContinuation { reply in
            let probe = SkinProbe(deadline: deadline) { outcome in
                if let failure = self.failure { return reply.resume(throwing: failure) }
                do throws(SkinHostError) {
                    let surface = try outcome.get()
                    try surface.enableSkinContent()
                    self.surfaces.add(surface)
                    reply.resume(returning: surface)
                } catch {
                    for surface in self.surfaces.allObjects { surface.revoke(error) }
                    self.first = .claimed
                    self.failure = error
                    reply.resume(throwing: error)
                }
            }
            loadRules { [weak probe] result in
                probe?.start {
                    let rules = try result.get()
                    return try SkinSurface(proxyPort: Self.deadProxy.get().port, rules: rules, makeView: self.makeView)
                }
            }
        }
        if let failure { throw failure }
        return surface
    }

    private func loadRules(_ receive: @escaping (Result<WKContentRuleList, SkinHostError>) -> Void) {
        if let rules { return receive(.success(rules)) }
        guard let store = store() else { return receive(.failure(.rules)) }
        let patterns = ["^http:", "^https:", "^ws:", "^wss:", "^ftp:", "^file:", "^vuskin://bundle/probe/blocked\\.txt$"]
        let entries = patterns.map { ["trigger": ["url-filter": $0], "action": ["type": "block"]] }
        do {
            let json = String(decoding: try JSONEncoder().encode(entries), as: UTF8.self)
            store.compileContentRuleList(forIdentifier: "SkinOffline-v1", encodedContentRuleList: json) { list, error in
                guard let list, error == nil else { return receive(.failure(.rules)) }
                self.rules = list
                receive(.success(list))
            }
        } catch { receive(.failure(.rules)) }
    }
}

/// Each probe owns one view, one deadline and one independent loopback witness.
@MainActor
final class SkinProbe {
    private var completion: ((Result<SkinSurface, SkinHostError>) -> Void)?
    private var timer: Task<Void, Never>?
    private var observation: Task<Void, Never>?
    private var witness: SkinLoopbackPort?
    private var candidate: SkinSurface?

    init(deadline: Duration, completion: @escaping (Result<SkinSurface, SkinHostError>) -> Void) {
        self.completion = completion
        timer = Task {
            try? await Task.sleep(for: deadline)
            if !Task.isCancelled { finish(.failure(.timeout)) }
        }
    }

    func start(makeSurface: () throws -> SkinSurface) {
        guard completion != nil else { return }
        do {
            let surface = try makeSurface()
            candidate = surface
            witness = try SkinLoopbackPort(listening: true)
            surface.onProbeNavigation = { [weak self] event in
                switch event {
                case .success: self?.checkEngine()
                case .failure(let reason): self?.finish(.failure(reason))
                }
            }
            if surface.webView.load(URLRequest(url: SkinResources.probe)) == nil { finish(.failure(.navigation)) }
        } catch { finish(.failure(error as? SkinHostError ?? .configuration)) }
    }

    static let engineWorld = WKContentWorld.world(name: "SkinHost.EngineCheck")

    static let engineFrames = """
        let child = null;
        try {
          const frame = document.createElement('iframe');
          document.body.appendChild(frame);
          const win = frame.contentWindow;
          if (win && win !== window && win.parent === window &&
              win.location.href === 'about:blank' && frame.contentDocument !== null) child = win;
        } catch {} // An inaccessible child supplies no affirmative engine receipt.
        """

    private func checkEngine() {
        let script = Self.engineFrames + """

            const absent = win => win.RTCPeerConnection === undefined && win.webkitRTCPeerConnection === undefined;
            return {main: absent(window), child: !!child && absent(child)};
            """
        candidate?.webView.callAsyncJavaScript(script, arguments: [:], in: nil, in: Self.engineWorld) { [weak self] reply in
            guard let self, completion != nil else { return }
            let values = (try? reply.get()) as? [String: Bool]
            do throws(SkinHostError) { try Self.validateEngine(values ?? [:]) }
            catch { return finish(.failure(error)) }
            checkPage()
        }
    }

    static func validateEngine(_ receipts: [String: Bool]) throws(SkinHostError) {
        guard receipts["main"] == true else { throw .engineMain }
        guard receipts["child"] == true else { throw .engineChild }
    }

    static let pageEntries = ["RTCPeerConnection", "webkitRTCPeerConnection", "WebTransport",
                              "sendBeacon", "serviceWorker", "mediaDevices", "register"]

    private func checkPage() {
        guard let port = witness?.port else { return finish(.failure(.loopback)) }
        let script = """
            const receipts = {};
            for (const key of ['RTCPeerConnection', 'webkitRTCPeerConnection', 'WebTransport'])
              receipts[key] = window[key] === undefined;
            for (const key of ['sendBeacon', 'serviceWorker', 'mediaDevices'])
              receipts[key] = navigator[key] === undefined;
            receipts.register = window.ServiceWorkerContainer?.prototype.register === undefined;
            try { receipts.control = (await (await fetch('control.txt')).text()) === 'control'; }
            catch { receipts.control = false; }
            async function rejected(url, options) {
              try { await fetch(url, options); return false; }
              catch { return true; }
            }
            receipts.rule = await rejected('blocked.txt');
            receipts.request = await rejected(target, {mode: 'no-cors'});
            return receipts;
            """
        let target = "http://127.0.0.1:\(port)/probe"
        candidate?.webView.callAsyncJavaScript(script, arguments: ["target": target], in: nil, in: .page) { [weak self] reply in
            guard let self, completion != nil else { return }
            guard candidate?.servedBlockedProbe == false else { return finish(.failure(.ruleProbe)) }
            guard let values = (try? reply.get()) as? [String: Bool] else { return finish(.failure(.requestReceipt)) }
            do throws(SkinHostError) { try Self.validatePage(values) }
            catch { return finish(.failure(error)) }
            observeSilence()
        }
    }

    static func validatePage(_ receipts: [String: Bool]) throws(SkinHostError) {
        for key in pageEntries where receipts[key] != true { throw .pageEntry(key) }
        guard receipts["control"] == true else { throw .controlResource }
        guard receipts["rule"] == true else { throw .ruleProbe }
        guard receipts["request"] == true else { throw .requestReceipt }
    }

    private func observeSilence() {
        observation = Task {
            // Listening starts before navigation. Keep listening for a full second AFTER the page replied.
            try? await Task.sleep(for: .seconds(1))
            guard !Task.isCancelled, let witness, let candidate else { return }
            do {
                try witness.requireSilence()
                finish(.success(candidate))
            } catch { finish(.failure(error as? SkinHostError ?? .loopback)) }
        }
    }

    private func finish(_ outcome: Result<SkinSurface, SkinHostError>) {
        guard let completion else { return }
        self.completion = nil
        timer?.cancel()
        observation?.cancel()
        candidate?.onProbeNavigation = nil
        if case .failure = outcome {
            candidate?.webView.stopLoading()
        }
        candidate = nil
        witness = nil
        completion(outcome)
    }
}
