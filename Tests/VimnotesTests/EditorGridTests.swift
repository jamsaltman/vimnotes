import AppKit
import XCTest
@testable import Vimnotes

final class EditorGridTests: XCTestCase {
    func testPartialRedrawAndScrollPreserveWideCells() async {
        await MainActor.run {
            let grid = EditorGrid(frame: NSRect(x: 0, y: 0, width: 400, height: 120))
            XCTAssertTrue(grid.clipsToBounds)
            grid.consume([
                ["grid_resize", [1, 8, 3]],
                ["grid_line", [1, 0, 0, [["a", 0], ["読"], [""], ["b"]], false],
                              [1, 1, 0, [["x", 2, 3]], false]],
                ["grid_cursor_goto", [1, 0, 3]]
            ])
            XCTAssertTrue(grid.displays("a読b"))
            XCTAssertEqual(grid.selectedRange().location, 2)
            grid.consume([["grid_line", [1, 0, 3, [["c", 0]], false]],
                          ["grid_scroll", [1, 0, 2, 0, 8, -1, 0]],
                          ["grid_resize", [1, 14, 4]]])
            XCTAssertTrue(grid.displays("a読c"))
            let rows = (grid.accessibilityValue() as? String)?.components(separatedBy: "\n")
            XCTAssertEqual(rows?[0], "")
            XCTAssertEqual(rows?[1], "a読c")
        }
    }

    func testChangingPointSizeReflowsGridAndPreservesComposedText() async throws {
        try await MainActor.run {
            let grid = EditorGrid(frame: NSRect(x: 0, y: 0, width: 720, height: 420))
            var sizes: [NSSize] = []
            grid.onResize = { sizes.append(NSSize(width: $0, height: $1)) }
            let originalCells = grid.cellSize
            XCTAssertEqual(originalCells.height, 21)
            let originalSize = try XCTUnwrap(sizes.last)
            grid.consume([["grid_resize", [1, 40, 8]], ["grid_cursor_goto", [1, 2, 3]]])
            grid.setMarkedText("メモ", selectedRange: NSRange(location: 2, length: 0),
                               replacementRange: NSRange(location: NSNotFound, length: 0))

            grid.setTextSize(24)
            XCTAssertEqual(grid.activeFont.pointSize, 24)
            XCTAssertEqual(grid.cellSize.height, 36)
            let newSize = try XCTUnwrap(sizes.last)
            XCTAssertLessThan(newSize.width, originalSize.width)
            XCTAssertLessThan(newSize.height, originalSize.height)
            let cursor = try XCTUnwrap(grid.cursorRect)
            XCTAssertEqual(cursor.minX, 3 * grid.cellSize.width)
            XCTAssertEqual(cursor.minY, 2 * grid.cellSize.height)
            let composition = try XCTUnwrap(grid.attributedSubstring(forProposedRange: grid.markedRange(), actualRange: nil))
            XCTAssertEqual(composition.string, "メモ")
            XCTAssertEqual((composition.attribute(.font, at: 0, effectiveRange: nil) as? NSFont)?.pointSize, 24)

            let changes = sizes.count
            grid.setTextSize(24)
            XCTAssertEqual(sizes.count, changes)
            let smallerFrame = CGRect(x: 0, y: 0, width: 480, height: 126)
            grid.configure(frame: smallerFrame, textSize: 14)
            XCTAssertEqual(sizes.count, changes + 1)
            XCTAssertEqual(grid.cellSize, originalCells)
            XCTAssertEqual(sizes.last, NSSize(width: floor(smallerFrame.width / originalCells.width), height: 6))
        }
    }

    func testInputMethodComposesBeforeSendingLiteralKeys() async {
        await MainActor.run {
            let grid = EditorGrid(frame: .zero)
            var sent = [String]()
            grid.onInput = { sent.append($0) }
            grid.consume([["grid_resize", [1, 20, 2]], ["grid_line", [1, 0, 0, [["あ", 0], [""], ["!"]], false]],
                          ["grid_cursor_goto", [1, 0, 2]]])
            let unspecified = NSRange(location: NSNotFound, length: 0)
            grid.setMarkedText("メモ", selectedRange: NSRange(location: 2, length: 0), replacementRange: unspecified)
            XCTAssertTrue(sent.isEmpty)
            XCTAssertEqual(grid.markedRange(), NSRange(location: 1, length: 2))
            XCTAssertEqual(grid.attributedSubstring(forProposedRange: grid.markedRange(), actualRange: nil)?.string, "メモ")
            grid.insertText("メモ<", replacementRange: unspecified)
            XCTAssertFalse(grid.hasMarkedText())
            XCTAssertEqual(sent, ["メモ<LT>"])

            grid.consume([["mode_change", ["insert", 2]]])
            let previousCharacter = NSRange(location: 0, length: 1)
            grid.setMarkedText("亜", selectedRange: NSRange(location: 1, length: 0), replacementRange: previousCharacter)
            grid.insertText("亜", replacementRange: unspecified)
            XCTAssertEqual(sent.suffix(2), ["<BS>", "亜"])
        }
    }
}
