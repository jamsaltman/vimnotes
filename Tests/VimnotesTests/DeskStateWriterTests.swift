import Foundation
import XCTest
@testable import Vimnotes

final class DeskStateWriterTests: XCTestCase {
    @MainActor
    func testSlowWriteCoalescesSnapshotsAndFinalFlushWaitsForLatestState() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = WorkspaceStore(root: root, stateDirectory: root)
        let firstStarted = expectation(description: "First save started")
        let wrote = expectation(description: "Only first and newest snapshot written")
        wrote.expectedFulfillmentCount = 2
        let lastSaved = expectation(description: "Coalesced completions delivered")
        lastSaved.expectedFulfillmentCount = 2
        let allowWrite = DispatchSemaphore(value: 0)
        let writer = DeskStateWriter { state in
            XCTAssertFalse(Thread.isMainThread)
            if state.viewportX == 1 {
                firstStarted.fulfill()
                guard allowWrite.wait(timeout: .now() + 5) == .success else {
                    throw CocoaError(.fileWriteUnknown)
                }
            }
            XCTAssertNotEqual(state.viewportX, 2)
            try store.save(state)
            wrote.fulfill()
        }
        var state = DeskState()
        state.viewportX = 1
        writer.save(state)
        await fulfillment(of: [firstStarted], timeout: 3)
        for location in [2, 3] {
            state.viewportX = CGFloat(location)
            writer.save(state) { result in
                if case .failure(let error) = result { XCTFail(error.localizedDescription) }
                XCTAssertEqual(try? store.load().viewportX, 3)
                lastSaved.fulfill()
            }
        }
        allowWrite.signal()
        await fulfillment(of: [wrote, lastSaved], timeout: 3)
    }
}
