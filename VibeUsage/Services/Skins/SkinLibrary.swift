import CryptoKit
import Darwin
import Foundation

enum SkinImportResult {
    case installed(SkinManifest), upgraded(SkinManifest), duplicate(SkinManifest)
    case needsDecision(SkinPackage)
}

actor SkinLibrary {
    enum ConflictResolution { case replace, saveAsNew }

    private struct Receipt: Codable {
        let manifest: SkinManifest
        let digest: Data
    }

    private let root: URL
    private let builtIns: [String: URL]
    private let interface: SkinInterface
    private let fm = FileManager.default

    init(root: URL = URL.applicationSupportDirectory.appending(path: "Vibe Usage/Skins"),
         builtIns: [String: URL] = [:], interface: SkinInterface) {
        self.root = root
        self.builtIns = builtIns
        self.interface = interface
    }

    // A skin id is opaque. It never becomes a filesystem path component.
    private func slot(_ id: String) -> URL {
        let key = SHA256.hash(data: Data(id.precomposedStringWithCanonicalMapping.utf8))
        return root.appending(path: key.map { String(format: "%02x", $0) }.joined())
    }

    func folder(for id: String) -> URL {
        builtIns[id] ?? slot(id).appending(path: "Package")
    }

    func load(_ id: String) throws -> SkinPackage {
        let package: SkinPackage
        if let folder = builtIns[id] {
            package = try SkinPackage.read(folder, interface: interface, folderOnly: true)
        } else {
            package = try SkinPackage.readInstalled(in: slot(id), interface: interface)
        }
        guard package.manifest.id == id else { throw SkinImportError.idMismatch }
        return package
    }

    func list() throws -> [SkinManifest] {
        var manifests = try builtIns.keys.map { try load($0).manifest }
        if fm.fileExists(atPath: root.path) {
            for url in try fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil, options: .skipsHiddenFiles) {
                guard let receipt = try? readReceipt(at: url) else { continue }
                let id = receipt.manifest.id
                // Keep a broken local edit visible so it can be replaced or removed.
                manifests.append((try? load(id).manifest) ?? receipt.manifest)
            }
        }
        return manifests.sorted { ($0.name, $0.id) < ($1.name, $1.id) }
    }

    func importSkin(at source: URL) throws -> SkinImportResult {
        let package = try SkinPackage.read(source, interface: interface)
        let manifest = package.manifest
        guard builtIns[manifest.id] == nil else { throw SkinImportError.reservedID }
        let installed = slot(manifest.id)
        guard fm.fileExists(atPath: installed.path) else {
            try install(package, replacing: false)
            return .installed(manifest)
        }
        guard let current = try? load(manifest.id) else { return .needsDecision(package) }
        let currentDigest = current.digest
        if currentDigest == package.digest { return .duplicate(manifest) }
        // Ignored entries (a `.git`, a README) are outside the digest, and the swap would delete them.
        guard !current.hasIgnoredEntries,
              current.manifest.name == manifest.name, current.manifest.author == manifest.author,
              let receipt = try? readReceipt(at: installed), currentDigest == receipt.digest
        else { return .needsDecision(package) }
        try install(package, replacing: true)
        return .upgraded(manifest)
    }

    /// The decision refers to the bytes reviewed at import time.
    func resolve(_ package: SkinPackage, as resolution: ConflictResolution) throws -> SkinManifest {
        switch resolution {
        case .replace:
            try install(package, replacing: true)
            return package.manifest
        case .saveAsNew:
            return try installCopy(of: package)
        }
    }

    func duplicate(_ id: String) throws -> SkinManifest {
        try installCopy(of: load(id))
    }

    func create(fromTemplate source: URL) throws -> SkinManifest {
        try installCopy(of: SkinPackage.read(source, interface: interface))
    }

    func delete(_ id: String) throws {
        guard builtIns[id] == nil else { throw SkinImportError.reservedID }
        try fm.removeItem(at: slot(id))
    }

    private func installCopy(of source: SkinPackage) throws -> SkinManifest {
        let copy = try source.withNewID(interface: interface)
        try install(copy, replacing: false)
        return copy.manifest
    }

    private func readReceipt(at url: URL) throws -> Receipt {
        try JSONDecoder().decode(Receipt.self, from: Data(contentsOf: url.appending(path: "receipt.json")))
    }

    private func install(_ package: SkinPackage, replacing: Bool) throws {
        let id = package.manifest.id
        guard builtIns[id] == nil else { throw SkinImportError.reservedID }
        let stage = root.appending(path: ".install-" + UUID().uuidString)
        let content = stage.appending(path: "Package")
        try fm.createDirectory(at: stage, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: stage) }
        try fm.createDirectory(at: content, withIntermediateDirectories: false)
        for (path, data) in package.files {
            let file = content.appendingPathComponent(path)
            try fm.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: file, options: .withoutOverwriting)
        }
        let staged = try SkinPackage.read(content, interface: interface, folderOnly: true)
        let digest = staged.digest
        guard digest == package.digest else { throw CocoaError(.fileWriteUnknown) }
        let receipt = Receipt(manifest: staged.manifest, digest: digest)
        try JSONEncoder().encode(receipt).write(to: stage.appending(path: "receipt.json"))

        // Publish the editable tree and its out-of-package receipt in one rename.
        // After a swap, the stage owns the old tree and the same cleanup removes it.
        // Replacement swaps the whole slot, so keep per-skin storage outside it and reopen file watchers by path.
        let flags = UInt32(replacing ? RENAME_SWAP : RENAME_EXCL)
        guard renamex_np(stage.path, slot(id).path, flags) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }
}
