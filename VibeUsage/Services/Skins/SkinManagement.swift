import AppKit
import Foundation

/// An import whose id is already installed, waiting for 「替换」 /
/// 「另存为新皮肤」 / 「取消」.
struct SkinConflict {
    let package: SkinPackage
    /// The installed skin's name: what 「替换」 replaces.
    let installedName: String
}

/// What a skin's menu on the 自定义皮肤 tab offers.
enum SkinMenuItem: Equatable {
    case preview, showInFinder, duplicate, delete

    var title: String {
        switch self {
        case .preview: "预览"
        case .showInFinder: "在 Finder 中显示"
        case .duplicate: "复制为新皮肤"
        case .delete: "删除"
        }
    }
}

/// The 自定义皮肤 tab's management (#196): 「导入…」 and a drop take the same
/// path, a same-id import asks first, copies and new skins get new ids, a
/// deleted skin goes to the Trash with its small store, and Finder opens the
/// installed copy. The library validates and installs; this keeps the list,
/// the choice and the open panel in step.
extension SkinPanel {
    enum ConflictChoice { case replace, saveAsNew, cancel }

    func setManagementFeedback(error: String? = nil, firstDropOnly: Bool = false) {
        manageError = error
        showsFirstDropNotice = firstDropOnly
    }

    func importDroppedSkins(_ urls: [URL]) async {
        guard let first = urls.first else { return }
        await importSkin(at: first, firstDropOnly: urls.count > 1)
    }

    /// A built-in skin is only copied: its files are inside the app.
    func menuItems(for id: String) -> [SkinMenuItem] {
        let edits: [SkinMenuItem] = library.isBuiltIn(id) ? [.duplicate] : [.showInFinder, .duplicate, .delete]
        return unsupported ? edits : [.preview] + edits
    }

    /// A folder or ZIP the user chose or dropped.
    func importSkin(at url: URL, firstDropOnly: Bool = false) async {
        pendingConflict = nil
        let result: SkinImportResult
        do {
            result = try await library.importSkin(at: url)
        } catch {
            setManagementFeedback(error: "导入失败：" + SkinImportError.reason(error), firstDropOnly: firstDropOnly)
            return
        }
        await refreshList()
        setManagementFeedback(firstDropOnly: firstDropOnly)
        switch result {
        case .installed, .duplicate:
            break
        case .upgraded(let manifest):
            skinWasReinstalled(manifest.id)
        case .needsDecision(let package):
            let installed = skins.first { $0.id == package.manifest.id }?.name ?? package.manifest.name
            pendingConflict = SkinConflict(package: package, installedName: installed)
        }
    }

    /// The answer to `pendingConflict`; 「取消」 leaves the installed skin as it is.
    func resolveConflict(_ conflict: SkinConflict, as choice: ConflictChoice) async {
        pendingConflict = nil
        guard choice != .cancel else { return }
        do {
            let manifest = try await library.resolve(conflict.package, as: choice == .replace ? .replace : .saveAsNew)
            await refreshList()
            if choice == .replace { skinWasReinstalled(manifest.id) }
            setManagementFeedback()
        } catch {
            setManagementFeedback(error: "导入失败：" + SkinImportError.reason(error))
        }
    }

    /// 「复制为新皮肤」: a new id, the original's files, an empty small store.
    func duplicateSkin(_ id: String) async {
        do {
            _ = try await library.duplicate(id)
            setManagementFeedback()
        } catch {
            setManagementFeedback(error: "复制失败：" + SkinImportError.reason(error))
        }
        await refreshList()
    }

    /// The selected skin gives the panel back to the default panel at once
    /// (saved). The files go to the Trash, the small store goes for good.
    func deleteSkin(_ id: String) async {
        do {
            try await library.delete(id)
            closePreview(id)
            if id == appState.selectedSkinID { select(nil) }
            appState.forgetRemovedSkin(id)
            storage?.remove(skin: id)
            setManagementFeedback()
        } catch {
            setManagementFeedback(error: "删除失败")
        }
        await refreshList()
    }

    /// 「新建皮肤」: the template under a new id, shown in Finder.
    func createSkin() async {
        guard let template else { return }
        do {
            let manifest = try await library.create(fromTemplate: template)
            await refreshList()
            revealInFinder(await library.folder(for: manifest.id))
            setManagementFeedback()
        } catch {
            setManagementFeedback(error: "新建失败：" + SkinImportError.reason(error))
        }
    }

    /// The installed copy, never a built-in skin's files inside the app.
    func showInFinder(_ id: String) async {
        guard !library.isBuiltIn(id) else { return }
        revealInFinder(await library.folder(for: id))
        setManagementFeedback()
    }

    /// The skin's folder open in Finder with its manifest selected.
    static func revealInFinder(_ folder: URL) {
        let manifest = folder.appending(path: "manifest.json")
        let target = FileManager.default.fileExists(atPath: manifest.path) ? manifest : folder
        NSWorkspace.shared.activateFileViewerSelecting([target])
    }
}
