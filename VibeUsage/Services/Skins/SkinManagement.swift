import AppKit
import Foundation

/// An import whose id is already installed, waiting for 「替换」 /
/// 「另存为新皮肤」 / 「取消」.
struct SkinConflict {
    let package: SkinPackage
    /// The installed skin's name: what 「替换」 replaces.
    let installedName: String
}

/// What a skin's menu on the 皮肤 page offers.
enum SkinMenuItem: Equatable {
    case showInFinder, duplicate, delete

    var title: String {
        switch self {
        case .showInFinder: "在 Finder 中显示"
        case .duplicate: "复制为新皮肤"
        case .delete: "删除"
        }
    }
}

/// The 皮肤 page's management (#196): 「导入…」 and a drop take the same
/// path, a same-id import asks first, copies and new skins get new ids, a
/// deleted skin goes to the Trash with its small store, and Finder opens the
/// installed copy. The library validates and installs; this keeps the list,
/// the choice and the open panel in step.
extension SkinPanel {
    enum ConflictChoice { case replace, saveAsNew, cancel }

    /// A built-in skin is only copied: its files are inside the app.
    func menuItems(for id: String) -> [SkinMenuItem] {
        library.isBuiltIn(id) ? [.duplicate] : [.showInFinder, .duplicate, .delete]
    }

    /// A folder or ZIP the user chose or dropped.
    func importSkin(at url: URL) async {
        manageError = nil
        pendingConflict = nil
        let result: SkinImportResult
        do {
            result = try await library.importSkin(at: url)
        } catch {
            manageError = "导入失败：" + SkinImportError.reason(error)
            return
        }
        await refreshList()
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
        } catch {
            manageError = "导入失败：" + SkinImportError.reason(error)
        }
    }

    /// 「复制为新皮肤」: a new id, the original's files, an empty small store.
    func duplicateSkin(_ id: String) async {
        manageError = nil
        do {
            _ = try await library.duplicate(id)
        } catch {
            manageError = "复制失败：" + SkinImportError.reason(error)
        }
        await refreshList()
    }

    /// The selected skin gives the panel back to the default panel at once
    /// (saved). The files go to the Trash, the small store goes for good.
    func deleteSkin(_ id: String) async {
        manageError = nil
        if id == appState.selectedSkinID { select(nil) }
        do {
            try await library.delete(id)
            storage?.remove(skin: id)
        } catch {
            manageError = "删除失败"
        }
        await refreshList()
    }

    /// 「新建皮肤」: the template under a new id, shown in Finder.
    func createSkin() async {
        manageError = nil
        guard let template else { return }
        do {
            let manifest = try await library.create(fromTemplate: template)
            await refreshList()
            revealInFinder(await library.folder(for: manifest.id))
        } catch {
            manageError = "新建失败：" + SkinImportError.reason(error)
        }
    }

    /// The installed copy, never a built-in skin's files inside the app.
    func showInFinder(_ id: String) async {
        guard !library.isBuiltIn(id) else { return }
        revealInFinder(await library.folder(for: id))
    }

    /// The skin's folder open in Finder with its manifest selected.
    static func revealInFinder(_ folder: URL) {
        let manifest = folder.appending(path: "manifest.json")
        let target = FileManager.default.fileExists(atPath: manifest.path) ? manifest : folder
        NSWorkspace.shared.activateFileViewerSelecting([target])
    }
}
