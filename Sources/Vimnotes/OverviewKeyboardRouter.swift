import AppKit

/// Keeps the shortcut and its following label on the same window event path.
/// A still-depressed Command key belongs to the opening chord until it is lifted.
@MainActor
final class OverviewKeyboardRouter {
    private var openingCommandIsDown = false
    private var capturedKey: UInt16?

    func reset() {
        openingCommandIsDown = false
        capturedKey = nil
    }

    func handle(_ event: NSEvent, in window: NSWindow, desk: WorkspaceWindow) -> Bool {
        switch event.type {
        case .flagsChanged:
            if !event.modifierFlags.contains(.command) { openingCommandIsDown = false }
            return false
        case .keyUp:
            if event.keyCode == capturedKey { capturedKey = nil }
            if !event.modifierFlags.contains(.command) { openingCommandIsDown = false }
            return false
        case .keyDown: break
        default: return false
        }
        guard window.attachedSheet == nil else { reset(); return false }
        if event.isARepeat && event.keyCode == capturedKey { return true }

        let modifiers = event.modifierFlags.intersection([.command, .control, .option, .shift])
        let character = event.charactersIgnoringModifiers
        if modifiers == .command && (character == "1" || event.keyCode == 18) {
            if !event.isARepeat {
                desk.toggleOverview()
                openingCommandIsDown = true
                capturedKey = event.keyCode
            }
            return true
        }
        if !modifiers.contains(.command) { openingCommandIsDown = false }
        guard desk.handleOverviewKey(event, allowingCommand: openingCommandIsDown) else {
            openingCommandIsDown = false
            return false
        }
        // Holding a label or Return across an asynchronous file switch must not
        // feed its repeats into the newly selected Vim buffer.
        if !DeskCanvas.isOverviewDirection(event) { capturedKey = event.keyCode }
        return true
    }
}
