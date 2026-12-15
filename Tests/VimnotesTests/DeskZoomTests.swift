import AppKit
import XCTest
@testable import Vimnotes

final class DeskZoomTests: XCTestCase {
    func testZoomSurvivesReopenAndOlderDesksUseReadableDefault() throws {
        let legacy = Data(#"{"cards":[],"viewportX":-36,"viewportY":42}"#.utf8)
        var state = try JSONDecoder().decode(DeskState.self, from: legacy)
        XCTAssertEqual(DeskState().zoom, 1.25)
        XCTAssertEqual(state.zoom, 1.25)
        state.zoom = 1.75

        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let first = WorkspaceStore(root: dir.appendingPathComponent("one"), stateDirectory: dir)
        let second = WorkspaceStore(root: dir.appendingPathComponent("two"), stateDirectory: dir)
        try first.save(state)
        XCTAssertEqual(try first.load(), state)
        XCTAssertEqual(try second.load().zoom, 1.25)
    }

    func testZoomMagnifiesSheetAndTextWithoutRewrappingOrMovingNotes() async throws {
        try await MainActor.run {
            let editor = EditorGrid(frame: .zero)
            let canvas = DeskCanvas(editor: editor)
            canvas.frame = CGRect(x: 0, y: 0, width: 1500, height: 850)
            var state = DeskState()
            let id = state.add(path: "passage.md")
            state.activeID = id
            state.move(id: id, to: CGPoint(x: 145, y: 100))
            var gridSizes: [CGSize] = []
            editor.onResize = { gridSizes.append(CGSize(width: $0, height: $1)) }
            canvas.onZoom = { zoom, viewport in
                state.zoom = zoom
                state.viewportX = viewport.x
                state.viewportY = viewport.y
            }
            canvas.update(state: state, overview: false)
            canvas.layoutSubtreeIfNeeded()
            let sheet = try XCTUnwrap(editor.superview as? DeskCardView)
            @MainActor func onscreenSheet() -> CGRect { sheet.convert(sheet.bounds, to: canvas) }
            @MainActor func onscreenCell() -> CGRect { editor.convert(CGRect(origin: .zero, size: editor.cellSize), to: canvas) }
            let original = onscreenSheet()
            let cell = onscreenCell()
            let gridSize = try XCTUnwrap(gridSizes.last)
            let world = sheet.card.frame

            canvas.zoomIn()
            canvas.layoutSubtreeIfNeeded()
            XCTAssertGreaterThan(canvas.zoomPercent, 125)
            XCTAssertEqual(onscreenSheet().width, world.width * state.zoom, accuracy: 1)
            XCTAssertEqual(onscreenSheet().midX, original.midX, accuracy: 1)
            XCTAssertEqual(onscreenSheet().midY, original.midY, accuracy: 1)
            XCTAssertEqual(onscreenCell().height / cell.height, state.zoom / 1.25, accuracy: 0.03)
            XCTAssertEqual(gridSizes.last, gridSize)
            XCTAssertEqual(sheet.card.frame, world)

            canvas.zoomOut()
            canvas.layoutSubtreeIfNeeded()
            XCTAssertEqual(canvas.zoomPercent, 125)
            XCTAssertEqual(onscreenSheet().minX, original.minX, accuracy: 1)
            XCTAssertEqual(onscreenSheet().minY, original.minY, accuracy: 1)
            canvas.resetZoom()
            XCTAssertEqual(canvas.zoomPercent, 100)
            XCTAssertEqual(onscreenSheet().width, world.width, accuracy: 1)
            XCTAssertEqual(gridSizes.last, gridSize)
        }
    }

    func testZoomKeepsEdgeCaretInPlaceAndFollowsKeyboardBeyondWindow() async throws {
        try await MainActor.run {
            let editor = EditorGrid(frame: .zero)
            let canvas = DeskCanvas(editor: editor)
            canvas.frame = CGRect(x: 0, y: 0, width: 620, height: 460)
            var state = DeskState()
            state.activeID = state.add(path: "passage.md")
            state.viewportX = 26
            canvas.update(state: state, overview: false)
            editor.consume([["grid_resize", [1, 55, 2]], ["grid_cursor_goto", [1, 0, 0]]])
            @MainActor func caretOnDesk() throws -> CGRect {
                editor.convert(try XCTUnwrap(editor.cursorRect), to: canvas)
            }
            let original = try caretOnDesk()
            XCTAssertTrue(canvas.bounds.contains(original))
            for expected in [150, 175, 200] {
                canvas.zoomIn()
                let caret = try caretOnDesk()
                XCTAssertEqual(canvas.zoomPercent, expected)
                XCTAssertTrue(canvas.bounds.contains(caret))
                XCTAssertEqual(caret.midX, original.midX, accuracy: 1)
                XCTAssertEqual(caret.midY, original.midY, accuracy: 1)
            }

            editor.onInput = { key in
                XCTAssertEqual(key, "$")
                editor.consume([["grid_cursor_goto", [1, 0, 54]], ["flush", []]])
            }
            let motion = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero,
                                                       modifierFlags: .shift, timestamp: 1,
                                                       windowNumber: 0, context: nil, characters: "$",
                                                       charactersIgnoringModifiers: "$", isARepeat: false, keyCode: 21))
            editor.keyDown(with: motion)
            XCTAssertTrue(canvas.bounds.contains(try caretOnDesk()))
            editor.onInput = nil
        }
    }

    func testClickDiscardsCompositionAndFocusesBeforeForwardingMousePress() async throws {
        try await MainActor.run {
            let editor = EditorGrid(frame: CGRect(x: 0, y: 0, width: 460, height: 100))
            editor.consume([["grid_resize", [1, 55, 4]], ["mode_change", ["insert", 2]]])
            editor.setMarkedText("かな", selectedRange: NSRange(location: 2, length: 0),
                                 replacementRange: NSRange(location: NSNotFound, length: 0))
            XCTAssertTrue(editor.hasMarkedText())
            var order: [String] = []
            editor.onPointerFocus = { [weak editor] in
                XCTAssertEqual(editor?.hasMarkedText(), false)
                order.append("focus")
            }
            editor.onInput = { _ in XCTFail("Clicking to focus committed marked text") }
            editor.onMouse = { button, action, _, _, _ in order.append("\(button) \(action)") }
            let click = try XCTUnwrap(NSEvent.mouseEvent(with: .leftMouseDown, location: CGPoint(x: 2, y: 3),
                                                        modifierFlags: [], timestamp: 1, windowNumber: 0,
                                                        context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
            editor.mouseDown(with: click)
            XCTAssertEqual(order, ["focus", "left press"])
        }
    }

    func testScrollOverTextPansDeskExactlyLikeBackground() async throws {
        try await MainActor.run {
            let editor = EditorGrid(frame: .zero)
            let canvas = DeskCanvas(editor: editor)
            canvas.frame = CGRect(x: 0, y: 0, width: 1000, height: 680)
            var state = DeskState()
            state.activeID = state.add(path: "passage.md")
            state.zoom = 1.5
            canvas.update(state: state, overview: false)
            editor.consume([["grid_resize", [1, 55, 4]]])
            var editorMouseEvents: [String] = []
            editor.onMouse = { button, _, _, _, _ in editorMouseEvents.append(button) }
            var panning: [CGPoint] = []
            canvas.onPan = { panning.append($0) }

            let raw = try XCTUnwrap(CGEvent(scrollWheelEvent2Source: nil, units: .line,
                                            wheelCount: 2, wheel1: 3, wheel2: 0, wheel3: 0))
            let wheel = try XCTUnwrap(NSEvent(cgEvent: raw))
            canvas.scrollWheel(with: wheel)
            let expectedPan = try XCTUnwrap(panning.last)
            XCTAssertNotEqual(expectedPan.y, state.viewportY)

            canvas.update(state: state, overview: false)
            panning.removeAll()
            editor.scrollWheel(with: wheel)
            XCTAssertEqual(panning.last, expectedPan)
            XCTAssertTrue(editorMouseEvents.isEmpty)
        }
    }
}
