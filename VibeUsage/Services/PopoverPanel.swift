import AppKit

/// Borderless panel for the menu-bar popover.
/// Becomes key when needed (so the API-key TextField on the unconfigured
/// screen receives keyboard input) but never becomes main.
final class PopoverPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

extension NSDatePicker {
    /// Takes the focus from a date field, which writes what was typed in the
    /// last second. Clicking a SwiftUI button does not. The window is found
    /// by its focus, not as `NSApp.keyWindow`: that is nil for the panel
    /// opened from the menu bar, which does not activate the app.
    static func endTyping() {
        for window in NSApp.windows where window.firstResponder is NSDatePicker {
            window.makeFirstResponder(nil)
        }
    }
}
