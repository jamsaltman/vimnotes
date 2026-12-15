import AppKit
import XCTest
@testable import Vimnotes

@MainActor
final class DeskOverviewKeyTests: XCTestCase {
    private func key(_ characters: String, code: UInt16, flags: NSEvent.ModifierFlags = [],
                     repeat repeating: Bool = false) throws -> NSEvent {
        try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags,
                                       timestamp: 1, windowNumber: 0, context: nil,
                                       characters: characters, charactersIgnoringModifiers: characters,
                                       isARepeat: repeating, keyCode: code))
    }

    private func makeDesk(_ count: Int, maximized: Bool = false) -> (DeskCanvas, [String]) {
        let canvas = DeskCanvas(editor: EditorGrid(frame: .zero))
        canvas.frame = CGRect(x: 0, y: 0, width: 1140, height: 620)
        var state = DeskState()
        // The key assignment follows desk membership, independently of where
        // the notes have been placed.
        let ids = (0..<count).map { index in
            let id = state.add(path: "note-\(index).md")
            state.move(id: id, to: CGPoint(x: (index % 6) * 562, y: (index / 6) * 180))
            return id
        }
        state.activeID = ids.first
        canvas.update(state: state, overview: true, maximized: maximized)
        return (canvas, ids)
    }

    func testShortcutRolloverOnlyMatchesARealLabel() throws {
        let (canvas, ids) = makeDesk(3, maximized: true)
        var picks: [String] = []
        canvas.onFocus = { picks.append($0) }
        let save = try key("s", code: 1, flags: .command)
        XCTAssertFalse(canvas.handleOverviewKey(save, allowingCommand: false))
        XCTAssertTrue(canvas.handleOverviewKey(save, allowingCommand: true))
        XCTAssertEqual(picks, [ids[1]])
        XCTAssertFalse(canvas.handleOverviewKey(try key("q", code: 12, flags: .command), allowingCommand: true))
        XCTAssertFalse(canvas.handleOverviewKey(try key("s", code: 1, flags: .control), allowingCommand: true))
    }

    func testLabelsUseLatinLayoutAndFallbackForNonLatinInputSource() throws {
        let (canvas, ids) = makeDesk(3)
        var picks: [String] = []
        canvas.onFocus = { picks.append($0) }
        // A remapped Latin layout wins over the physical US key position.
        XCTAssertTrue(canvas.handleOverviewKey(try key("d", code: 1), allowingCommand: false))
        // On non-Latin input sources the printed label can still be selected.
        XCTAssertTrue(canvas.handleOverviewKey(try key("と", code: 1), allowingCommand: false))
        XCTAssertEqual(picks, [ids[2], ids[1]])
    }

    func testMultiLetterHintsNeverCommitOnKeyRepeat() throws {
        let (canvas, ids) = makeDesk(24)
        var picks: [String] = []
        canvas.onFocus = { picks.append($0) }
        XCTAssertTrue(canvas.handleOverviewKey(try key("a", code: 0), allowingCommand: false))
        XCTAssertEqual(picks, [ids[0]]) // First note keeps its single-key hint.
        XCTAssertTrue(canvas.handleOverviewKey(try key("m", code: 46), allowingCommand: false))
        XCTAssertTrue(canvas.handleOverviewKey(try key("m", code: 46, repeat: true), allowingCommand: false))
        XCTAssertEqual(picks.count, 1)
        XCTAssertTrue(canvas.handleOverviewKey(try key("s", code: 1), allowingCommand: false))
        XCTAssertEqual(picks, [ids[0], ids[22]]) // "ms"
        XCTAssertTrue(canvas.handleOverviewKey(try key("m", code: 46), allowingCommand: false))
        XCTAssertTrue(canvas.handleOverviewKey(try key("l", code: 37), allowingCommand: false))
        XCTAssertTrue(canvas.handleOverviewKey(try key("a", code: 0), allowingCommand: false))
        XCTAssertEqual(picks, [ids[0], ids[22], ids[0]])
    }
}
