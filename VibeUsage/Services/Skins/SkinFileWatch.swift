import CoreServices
import Foundation

/// Watch the library by path so replacing the entire slot keeps the same stream.
@MainActor
final class SkinFileWatch {
    @MainActor private final class Context {
        weak var watch: SkinFileWatch?
        let slot: String

        init(watch: SkinFileWatch, slot: String) {
            self.watch = watch
            self.slot = slot
        }

        nonisolated func affectsPackage(_ path: String, flags: FSEventStreamEventFlags) -> Bool {
            if path == slot { return true }
            // On overflow FSEvents can report only a common ancestor (even "/").
            if flags & UInt32(kFSEventStreamEventFlagMustScanSubDirs) != 0,
               path == "/" || slot.hasPrefix(path + "/") { return true }
            let package = slot + "/Package"
            if path == package { return true }
            guard path.hasPrefix(package + "/") else { return false }
            return !path.dropFirst(package.count + 1).split(separator: "/").contains {
                $0.hasPrefix(".") || $0 == "__MACOSX" || $0 == "node_modules"
            }
        }
    }

    private final class Stream {
        let ref: FSEventStreamRef

        init?(library: String, box: Context) {
            var context = FSEventStreamContext(
                version: 0, info: Unmanaged.passUnretained(box).toOpaque(),
                retain: { info in
                    _ = Unmanaged<Context>.fromOpaque(info!).retain()
                    return info
                },
                release: { Unmanaged<Context>.fromOpaque($0!).release() }, copyDescription: nil
            )
            let stream = withExtendedLifetime(box) {
                FSEventStreamCreate(nil, SkinFileWatch.callback, &context, [library] as CFArray,
                                    FSEventStreamEventId(kFSEventStreamEventIdSinceNow), 0.05,
                                    UInt32(kFSEventStreamCreateFlagFileEvents))
            }
            guard let stream else { return nil }
            FSEventStreamSetDispatchQueue(stream, .main)
            guard FSEventStreamStart(stream) else {
                FSEventStreamInvalidate(stream)
                FSEventStreamRelease(stream)
                return nil
            }
            ref = stream
        }

        deinit {
            FSEventStreamStop(ref)
            FSEventStreamInvalidate(ref)
            FSEventStreamRelease(ref)
        }
    }

    private nonisolated static let callback: FSEventStreamCallback = { _, info, count, rawPaths, flags, _ in
        guard let info else { return }
        let box = Unmanaged<Context>.fromOpaque(info).takeUnretainedValue()
        let paths = rawPaths.assumingMemoryBound(to: UnsafePointer<CChar>.self)
        for index in 0..<count {
            let path = String(cString: paths[index])
            if box.affectsPackage(path, flags: flags[index]) {
                MainActor.assumeIsolated { box.watch?.schedule() }
                return
            }
        }
    }

    private let changed: @MainActor () -> Void
    private var stream: Stream?
    private var pending: Task<Void, Never>?

    init(slot: URL, changed: @escaping @MainActor () -> Void) {
        self.changed = changed
        // Resolve the library once. FSEvents reports physical paths; never resolve a
        // slot or a package entry through a symlink supplied by an editor.
        guard let root = realpath(slot.deletingLastPathComponent().path, nil) else { return }
        defer { free(root) }
        let library = String(cString: root)
        stream = Stream(library: library, box: Context(watch: self, slot: library + "/" + slot.lastPathComponent))
    }

    private func schedule() {
        guard stream != nil else { return }
        pending?.cancel()
        pending = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(250))
            guard !Task.isCancelled else { return }
            self?.changed()
        }
    }

    func stop() {
        pending?.cancel()
        pending = nil
        stream = nil
    }
}
