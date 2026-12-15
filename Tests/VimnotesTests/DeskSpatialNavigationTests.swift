import AppKit
import XCTest
@testable import Vimnotes

final class DeskSpatialNavigationTests: XCTestCase {
    func testDirectionUsesNearbyEdgesAndRejectsNearlyPerpendicularNotes() {
        var state = DeskState()
        let current = state.add()
        let above = state.add()
        let diagonal = state.add()
        let inRow = state.add()
        let farther = state.add()
        state.move(id: above, to: CGPoint(x: 3, y: -510))
        state.move(id: diagonal, to: CGPoint(x: 540, y: 190))
        state.move(id: inRow, to: CGPoint(x: 750, y: 50))
        state.move(id: farther, to: CGPoint(x: 1700, y: 40))

        // Prefer a slightly farther neighbor in the same row over a diagonal.
        XCTAssertEqual(state.neighbor(of: current, direction: "l"), inRow)
        XCTAssertEqual(state.neighbor(of: current, direction: "k"), above)
        state.cards.removeAll { $0.id == inRow || $0.id == farther }
        XCTAssertEqual(state.neighbor(of: current, direction: "l"), diagonal)
        state.cards.removeAll { $0.id == diagonal }
        XCTAssertNil(state.neighbor(of: current, direction: "l"))
        XCTAssertNil(state.neighbor(of: current, direction: "j"))
    }

    func testGrowingCardDoesNotMoveItsHeaderIntoAnotherRow() {
        var state = DeskState()
        let current = state.add()
        let beside = state.add(beside: current)
        let alignedBelow = state.add()
        state.move(id: alignedBelow, to: CGPoint(x: 0, y: 440))
        state.apply(DeskSnapshot(payload: ["id": beside, "totalLines": 100]))
        XCTAssertEqual(state.neighbor(of: current, direction: "l"), beside)
        XCTAssertEqual(state.neighbor(of: current, direction: "j"), alignedBelow)
        XCTAssertNil(state.neighbor(of: current, direction: "k"))
    }

    @MainActor
    func testOverviewMovementFollowsDisplayedRowsAndRevealsSelection() {
        let canvas = DeskCanvas(editor: EditorGrid(frame: .zero))
        canvas.frame = CGRect(x: 0, y: 0, width: 285, height: 360)
        var state = DeskState()
        state.zoom = 1
        let first = state.add(path: "a.md")
        let second = state.add(path: "b.md", beside: first)
        let third = state.add(path: "c.md", beside: second)
        let fourth = state.add(path: "d.md", beside: third)
        state.activeID = first
        canvas.update(state: state, overview: true)

        XCTAssertEqual(state.neighbor(of: first, direction: "l"), second)
        canvas.moveOverviewSelection("l")
        XCTAssertEqual(canvas.overviewSelectionID, first)
        for expected in [second, third, fourth] {
            canvas.moveOverviewSelection("j")
            XCTAssertEqual(canvas.overviewSelectionID, expected)
            let view = canvas.subviews.compactMap { $0 as? DeskCardView }.first { $0.id == expected }
            XCTAssertEqual(view.map { canvas.bounds.contains($0.frame) }, true)
        }
    }

    @MainActor
    func testOverviewKeepsEditingLayoutButReflowsMovedAndRemovedNotes() throws {
        let canvas = DeskCanvas(editor: EditorGrid(frame: .zero))
        canvas.frame = CGRect(x: 0, y: 0, width: 1200, height: 800)
        var state = DeskState()
        let first = state.add()
        let right = state.add()
        let lower = state.add()
        state.zoom = 1
        state.activeID = first
        state.move(id: first, to: .zero)
        state.move(id: right, to: CGPoint(x: 800, y: 0))
        state.move(id: lower, to: CGPoint(x: 0, y: 500))
        func frames() -> [String: CGRect] {
            Dictionary(uniqueKeysWithValues: canvas.subviews.compactMap { ($0 as? DeskCardView).map { ($0.id, $0.frame) } })
        }

        canvas.update(state: state, overview: true)
        let original = frames()
        XCTAssertEqual(original.count, 3)
        state.cards[0].snapshot.lines = ["a changing note"]
        canvas.update(state: state, overview: true)
        XCTAssertEqual(frames(), original)

        state.move(id: right, to: CGPoint(x: 0, y: 500))
        state.move(id: lower, to: CGPoint(x: 800, y: 0))
        canvas.update(state: state, overview: true)
        XCTAssertEqual(frames()[right], original[lower])
        XCTAssertEqual(frames()[lower], original[right])

        state.cards.removeAll { $0.id == lower }
        canvas.update(state: state, overview: true)
        XCTAssertEqual(Set(frames().keys), [first, right])
    }

    @MainActor
    func testOverviewDirectionsExploreBeforeReturnAndEscapeRestoresItsOrigin() throws {
        let canvas = DeskCanvas(editor: EditorGrid(frame: .zero))
        canvas.frame = CGRect(x: 0, y: 0, width: 840, height: 420)
        var state = DeskState()
        let first = state.add(path: "writing.md")
        let second = state.add(path: "question.md", beside: first)
        state.activeID = first
        var committed: [String] = []
        canvas.onFocus = { committed.append($0) }
        canvas.onOverviewExit = { canvas.update(state: state, overview: false) }

        func key(_ characters: String, code: UInt16) throws {
            let input = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                                                       timestamp: 1, windowNumber: 0, context: nil,
                                                       characters: characters, charactersIgnoringModifiers: characters,
                                                       isARepeat: false, keyCode: code))
            canvas.keyDown(with: input)
        }

        canvas.update(state: state, overview: true)
        try key("l", code: 37)
        XCTAssertEqual(canvas.overviewSelectionID, second)
        try key("l", code: 37)
        XCTAssertEqual(canvas.overviewSelectionID, second)
        XCTAssertTrue(committed.isEmpty)
        try key("\u{1B}", code: 53)
        XCTAssertNil(canvas.overviewSelectionID)

        canvas.update(state: state, overview: true)
        XCTAssertEqual(canvas.overviewSelectionID, first)
        try key("l", code: 37)
        // Background snapshot redraws keep the exploratory selection.
        canvas.update(state: state, overview: true)
        try key("\r", code: 36)
        XCTAssertEqual(committed, [second])
        try key("a", code: 0)
        XCTAssertEqual(committed, [second, first])
        canvas.onOverviewExit = nil
    }
}
