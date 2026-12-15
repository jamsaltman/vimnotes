import AppKit

/// Coordinates a single note's presentation with AppKit's asynchronous transition
/// between the desk's original window and a native full-screen Space.
@MainActor
final class NoteFullScreen: NSObject {
    private enum Phase { case windowed, entering, fullScreen, exiting }
    private let center: NotificationCenter
    private weak var window: NSWindow?
    private var phase: Phase = .windowed
    private var maximized = false
    private var enteredForNote = false

    var onReturnToDesk: (() -> Void)?

    init(center: NotificationCenter = .default) {
        self.center = center
    }

    func attach(to window: NSWindow) {
        center.removeObserver(self)
        self.window = window
        phase = window.styleMask.contains(.fullScreen) ? .fullScreen : .windowed
        maximized = false
        enteredForNote = false
        window.collectionBehavior.insert(.fullScreenPrimary)
        center.addObserver(self, selector: #selector(willEnter), name: NSWindow.willEnterFullScreenNotification, object: window)
        center.addObserver(self, selector: #selector(didEnter), name: NSWindow.didEnterFullScreenNotification, object: window)
        center.addObserver(self, selector: #selector(willExit), name: NSWindow.willExitFullScreenNotification, object: window)
        center.addObserver(self, selector: #selector(didExit), name: NSWindow.didExitFullScreenNotification, object: window)
        center.addObserver(self, selector: #selector(willClose), name: NSWindow.willCloseNotification, object: window)
    }

    func setMaximized(_ enabled: Bool) {
        maximized = enabled
        reconcile()
    }

    private func reconcile() {
        guard let window else { return }
        switch phase {
        case .windowed where maximized:
            enteredForNote = true
            phase = .entering
            window.toggleFullScreen(nil)
        case .fullScreen where enteredForNote && !maximized:
            phase = .exiting
            window.toggleFullScreen(nil)
        default: break
        }
    }

    @objc private func willEnter(_ notification: Notification) { phase = .entering }

    @objc private func didEnter(_ notification: Notification) {
        phase = .fullScreen
        finishTransition()
    }

    @objc private func willExit(_ notification: Notification) {
        let manualExit = phase != .exiting
        phase = .exiting
        if manualExit { returnToDeskIfNeeded() }
    }

    @objc private func didExit(_ notification: Notification) {
        let manualExit = phase != .exiting
        phase = .windowed
        enteredForNote = false
        if manualExit { returnToDeskIfNeeded() }
        finishTransition()
    }

    private func finishTransition() {
        // AppKit is still completing its animation inside didEnter/didExit.
        DispatchQueue.main.async { [weak self] in self?.reconcile() }
    }

    private func returnToDeskIfNeeded() {
        guard maximized else { return }
        maximized = false
        onReturnToDesk?()
    }

    func failedToEnter() {
        phase = .windowed
        enteredForNote = false
        returnToDeskIfNeeded()
    }

    func failedToExit() {
        // The user has their desk back; leave control of this Space to macOS.
        phase = .fullScreen
        enteredForNote = false
    }

    @objc private func willClose(_ notification: Notification) {
        center.removeObserver(self)
        window = nil
    }
}
