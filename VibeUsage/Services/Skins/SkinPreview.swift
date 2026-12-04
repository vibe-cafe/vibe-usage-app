import AppKit
import Observation

/// One preview per skin. It consumes the same verified surfaces and in-memory
/// snapshot builders as the panel, without selecting a skin or opening the dashboard.
@Observable @MainActor
final class SkinPreview {
    private(set) var manifest: SkinManifest
    private(set) var surface: (any SkinPanelSurface)?
    private(set) var ready = false
    private(set) var issues: [SkinPageIssue] = []
    private(set) var height: CGFloat
    @ObservationIgnored private let panel: SkinPanel
    @ObservationIgnored private var window: SkinPreviewWindow?
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var account: UInt?
    @ObservationIgnored private var scope: String?
    @ObservationIgnored private var snapshot = SkinSnapshot()
    @ObservationIgnored private var load: Task<Void, Never>?
    @ObservationIgnored private var deadline: Task<Void, Never>?
    @ObservationIgnored private var push: Task<Void, Never>?
    @ObservationIgnored private var tick: Task<Void, Never>?

    init(skin: SkinManifest, panel: SkinPanel) {
        manifest = skin
        height = CGFloat(skin.height)
        self.panel = panel
    }

    func showWindow() {
        if window == nil {
            let preview = SkinPreviewWindow(preview: self)
            panel.appState.appearance.followSkinAppearance(on: preview.window)
            window = preview
        }
        window?.present()
    }

    func close() { panel.closePreview(manifest.id) }

    func stop() {
        discard()
        window?.dismiss()
        window = nil
    }

    private func discard() {
        generation += 1
        load?.cancel()
        load = nil
        deadline?.cancel()
        deadline = nil
        stopPushes()
        ready = false
        surface?.onPageEvent = nil
        surface?.onAction = nil
        surface?.view.removeFromSuperview()
        surface = nil
        snapshot = SkinSnapshot()
    }

    func reload() {
        discard()
        issues.removeAll()
        guard panel.host.failure == nil else { return hostFailed() }
        let token = generation
        let state = panel.appState
        account = state.usageAccount
        scope = state.skinStorageScopeKnown ? state.accountFingerprint : nil
        load = Task { [self] in
            do {
                let package = try await panel.library.load(manifest.id)
                guard generation == token, account == state.usageAccount else { return }
                let page = try await panel.host.makeSurface()
                guard generation == token, page.isVerified, account == state.usageAccount else { return }
                manifest = package.manifest
                height = CGFloat(manifest.height)
                surface = page
                state.appearance.followSkinAppearance(on: page.view)
                page.onPageEvent = { [weak self] event in
                    guard let self, self.generation == token else { return }
                    self.receive(event)
                }
                page.onAction = { [weak self] body in
                    guard let self, self.generation == token else { return .rejected(.unavailable) }
                    return self.perform(body)
                }
                armDeadline()
                try page.show(package, preview: true)
                load = nil
            } catch {
                guard generation == token else { return }
                if panel.host.failure != nil { return hostFailed() }
                fail(.init(kind: .load, detail: SkinImportError.reason(error)))
            }
        }
    }

    func accountDidChange() {
        let state = panel.appState
        if account != state.usageAccount || (scope != nil) != state.skinStorageScopeKnown { reload() }
    }

    func hostFailed() { fail(.init(kind: .load, detail: "皮肤宿主自检失败")) }

    private func fail(_ issue: SkinPageIssue) {
        discard()
        append(issue)
    }

    private func armDeadline() {
        deadline = Task { [weak self] in
            try? await Task.sleep(for: .seconds(3))
            guard !Task.isCancelled else { return }
            self?.fail(.init(kind: .timeout, detail: "3 秒内未完成加载"))
        }
    }

    private func receive(_ event: SkinPageEvent) {
        guard surface?.isVerified == true, account == panel.appState.usageAccount else { return }
        switch event {
        case .loading:
            if ready {
                ready = false
                issues.removeAll()
                stopPushes()
                armDeadline()
            }
        case .ready:
            deadline?.cancel()
            ready = true
            snapshot.stale = SkinPanel.Block.all
            deliver()
            tick?.cancel()
            tick = Task { [weak self] in
                while !Task.isCancelled {
                    try? await Task.sleep(for: .seconds(30))
                    guard !Task.isCancelled, let self else { return }
                    self.dataDidChange([.quota])
                }
            }
        case .issue(let issue): append(issue)
        case .failed: fail(.init(kind: .load, detail: "入口页面加载失败"))
        case .terminated: fail(.init(kind: .crash, detail: ""))
        }
    }

    private func append(_ issue: SkinPageIssue) {
        guard issues.last != issue else { return }
        if issues.count == 100 { issues.removeFirst() }
        issues.append(issue)
    }

    private func perform(_ body: Any) -> SkinActionReceipt {
        let state = panel.appState
        guard surface?.isVerified == true, account == state.usageAccount else { return .rejected(.unavailable) }
        if let name = (body as? [String: Any])?["name"] as? String, let known = SkinAction.Name(rawValue: name),
           known != .resizeHeight && known != .storageGet && known != .storageSet {
            append(.init(kind: .action, detail: known.rawValue))
            return .rejected(.unavailable)
        }
        switch SkinAction.parse(body) {
        case .success(.resizeHeight(let value)):
            height = max(SkinPanel.minimumHeight, value.rounded())
            return .ok
        case .success(let action):
            guard let storage = panel.storage, let scope, state.skinStorageScopeKnown else { return .rejected(.unavailable) }
            return storage.perform(action, skin: manifest.id, scope: scope)
        case .failure(let reason): return .rejected(reason)
        }
    }

    func dataDidChange(_ blocks: Set<SkinPanel.Block>) {
        snapshot.stale.formUnion(blocks)
        schedulePush()
    }

    private func schedulePush() {
        guard ready, push == nil else { return }
        push = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(250))
            guard !Task.isCancelled, let self else { return }
            self.push = nil
            self.deliver()
        }
    }

    private func deliver() {
        guard ready, let surface, surface.isVerified, account == panel.appState.usageAccount else { return }
        if let data = snapshot.payload(for: panel, preview: true, changed: { [weak self] in self?.schedulePush() }) {
            surface.deliver(data)
        }
    }

    private func stopPushes() {
        tick?.cancel()
        tick = nil
        push?.cancel()
        push = nil
    }

    var textForCopy: String { issues.map(\.copyText).joined(separator: "\n") }

    func copyIssues(to pasteboard: NSPasteboard = .general) {
        pasteboard.clearContents()
        pasteboard.setString(textForCopy, forType: .string)
    }
}
