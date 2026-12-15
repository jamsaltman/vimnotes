import AppKit
import XCTest
@testable import Vimnotes

final class MarginTests: XCTestCase {
    func testSixCapturesStayInSightAndCanBecomePages() async throws {
        try await MainActor.run {
            let canvas = DeskCanvas(editor: EditorGrid(frame: .zero))
            canvas.frame = CGRect(x: 0, y: 0, width: 1320, height: 700)
            var desk = DeskState()
            let source = desk.add(path: "Writing.md")
            desk.activeID = source
            desk.apply(DeskSnapshot(payload: ["id": source, "path": "Writing.md", "totalLines": 30]))
            let origin = desk.cards[0].frame
            let captures = (1...6).map { number -> String in
                let text = "What about idea \(number)?"
                let jot = desk.addJot(beside: source)
                desk.apply(DeskSnapshot(payload: ["id": jot, "path": "notes/\(number).md",
                                                   "title": text, "lines": [text], "wrappedRows": 1]))
                return jot
            }
            canvas.update(state: desk, overview: false)
            canvas.reveal(id: source, include: captures.last)
            let visible = canvas.subviews.compactMap { $0 as? DeskCardView }
            XCTAssertEqual(visible.count, 7)
            XCTAssertTrue(visible.allSatisfy { canvas.bounds.contains($0.frame) })
            XCTAssertEqual(desk.cards[0].frame, origin)
            XCTAssertEqual(desk.neighbor(of: source, direction: "l"), captures.last)
            let newest = try XCTUnwrap(captures.last)
            XCTAssertEqual(desk.neighbor(of: newest, direction: "j"), captures[4])
            desk.reorderJot(newest, down: true)
            XCTAssertEqual(desk.neighbor(of: newest, direction: "k"), captures[4])
            desk.makePage(newest)
            let page = try XCTUnwrap(desk.cards.first { $0.id == newest })
            XCTAssertEqual(page.snapshot.path, "notes/6.md")
            XCTAssertFalse(page.isJot)
            XCTAssertGreaterThan(page.y, origin.maxY)
            let anchor = desk.cards.first { $0.id == captures[4] }!.frame
            desk.move(id: source, to: CGPoint(x: 30, y: 40))
            XCTAssertEqual(desk.cards.first { $0.id == captures[4] }!.frame, anchor.offsetBy(dx: 30, dy: 40))
        }
    }

    func testExampleIsWritableAndNeverOverwritesChanges() throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: base) }
        let layout = base.appendingPathComponent("Layout")
        let folder = try ExampleDesk.open(at: base.appendingPathComponent("Example"), stateDirectory: layout)
        let saved = try WorkspaceStore(root: folder, stateDirectory: layout).load()
        XCTAssertEqual(saved.cards.filter(\.isJot).count, 6)
        XCTAssertTrue(saved.cards.allSatisfy { FileManager.default.fileExists(atPath: folder.appendingPathComponent($0.snapshot.path).path) })
        let note = folder.appendingPathComponent(saved.cards[0].snapshot.path)
        try Data("My own writing".utf8).write(to: note)
        _ = try ExampleDesk.open(at: folder, stateDirectory: layout)
        XCTAssertEqual(try String(contentsOf: note, encoding: .utf8), "My own writing")
    }

    func testOverviewUsesIndependentScaleAndKeepsJumpKeys() async throws {
        try await MainActor.run {
            let canvas = DeskCanvas(editor: EditorGrid(frame: .zero))
            canvas.frame = CGRect(x: 0, y: 0, width: 1320, height: 700)
            var desk = DeskState()
            let source = desk.add()
            desk.activeID = source
            let second = desk.addJot(beside: source)
            let third = desk.addJot(beside: source)
            desk.zoom = 0.5
            canvas.update(state: desk, overview: true)
            XCTAssertEqual(canvas.zoomPercent, 100)
            canvas.zoomIn()
            desk.removeViews([second])
            canvas.update(state: desk, overview: true)
            var pick: String?
            canvas.onFocus = { pick = $0 }
            let d = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 1,
                                                windowNumber: 0, context: nil, characters: "d", charactersIgnoringModifiers: "d",
                                                isARepeat: false, keyCode: 2))
            canvas.keyDown(with: d)
            XCTAssertEqual(pick, third)
            canvas.update(state: desk, overview: false)
            XCTAssertEqual(canvas.zoomPercent, 50)
        }
    }
}
