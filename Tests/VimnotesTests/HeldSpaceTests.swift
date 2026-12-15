import AppKit
import XCTest
@testable import Vimnotes

@MainActor
final class HeldSpaceTests: XCTestCase {
    private func desk() -> (DeskWindow, EditorGrid) {
        let window = DeskWindow(contentRect: CGRect(x: 0, y: 0, width: 480, height: 160),
                                styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let editor = EditorGrid(frame: CGRect(x: 0, y: 0, width: 480, height: 160))
        window.contentView = editor
        window.makeFirstResponder(editor)
        return (window, editor)
    }

    private func key(_ text: String, code: UInt16, in window: NSWindow, up: Bool = false,
                     repeatKey: Bool = false) throws -> NSEvent {
        try XCTUnwrap(NSEvent.keyEvent(with: up ? .keyUp : .keyDown, location: .zero,
                                       modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                       windowNumber: window.windowNumber, context: nil, characters: text,
                                       charactersIgnoringModifiers: text, isARepeat: repeatKey, keyCode: code))
    }

    func testHeldSpaceSendsACompleteVimMappingForEveryDirection() throws {
        let (window, editor) = desk()
        var input: [String] = []
        editor.onInput = { input.append($0) }
        window.sendEvent(try key(" ", code: 49, in: window))
        window.sendEvent(try key(" ", code: 49, in: window, repeatKey: true))
        XCTAssertTrue(input.isEmpty)
        for (letter, code): (String, UInt16) in [("l", 37), ("j", 38), ("h", 4), ("k", 40)] {
            window.sendEvent(try key(letter, code: code, in: window))
            window.sendEvent(try key(letter, code: code, in: window, up: true))
        }
        window.sendEvent(try key("l", code: 37, in: window))
        window.sendEvent(try key("l", code: 37, in: window, repeatKey: true))
        window.sendEvent(try key(" ", code: 49, in: window, up: true))
        window.sendEvent(try key("h", code: 4, in: window))
        XCTAssertEqual(input, [" l", " j", " h", " k", " l", " l", "h"])
    }

    func testTappedSpaceKeepsItsVimMeaningAndPreservesUnrelatedInput() throws {
        let (window, editor) = desk()
        var input: [String] = []
        editor.onInput = { input.append($0) }
        for _ in 0..<2 {
            window.sendEvent(try key(" ", code: 49, in: window))
            window.sendEvent(try key(" ", code: 49, in: window, up: true))
        }
        window.sendEvent(try key(" ", code: 49, in: window))
        window.sendEvent(try key("x", code: 7, in: window))
        window.sendEvent(try key(" ", code: 49, in: window, up: true))
        XCTAssertEqual(input, [" ", " ", " ", "x"])
    }

    func testInactiveEditorCannotReceiveAPendingTap() throws {
        let (window, editor) = desk()
        var input: [String] = []
        editor.onInput = { input.append($0) }
        window.sendEvent(try key(" ", code: 49, in: window))
        let field = NSTextView(frame: .zero)
        editor.addSubview(field)
        window.makeFirstResponder(field)
        window.makeFirstResponder(editor)
        window.sendEvent(try key(" ", code: 49, in: window, up: true))
        window.sendEvent(try key("j", code: 38, in: window))
        XCTAssertEqual(input, ["j"])

        editor.consume([["mode_change", ["insert", 0]]])
        let insertSpace = try key(" ", code: 49, in: window)
        XCTAssertFalse(window.performKeyEquivalent(with: insertSpace))
        window.sendEvent(insertSpace)
        window.sendEvent(try key("h", code: 4, in: window))
        window.sendEvent(try key(" ", code: 49, in: window, up: true))
        XCTAssertEqual(input, ["j", " ", "h"])
    }
}
