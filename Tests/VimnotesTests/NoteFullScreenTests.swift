import AppKit
import XCTest
@testable import Vimnotes

final class NoteFullScreenTests: XCTestCase {
    /// Drives the coordinator with AppKit's notification names, without moving
    /// the user's desktop into a new Space or even ordering a window onscreen.
    @MainActor
    private final class RecordingWindow: NSWindow {
        var toggles = 0
        override func toggleFullScreen(_ sender: Any?) { toggles += 1 }
    }

    @MainActor
    private final class Fixture {
        let center = NotificationCenter()
        let window = RecordingWindow(contentRect: .zero, styleMask: [.titled, .resizable], backing: .buffered, defer: true)
        let coordinator: NoteFullScreen
        var returnedToDesk = 0

        init() {
            coordinator = NoteFullScreen(center: center)
            coordinator.attach(to: window)
            coordinator.onReturnToDesk = { [weak self] in self?.returnedToDesk += 1 }
        }

        func completeEnter() {
            center.post(name: NSWindow.willEnterFullScreenNotification, object: window)
            center.post(name: NSWindow.didEnterFullScreenNotification, object: window)
        }

        func completeExit() {
            center.post(name: NSWindow.willExitFullScreenNotification, object: window)
            center.post(name: NSWindow.didExitFullScreenNotification, object: window)
        }

        func nextMainQueueTurn() async {
            await withCheckedContinuation { resume in
                DispatchQueue.main.async { resume.resume() }
            }
        }
    }

    @MainActor
    func testOnlyExitFullScreenWhenEnteredForMaximizedNote() async {
        let fixture = Fixture()
        fixture.coordinator.setMaximized(true)
        XCTAssertEqual(fixture.window.toggles, 1)
        fixture.completeEnter()
        fixture.coordinator.setMaximized(false)
        XCTAssertEqual(fixture.window.toggles, 2)
        fixture.completeExit()
        XCTAssertEqual(fixture.returnedToDesk, 0)

        fixture.completeEnter() // User manually made the entire desk full screen.
        fixture.coordinator.setMaximized(true)
        fixture.coordinator.setMaximized(false)
        await fixture.nextMainQueueTurn()
        XCTAssertEqual(fixture.window.toggles, 2)
    }

    @MainActor
    func testRapidTogglesWaitUntilEachTransitionCompletes() async {
        let fixture = Fixture()
        fixture.coordinator.setMaximized(true)
        fixture.coordinator.setMaximized(false)
        XCTAssertEqual(fixture.window.toggles, 1)
        fixture.completeEnter()
        await fixture.nextMainQueueTurn()
        XCTAssertEqual(fixture.window.toggles, 2)

        fixture.coordinator.setMaximized(true)
        XCTAssertEqual(fixture.window.toggles, 2)
        fixture.completeExit()
        await fixture.nextMainQueueTurn()
        XCTAssertEqual(fixture.window.toggles, 3)
        XCTAssertEqual(fixture.returnedToDesk, 0)
    }

    @MainActor
    func testManualExitRestoresDeskAndDoesNotReenter() async {
        let fixture = Fixture()
        fixture.coordinator.setMaximized(true)
        fixture.completeEnter()
        fixture.completeExit()
        await fixture.nextMainQueueTurn()
        XCTAssertEqual(fixture.returnedToDesk, 1)
        XCTAssertEqual(fixture.window.toggles, 1)
    }

    @MainActor
    func testInterruptedEntryReturnsToDeskAndMayBeRetried() async {
        let fixture = Fixture()
        fixture.coordinator.setMaximized(true)
        fixture.coordinator.failedToEnter()
        XCTAssertEqual(fixture.returnedToDesk, 1)
        fixture.coordinator.setMaximized(true)
        XCTAssertEqual(fixture.window.toggles, 2)
        fixture.completeEnter()
        fixture.coordinator.setMaximized(false)
        fixture.coordinator.failedToExit()
        await fixture.nextMainQueueTurn()
        XCTAssertEqual(fixture.window.toggles, 3)
    }
}
