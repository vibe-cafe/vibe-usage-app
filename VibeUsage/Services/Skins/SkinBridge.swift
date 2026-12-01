import Foundation
import WebKit

/// The page side of the skin data interface (docs/SKIN_DATA_INTERFACE.zh-CN.md):
/// `window.vibeUsage` with the interface version, the capabilities, the latest
/// snapshot (`data`, deep-frozen, `null` until the first push) and
/// `onUpdate(callback)`, called with every full snapshot. Installed at
/// document start in the page world, before any skin script runs; the object
/// and its delivery function are non-writable and non-configurable, so a page
/// cannot redirect a push. A page can only ever lie to itself.
enum SkinBridge {
    /// Hands one `SkinInterface.json` payload (a JSON string) to the page.
    static let deliver = "window.__vibeUsageDeliver(payload);"

    @MainActor
    static func script(_ interface: SkinInterface = .current) -> WKUserScript {
        let capabilities = (try? JSONSerialization.data(withJSONObject: interface.capabilities.sorted()))
            .map { String(decoding: $0, as: UTF8.self) } ?? "[]"
        let source = """
            (() => {
              const freeze = Object.freeze, keys = Object.keys, parse = JSON.parse, later = setTimeout;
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
              });
              Object.defineProperty(window, 'vibeUsage', { value: api, enumerable: true });
              Object.defineProperty(window, '__vibeUsageDeliver', { value(payload) {
                data = deepFreeze(parse(payload).data);
                const current = listeners.slice();
                for (let i = 0; i < current.length; i++) {
                  // One failing callback neither stops the others nor the push.
                  try { current[i](data); } catch (error) { later(() => { throw error; }); }
                }
              } });
            })();
            """
        return WKUserScript(source: source, injectionTime: .atDocumentStart, forMainFrameOnly: true, in: .page)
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
