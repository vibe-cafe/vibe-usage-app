import Darwin
import Foundation

/// The library root watches only its slot, the slot only Package. Within
/// Package, directories report new names and files report in-place writes.
/// Reconcile by inode after renames, keeping unchanged descriptors alive.
@MainActor
final class SkinFileWatch {
    private final class Node {
        let source: any DispatchSourceFileSystemObject
        let info: stat
        init(_ fd: Int32, info: stat) {
            self.info = info
            source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd, eventMask: [.write, .rename, .delete],
                                                                queue: .main)
            source.setCancelHandler { close(fd) }
        }
        deinit { source.cancel() }
    }

    /// A package holds at most 200 files; anything past this goes unwatched.
    static let maxNodes = 128
    private let slot: URL
    private let changed: @MainActor () -> Void
    /// Keys are relative to the library root, which has key "".
    private var nodes: [String: Node] = [:]
    private var pending: Task<Void, Never>?

    init(slot: URL, changed: @escaping @MainActor () -> Void) {
        self.slot = slot
        self.changed = changed
        _ = reconcile()
    }

    /// Use directory-relative descriptors throughout. Never follow a
    /// symlink introduced by an editor, even between inspection and open.
    private func reconcile() -> Bool {
        var next: [String: Node] = [:]
        var replaced = false
        func visit(_ path: String, name: String, parent: Int32) {
            // One descriptor per entry: stay well under the process's open-file limit.
            guard next.count < Self.maxNodes else { return }
            var info = stat()
            guard fstatat(parent, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else { return }
            let type = info.st_mode & S_IFMT
            guard type == S_IFREG || type == S_IFDIR else { return }
            let node: Node
            if let old = nodes[path], old.info.st_dev == info.st_dev, old.info.st_ino == info.st_ino {
                node = old
            } else {
                let fd = openat(parent, name, O_EVTONLY | O_NOFOLLOW | O_CLOEXEC)
                guard fd >= 0 else { return }
                guard fstat(fd, &info) == 0 else { close(fd); return }
                node = Node(fd, info: info)
                node.source.setEventHandler { [weak self] in
                    guard let self else { return }
                    MainActor.assumeIsolated {
                        guard let node = self.nodes[path], node.source.handle == fd else { return }
                        // A sibling slot changing affects neither this view nor its timer.
                        if node.info.st_mode & S_IFMT == S_IFDIR {
                            let changed = self.reconcile()
                            if changed || path.contains("/") { self.schedule() }
                        } else { self.schedule() }
                    }
                }
                node.source.resume()
                replaced = true
            }
            next[path] = node
            guard node.info.st_mode & S_IFMT == S_IFDIR else { return }
            let fd = node.source.handle
            if path.isEmpty {
                visit(slot.lastPathComponent, name: slot.lastPathComponent, parent: fd)
            } else if path == slot.lastPathComponent {
                visit(path + "/Package", name: "Package", parent: fd)
            } else {
                let reader = openat(fd, ".", O_RDONLY | O_DIRECTORY | O_CLOEXEC)
                guard reader >= 0 else { return }
                guard let dir = fdopendir(reader) else { close(reader); return }
                defer { closedir(dir) }
                while let entry = readdir(dir) {
                    // Copy the record first: the closure must not capture the pointer.
                    let record = entry.pointee
                    let length = Int(record.d_namlen)
                    let name = withUnsafeBytes(of: record.d_name) {
                        String(decoding: $0.prefix(length), as: UTF8.self)
                    }
                    if !name.hasPrefix("."), name != "__MACOSX", name != "node_modules" {
                        visit(path + "/" + name, name: name, parent: fd)
                    }
                }
            }
        }
        visit("", name: slot.deletingLastPathComponent().path, parent: AT_FDCWD)
        let changed = replaced || next.count != nodes.count
        nodes = next
        return changed
    }

    private func schedule() {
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
        nodes.removeAll()
    }
}
