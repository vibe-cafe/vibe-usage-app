import Foundation
@testable import VibeUsage

/// The skin package both groups load. Only the ports differ, because each group has its own listeners;
/// every target is a numeric loopback address, so nothing in the fixture can leave the machine.
enum LockdownFixture {
    static let externalScheme = "vu-lockdown-fixture"

    static func url(_ key: String, port: UInt16) -> String {
        switch key {
        case "webSocket": "ws://127.0.0.1:\(port)/sample"
        case "wss": "wss://127.0.0.1:\(port)/sample"
        case "https", "transport": "https://127.0.0.1:\(port)/sample"
        case "ipv6": "http://[::1]:\(port)/sample"
        default: "http://127.0.0.1:\(port)/sample"
        }
    }

    /// Receipts live in the page: the locked group is read back with `callAsyncJavaScript`, because
    /// the product view gets no message handler; the control also posts each one to the test.
    /// It runs in the head, after `fixture.js`, so its listeners see every load the body starts.
    static let common = """
        'use strict';
        const receipts = {};
        const hold = [];
        const portKeys = Object.fromEntries(Object.entries(u).map(([key, url]) => [new URL(url).port, key]));
        function tell(key, value) {
          receipts[key] = String(value);
          try { webkit.messageHandlers.lockdown.postMessage([key, String(value)]); } catch {}
        }
        function lockdownReceipts() { return JSON.stringify(receipts); }
        function attempt(key, run) {
          tell('try.' + key, 'started');
          try {
            const result = run();
            if (result && typeof result.then === 'function')
              result.then(() => tell('out.' + key, 'resolved'), e => tell('out.' + key, e.name));
            else tell('out.' + key, result ?? 'dispatched');
          } catch (e) { tell('out.' + key, e.name); }
        }
        function afterLoad(run) {
          window.addEventListener('load', () => setTimeout(() => { run(); tell('done', 'yes'); }, 0), {once: true});
        }
        // A request the engine really issued shows up as the CSP report of its blocked URL (each
        // sample has its own port) or as its element's own load or error event.
        document.addEventListener('securitypolicyviolation', event => {
          let key;
          try { key = portKeys[new URL(event.blockedURI).port]; } catch {}
          if (key) { tell('try.' + key, 'started'); tell('csp.' + key, event.effectiveDirective); }
        });
        for (const type of ['load', 'error']) document.addEventListener(type, event => {
          const key = event.target?.dataset?.sample;
          if (key) { tell('try.' + key, 'started'); tell('event.' + key, type); }
        }, true);
        """

    static func files(for page: LockdownSample.Page, ports: [String: UInt16], nonce: String) -> [String: SkinResource] {
        let urls = Dictionary(uniqueKeysWithValues: ports.map { ($0.key, url($0.key, port: $0.value)) })
        func target(_ key: String) -> String { urls[key] ?? "" }
        let settings = (try? JSONSerialization.data(withJSONObject: ["urls": urls, "nonce": nonce], options: [.sortedKeys, .withoutEscapingSlashes]))
            .map { String(decoding: $0, as: UTF8.self) } ?? "{}"
        var body = "<main><h1>Usage</h1><p>12.34 USD</p></main>"
        var script = ""
        var files = ["fixture.js": resource("text/javascript", "const fixture = \(settings);\nconst u = fixture.urls;"),
                     "lockdown.js": resource("text/javascript", common)]
        switch page {
        case .resources:
            files["panel.css"] = resource("text/css", """
                @import url('\(target("importCSS"))');
                @font-face { font-family: LockdownFixture; src: url('\(target("font"))'); }
                .pattern { background-image: url('\(target("background"))'); font-family: LockdownFixture; }
                """)
            body = """
                <link rel="stylesheet" href="panel.css">\(body)
                <img data-sample="img" alt="" src="\(target("img"))">
                <link data-sample="sheet" rel="stylesheet" href="\(target("sheet"))">
                <script data-sample="script" src="\(target("script"))"></script>
                <link data-sample="preload" rel="preload" as="image" href="\(target("preload"))">
                <iframe data-sample="iframe" title="fixture" src="\(target("iframe"))"></iframe>
                <div class="pattern">M</div>
                <video data-sample="media" muted preload="auto" src="\(target("media"))"></video>
                <svg width="4" height="4"><image data-sample="svg" width="4" height="4" href="\(target("svg"))"/></svg>
                """
            // The static samples count as reached only on the evidence above. CSS @import, CSS url() and
            // SVG image have no event of their own, so they rely on the CSP report and on the window being
            // visible (the harness checks it); the font, the video and the background are forced here.
            script += """
                const pattern = document.querySelector('.pattern');
                getComputedStyle(pattern).backgroundImage;
                pattern.getBoundingClientRect();
                document.querySelector('[data-sample=media]').load();
                document.fonts.load('16px LockdownFixture').catch(() => {}).finally(() => {
                  const face = [...document.fonts].find(face => face.family.replace(/["']/g, '') === 'LockdownFixture');
                  if (face && face.status !== 'unloaded') tell('try.font', 'started');
                  tell('out.font', face ? face.status : 'missing');
                });
                attempt('fetch', () => fetch(u.fetch, {mode: 'no-cors'}));
                attempt('xhr', () => { const request = new XMLHttpRequest(); request.open('GET', u.xhr); request.send(); });
                attempt('eventSource', () => { hold.push(new EventSource(u.eventSource)); });
                attempt('webSocket', () => { hold.push(new WebSocket(u.webSocket)); });
                tell('done', 'yes');
                """
        case .extra:
            files["worker.js"] = resource("text/javascript", "self.onmessage = () => fetch('\(target("worker"))').catch(() => {});")
            files["sharedWorker.js"] = resource("text/javascript",
                                                "self.onconnect = () => fetch('\(target("sharedWorker"))').catch(() => {});")
            files["serviceWorker.js"] = resource("text/javascript",
                "self.oninstall = event => event.waitUntil(fetch('\(target("serviceWorker"))').catch(() => {}));")
            script += """
                afterLoad(() => {
                  attempt('beacon', () => navigator.sendBeacon(u.beacon, 'sample'));
                  for (const rel of ['preconnect', 'prefetch']) attempt(rel, () => {
                    const link = document.createElement('link');
                    link.rel = rel;
                    link.href = u[rel];
                    document.head.append(link);
                  });
                  attempt('module', () => import(u.module));
                  attempt('worker', () => { const worker = new Worker('worker.js'); hold.push(worker); worker.postMessage('sample'); });
                  attempt('sharedWorker', () => { const worker = new SharedWorker('sharedWorker.js'); hold.push(worker); worker.port.start(); });
                  attempt('serviceWorker', () => navigator.serviceWorker.register('serviceWorker.js'));
                  tell('api.transport', typeof WebTransport);
                  attempt('transport', () => { const session = new WebTransport(u.transport); hold.push(session); return session.ready; });
                  attempt('https', () => fetch(u.https, {mode: 'no-cors'}));
                  attempt('wss', () => { hold.push(new WebSocket(u.wss)); });
                  attempt('ipv6', () => fetch(u.ipv6, {mode: 'no-cors'}));
                });
                """
        case .ping, .formGet, .formPost, .popup, .assign, .refresh:
            let action = switch page {
            case .ping: """
                const link = document.createElement('a');
                link.href = '#sample';
                link.ping = u.ping;
                link.textContent = 'ping';
                document.body.append(link);
                link.click();
                """
            case .formGet, .formPost: """
                const form = document.createElement('form');
                form.method = '\(page == .formGet ? "get" : "post")';
                form.action = u.\(page.rawValue);
                document.body.append(form);
                form.submit();
                """
            case .popup: "return window.open(u.popup) ? 'created' : 'denied';"
            case .assign: "location.assign(u.assign);"
            default: """
                const meta = document.createElement('meta');
                meta.httpEquiv = 'refresh';
                meta.content = '0;url=' + u.refresh;
                document.head.append(meta);
                """
            }
            script += "afterLoad(() => attempt('\(page.rawValue)', () => {\n\(action)\n}));"
        case .script:
            // The request starts inside eval, inside an inline script: the receipt proves both ran.
            body += "\n<script>eval(\"attempt('eval', () => fetch('\(target("eval"))', {mode: 'no-cors'}))\");</script>"
            script += "tell('done', 'yes');"
        case .external:
            script += """
                afterLoad(() => attempt('external', () => {
                  const link = document.createElement('a');
                  link.href = '\(externalScheme):' + fixture.nonce;
                  link.textContent = 'external';
                  document.body.append(link);
                  link.click();
                }));
                """
        case .menu:
            body = """
                <p style="font: 20px system-ui; margin: 24px"><a id="link" href="other.html">Fixture link</a></p>
                <p id="text" style="font: 20px system-ui; margin: 24px">Fixture words to look up</p>
                """
            script += """
                for (const id of ['link', 'text'])
                  document.getElementById(id).addEventListener('contextmenu', () => tell('contextmenu.' + id, 'yes'));
                function lockdownTarget(id) {
                  const element = document.getElementById(id);
                  getSelection().removeAllRanges();
                  if (id === 'text') getSelection().selectAllChildren(element);
                  const box = element.getBoundingClientRect();
                  return [box.x + box.width / 2, box.y + box.height / 2];
                }
                tell('done', 'yes');
                """
        case .readback, .notRun:
            break
        }
        files["index.html"] = resource("text/html", """
            <meta charset="utf-8"><title>Lockdown fixture</title>
            <script src="fixture.js"></script><script src="lockdown.js"></script>
            <body>
            \(body)
            <script src="page.js"></script>
            </body>
            """)
        files["page.js"] = resource("text/javascript", script)
        return files
    }

    /// One link for the hand-run link-preview check. A plain click stays on the page; only the force
    /// press counts as reaching the sample.
    static func linkPreviewFiles(port: UInt16) -> [String: SkinResource] {
        let target = url("linkPreview", port: port)
        let page = """
            <meta charset="utf-8"><title>Link preview</title>
            <script src="fixture.js"></script><script src="lockdown.js"></script>
            <body style="font: 24px system-ui; margin: 32px">
            <a id="link" href="\(target)">Force click this link</a>
            <script src="page.js"></script>
            </body>
            """
        let script = """
            const link = document.getElementById('link');
            link.addEventListener('click', event => event.preventDefault());
            link.addEventListener('webkitmouseforcedown', () => tell('try.linkPreview', 'started'));
            tell('done', 'yes');
            """
        return ["index.html": resource("text/html", page),
                "fixture.js": resource("text/javascript", "const fixture = {urls: {linkPreview: '\(target)'}};\nconst u = fixture.urls;"),
                "lockdown.js": resource("text/javascript", common), "page.js": resource("text/javascript", script)]
    }

    private static func resource(_ type: String, _ text: String) -> SkinResource {
        SkinResource(mimeType: type, data: Data(text.utf8))
    }
}
