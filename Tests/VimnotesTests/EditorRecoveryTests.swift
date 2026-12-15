import AppKit
import XCTest
@testable import Vimnotes

@MainActor
final class EditorRecoveryTests: XCTestCase {
    private struct TimedOut: LocalizedError {
        let operation: String
        var errorDescription: String? { "Timed out waiting for " + operation }
    }

    private func wait(for operation: String, until condition: () -> Bool) async throws {
        let deadline = ProcessInfo.processInfo.systemUptime + 6
        while !condition() {
            guard ProcessInfo.processInfo.systemUptime < deadline else {
                XCTFail("Timed out waiting for " + operation)
                throw TimedOut(operation: operation)
            }
            try await Task.sleep(for: .milliseconds(12))
        }
    }

    private func lua(_ engine: NvimEngine, _ code: String, _ arguments: [Any] = []) async throws -> Any {
        var result: Result<Any, Error>?
        engine.lua(code, arguments) { result = $0 }
        try await wait(for: "editor RPC: " + code, until: { result != nil })
        return try XCTUnwrap(result).get()
    }

    private func fixture() throws -> (URL, URL, String) {
        _ = NSApplication.shared
        let source = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let vendor = source.appendingPathComponent(".build/vendor")
        let bins = (try? FileManager.default.contentsOfDirectory(at: vendor, includingPropertiesForKeys: nil)) ?? []
        let executable = ProcessInfo.processInfo.environment["NVIM"].map(URL.init(fileURLWithPath:)) ??
            bins.map { $0.appendingPathComponent("bin/nvim") }.first { FileManager.default.isExecutableFile(atPath: $0.path) }
        guard let executable else { throw XCTSkip("Build the bundled Neovim runtime to run the recovery tests.") }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root.appendingPathComponent(".swap"), withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let script = try String(contentsOf: source.appendingPathComponent("Sources/Vimnotes/Resources/desk.lua"), encoding: .utf8)
        let isolated = "vim.o.directory = vim.uv.cwd() .. '/.swap//'; vim.opt.swapfile = true; vim.opt.undofile = false"
        return (root, executable, script + "\n" + isolated)
    }

    private func descendants(of view: NSView) -> [NSView] {
        view.subviews.flatMap { [$0] + descendants(of: $0) }
    }

    func testConfirmedDisconnectRequiresExplicitReopenAndDropsOfflineTyping() async throws {
        let (root, executable, script) = try fixture()
        let original = Data("# Original\n保存済み.\n".utf8)
        let file = root.appendingPathComponent("README.md")
        try original.write(to: file)
        let desk = try WorkspaceWindow(root: root, engineURL: executable, lua: script, stateDirectory: root.appendingPathComponent(".desk"))
        defer { desk.engine.stop() }
        try desk.start()
        try await wait(for: "initial saved note", until: { desk.state.cards.first?.snapshot.lines.first == "# Original" })
        let views = descendants(of: try XCTUnwrap(desk.window?.contentView))
        let button = try XCTUnwrap(views.compactMap { $0 as? NSButton }.first { $0.title == "Reopen Saved Notes" })
        let editor = try XCTUnwrap(views.compactMap { $0 as? EditorGrid }.first)
        XCTAssertTrue(button.isHidden)

        desk.engine.lua("vim.schedule(function() vim.cmd('qall!') end)")
        try await wait(for: "confirmed editor exit", until: { !button.isHidden && !desk.engine.isReady })
        editor.onInput?("ioffline text<Esc>")
        XCTAssertEqual(try Data(contentsOf: file), original)

        button.performClick(nil)
        try await wait(for: "explicit editor reopen", until: { button.isHidden && desk.engine.isReady && !desk.changingFocus })
        var reloaded = false
        desk.whenFocused { reloaded = true }
        try await wait(for: "restored focus", until: { reloaded })
        let text = try await lua(desk.engine, "return vim.api.nvim_buf_get_lines(0, 0, -1, false)")
        XCTAssertEqual(text as? [String], ["# Original", "保存済み."])
        var saved: Bool?
        desk.flushForExit { saved = $0 }
        try await wait(for: "restored desk flush", until: { saved != nil })
        XCTAssertEqual(saved, true)
        XCTAssertEqual(try Data(contentsOf: file), original)
    }

    func testStartupConflictOpensWritableJotAndCloseWaitsForPendingFocus() async throws {
        let (root, executable, script) = try fixture()
        let locked = root.appendingPathComponent("README.md")
        let original = Data("original on disk\n".utf8)
        try original.write(to: locked)
        try Data("next note\n".utf8).write(to: root.appendingPathComponent("other.md"))

        let owner = NvimEngine(executable: executable, workspace: root)
        defer { owner.stop() }
        try owner.start()
        try await wait(for: "existing editor attachment", until: { owner.isReady })
        _ = try await lua(owner, """
            vim.o.directory = vim.uv.cwd() .. '/.swap//'
            vim.o.swapfile = true
            vim.cmd("silent edit README.md")
            vim.api.nvim_set_current_line("owner's unsaved edit")
            vim.cmd("silent preserve")
            """)

        // The standalone owner is not running the desk configuration. Vim can
        // pause on its startup/preserve message; acknowledge it before the
        // competing session begins and verify the owner's actual buffer.
        owner.input("<CR>")
        let before = try await lua(owner, "return vim.api.nvim_get_current_line()")
        XCTAssertEqual(before as? String, "owner's unsaved edit")

        let stateDirectory = root.appendingPathComponent(".desk")
        let desk = try WorkspaceWindow(root: root, engineURL: executable, lua: script, stateDirectory: stateDirectory)
        defer { desk.engine.stop() }
        try desk.start()
        try await wait(for: "writable conflict fallback", until: {
            !desk.changingFocus && desk.state.cards.count == 2 && desk.lastError != nil &&
                desk.state.cards.first(where: { $0.id == desk.state.activeID })?.snapshot.path == ""
        })
        let current = try await lua(desk.engine, "return Desk.snapshot().path")
        XCTAssertEqual(current as? String, "")
        let editor = try XCTUnwrap(descendants(of: try XCTUnwrap(desk.window?.contentView)).compactMap { $0 as? EditorGrid }.first)
        editor.onInput?("iWork in progress<Esc>")
        desk.openNote("other.md")
        var quitReady: Bool?
        var windowClosed = false
        desk.didClose = { windowClosed = true }
        desk.flushForExit { quitReady = $0 }
        XCTAssertFalse(desk.windowShouldClose(try XCTUnwrap(desk.window)))
        try await wait(for: "asynchronous close and quit flush", until: { windowClosed && quitReady != nil })
        XCTAssertEqual(quitReady, true)
        XCTAssertEqual(try Data(contentsOf: locked), original)
        // Neovim can notify the swap owner when another client attempts
        // to open its file. Acknowledge informational hit-enter only.
        var inspectedOwner = false
        owner.dismissPromptIfBlocked(with: "<CR>", whilePending: { true }) { _ in inspectedOwner = true }
        try await wait(for: "swap owner's prompt check", until: { inspectedOwner })
        let ownerText = try await lua(owner, "return vim.api.nvim_get_current_line()")
        XCTAssertEqual(ownerText as? String, "owner's unsaved edit")
        let stored = try WorkspaceStore(root: root, stateDirectory: stateDirectory).load()
        XCTAssertEqual(stored.cards.first(where: { $0.id == stored.activeID })?.snapshot.path, "other.md")
        let jot = try XCTUnwrap(stored.cards.first(where: { $0.snapshot.path.hasPrefix("notes/") }))
        XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent(jot.snapshot.path)), Data("Work in progress\n".utf8))
    }

    func testSixJotsRestoreTheWritingPassageAndMode() async throws {
        let (root, bin, script) = try fixture()
        let stateFolder = root.appendingPathComponent(".desktop")
        let workspace = try ExampleDesk.open(at: root.appendingPathComponent("Sample"), stateDirectory: stateFolder)
        let desk = try WorkspaceWindow(root: workspace, engineURL: bin, lua: script, stateDirectory: stateFolder)
        defer { desk.engine.stop() }
        let all = descendants(of: try XCTUnwrap(desk.window?.contentView))
        let edit = try XCTUnwrap(all.compactMap { $0 as? EditorGrid }.first)
        try desk.start()
        try await wait(for: "sample passage") { !desk.changingFocus && desk.state.cards[0].snapshot.screenLines != nil }
        let origin = desk.state.activeID
        edit.onInput?("i")
        try await wait(for: "insert caret") { desk.state.cards[0].snapshot.mode == "i" }
        let before = desk.state.cards[0].snapshot
        for i in 1...6 {
            desk.jot()
            edit.onInput?("Moment \(i)")
            desk.jot()
            try await wait(for: "jot \(i) back on the page") {
                desk.state.activeID == origin && !desk.changingFocus && desk.state.cards.count == 8 + i
            }
            let file = try XCTUnwrap(desk.state.cards.last?.snapshot.path)
            XCTAssertEqual(try String(contentsOf: workspace.appendingPathComponent(file), encoding: .utf8), "Moment \(i)\n")
        }
        let response = try await lua(desk.engine, "return Desk.snapshot()")
        let after = DeskSnapshot(payload: try XCTUnwrap(response as? [String: Any]))
        XCTAssertEqual(after.mode, "i")
        XCTAssertEqual(after.column, before.column)
        XCTAssertEqual(after.line, before.line)
        XCTAssertEqual(after.topline, before.topline)
    }

    func testJotTypeaheadSurvivesSourceConflict() async throws {
        let (root, bin, script) = try fixture()
        let url = root.appendingPathComponent("README.md")
        try Data("Original\n".utf8).write(to: url)
        let desk = try WorkspaceWindow(root: root, engineURL: bin, lua: script, stateDirectory: root.appendingPathComponent(".desk"))
        defer { desk.engine.stop() }
        let edit = try XCTUnwrap(descendants(of: try XCTUnwrap(desk.window?.contentView)).compactMap { $0 as? EditorGrid }.first)
        try desk.start()
        try await wait(for: "ready") { desk.state.cards.first?.snapshot.lines.first == "Original" && !desk.changingFocus }
        edit.onInput?("A draft")
        try await wait(for: "dirty") { desk.state.cards.first?.snapshot.modified == true }
        try Data("Edited elsewhere\n".utf8).write(to:url,options:.atomic)
        desk.jot()
        edit.onInput?("A very important thought")
        try await wait(for: "capture despite conflict") {
            desk.state.cards.last?.snapshot.lines.first == "A very important thought"
        }
        desk.jot()
        try await wait(for: "return to edited source") { desk.state.activeID == desk.state.cards.first?.id && !desk.changingFocus }
        let live = try await lua(desk.engine, "return vim.api.nvim_buf_get_lines(0,0,-1,false)")
        XCTAssertEqual(live as? [String], ["Original draft"])
        XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), "Edited elsewhere\n")
        let path = try XCTUnwrap(desk.state.cards.last?.snapshot.path)
        XCTAssertEqual(try String(contentsOf: root.appendingPathComponent(path), encoding: .utf8), "A very important thought\n")
    }

    func testUnwrittenJotSurvivesUnexpectedEditorExit() async throws {
        let (root, bin, script) = try fixture()
        let url = root.appendingPathComponent("README.md")
        try Data("Original\n".utf8).write(to: url)
        let desk = try WorkspaceWindow(root: root, engineURL: bin, lua: script, stateDirectory: root.appendingPathComponent(".desk"))
        defer { desk.engine.stop() }
        let all = descendants(of: try XCTUnwrap(desk.window?.contentView))
        let edit = try XCTUnwrap(all.compactMap { $0 as? EditorGrid }.first)
        let button = try XCTUnwrap(all.compactMap { $0 as? NSButton }.first { $0.title == "Reopen Saved Notes" })
        try desk.start()
        try await wait(for: "ready") { desk.state.cards.first?.snapshot.lines.first == "Original" && !desk.changingFocus }
        desk.jot()
        edit.onInput?("A thought worth keeping")
        try await wait(for: "jot appears") { desk.state.cards.last?.snapshot.lines.first == "A thought worth keeping" }
        let store = WorkspaceStore(root: root, stateDirectory: root.appendingPathComponent(".desk"))
        let id = try XCTUnwrap(desk.state.activeID)
        try await wait(for: "recovery record") {
            FileManager.default.fileExists(atPath: store.draftDirectory.appendingPathComponent(id + ".json").path)
        }
        XCTAssertEqual(desk.state.cards.last?.snapshot.path, "")
        desk.engine.lua("vim.schedule(function() os.exit(0) end)")
        try await wait(for: "engine loss") { !button.isHidden && !desk.engine.isReady }
        button.performClick(nil)
        try await wait(for: "recovered jot") {
            button.isHidden && desk.engine.isReady && !desk.changingFocus && desk.state.cards.last?.snapshot.modified == true
        }
        let lines = try await lua(desk.engine, "return vim.api.nvim_buf_get_lines(0,0,-1,false)")
        XCTAssertEqual(lines as? [String], ["A thought worth keeping"])
        var saved: Bool?
        desk.flushForExit { saved = $0 }
        try await wait(for: "durable jot") { saved != nil }
        XCTAssertEqual(saved, true)
        let note = try XCTUnwrap(try store.load().cards.first { $0.id == id })
        XCTAssertTrue(note.snapshot.path.hasPrefix("notes/"))
        XCTAssertEqual(try String(contentsOf: root.appendingPathComponent(note.snapshot.path), encoding: .utf8),
                       "A thought worth keeping\n")
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.draftDirectory.appendingPathComponent(id + ".json").path))
    }

    func testWorkspaceIndexOpensExactMatchAndCompletesATaskWithoutMovingFocus() async throws {
        let (root, bin, script) = try fixture()
        let original = root.appendingPathComponent("README.md")
        let task = root.appendingPathComponent("Project.md")
        try Data("A sentence\n".utf8).write(to: original)
        try Data("## Plans\n日本語 platform\n- [ ] Follow up\n".utf8).write(to: task)
        let window = try WorkspaceWindow(root: root, engineURL: bin, lua: script, stateDirectory: root.appendingPathComponent(".desk"))
        defer { window.engine.stop() }
        let views = descendants(of: try XCTUnwrap(window.window?.contentView))
        let index = try XCTUnwrap(views.compactMap { $0 as? IndexView }.first)
        let field = try XCTUnwrap(views.compactMap { $0 as? NSSearchField }.first)
        let initial = window.state.activeID
        try window.start()
        try await wait(for: "active source") { !window.changingFocus && window.state.cards.first?.snapshot.lines.first == "A sentence" }

        window.reviewTasks()
        try await wait(for: "workspace tasks") { index.selected?.title == "Follow up" }
        index.onToggle?(try XCTUnwrap(index.selected))
        try await wait(for: "task completed") { !window.changingFocus && index.selected == nil }
        XCTAssertEqual(try String(contentsOf: task, encoding: .utf8), "## Plans\n日本語 platform\n- [x] Follow up\n")
        XCTAssertEqual(window.state.activeID, initial)
        XCTAssertEqual(window.state.cards.count, 1)
        window.findInWorkspace()
        field.stringValue = "platform"
        index.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification))
        try await wait(for: "exact result") { index.selected?.row == 2 }
        index.onOpen?(try XCTUnwrap(index.selected))
        try await wait(for: "exact passage") {
            !window.changingFocus && !window.isIndexVisible && window.state.cards.last?.snapshot.line == 2
        }
        XCTAssertEqual(window.state.cards.last?.snapshot.column, "日本語 ".utf8.count)
    }

    func testTaskCaptureAndSourceJumpPreserveExactOrigin() async throws {
        let (root, bin, script) = try fixture()
        try Data("Opening\nLast departure, first arrival\n".utf8).write(to: root.appendingPathComponent("README.md"))
        let desk = try WorkspaceWindow(root: root, engineURL: bin, lua: script, stateDirectory: root.appendingPathComponent(".desk"))
        defer { desk.engine.stop() }
        let editor = try XCTUnwrap(descendants(of: try XCTUnwrap(desk.window?.contentView)).compactMap { $0 as? EditorGrid }.first)
        try desk.start()
        try await wait(for: "source") { desk.state.cards.first?.snapshot.lines.first == "Opening" && !desk.changingFocus }
        let original = desk.state.activeID
        editor.onInput?("G0wi")
        try await wait(for: "caret") { desk.state.cards[0].snapshot.column == 5 && desk.state.cards[0].snapshot.mode == "i" }
        desk.newTask()
        editor.onInput?("Ask about the train")
        desk.jot()
        try await wait(for: "return") { !desk.changingFocus && desk.state.cards.count == 2 && desk.state.activeID == original }
        let jot = try XCTUnwrap(desk.state.cards.last)
        XCTAssertEqual(jot.source?.row, 2)
        XCTAssertEqual(jot.source?.column, 5)
        XCTAssertEqual(try String(contentsOf: root.appendingPathComponent(jot.snapshot.path), encoding: .utf8), "- [ ] Ask about the train\n")
        editor.onInput?("<Esc>gg")
        try await wait(for: "cursor moved") { desk.state.cards[0].snapshot.line == 1 }
        desk.nextNote()
        try await wait(for: "selected jot") { !desk.changingFocus && desk.state.activeID == jot.id }
        desk.jumpToSource()
        try await wait(for: "jump to origin") { !desk.changingFocus && desk.state.activeID == original }
        XCTAssertEqual(desk.state.cards.first?.snapshot.line, 2)
        XCTAssertEqual(desk.state.cards.first?.snapshot.column, 5)
    }
}
