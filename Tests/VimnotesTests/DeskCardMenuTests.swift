import AppKit
import XCTest
@testable import Vimnotes

final class DeskCardMenuTests: XCTestCase {
    func testActionsTargetTheInactiveCardThatOpenedTheMenu() async throws {
        try await MainActor.run {
            let app = NSApplication.shared
            let grid = EditorGrid(frame: .zero)
            let note = DeskCard(x: 0, y: 0, snapshot: DeskSnapshot(id: "other", path: "notes/idea.md"))
            let card = DeskCardView(card: note)
            card.configure(card: note, active: false, shortcut: nil, font: EditorGrid.textFont, cellSize: grid.cellSize)
            let button = try XCTUnwrap(card.subviews.compactMap { $0 as? NSButton }.first)
            XCTAssertEqual(button.accessibilityLabel(), "Actions for idea.md")
            XCTAssertTrue(button.isHidden)
            let click = try XCTUnwrap(NSEvent.mouseEvent(with: .rightMouseDown, location: .zero,
                modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
            let menu = try XCTUnwrap(card.menu(for: click))
            var received: [DeskNoteAction] = []
            card.onNoteAction = { received.append($0) }
            let rows = menu.items.filter { !$0.isSeparatorItem }
            XCTAssertEqual(rows.map(\.title), ["Hide Title", "Add Cover…", "Close Note", "Rename File…", "Move File to Trash…"])
            for row in rows {
                XCTAssertTrue(row.target === card)
                XCTAssertTrue(row.isEnabled)
                let action = try XCTUnwrap(row.action)
                XCTAssertTrue(app.sendAction(action, to: row.target, from: row))
            }
            XCTAssertEqual(received, [.toggleTitle, .chooseCover, .close, .rename, .trash])

            let draft = DeskCard(x: 0, y: 0, snapshot: DeskSnapshot(id: "untitled"))
            let draftView = DeskCardView(card: draft)
            let draftMenu = try XCTUnwrap(draftView.menu(for: click))
            XCTAssertFalse(try XCTUnwrap(draftMenu.item(withTitle: "Move File to Trash…")).isEnabled)
            XCTAssertTrue(try XCTUnwrap(draftMenu.item(withTitle: "Rename File…")).isEnabled)
        }
    }
}
