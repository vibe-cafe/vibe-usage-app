import CryptoKit
import Darwin
import Foundation

enum SkinImportResult {
    case installed(SkinManifest), upgraded(SkinManifest), duplicate(SkinManifest)
    case needsDecision(SkinPackage)
}

/// One skin the 皮肤 page lists: its manifest (a broken local edit keeps the
/// one from its receipt) and why it does not load, if it does not.
struct SkinListing {
    let manifest: SkinManifest
    let problem: String?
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
    /// Where a deleted skin's files and the files a 「替换」 replaced go
    /// (the Trash in the app); nil removes them for good.
    private let trash: (@Sendable (URL) throws -> Void)?
    private let fm = FileManager.default

    init(root: URL = URL.applicationSupportDirectory.appending(path: "Vibe Usage/Skins"),
         builtIns: [String: URL] = [:], interface: SkinInterface,
         trash: (@Sendable (URL) throws -> Void)? = nil) {
        self.root = root
        self.builtIns = builtIns
        self.interface = interface
        self.trash = trash
    }

    /// The user's Trash (`trash` in the app).
    static let moveToTrash: @Sendable (URL) throws -> Void = { url in
        try FileManager.default.trashItem(at: url, resultingItemURL: nil)
    }

    /// Built-in skins can be copied, never deleted or opened in place.
    nonisolated func isBuiltIn(_ id: String) -> Bool { builtIns[id] != nil }

    // A skin id is opaque. It never becomes a filesystem path component.
    nonisolated func slot(_ id: String) -> URL {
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

    /// Compare the same validated bytes the panel would load. Hash on the library actor.
    func loadForPanel(_ id: String) throws -> (SkinPackage, Data) {
        let package = try load(id)
        return (package, package.digest)
    }

    func list() throws -> [SkinListing] {
        var listings = try builtIns.keys.map { SkinListing(manifest: try load($0).manifest, problem: nil) }
        if fm.fileExists(atPath: root.path) {
            for url in try fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil, options: .skipsHiddenFiles) {
                guard let receipt = try? readReceipt(at: url) else { continue }
                // Keep a broken local edit visible, with why, so it can be replaced or removed.
                do {
                    listings.append(SkinListing(manifest: try load(receipt.manifest.id).manifest, problem: nil))
                } catch {
                    listings.append(SkinListing(manifest: receipt.manifest, problem: SkinImportError.reason(error)))
                }
            }
        }
        return listings.sorted { ($0.manifest.name, $0.manifest.id) < ($1.manifest.name, $1.manifest.id) }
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

    /// The decision refers to the bytes reviewed at import time. 「替换」
    /// sends the files it replaces, local edits included, to the Trash.
    func resolve(_ package: SkinPackage, as resolution: ConflictResolution) throws -> SkinManifest {
        switch resolution {
        case .replace:
            try install(package, replacing: true, keepingOld: true)
            return package.manifest
        case .saveAsNew:
            return try installCopy(of: package, nameSuffix: Self.copySuffix)
        }
    }

    /// A copy is named apart from its original.
    static let copySuffix = " 副本"

    func duplicate(_ id: String) throws -> SkinManifest {
        try installCopy(of: load(id), nameSuffix: Self.copySuffix)
    }

    func create(fromTemplate source: URL) throws -> SkinManifest {
        try installCopy(of: SkinPackage.read(source, interface: interface), nameSuffix: "")
    }

    /// Retire the whole slot, including files the user renamed or added beside Package.
    func delete(_ id: String) throws {
        guard builtIns[id] == nil else { throw SkinImportError.reservedID }
        if let trash {
            try trashSlot(id, using: trash)
        } else {
            try fm.removeItem(at: slot(id))
        }
    }

    private func installCopy(of source: SkinPackage, nameSuffix: String) throws -> SkinManifest {
        let copy = try source.withNewID(nameSuffix: nameSuffix, interface: interface)
        try install(copy, replacing: false)
        return copy.manifest
    }

    private func currentName(_ id: String) -> String {
        (try? load(id).manifest.name) ?? (try? readReceipt(at: slot(id)).manifest.name) ?? id
    }

    private func rename(_ from: URL, to: URL, swapping: Bool) throws {
        guard renamex_np(from.path, to.path, UInt32(swapping ? RENAME_SWAP : RENAME_EXCL)) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }

    /// A replacement trades places atomically with the installed slot. If
    /// the Trash refuses it, reversing the same rename restores the original.
    private func trashSlot(_ id: String, replacingWith replacement: URL? = nil,
                           using trash: (URL) throws -> Void) throws {
        let installed = slot(id)
        let holder = root.appending(path: ".trash-" + UUID().uuidString)
        let name = currentName(id).replacingOccurrences(of: "/", with: "-")
        let named = holder.appending(component: name == "." || name == ".." ? "皮肤" : name)
        try fm.createDirectory(at: holder, withIntermediateDirectories: false)
        var holdsOriginal = false
        defer { if !holdsOriginal { try? fm.removeItem(at: holder) } }
        if let replacement { try fm.moveItem(at: replacement, to: named) }
        try rename(installed, to: named, swapping: replacement != nil)
        holdsOriginal = true
        do {
            try trash(named)
        } catch {
            try rename(named, to: installed, swapping: replacement != nil)
            holdsOriginal = false
            throw error
        }
        holdsOriginal = false
    }

    private func readReceipt(at url: URL) throws -> Receipt {
        try JSONDecoder().decode(Receipt.self, from: Data(contentsOf: url.appending(path: "receipt.json")))
    }

    /// `keepingOld`: a replaced tree goes to `trash` instead of being removed.
    private func install(_ package: SkinPackage, replacing: Bool, keepingOld: Bool = false) throws {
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

        if keepingOld, let trash {
            try trashSlot(id, replacingWith: stage, using: trash)
        } else {
            try rename(stage, to: slot(id), swapping: replacing)
        }
    }
}
