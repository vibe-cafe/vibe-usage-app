import AppKit
import SwiftUI
import XCTest
@testable import VibeUsage

@MainActor
final class SettingsSkinRowTests: XCTestCase {
    func testSelectionLabelCoversTheRow() async throws {
        for theme in [SettingsTheme.classic, .modern] {
            try await assertSelectionLabelCoversTheRow(in: theme, hasMenu: false)
            try await assertSelectionLabelCoversTheRow(in: theme, hasMenu: true)
        }
    }

    private func assertSelectionLabelCoversTheRow(in theme: SettingsTheme, hasMenu: Bool) async throws {
        let row = SettingsSkinRow(
            title: hasMenu ? "极简" : "默认面板", caption: hasMenu ? "Vibe Usage · 1" : nil,
            isSelected: !hasMenu, menu: hasMenu ? [.duplicate] : nil, select: {}
        )
        var labelFrame: CGRect?
        let width: CGFloat = 380
        let view = row.row(buttonStyle: LabelFrameStyle { labelFrame = $0 })
            .environment(\.settingsTheme, theme)
            .coordinateSpace(name: "skinRow")
            .frame(width: width)
        let host = NSHostingView(rootView: view)
        host.frame.size = host.fittingSize
        for _ in 0..<10 where labelFrame == nil {
            host.layoutSubtreeIfNeeded()
            await Task.yield()
        }

        let frame = try XCTUnwrap(labelFrame)
        let height = (hasMenu ? theme.tallRowHeight : theme.rowHeight) + (theme.isModern ? 1 : 0)
        let besideMenu = width - theme.rowTrailing - 22 - 2
        let context = "\(theme.style), \(row.title), actual label \(frame)"
        XCTAssertEqual(host.fittingSize.height, height, accuracy: 0.5, context)
        XCTAssertEqual(frame.height, height, accuracy: 0.5, context)
        XCTAssertEqual(frame.width, width, accuracy: 0.5, context)
        XCTAssertTrue(frame.contains(CGPoint(x: width / 2, y: 2)), "Top: \(context)")
        XCTAssertTrue(frame.contains(CGPoint(x: width / 2, y: height - 2)), "Bottom: \(context)")
        XCTAssertTrue(frame.contains(CGPoint(x: besideMenu, y: height / 2)), "Beside menu: \(context)")
        if !hasMenu {
            XCTAssertTrue(frame.contains(CGPoint(x: width - theme.rowTrailing - 11, y: height / 2)),
                          "Placeholder: \(context)")
        }
    }

    private struct LabelFrameStyle: ButtonStyle {
        let measure: (CGRect) -> Void

        func makeBody(configuration: Configuration) -> some View {
            configuration.label.onGeometryChange(for: CGRect.self) {
                $0.frame(in: .named("skinRow"))
            } action: { measure($0) }
        }
    }
}
