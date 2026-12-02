import CryptoKit
import Darwin
import Foundation

struct SkinInterface {
    let version: Int
    let capabilities: Set<String>

    /// What this app offers: the one source for checking a manifest's
    /// `interfaceVersion` / `requires` and for what a page is told
    /// (`json(_:)`). v1's capabilities are the snapshot's field groups and
    /// the names of the actions that have shipped (`SkinAction.Name`, the
    /// small store as `storage`).
    static let current = SkinInterface(
        version: 1,
        capabilities: Set(["meta", "app", "account", "sync", "usage", "activity", "quota"]
            + SkinAction.Name.allCases.map(\.capability))
    )
}

struct SkinManifest: Codable, Equatable {
    let id: String
    let name: String
    let author: String
    let version: String
    let interfaceVersion: Int
    let requires: [String]?
    fileprivate(set) var entry: String
    let width: Int
    let height: Int
}

enum SkinImportError: Error, Equatable, LocalizedError {
    case missingManifest, invalidManifest, missingEntry(String)
    case tooLarge, tooManyFiles, unsupportedVersion(Int), missingCapability(String)
    case invalidPath(String), duplicatePath(String), unsupportedFile(String)
    case invalidZip, zipTooLarge, zipTooManyEntries, reservedID, idMismatch

    var errorDescription: String? {
        switch self {
        case .missingManifest: "缺少 manifest.json"
        case .invalidManifest: "manifest.json 格式无效"
        case .missingEntry(let path): "缺少入口页面 " + path
        case .tooLarge: "皮肤超过 5 MB"
        case .tooManyFiles: "皮肤超过 200 个文件"
        case .unsupportedVersion(let version): "需要更新的 App（接口版本 \(version)）"
        case .missingCapability(let name): "缺少能力 " + name
        case .invalidPath(let path): "无效的皮肤路径 " + path
        case .duplicatePath(let path): "重复的皮肤路径 " + path
        case .unsupportedFile(let path): "不支持的文件类型 " + path
        case .invalidZip: "zip 格式无效或不受支持"
        case .zipTooLarge: "zip 超过 20 MB"
        case .zipTooManyEntries: "zip 超过 2000 个条目"
        case .reservedID: "内置皮肤不能被替换或删除"
        case .idMismatch: "清单 id 与已安装皮肤不符"
        }
    }

    /// One line for any failure to read a skin: the reason when it is ours.
    static func reason(_ error: any Error) -> String {
        (error as? SkinImportError)?.errorDescription ?? "包有问题"
    }
}

/// The host receives only these owned bytes, never a URL to editable files.
struct SkinPackage {
    let manifest: SkinManifest
    let files: [String: Data]
    /// A folder also held entries outside `files` and the digest (Finder's `.DS_Store` aside).
    let hasIgnoredEntries: Bool

    fileprivate init(files: [String: Data], interface: SkinInterface, hasIgnoredEntries: Bool = false) throws {
        guard let json = files["manifest.json"] else { throw SkinImportError.missingManifest }
        guard var manifest = try? JSONDecoder().decode(SkinManifest.self, from: json),
              [manifest.id, manifest.name, manifest.author, manifest.version].allSatisfy({ !$0.isEmpty }),
              manifest.interfaceVersion > 0, (320...720).contains(manifest.width), manifest.height > 0
        else { throw SkinImportError.invalidManifest }
        guard manifest.interfaceVersion <= interface.version else {
            throw SkinImportError.unsupportedVersion(manifest.interfaceVersion)
        }
        for capability in manifest.requires ?? [] where !interface.capabilities.contains(capability) {
            throw SkinImportError.missingCapability(capability)
        }
        manifest.entry = try SkinFiles.path(manifest.entry)
        guard files[manifest.entry] != nil else { throw SkinImportError.missingEntry(manifest.entry) }
        guard (manifest.entry as NSString).pathExtension.lowercased() == "html" else {
            throw SkinImportError.unsupportedFile(manifest.entry)
        }
        self.manifest = manifest
        self.files = files
        self.hasIgnoredEntries = hasIgnoredEntries
    }

    var digest: Data {
        var hash = SHA256()
        for (path, content) in files.sorted(by: { $0.key < $1.key }) {
            // A NUL cannot occur in a path. The fixed-width size frames the file bytes.
            hash.update(data: Data(path.precomposedStringWithCanonicalMapping.utf8))
            hash.update(data: [UInt8(0)])
            withUnsafeBytes(of: UInt64(content.count).bigEndian) { hash.update(bufferPointer: $0) }
            hash.update(data: content)
        }
        return Data(hash.finalize())
    }

    func withNewID(nameSuffix: String = "", interface: SkinInterface) throws -> SkinPackage {
        guard let data = files["manifest.json"],
              var json = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw SkinImportError.invalidManifest
        }
        json["id"] = UUID().uuidString.lowercased()
        if !nameSuffix.isEmpty { json["name"] = manifest.name + nameSuffix }
        var copy = files
        copy["manifest.json"] = try JSONSerialization.data(
            withJSONObject: json, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        )
        guard copy.values.reduce(0, { $0 + $1.count }) <= SkinFiles.maxBytes else { throw SkinImportError.tooLarge }
        return try SkinPackage(files: copy, interface: interface)
    }

    static func read(_ source: URL, interface: SkinInterface, folderOnly: Bool = false) throws -> SkinPackage {
        guard source.isFileURL else { throw SkinImportError.invalidPath(source.absoluteString) }
        let handle = try openSkinFile(source.path, directory: AT_FDCWD)
        switch try skinFileType(handle) {
        case S_IFDIR:
            return try readFolder(handle, interface: interface)
        case S_IFREG where !folderOnly && source.pathExtension.lowercased() == "zip":
            var tree = try SkinZip.read(handle)
            tree.removeZipWrapper()
            return try SkinPackage(files: tree.files, interface: interface)
        default:
            throw SkinImportError.unsupportedFile(source.lastPathComponent)
        }
    }

    static func readInstalled(in slot: URL, interface: SkinInterface) throws -> SkinPackage {
        let parent = try openSkinFile(slot.path, directory: AT_FDCWD)
        let folder = try withExtendedLifetime(parent) {
            try openSkinFile("Package", directory: parent.fileDescriptor)
        }
        return try readFolder(folder, interface: interface)
    }

    private static func readFolder(_ folder: FileHandle, interface: SkinInterface) throws -> SkinPackage {
        var tree = SkinFiles()
        try tree.readDirectory(folder, prefix: "")
        return try SkinPackage(files: tree.files, interface: interface, hasIgnoredEntries: tree.hasIgnoredEntries)
    }
}

private func openSkinFile(_ path: String, directory: Int32) throws -> FileHandle {
    let fd = openat(directory, path, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
    guard fd >= 0 else {
        if errno == ELOOP { throw SkinImportError.unsupportedFile(path) }
        throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }
    return FileHandle(fileDescriptor: fd, closeOnDealloc: true)
}

private func skinFileType(_ file: FileHandle) throws -> mode_t {
    var info = stat()
    guard fstat(file.fileDescriptor, &info) == 0 else { throw POSIXError(.EIO) }
    return info.st_mode & S_IFMT
}

/// Folder imports, installed loads and ZIP entries use the same namespace and limits.
struct SkinFiles {
    static let maxBytes = 5 * 1024 * 1024
    private static let allowedExtensions: Set<String> = [
        "html", "css", "js", "mjs", "json", "svg", "png", "jpg", "jpeg", "webp", "gif", "woff", "woff2", "ttf", "otf", "txt", "md",
    ]
    private(set) var files: [String: Data] = [:]
    /// Whether skipped entries exist that the digest does not cover.
    private(set) var hasIgnoredEntries = false
    private struct Node {
        let path: String
        let directory: Bool
        let explicit: Bool
    }
    private var nodes: [String: Node] = [:]
    private var roots = Set<String>()
    private var byteCount = 0

    static func path(_ raw: String) throws -> String {
        let bytes = raw.utf8
        guard !bytes.isEmpty, bytes.first != UInt8(ascii: "/"), !bytes.contains(UInt8(ascii: "\\")), !bytes.contains(0),
              !(raw.prefix(1).allSatisfy(\.isLetter) && raw.dropFirst().hasPrefix(":/"))
        else { throw SkinImportError.invalidPath(raw) }
        var parts: [String] = []
        for component in bytes.split(separator: UInt8(ascii: "/")) {
            let part = String(decoding: component, as: UTF8.self).precomposedStringWithCanonicalMapping
            switch part {
            case ".": continue
            case "..":
                guard parts.popLast() != nil else { throw SkinImportError.invalidPath(raw) }
            default: parts.append(part)
            }
        }
        return parts.joined(separator: "/")
    }

    private static func ignoresComponent(_ name: String) -> Bool {
        name == "__MACOSX" || name.utf8.first == UInt8(ascii: ".")
    }

    /// Dot-prefixed and `__MACOSX` entries are ignored with their subtrees before any type check.
    static func isIgnored(_ raw: String) throws -> Bool {
        try path(raw).utf8.split(separator: UInt8(ascii: "/")).contains {
            ignoresComponent(String(decoding: $0, as: UTF8.self))
        }
    }

    /// Filters ignored entries before recording paths and counting files.
    mutating func register(_ raw: String, directory: Bool) throws -> String? {
        let path = try Self.path(raw)
        let parts = path.utf8.split(separator: UInt8(ascii: "/")).map { String(decoding: $0, as: UTF8.self) }
        if parts.contains(where: Self.ignoresComponent) { return nil }
        guard let first = parts.first else {
            if directory { return nil }
            throw SkinImportError.invalidPath(raw)
        }
        let pathExtension = (path as NSString).pathExtension.lowercased()
        if !directory && pathExtension.isEmpty {
            hasIgnoredEntries = true
            return nil
        }
        guard path.utf8.count < PATH_MAX else { throw SkinImportError.invalidPath(raw) }
        roots.insert(first)
        var prefix = ""
        for (i, part) in parts.enumerated() {
            prefix += (i == 0 ? "" : "/") + part
            let key = prefix.folding(options: .caseInsensitive, locale: Locale(identifier: "en_US_POSIX"))
            let last = i == parts.count - 1
            let isDirectory = !last || directory
            if let node = nodes[key] {
                guard node.path == prefix, node.directory && isDirectory, !(last && node.explicit)
                else { throw SkinImportError.duplicatePath(prefix) }
                if !last { continue }
            }
            nodes[key] = Node(path: prefix, directory: isDirectory, explicit: last)
        }
        if !directory {
            guard files.count < 200 else { throw SkinImportError.tooManyFiles }
            guard Self.allowedExtensions.contains(pathExtension) else {
                throw SkinImportError.unsupportedFile(path)
            }
        }
        return path
    }

    mutating func add(_ path: String, read: (Int) throws -> Data) throws {
        let data = try read(Self.maxBytes - byteCount)
        byteCount += data.count
        files[path] = data
    }

    mutating func removeZipWrapper() {
        guard files["manifest.json"] == nil, roots.count == 1, let root = roots.first,
              files[root + "/manifest.json"] != nil else { return }
        let prefixLength = root.utf8.count + 1
        files = Dictionary(uniqueKeysWithValues: files.map { path, data in
            (String(decoding: path.utf8.dropFirst(prefixLength), as: UTF8.self), data)
        })
    }

    fileprivate mutating func readDirectory(_ handle: FileHandle, prefix: String) throws {
        // Open each child relative to its still-open parent; a Finder replacement
        // between enumeration and read cannot redirect a symlink into another tree.
        let fd = dup(handle.fileDescriptor)
        guard fd >= 0 else { throw POSIXError(.EMFILE) }
        guard let dir = fdopendir(fd) else {
            close(fd)
            throw POSIXError(.EIO)
        }
        defer { closedir(dir) }
        while true {
            errno = 0
            guard let entry = readdir(dir) else {
                if errno != 0 { throw POSIXError(.EIO) }
                break
            }
            let bytes = withUnsafeBytes(of: entry.pointee.d_name) { Array($0.prefix(Int(entry.pointee.d_namlen))) }
            guard let name = String(bytes: bytes, encoding: .utf8) else { throw SkinImportError.invalidPath(prefix) }
            if name == "." || name == ".." { continue }
            if Self.ignoresComponent(name) {
                // Finder's view state is not the author's work; an upgrade may drop it.
                if name != ".DS_Store" { hasIgnoredEntries = true }
                continue
            }
            let raw = prefix + name
            switch Int32(entry.pointee.d_type) {
            case DT_DIR, DT_REG, DT_UNKNOWN: break
            default: throw SkinImportError.unsupportedFile(raw)
            }
            let child = try openSkinFile(name, directory: handle.fileDescriptor)
            switch try skinFileType(child) {
            case S_IFDIR:
                if let path = try register(raw, directory: true) { try readDirectory(child, prefix: path + "/") }
            case S_IFREG:
                if let path = try register(raw, directory: false) {
                    try add(path) { limit in
                        var content = Data()
                        while let chunk = try child.read(upToCount: min(32_768, limit - content.count + 1)), !chunk.isEmpty {
                            guard content.count + chunk.count <= limit else { throw SkinImportError.tooLarge }
                            content.append(chunk)
                        }
                        return content
                    }
                }
            default: throw SkinImportError.unsupportedFile(raw)
            }
        }
    }
}
