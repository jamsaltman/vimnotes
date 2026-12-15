import AppKit

final class DeskWindow: NSWindow {
    private let overviewKeyboard = OverviewKeyboardRouter()
    private weak var spaceEditor: EditorGrid?
    private var pendingSpace = false
    private var hintDelay: DispatchWorkItem?

    private func releaseSpace(deliverTap: Bool) {
        let target = spaceEditor
        let sendTap = pendingSpace && deliverTap && target === firstResponder
        hintDelay?.cancel()
        hintDelay = nil
        if spaceEditor != nil { (windowController as? WorkspaceWindow)?.showSpatialKeys(false) }
        spaceEditor = nil
        pendingSpace = false
        if sendTap { target?.onInput?(" ") }
    }

    // Space is a regular key, so NSEvent's modifier flags never report it as
    // held. Delay its Vim input until we know whether this is a tap or a chord.
    // Deliver every chord through Vim (including repeated directions), keeping
    // operator arguments, macro recording, and the existing Space mappings intact.
    private func handleHeldSpace(_ event: NSEvent, desk: WorkspaceWindow?) -> Bool {
        let modifiers = event.modifierFlags.intersection([.command, .control, .option, .shift])
        if event.keyCode == 49 {
            if event.type == .keyUp {
                let captured = spaceEditor != nil
                releaseSpace(deliverTap: true)
                return captured
            }
            if event.isARepeat && spaceEditor != nil { return true }
            guard modifiers.isEmpty, event.characters == " ",
                  let editor = firstResponder as? EditorGrid, editor.acceptsSpatialShortcut,
                  !event.isARepeat, desk?.engine.waitingForInput != true else { return false }
            spaceEditor = editor
            pendingSpace = true
            let show = DispatchWorkItem { [weak self, weak desk] in
                guard self?.spaceEditor != nil else { return }
                desk?.showSpatialKeys(true)
            }
            hintDelay = show
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.18, execute: show)
            return true
        }

        guard event.type == .keyDown, let editor = spaceEditor else { return false }
        guard firstResponder === editor else {
            releaseSpace(deliverTap: false)
            return false
        }
        if modifiers.subtracting(.shift).isEmpty, editor.acceptsSpatialShortcut,
           let key = event.characters, ["h", "j", "k", "l"].contains(key.lowercased()) {
            pendingSpace = false
            editor.onInput?(" " + key)
            return true
        }
        // Preserve ordinary sequences such as f<Space>x. App commands and
        // focus changes cancel the gesture instead of leaving a pending leader.
        releaseSpace(deliverTap: !modifiers.contains(.command))
        return false
    }

    @discardableResult
    override func makeFirstResponder(_ responder: NSResponder?) -> Bool {
        let accepted = super.makeFirstResponder(responder)
        if accepted, let destination = firstResponder, destination !== self,
           destination !== spaceEditor {
            releaseSpace(deliverTap: false)
        }
        return accepted
    }

    override func resignKey() {
        releaseSpace(deliverTap: false)
        overviewKeyboard.reset()
        super.resignKey()
    }

    private func handleDeskShortcut(_ event: NSEvent) -> Bool {
        if attachedSheet != nil {
            releaseSpace(deliverTap: false)
            overviewKeyboard.reset()
            return false
        }
        let desk = windowController as? WorkspaceWindow
        if let desk, desk.isIndexVisible, event.type == .keyDown {
            let flags = event.modifierFlags.intersection([.command, .option, .control, .shift])
            if flags.isEmpty && event.keyCode == 53 { desk.closeIndex(); return true }
            if flags == .command && event.charactersIgnoringModifiers == "1" { desk.toggleOverview(); return true }
            return false
        }
        if let desk, overviewKeyboard.handle(event, in: self, desk: desk) {
            releaseSpace(deliverTap: false)
            return true
        }
        switch event.type {
        case .keyDown, .keyUp:
            if handleHeldSpace(event, desk: desk) { return true }
        case .leftMouseDown, .rightMouseDown, .otherMouseDown:
            releaseSpace(deliverTap: false)
        default: break
        }
        guard event.type == .keyDown, let desk else { return false }
        let modifiers = event.modifierFlags.intersection([.command, .control, .option, .shift])
        let key = event.charactersIgnoringModifiers?.lowercased()
        if modifiers == .option, let key, ["h", "j", "k", "l"].contains(key) {
            // In Insert mode the input method still owns Option combinations.
            return desk.handleDirectionalShortcut(key)
        }
        if modifiers == .control, event.keyCode == 48 || key == "\t" {
            if !event.isARepeat { desk.previousActiveNote() }
            return true
        }
        guard modifiers == .command else { return false }
        if event.keyCode == 36 || event.keyCode == 76 || key == "\r" {
            if !event.isARepeat { desk.toggleMaximized() }
            return true
        }
        if key == "j" {
            desk.jot()
            return true
        }
        // Accept the unshifted = on keyboards where + shares that key.
        if key == "=" {
            desk.zoomIn()
            return true
        }
        return false
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        handleDeskShortcut(event) || super.performKeyEquivalent(with: event)
    }

    override func sendEvent(_ event: NSEvent) {
        // Control-Tab can reach the window as ordinary key input. Intercept it
        // before AppKit cycles key views or the editor sends a Tab to Neovim.
        if !handleDeskShortcut(event) { super.sendEvent(event) }
    }
}
