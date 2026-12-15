import AppKit
import XCTest
@testable import Vimnotes

final class DeskMaximizeTests: XCTestCase {
    func testMaximizeResizesTheLiveEditorAndRestoresTheMap() async throws {
        try await MainActor.run {
            let suite = "test.writing-size." + UUID().uuidString
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            defer { defaults.removePersistentDomain(forName: suite) }
            let editor = EditorGrid(frame: .zero)
            let canvas = DeskCanvas(editor: editor, defaults: defaults)
            canvas.frame = CGRect(x: 0, y: 0, width: 1460, height: 780)
            var state = DeskState()
            let first = state.add(path: "writing.md")
            let second = state.add(path: "question.md", beside: first)
            state.activeID = first
            state.viewportX = -30
            state.viewportY = 8
            var gridSizes: [CGSize] = []
            editor.onResize = { gridSizes.append(CGSize(width: $0, height: $1)) }
            canvas.update(state: state, overview: false)
            let mapGrid = try XCTUnwrap(gridSizes.last)
            let sheet = try XCTUnwrap(editor.superview as? DeskCardView)
            let frames = Dictionary(uniqueKeysWithValues: canvas.subviews.compactMap { view in
                (view as? DeskCardView).map { ($0.id, $0.frame) }
            })
            XCTAssertEqual(Set(frames.keys), [first, second])

            canvas.onPan = { _ in XCTFail("Expanded writing changed the desk camera") }
            canvas.onMove = { _, _ in XCTFail("Expanded writing reordered a note") }
            canvas.onZoom = { _, _ in XCTFail("Expanded writing changed the desk zoom") }
            canvas.update(state: state, overview: false, maximized: true)
            canvas.layoutSubtreeIfNeeded()
            XCTAssertTrue(editor.superview === sheet)
            XCTAssertEqual(sheet.frame, canvas.bounds)
            XCTAssertEqual(canvas.subviews.compactMap { ($0 as? DeskCardView)?.id }, [first])
            let expandedGrid = try XCTUnwrap(gridSizes.last)
            XCTAssertGreaterThan(expandedGrid.width, mapGrid.width)
            XCTAssertGreaterThan(expandedGrid.height, mapGrid.height)
            XCTAssertGreaterThan(expandedGrid.width, 90)
            XCTAssertEqual(sheet.frame.size, sheet.bounds.size)
            XCTAssertEqual(editor.activeFont.pointSize, 18)
            let liveRect = editor.convert(editor.bounds, to: canvas)
            XCTAssertEqual(liveRect.midX, canvas.bounds.midX, accuracy: 1)
            XCTAssertGreaterThan(liveRect.height, canvas.bounds.height * 0.8)
            XCTAssertEqual(liveRect.width, canvas.bounds.width - 2 * DeskCardView.horizontalTextInset, accuracy: 0.5)

            let wheel = try XCTUnwrap(CGEvent(scrollWheelEvent2Source: nil, units: .line,
                                               wheelCount: 2, wheel1: 2, wheel2: 1, wheel3: 0))
            editor.scrollWheel(with: try XCTUnwrap(NSEvent(cgEvent: wheel)))
            canvas.reveal(id: second)
            editor.onKeyboardCursor?(CGRect(x: 2000, y: 2000, width: 9, height: 21))
            canvas.zoomIn()
            XCTAssertEqual(canvas.maximizedFontSize, 19)
            XCTAssertEqual(editor.activeFont.pointSize, 19)
            XCTAssertEqual(editor.convert(editor.bounds, to: canvas), liveRect)
            XCTAssertLessThan(try XCTUnwrap(gridSizes.last).width, expandedGrid.width)
            canvas.update(state: state, overview: false, maximized: true)
            XCTAssertEqual(editor.activeFont.pointSize, 19)

            canvas.update(state: state, overview: false, maximized: false)
            XCTAssertEqual(canvas.zoomPercent, 125)
            XCTAssertEqual(editor.activeFont.pointSize, EditorGrid.textFont.pointSize)
            XCTAssertEqual(gridSizes.last, mapGrid)
            for view in canvas.subviews.compactMap({ $0 as? DeskCardView }) {
                XCTAssertEqual(view.frame, frames[view.id])
            }
            XCTAssertEqual(canvas.subviews.compactMap { $0 as? DeskCardView }.count, frames.count)
        }
    }

    func testWritingSizePersistsAcrossDesksAndRelaunchIndependentOfTheirZoom() async throws {
        try await MainActor.run {
            let suite = "test.shared-writing-size." + UUID().uuidString
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            defer { defaults.removePersistentDomain(forName: suite) }

            let a = DeskCanvas(editor: EditorGrid(frame: .zero), defaults: defaults)
            let b = DeskCanvas(editor: EditorGrid(frame: .zero), defaults: defaults)
            a.frame.size = CGSize(width: 1200, height: 800)
            b.frame.size = CGSize(width: 900, height: 600)
            var first = DeskState(), other = DeskState()
            first.activeID = first.add(path: "one.md")
            other.activeID = other.add(path: "two.md")
            first.zoom = 0.5
            other.zoom = 2
            a.update(state: first, overview: false, maximized: true)
            b.update(state: other, overview: false, maximized: true)
            XCTAssertEqual(a.editor.activeFont.pointSize, 18)
            XCTAssertEqual(b.editor.activeFont.pointSize, 18)
            var refreshed = 0
            b.onDisplayZoomChange = { refreshed += 1 }
            a.zoomIn()
            XCTAssertEqual(b.editor.activeFont.pointSize, 19)
            XCTAssertEqual(refreshed, 1)

            let reopenedDefaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            let reopened = DeskCanvas(editor: EditorGrid(frame: .zero), defaults: reopenedDefaults)
            reopened.frame = a.frame
            reopened.update(state: other, overview: false, maximized: true)
            XCTAssertEqual(reopened.editor.activeFont.pointSize, 19)
            a.update(state: first, overview: true, maximized: true)
            a.onZoom = { scale, _ in first.zoom = scale }
            a.zoomIn()
            XCTAssertEqual(first.zoom, 0.5, accuracy: 0.001)
            XCTAssertEqual(a.zoomPercent, 125)
            XCTAssertEqual(b.editor.activeFont.pointSize, 19)
            b.resetZoom()
            XCTAssertEqual(reopened.editor.activeFont.pointSize, 18)
            XCTAssertEqual(a.maximizedFontSize, 18)
            a.update(state: first, overview: false, maximized: true)
            XCTAssertEqual(a.editor.activeFont.pointSize, 18)

            for _ in 0..<35 { a.zoomIn() }
            XCTAssertEqual(reopened.editor.activeFont.pointSize, 36)
            XCTAssertFalse(a.canIncreaseSize)
            for _ in 0..<35 { a.zoomOut() }
            XCTAssertEqual(b.editor.activeFont.pointSize, 10)
            XCTAssertFalse(a.canDecreaseSize)
            a.resetZoom()
            XCTAssertFalse(b.canResetSize)
            b.update(state: other, overview: false)
            XCTAssertEqual(b.zoomPercent, 200)
            XCTAssertEqual(b.editor.activeFont.pointSize, EditorGrid.textFont.pointSize)
        }
    }

    func testOverviewSelectionAndWindowResizeKeepTheNewNoteMaximized() async throws {
        try await MainActor.run {
            let suite = "test.writing-size." + UUID().uuidString
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            defer { defaults.removePersistentDomain(forName: suite) }
            let editor = EditorGrid(frame: .zero)
            let canvas = DeskCanvas(editor: editor, defaults: defaults)
            canvas.frame = CGRect(x: 0, y: 0, width: 900, height: 650)
            var state = DeskState()
            let first = state.add(path: "a.md")
            let second = state.add(path: "b.md", beside: first)
            state.activeID = first
            var gridHeight = 0
            editor.onResize = { _, rows in gridHeight = rows }
            canvas.update(state: state, overview: false, maximized: true)
            canvas.layoutSubtreeIfNeeded()
            let originalRows = gridHeight
            canvas.update(state: state, overview: true, maximized: true)
            XCTAssertTrue(editor.isHidden)
            XCTAssertEqual(Set(canvas.subviews.compactMap { ($0 as? DeskCardView)?.id }), [first, second])
            canvas.onFocus = { id in
                state.activeID = id
                canvas.update(state: state, overview: false, maximized: true)
            }
            let jump = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                                                     timestamp: 1, windowNumber: 0, context: nil, characters: "s",
                                                     charactersIgnoringModifiers: "s", isARepeat: false, keyCode: 1))
            canvas.keyDown(with: jump)
            XCTAssertFalse(editor.isHidden)
            let sheet = try XCTUnwrap(editor.superview as? DeskCardView)
            XCTAssertEqual(sheet.id, second)
            XCTAssertEqual(canvas.subviews.compactMap { ($0 as? DeskCardView)?.id }, [second])
            canvas.frame.size.height += 150
            canvas.layoutSubtreeIfNeeded()
            XCTAssertEqual(sheet.frame, canvas.bounds)
            XCTAssertGreaterThan(gridHeight, originalRows)
            canvas.onFocus = nil
        }
    }
}
