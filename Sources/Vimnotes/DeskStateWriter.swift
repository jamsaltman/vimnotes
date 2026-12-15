import Foundation

/// The main actor hands off immutable desk snapshots. At most one write and
/// one newer snapshot are retained, even when the backing volume is slow.
@MainActor
final class DeskStateWriter {
    typealias Completion = (Result<Void, Error>) -> Void

    private let queue = DispatchQueue(label: "app.vimnotes.desk-state", qos: .utility)
    private let write: @Sendable (DeskState) throws -> Void
    private var writing = false
    private var next: DeskState?
    private var waiters: [Completion] = []

    init(write: @escaping @Sendable (DeskState) throws -> Void) {
        self.write = write
    }

    func save(_ snapshot: DeskState, completion: Completion? = nil) {
        next = snapshot
        if let completion { waiters.append(completion) }
        startNext()
    }

    private func startNext() {
        guard !writing, let snapshot = next else { return }
        writing = true
        next = nil
        let callbacks = waiters
        waiters.removeAll()
        queue.async { [self, write] in
            let result = Result { try write(snapshot) }
            DispatchQueue.main.async {
                self.writing = false
                // Start any waiting write before invoking callbacks that may
                // synchronously request another flush or close the window.
                self.startNext()
                for callback in callbacks { callback(result) }
            }
        }
    }
}
