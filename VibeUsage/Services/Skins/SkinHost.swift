import WebKit

enum SkinHostError: Error, Equatable {
    case loopback, rules, proxy, configuration, peerPreference
    case navigation, webContent, engineMain, engineChild, pageEntry(String)
    case controlResource, ruleProbe, requestReceipt, connectionReceived, timeout, entry
}

/// Idle preflight and panel/preview creation share one verdict, never a website data store.
@MainActor
final class SkinHost {
    static let shared = SkinHost(store: { .default() })
    private static let deadProxy = Result { try SkinLoopbackPort(listening: false) }

    private let store: () -> WKContentRuleListStore?
    private let makeView: (WKWebViewConfiguration) -> SkinWebView
    private let deadline: Duration
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private var result: Result<WKContentRuleList, SkinHostError>?
    private var timer: Task<Void, Never>?
    private var observation: Task<Void, Never>?
    private var witness: SkinLoopbackPort?
    private var candidate: SkinSurface?

    init(store: @escaping () -> WKContentRuleListStore?,
         deadline: Duration = .seconds(10),
         makeView: @escaping (WKWebViewConfiguration) -> SkinWebView = { SkinWebView(frame: .zero, configuration: $0) }) {
        self.store = store
        self.deadline = deadline
        self.makeView = makeView
    }

    private func waitForProbe() async {
        guard result == nil else { return }
        await withCheckedContinuation { continuation in
            waiters.append(continuation)
            if waiters.count == 1 { start() }
        }
    }

    func preflightWhenIdle() async throws {
        await waitForProbe()
        _ = try result!.get()
    }

    func prepare() async throws -> SkinSurface {
        await waitForProbe()
        // finish publishes the verdict before resuming any waiter.
        let rules = try result!.get()
        do {
            let surface = try makeSurface(using: rules)
            try surface.enableSkinContent()
            return surface
        } catch {
            let reason = error as? SkinHostError ?? .configuration
            result = .failure(reason)
            throw reason
        }
    }

    private func makeSurface(using rules: WKContentRuleList) throws -> SkinSurface {
        try SkinSurface(proxyPort: Self.deadProxy.get().port, rules: rules, makeView: makeView)
    }

    private func start() {
        timer = Task {
            try? await Task.sleep(for: deadline)
            if !Task.isCancelled { finish(.failure(.timeout)) }
        }
        guard let store = store() else { return finish(.failure(.rules)) }
        let patterns = ["^http:", "^https:", "^ws:", "^wss:", "^ftp:", "^file:", "^vuskin://bundle/probe/blocked\\.txt$"]
        let rules = patterns.map { ["trigger": ["url-filter": $0], "action": ["type": "block"]] }
        do {
            let json = String(decoding: try JSONEncoder().encode(rules), as: UTF8.self)
            store.compileContentRuleList(forIdentifier: "SkinOffline-v1", encodedContentRuleList: json) { [weak self] list, error in
                guard let self, result == nil else { return }
                guard let list, error == nil else { return finish(.failure(.rules)) }
                do {
                    witness = try SkinLoopbackPort(listening: true)
                    let surface = try makeSurface(using: list)
                    candidate = surface
                    surface.onProbeNavigation = { [weak self] event in
                        switch event {
                        case .success: self?.checkEngine(rules: list)
                        case .failure(let reason): self?.finish(.failure(reason))
                        }
                    }
                    if surface.webView.load(URLRequest(url: SkinResources.probe)) == nil { finish(.failure(.navigation)) }
                } catch { finish(.failure(error as? SkinHostError ?? .configuration)) }
            }
        } catch { finish(.failure(.rules)) }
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

    private func checkEngine(rules: WKContentRuleList) {
        let script = Self.engineFrames + """

            const absent = win => win.RTCPeerConnection === undefined && win.webkitRTCPeerConnection === undefined;
            return {main: absent(window), child: !!child && absent(child)};
            """
        candidate?.webView.callAsyncJavaScript(script, arguments: [:], in: nil, in: Self.engineWorld) { [weak self] reply in
            guard let self, result == nil else { return }
            let values = (try? reply.get()) as? [String: Bool]
            do throws(SkinHostError) { try Self.validateEngine(values ?? [:]) }
            catch { return finish(.failure(error)) }
            checkPage(rules: rules)
        }
    }

    static func validateEngine(_ receipts: [String: Bool]) throws(SkinHostError) {
        guard receipts["main"] == true else { throw .engineMain }
        guard receipts["child"] == true else { throw .engineChild }
    }

    static let pageEntries = ["RTCPeerConnection", "webkitRTCPeerConnection", "WebTransport",
                              "sendBeacon", "serviceWorker", "mediaDevices", "register"]

    private func checkPage(rules: WKContentRuleList) {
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
            guard let self, result == nil else { return }
            guard candidate?.servedBlockedProbe == false else { return finish(.failure(.ruleProbe)) }
            guard let values = (try? reply.get()) as? [String: Bool] else { return finish(.failure(.requestReceipt)) }
            do throws(SkinHostError) { try Self.validatePage(values) }
            catch { return finish(.failure(error)) }
            observeSilence(rules: rules)
        }
    }

    static func validatePage(_ receipts: [String: Bool]) throws(SkinHostError) {
        for key in pageEntries where receipts[key] != true { throw .pageEntry(key) }
        guard receipts["control"] == true else { throw .controlResource }
        guard receipts["rule"] == true else { throw .ruleProbe }
        guard receipts["request"] == true else { throw .requestReceipt }
    }

    private func observeSilence(rules: WKContentRuleList) {
        observation = Task {
            // Listening starts before navigation. Keep listening for a full second AFTER the page replied.
            try? await Task.sleep(for: .seconds(1))
            guard !Task.isCancelled, let witness else { return }
            do {
                try witness.requireSilence()
                finish(.success(rules))
            } catch { finish(.failure(error as? SkinHostError ?? .loopback)) }
        }
    }

    private func finish(_ outcome: Result<WKContentRuleList, SkinHostError>) {
        guard result == nil else { return }
        result = outcome
        timer?.cancel()
        observation?.cancel()
        candidate?.onProbeNavigation = nil
        if case .failure = outcome {
            candidate?.webView.stopLoading()
        }
        candidate = nil
        witness = nil
        for waiter in waiters { waiter.resume() }
        waiters.removeAll()
    }
}
