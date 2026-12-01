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
        let index = try XCTUnwrap(appMenu.items.firstIndex { $0.title == "Settings…" })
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
    private final class SettingsTarget: NSObject {
        var opens = 0
        @objc func showSettings(_ sender: Any?) { opens += 1 }
    }
}
