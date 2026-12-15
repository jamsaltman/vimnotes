import AppKit
import XCTest
@testable import Vimnotes

final class CanvasLayoutTests: XCTestCase {
    func testSixCapturesStayInSightAndMoveIndependently() async throws {
        try await MainActor.run {
            let canvas = DeskCanvas(editor: EditorGrid(frame: .zero))
            canvas.frame = CGRect(x: 0, y: 0, width: 1320, height: 700)
            var desk = DeskState()
            let source = desk.add(path: "Writing.md")
            desk.activeID = source
            desk.apply(DeskSnapshot(payload: ["id": source, "path": "Writing.md", "totalLines": 30]))
            let origin = desk.cards[0].frame
            canvas.update(state: desk, overview: false)
            let captures = (1...6).map { number -> String in
                let text = "What about idea \(number)?"
                let jot = desk.add(beside: source, visible: canvas.visibleWorld, quick: true)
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
            XCTAssertEqual(desk.neighbor(of: source, direction: "l"), captures.first)
            let newest = try XCTUnwrap(captures.last)
            let previous = Array(desk.cards.dropLast())
            desk.move(id: newest, to: CGPoint(x: -245, y: 20))
            desk.resize(id: newest, width: 230)
            XCTAssertEqual(Array(desk.cards.dropLast()), previous)
            let note = try XCTUnwrap(desk.cards.last)
            XCTAssertEqual(note.snapshot.path, "notes/6.md")
            XCTAssertTrue(note.isCompact)
            XCTAssertEqual(note.frame.origin, CGPoint(x: -245, y: 20))
            XCTAssertEqual(note.frame.width, 230)
            desk.move(id: source, to: CGPoint(x: 30, y: 40))
            desk.removeViews([source])
            XCTAssertEqual(desk.cards.last, note)
        }
    }

    func testOpenLongFileUsesItsRealHeightWithoutMovingNeighbors() {
        var desk = DeskState()
        let source = desk.add()
        desk.add(at: CGPoint(x: 400, y: 150))
        let neighbors = desk.cards
        let file = desk.add(path: "trip.md", beside: source)
        desk.apply(DeskSnapshot(payload: ["id": file, "path": "trip.md", "totalLines": 64]))
        XCTAssertTrue(desk.cards[1].frame.intersects(desk.cards[2].frame))
        desk.placeLoadedFile(file, beside: source, visible: nil)
        XCTAssertEqual(Array(desk.cards.prefix(2)), neighbors)
        XCTAssertTrue(neighbors.allSatisfy { !$0.frame.intersects(desk.cards[2].frame) })
        let placement = desk.cards[2].frame.origin
        desk.apply(DeskSnapshot(payload: ["id": file, "path": "trip.md", "totalLines": 1]))
        XCTAssertEqual(desk.cards[2].frame.origin, placement)
    }

    func testOldAttachmentsLoadInPlaceAndLoseOnlyTheLayoutConstraint() throws {
        var state = DeskState()
        let origin = state.add(path: "older.md")
        let id = state.add(path: "idea.md", at: CGPoint(x: 625, y: -23))
        state.cards[1].source = JotSource(id: origin, path: "older.md", row: 4, column: 3, quote: "Trip")
        let data = try JSONEncoder().encode(state.cards[1])
        var card = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        card["marginID"] = origin
        card["noteWidth"] = nil
        card["hidesTitle"] = nil
        let original = try JSONSerialization.data(withJSONObject: card)
        let restored = try JSONDecoder().decode(DeskCard.self, from: original)
        XCTAssertEqual(restored.id, id)
        XCTAssertEqual(restored.frame, CGRect(x: 625, y: -23, width: 348, height: 56))
        XCTAssertEqual(restored.source, state.cards[1].source)
        let saved = try JSONEncoder().encode(restored)
        XCTAssertFalse(String(decoding: saved, as: UTF8.self).contains("marginID"))
        XCTAssertEqual(try JSONDecoder().decode(DeskCard.self, from: saved), restored)
    }

    func testFitCanvasAcrossNegativeAndDistantCoordinates() async throws {
        await MainActor.run {
            let canvas = DeskCanvas(editor: EditorGrid(frame: .zero))
            canvas.frame = CGRect(x: 0, y: 0, width: 940, height: 600)
            var desk = DeskState()
            desk.activeID = desk.add(at: CGPoint(x: -1220, y: -250))
            desk.add(at: CGPoint(x: 1670, y: 880))
            canvas.update(state: desk, overview: false)
            canvas.fitAll()
            XCTAssertLessThan(canvas.displayZoom, 0.5)
            XCTAssertEqual(canvas.subviews.count, 2)
            XCTAssertTrue(canvas.subviews.allSatisfy { canvas.bounds.contains($0.frame) })
            XCTAssertTrue(canvas.visibleWorld?.contains(desk.extent) == true)
            XCTAssertFalse(canvas.editor.isHidden)
        }
    }

    @MainActor
    func testDoubleClickAndWidthDragUseTheCurrentPanAndZoom() throws {
        _ = NSApplication.shared
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 1200, height: 730),
                              styleMask: .borderless, backing: .buffered, defer: false)
        let canvas = DeskCanvas(editor: EditorGrid(frame: .zero))
        window.contentView = canvas
        var state = DeskState()
        state.viewportX = -124
        state.viewportY = 33
        state.zoom = 1.5
        let origin = CGPoint(x: -100, y: 52)
        state.activeID = state.add(at: origin, quick: true)
        canvas.update(state: state, overview: false)
        canvas.layoutSubtreeIfNeeded()
        let card = try XCTUnwrap(canvas.subviews.first as? DeskCardView)
        func mouse(_ type: NSEvent.EventType, _ point: CGPoint, clicks: Int = 1) throws -> NSEvent {
            try XCTUnwrap(NSEvent.mouseEvent(with: type, location: canvas.convert(point, to: nil),
                modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil,
                eventNumber: 1, clickCount: clicks, pressure: 1))
        }

        var point: CGPoint?
        canvas.onCreate = { point = $0 }
        let empty = CGPoint(x: card.frame.minX + 600, y: card.frame.minY + 300)
        canvas.mouseDown(with: try mouse(.leftMouseDown, empty))
        XCTAssertNil(point)
        canvas.mouseDown(with: try mouse(.leftMouseDown, empty, clicks: 2))
        let location = try XCTUnwrap(point)
        XCTAssertEqual(location.x, origin.x + 400, accuracy: 0.01)
        XCTAssertEqual(location.y, origin.y + 200, accuracy: 0.01)

        var width: CGFloat?
        var committed = false
        canvas.onResize = { id, newWidth, done in
            XCTAssertEqual(id, state.activeID)
            width = newWidth
            committed = done
        }
        let edge = CGPoint(x: card.frame.maxX - 3, y: card.frame.midY)
        let end = CGPoint(x: edge.x + 90, y: edge.y)
        card.mouseDown(with: try mouse(.leftMouseDown, edge))
        card.mouseDragged(with: try mouse(.leftMouseDragged, end))
        XCTAssertFalse(committed)
        card.mouseUp(with: try mouse(.leftMouseUp, end))
        XCTAssertTrue(committed)
        XCTAssertEqual(try XCTUnwrap(width), DeskCard.quickWidth + 60, accuracy: 0.01)
        canvas.update(state: state, overview: true)
        point = nil
        canvas.mouseDown(with: try mouse(.leftMouseDown, empty, clicks: 2))
        XCTAssertNil(point)
    }

    func testExampleIsWritableAndNeverOverwritesChanges() throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: base) }
        let layout = base.appendingPathComponent("Layout")
        let folder = try ExampleDesk.open(at: base.appendingPathComponent("Example"), stateDirectory: layout)
        let saved = try WorkspaceStore(root: folder, stateDirectory: layout).load()
        XCTAssertEqual(saved.cards.filter(\.isCompact).count, 3)
        XCTAssertEqual(saved.cards.count, 8)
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
            let second = desk.add(beside: source, quick: true)
            let third = desk.add(beside: source, quick: true)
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
