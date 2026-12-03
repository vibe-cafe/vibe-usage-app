import AppKit
import XCTest
@testable import VibeUsage

final class ApplicationMenuTests: XCTestCase {
    @MainActor
    func testSettingsMenuItemAndCommandCommaReachTheSameTarget() throws {
        _ = NSApplication.shared
        let target = SettingsTarget()
        let menu = ApplicationMenu(settingsTarget: target).main
        let appMenu = try XCTUnwrap(menu.items.first?.submenu)
        let index = try XCTUnwrap(appMenu.items.firstIndex { $0.action == #selector(AppDelegate.showSettings(_:)) })
        appMenu.performActionForItem(at: index)
        XCTAssertEqual(target.opens, 1)

        let commandComma = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0,
            windowNumber: 0, context: nil, characters: ",", charactersIgnoringModifiers: ",",
            isARepeat: false, keyCode: 43
        ))
        XCTAssertTrue(menu.performKeyEquivalent(with: commandComma))
        XCTAssertEqual(target.opens, 2)
    }

    @MainActor
    func testLanguagesKeepTheSameMenuStructureActionsAndShortcuts() {
        _ = NSApplication.shared
        let target = SettingsTarget()
        let english = ApplicationMenu(settingsTarget: target, language: "en").main
        let chinese = ApplicationMenu(settingsTarget: target, language: "zh-Hans").main

        XCTAssertEqual(english.items.map(\.title), [AppConfig.displayName, "File", "Edit", "View", "Window", "Help"])
        XCTAssertEqual(chinese.items.map(\.title), [AppConfig.displayName, "文件", "编辑", "显示", "窗口", "帮助"])
        XCTAssertEqual(bindings(in: english), bindings(in: chinese))
    }

    private struct MenuItemBinding: Equatable {
        let action: Selector?
        let keyEquivalent: String
        let modifiers: NSEvent.ModifierFlags
        let isSeparator: Bool
        let submenu: [MenuItemBinding]?
    }

    @MainActor
    private func bindings(in menu: NSMenu) -> [MenuItemBinding] {
        menu.items.map { item in
            MenuItemBinding(action: item.action, keyEquivalent: item.keyEquivalent,
                            modifiers: item.keyEquivalentModifierMask, isSeparator: item.isSeparatorItem,
                            submenu: item.submenu.map { bindings(in: $0) })
        }
    }

    @MainActor
    private final class SettingsTarget: NSObject {
        var opens = 0
        @objc func showSettings(_ sender: Any?) { opens += 1 }
    }
}
