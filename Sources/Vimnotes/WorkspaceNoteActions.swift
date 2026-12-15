import AppKit
import Darwin

extension WorkspaceWindow {
    @objc func renameNote() {
        whenFocused { [weak self] in
            guard let self, let window, window.attachedSheet == nil,
                  let note = state.cards.first(where: { $0.id == self.state.activeID }) else { return }
            let sheet = NSAlert()
            sheet.messageText = "Rename File"
            let oldName = (note.snapshot.path as NSString).lastPathComponent
            let parent = (note.snapshot.path as NSString).deletingLastPathComponent
            let folder = note.snapshot.path.isEmpty ? "notes" : parent.isEmpty ? workspace.lastPathComponent : parent
            sheet.informativeText = "Choose a filename in \(folder)."
            let input = NSTextField(frame: CGRect(x: 0, y: 0, width: 310, height: 26))
            input.placeholderString = "Note name.md"
            input.stringValue = oldName.isEmpty ? "Untitled.md" : oldName
            input.setAccessibilityLabel("Filename")
            let update = NSButton(checkboxWithTitle: "Update topic headings in open notes", target: nil, action: nil)
            update.state = .off
            if !oldName.isEmpty && state.cards.count > 1 {
                let stack = NSStackView(views: [input, update])
                stack.orientation = .vertical
                stack.alignment = .leading
                stack.spacing = 9
                stack.frame = NSRect(x: 0, y: 0, width: 310, height: 56)
                input.widthAnchor.constraint(equalToConstant: 310).isActive = true
                sheet.accessoryView = stack
            } else { sheet.accessoryView = input }
            sheet.addButton(withTitle: "Rename")
            sheet.addButton(withTitle: "Cancel")
            sheet.window.initialFirstResponder = input
            sheet.beginSheetModal(for: window) { [weak self] answer in
                guard answer == .alertFirstButtonReturn else { return }
                self?.rename(note.id, to: input.stringValue, updateTopics: update.state == .on)
            }
            if let fieldEditor = input.currentEditor() {
                let stem = (input.stringValue as NSString).deletingPathExtension
                fieldEditor.selectedRange = NSRange(location: 0, length: (stem as NSString).length)
            }
        }
    }

    private func rename(_ id: String, to name: String, updateTopics: Bool) {
        whenFocused { [weak self] in
            guard let self, state.activeID == id else { return }
            changingFocus = true
            engine.luaIfUnblocked("return Desk.rename(...)", [id, name, updateTopics]) { [weak self] result in
                guard let self else { return }
                switch result {
                case .failure(let error):
                    showError(error.localizedDescription)
                case .success(let value):
                    if let payload = value as? [String: Any], let previous = payload["previousPath"] as? String,
                       let path = payload["path"] as? String {
                        // Restored cards can still be waiting to attach to their shared buffer.
                        if !previous.isEmpty {
                            for i in state.cards.indices where state.cards[i].source?.path == previous {
                                state.cards[i].source?.path = path
                            }
                            for i in state.cards.indices where state.cards[i].snapshot.path == previous {
                                state.cards[i].snapshot.path = path
                            }
                        }
                        lastError = payload["linkWarning"] as? String
                        state.apply(DeskSnapshot(payload: payload))
                        render()
                        saveSoon()
                        startIndex()
                    }
                }
                changingFocus = false
                drainActions()
            }
        }
    }

    @objc func trashNote() {
        whenFocused { [weak self] in
            guard let self, let window, window.attachedSheet == nil,
                  let card = state.cards.first(where: { $0.id == self.state.activeID }) else { return }
            let path = card.snapshot.path
            let name = path.isEmpty ? "this note" : "“\((path as NSString).lastPathComponent)”"
            let alert = NSAlert()
            alert.messageText = "Move \(name) to Trash?"
            alert.informativeText = "This closes every view of the note on this canvas. You can recover the file from the Trash in Finder."
            alert.addButton(withTitle: "Cancel").keyEquivalent = "\r"
            let trash = alert.addButton(withTitle: "Move to Trash")
            trash.hasDestructiveAction = true
            alert.beginSheetModal(for: window) { [weak self] answer in
                if answer == .alertSecondButtonReturn { self?.moveToTrash(card.id) }
            }
        }
    }

    private func moveToTrash(_ id: String) {
        whenFocused { [weak self] in
            guard let self, state.activeID == id else { return }
            changingFocus = true
            engine.luaIfUnblocked("return Desk.prepareTrash(...)", [id]) { [weak self] result in
                guard let self else { return }
                do {
                    guard let details = try result.get() as? [String: Any], let path = details["path"] as? String else {
                        throw NvimError(message: "The editor could not identify this file.")
                    }
                    let file = path.isEmpty ? nil : try TrashFile(details: details)
                    Task { await self.finishTrash(id: id, path: path, file: file) }
                } catch { fileActionFailed(error.localizedDescription) }
            }
        }
    }

    private func finishTrash(id: String, path: String, file: TrashFile?) async {
        let move: TrashMove?
        do {
            if let file {
                let root = workspace
                move = try await Task.detached(priority: .userInitiated) {
                    try file.moveToTrash(in: root, path: path)
                }.value
            } else {
                move = nil // An untouched draft has no disk file.
            }
        } catch {
            fileActionFailed(error.localizedDescription)
            return
        }

        // Once the move succeeds, the editor must release its buffers before
        // the focus gate opens. A rejected preflight here would split the transaction.
        do {
            var removed: Set<String> = try await withCheckedThrowingContinuation { continuation in
                engine.lua("return Desk.didTrash(...)", [id, path]) { result in
                    continuation.resume(with: result.map { Set($0 as? [String] ?? [id]) })
                }
            }
            if !path.isEmpty {
                for card in state.cards where card.snapshot.path == path { removed.insert(card.id) }
            }
            lastError = nil
            startIndex()
            didTrashNotes(ids: removed)
        } catch {
            var message = error.localizedDescription
            if let move {
                do { try await Task.detached(priority: .userInitiated) { try move.restore() }.value }
                catch { message += " Recover the file from Finder’s Trash. " + error.localizedDescription }
            } else if file != nil {
                message += " Recover the file from Finder’s Trash."
            }
            fileActionFailed(message)
        }
    }

    private func fileActionFailed(_ message: String) {
        showError(message)
        changingFocus = false
        drainActions()
    }
}

private struct TrashMove: Sendable {
    let source: URL
    let destination: URL

    func restore() throws {
        guard source.resolvingSymlinksInPath().path == source.path else {
            throw NvimError(message: "The original location changed.")
        }
        // moveItem fails if an external change has created a new file here.
        try FileManager.default.moveItem(at: destination, to: source)
    }
}

/// Only this typed identity crosses from the editor callback to the file worker.
private struct TrashFile: Sendable {
    let device: Int64
    let inode: UInt64
    let size: Int64
    let seconds: Int
    let nanoseconds: Int

    init(details: [String: Any]) throws {
        guard let device = details["device"] as? NSNumber, let inode = details["inode"] as? NSNumber,
              let size = details["size"] as? NSNumber, let seconds = details["sec"] as? NSNumber,
              let nanoseconds = details["nsec"] as? NSNumber else {
            throw NvimError(message: "The editor could not identify this file.")
        }
        self.device = device.int64Value
        self.inode = inode.uint64Value
        self.size = size.int64Value
        self.seconds = seconds.intValue
        self.nanoseconds = nanoseconds.intValue
    }

    /// A file provider may block for an unpredictable duration during coordination.
    /// Validate the editor's saved file inside the accessor and move it there.
    func moveToTrash(in workspace: URL, path: String) throws -> TrashMove? {
        let root = workspace.resolvingSymlinksInPath().standardizedFileURL
        let file = root.appendingPathComponent(path).standardizedFileURL
        let prefix = root.path.hasSuffix("/") ? root.path : root.path + "/"
        guard file.path.hasPrefix(prefix) else { throw NvimError(message: "The note is outside this workspace.") }
        var error: NSError?
        var target: NSURL?
        var operationError: Error?
        let coordinator = NSFileCoordinator()
        coordinator.coordinate(writingItemAt: file, options: .forDeleting, error: &error) { url in
            do {
                var info = stat()
                guard url.standardizedFileURL.path == file.path,
                      file.resolvingSymlinksInPath().path == file.path,
                      lstat(url.path, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG,
                      device == Int64(info.st_dev), inode == info.st_ino, size == info.st_size,
                      seconds == info.st_mtimespec.tv_sec, nanoseconds == info.st_mtimespec.tv_nsec else {
                    throw NvimError(message: "The file changed before it could be moved to Trash. Reopen it and try again.")
                }
                try FileManager.default.trashItem(at: url, resultingItemURL: &target)
            } catch { operationError = error }
        }
        if let error { throw error }
        if let operationError { throw operationError }
        return target.map { TrashMove(source: file, destination: $0 as URL) }
    }
}
