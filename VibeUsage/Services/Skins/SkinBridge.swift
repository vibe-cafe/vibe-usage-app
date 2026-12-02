import Foundation
import WebKit

/// The page side of the skin data interface (docs/SKIN_DATA_INTERFACE.zh-CN.md):
/// `window.vibeUsage` with the interface version, the capabilities, the latest
/// snapshot (`data`, deep-frozen, `null` until the first push),
/// `onUpdate(callback)`, called with every full snapshot, and
/// `action(name, args)`, which posts `{name, args}` to the `channel` message
/// handler and resolves to the app's frozen receipt. While update callbacks
/// run, an action that reaches outside the panel is refused here without
/// asking the app (#194). `storage.get(key)` / `storage.set(key, value)`
/// (#196) post the actions `storage.get` / `storage.set` on the same channel,
/// `set` with `JSON.stringify(value)`; `get` resolves to `{ok: true, value}`,
/// `null` for a missing key. Installed at document start in the page world,
/// before any skin script runs; the object and its delivery function are
/// non-writable and non-configurable, so a page cannot redirect a push. A
/// page can only ever lie to itself: the app checks every action again.
enum SkinBridge {
    /// Hands one `SkinInterface.json` payload (a JSON string) to the page.
    static let deliver = "window.__vibeUsageDeliver(payload);"
    /// The action message handler (`WKScriptMessageHandlerWithReply`, page world).
    static let channel = "vibeUsageAction"

    @MainActor
    static func script(_ interface: SkinInterface = .current, preview: Bool = false) -> WKUserScript {
        let capabilities = json(interface.capabilities.sorted())
        let outside = json(preview ? [] : SkinAction.Name.allCases.filter(\.reachesOutside).map(\.rawValue))
        let source = """
            (() => {
              const freeze = Object.freeze, keys = Object.keys, parse = JSON.parse, stringify = JSON.stringify;
              const later = setTimeout;
              const handlers = window.webkit && window.webkit.messageHandlers;
              const channel = handlers && handlers.\(channel);
              const post = channel && channel.postMessage.bind(channel);
              const outside = freeze(\(outside));
              let updating = 0;
              const receipt = reply => freeze(reply && reply.ok === true ? {ok: true}
                : {ok: false, reason: reply && typeof reply.reason === 'string' ? reply.reason : 'unavailable'});
              const refused = reason => Promise.resolve(receipt({ok: false, reason}));
              // The app's raw reply; never rejects.
              const send = (name, args) => {
                if (!post) return Promise.resolve({ok: false, reason: 'unavailable'});
                try { return post({name, args}).then(reply => reply, () => null); }
                catch { return Promise.resolve({ok: false, reason: 'invalidArgs'}); } // Not something a message can carry.
              };
              const decode = text => { try { return parse(text); } catch { return null; } };
              const storage = freeze({
                get(key) {
                  return send('storage.get', {key}).then(reply => reply && reply.ok === true
                    ? freeze({ok: true, value: typeof reply.value === 'string' ? decode(reply.value) : null})
                    : receipt(reply));
                },
                set(key, value) {
                  let json;
                  try { json = stringify(value); } catch { return refused('invalidArgs'); } // A cycle, a BigInt.
                  if (typeof json !== 'string') return refused('invalidArgs'); // undefined, a function.
                  return send('storage.set', {key, value: json}).then(receipt);
                },
              });
              const deepFreeze = value => {
                if (value !== null && typeof value === 'object') {
                  const names = keys(value);
                  for (let i = 0; i < names.length; i++) deepFreeze(value[names[i]]);
                  freeze(value);
                }
                return value;
              };
              let data = null;
              const listeners = [];
              const api = freeze({
                interfaceVersion: \(interface.version),
                capabilities: freeze(\(capabilities)),
                get data() { return data; },
                onUpdate(callback) { if (typeof callback === 'function') listeners.push(callback); },
                action(name, args) {
                  if (updating > 0) {
                    for (let i = 0; i < outside.length; i++) if (outside[i] === name) return refused('needsUserActivation');
                  }
                  return send(name, args === undefined ? null : args).then(receipt);
                },
                storage,
              });
              Object.defineProperty(window, 'vibeUsage', { value: api, enumerable: true });
              Object.defineProperty(window, '__vibeUsageDeliver', { value(payload) {
                data = deepFreeze(parse(payload).data);
                const current = listeners.slice();
                updating += 1;
                try {
                  for (let i = 0; i < current.length; i++) {
                    // One failing callback neither stops the others nor the push.
                    try { current[i](data); } catch (error) { later(() => { throw error; }); }
                  }
                } finally { updating -= 1; }
              } });
            })();
            """
        return WKUserScript(source: source, injectionTime: .atDocumentStart, forMainFrameOnly: true, in: .page)
    }

    private static func json(_ strings: [String]) -> String {
        (try? JSONSerialization.data(withJSONObject: strings)).map { String(decoding: $0, as: UTF8.self) } ?? "[]"
    }

    /// The package's files with the types the scheme handler serves them as.
    static func resources(_ files: [String: Data]) -> [String: SkinResource] {
        Dictionary(uniqueKeysWithValues: files.map { path, data in
            (path, SkinResource(mimeType: mimeType(path), data: data))
        })
    }

    static func mimeType(_ path: String) -> String {
        switch (path as NSString).pathExtension.lowercased() {
        case "html": "text/html"
        case "css": "text/css"
        case "js", "mjs": "text/javascript"
        case "json": "application/json"
        case "svg": "image/svg+xml"
        case "png": "image/png"
        case "jpg", "jpeg": "image/jpeg"
        case "webp": "image/webp"
        case "gif": "image/gif"
        case "woff": "font/woff"
        case "woff2": "font/woff2"
        case "ttf": "font/ttf"
        case "otf": "font/otf"
        case "md": "text/markdown"
        default: "text/plain"
        }
    }
}
