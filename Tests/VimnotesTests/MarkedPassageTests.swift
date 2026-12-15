import AppKit
import XCTest
@testable import Vimnotes

final class MarkedPassageTests: XCTestCase {
    func testMarkedPassageAndByteColumnsSurviveDeskRestore() throws {
        let payload: [String: Any] = [
            "id": "draft", "path": "notes/draft.md", "line": 30, "column": 2,
            "marks": ["x": [2, 0], "a": [7, 6]], "markOrder": "xa",
            "featuredMark": "a", "markedLine": "  東京 — check this example",
            "markFileStamp": "saved-version", "excerpt": ["Another paragraph"]
        ]
        var rpc = MessagePack.Decoder()
        rpc.append(try MessagePack.encode(payload))
        let snapshot = DeskSnapshot(payload: try XCTUnwrap(try rpc.next() as? [String: Any]))
        let decoded = try JSONDecoder().decode(DeskSnapshot.self, from: JSONEncoder().encode(snapshot))
        XCTAssertEqual(decoded.featuredPassage?.mark, "a")
        XCTAssertEqual(decoded.featuredPassage?.text, "東京 — check this example")
        XCTAssertEqual(decoded.restore["marks"] as? [String: [Int]], ["x": [2, 0], "a": [7, 6]])
        XCTAssertEqual(decoded.restore["featuredMark"] as? String, "a")
        XCTAssertEqual(decoded.restore["markFileStamp"] as? String, "saved-version")
        XCTAssertEqual(decoded.restore["markOrder"] as? String, "xa")
        XCTAssertEqual(decoded.restore["line"] as? Int, 30)
        XCTAssertEqual(decoded.restore["column"] as? Int, 2)
    }

    func testOverviewDescribesABlankMarkedLineAndClearsForLegacyNotes() async throws {
        try await MainActor.run {
            var card = DeskCard(x: 0, y: 0, snapshot: DeskSnapshot(payload: [
                "id": "note", "marks": ["b": [24, 0]], "featuredMark": "b", "markedLine": ""
            ]))
            let sheet = DeskCardView(card: card)
            let editor = EditorGrid(frame: .zero)
            sheet.configure(card: card, active: true, shortcut: "s", font: EditorGrid.textFont, cellSize: editor.cellSize)
            XCTAssertEqual(sheet.accessibilityHelp(), "Jump to mark b, Line 24")
            let oldDesk = #"{"id":"note","path":"page.md","title":"Paper","lines":["Paper"],"excerpt":["Paper"],"line":1,"column":0,"topline":1,"leftcol":0,"mode":"n","modified":false,"totalLines":1,"view":{}}"#
            card.snapshot = try JSONDecoder().decode(DeskSnapshot.self, from: Data(oldDesk.utf8))
            sheet.configure(card: card, active: true, shortcut: "s", font: EditorGrid.textFont, cellSize: editor.cellSize)
            XCTAssertNil(card.snapshot.featuredPassage)
            XCTAssertNil(card.snapshot.restore["marks"])
            XCTAssertFalse(sheet.accessibilityHelp()?.contains("Jump to mark") ?? false)
        }
    }
}
