import SwiftUI

@MainActor
final class SkinPreviewWindow: NSObject, NSWindowDelegate {
    let window: NSWindow
    private let preview: SkinPreview
    private var registered = false

    init(preview: SkinPreview) {
        self.preview = preview
        window = NSWindow(contentRect: .zero, styleMask: [.titled, .closable, .miniaturizable, .resizable],
                          backing: .buffered, defer: false)
        super.init()
        let host = NSHostingController(rootView: SkinPreviewView(preview: preview))
        host.sizingOptions = []
        window.contentViewController = host
        window.isReleasedWhenClosed = false
        window.delegate = self
        updateSize()
        window.center()
    }

    private func updateSize() {
        let size = withObservationTracking {
            window.title = preview.manifest.name + " — 预览"
            return CGSize(width: CGFloat(preview.manifest.width),
                          height: preview.height + SkinPreviewView.issueHeight(preview.issues.count))
        } onChange: { [weak self] in
            Task { @MainActor in self?.updateSize() }
        }
        let screen = window.screen ?? NSScreen.main
        let maxSize = screen.map { window.contentRect(forFrameRect: $0.visibleFrame).size } ?? size
        let oldTop = window.frame.maxY
        window.setContentSize(CGSize(width: min(size.width, maxSize.width), height: min(size.height, maxSize.height)))
        if window.isVisible {
            let y = max(screen?.visibleFrame.minY ?? 0, oldTop - window.frame.height)
            window.setFrameOrigin(NSPoint(x: window.frame.minX, y: y))
        }
    }

    func present() {
        registered = true
        ActivationCoordinator.shared.windowDidOpen(.preview(preview.manifest.id))
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
    }

    func dismiss() {
        window.delegate = nil
        if registered {
            registered = false
            ActivationCoordinator.shared.windowDidClose(.preview(preview.manifest.id))
            window.close()
        }
        window.contentViewController = nil
    }

    func windowWillClose(_ notification: Notification) {
        registered = false
        ActivationCoordinator.shared.windowDidClose(.preview(preview.manifest.id))
        preview.close()
    }
}

struct SkinPreviewView: View {
    let preview: SkinPreview

    static func issueHeight(_ count: Int) -> CGFloat { count == 0 ? 0 : 42 + CGFloat(min(count, 3)) * 54 }

    var body: some View {
        VStack(spacing: 0) {
            ZStack {
                Color(nsColor: .windowBackgroundColor)
                if let page = preview.surface {
                    SkinWebViewHost(view: page.view)
                        .id(ObjectIdentifier(page))
                        .opacity(preview.ready ? 1 : 0)
                        .allowsHitTesting(preview.ready)
                }
            }
            if !preview.issues.isEmpty {
                VStack(spacing: 0) {
                    Divider()
                    HStack {
                        Text("报错").font(.headline)
                        Spacer()
                        Button("复制报错") { preview.copyIssues() }.controlSize(.small)
                    }
                    .padding(.horizontal, 14)
                    .frame(height: 36)
                    ScrollView {
                        VStack(alignment: .leading, spacing: 10) {
                            ForEach(Array(preview.issues.enumerated()), id: \.offset) { _, issue in
                                HStack(alignment: .top, spacing: 8) {
                                    Image(systemName: "exclamationmark.triangle").foregroundStyle(.orange)
                                    VStack(alignment: .leading, spacing: 3) {
                                        Text([issue.kind.rawValue, issue.location ?? (issue.kind == .script ? "位置未知" : nil)]
                                            .compactMap { $0 }.joined(separator: "　"))
                                            .font(.callout.weight(.medium))
                                        if !issue.detail.isEmpty {
                                            Text(issue.detail).font(.caption).foregroundStyle(.secondary)
                                                .fixedSize(horizontal: false, vertical: true)
                                        }
                                    }
                                }
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 14)
                        .padding(.bottom, 8)
                    }
                }
                .frame(height: Self.issueHeight(preview.issues.count))
                .background(.bar)
            }
        }
    }
}
