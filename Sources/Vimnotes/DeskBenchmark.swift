import AppKit

/// Drives the production input, redraw, and workspace-indexing paths on a disposable desk.
@MainActor
final class DeskBenchmark {
    nonisolated static func stateDirectory(in workspace: URL) -> URL {
        workspace.appendingPathComponent(".benchmark-state", isDirectory: true)
    }

    nonisolated static func prepare(at workspace: URL) throws {
        let files = FileManager.default
        try files.createDirectory(at: workspace, withIntermediateDirectories: true)
        guard try files.contentsOfDirectory(atPath: workspace.path).isEmpty else {
            throw CocoaError(.fileWriteFileExists)
        }

        var desk = DeskState()
        for group in 0..<100 {
            let directory = workspace.appendingPathComponent("topic-\(group)", isDirectory: true)
            try files.createDirectory(at: directory, withIntermediateDirectories: false)
            for page in 0..<100 {
                let content = group == 0 && page == 0 ? "BeforeAfter" : "Idea \(group).\(page)"
                let file = directory.appendingPathComponent("note-\(page).md")
                try Data((content + "\n").utf8).write(to: file)
                guard group == 0, page < 6 else { continue }
                let path = "topic-0/note-\(page).md"
                let id = desk.add(path: path)
                desk.apply(DeskSnapshot(payload: ["id": id, "path": path, "title": content,
                                                  "lines": [content], "totalLines": 1]))
                desk.move(id: id, to: CGPoint(x: (page % 2) * 562, y: (page / 2) * 148))
                if page == 0 { desk.activeID = id }
            }
        }
        try WorkspaceStore(root: workspace, stateDirectory: stateDirectory(in: workspace)).save(desk)
    }

    private struct AwaitedFrame {
        let predicate: (EditorGrid) -> Bool
        let complete: (TimeInterval) -> Void
    }

    private let workspace: URL
    private let output: URL
    private let started: TimeInterval
    private weak var grid: EditorGrid?
    private var awaitedFrame: AwaitedFrame?
    private var indexTask: Task<Void, Never>?
    private var timeout: DispatchWorkItem?
    private var stage = "writable restored note"
    private var readyAt: TimeInterval?
    private var launchToWritable: Double?
    private var indexPasses = 0
    private var indexedFiles = 0
    private var visibleCards = 0
    private var latencies: [Double] = []
    private var exactReturn = false
    private var filesVerified = false
    private var finished = false
    private var launchMilestones: [String: Double] = [:]
    func markLaunch(_ phase: String) {
        launchMilestones[phase] = (now - started) * 1000
    }
    private let sampleCount = 120

    private var now: TimeInterval { ProcessInfo.processInfo.systemUptime }

    init(workspace: URL, output: URL, started: TimeInterval) {
        self.workspace = workspace
        self.output = output
        self.started = started
        markLaunch("benchmark created")
        armTimeout()
    }

    func attach(grid: EditorGrid) {
        self.grid = grid
        markLaunch("grid attached")
        grid.afterDraw = { [weak self] in self?.didDraw() }
    }

    func ready() {
        guard readyAt == nil, !finished else { return }
        readyAt = now
        markLaunch("Neovim focus ready")
        guard let grid else { finish(error: "editor grid unavailable"); return }
        let store = WorkspaceStore(root: workspace, stateDirectory: Self.stateDirectory(in: workspace))
        guard let saved = try? store.load(), saved.cards.count == 6,
              let origin = saved.cards.first(where: { $0.id == saved.activeID }),
              origin.snapshot.path == "topic-0/note-0.md",
              (try? String(contentsOf: workspace.appendingPathComponent(origin.snapshot.path),
                           encoding: .utf8)) == "BeforeAfter\n" else {
            finish(error: "benchmark requires a fresh --prepare-benchmark fixture")
            return
        }
        indexTask = Task { [weak self] in
            while !Task.isCancelled {
                let count = await store.markdownPaths().count
                guard !Task.isCancelled, let self else { return }
                self.indexedFiles = count
                self.indexPasses += 1
            }
        }
        waitForFrame("writable restored note", showing: "BeforeAfter") { [weak self] time in
            guard let self else { return }
            if let raw = ProcessInfo.processInfo.environment["VIMNOTES_BENCHMARK_LAUNCH_EPOCH"],
               let epoch = Double(raw) {
                self.launchToWritable = (Date().timeIntervalSince1970 - epoch) * 1000
            }
            self.readyAt = time
            self.visibleCards = self.visibleNoteCount(in: grid.window?.contentView)
            guard self.visibleCards == 6 else {
                self.finish(error: "expected all six fixture cards to be visible")
                return
            }
            self.enterSentence()
        }
        // The restored buffer can already have painted before the controller's ready callback.
        grid.needsDisplay = true
    }

    private func visibleNoteCount(in view: NSView?) -> Int {
        guard let view, !view.isHiddenOrHasHiddenAncestor else { return 0 }
        if view is DeskCardView { return view.visibleRect.isEmpty ? 0 : 1 }
        return view.subviews.reduce(0) { $0 + visibleNoteCount(in: $1) }
    }

    private func enterSentence() {
        waitForFrame("insert in the middle of the restored sentence", showing: "BeforemAfter") { [weak self] _ in
            self?.measureKey()
        }
        for key in ["0", "f", "A", "i", "m"] { send(key) }
    }

    private func measureKey() {
        if latencies.count == sampleCount {
            verifyJot()
            return
        }
        let inserting = latencies.count.isMultiple(of: 2)
        let expected = inserting ? "BeforemxAfter" : "BeforemAfter"
        var dispatchTime = now
        waitForFrame("latency sample \(latencies.count + 1)", showing: expected) { [weak self] rendered in
            guard let self else { return }
            self.latencies.append((rendered - dispatchTime) * 1000)
            self.measureKey()
        }
        dispatchTime = now
        if inserting {
            send("x")
        } else {
            send("\u{7f}", keyCode: 51)
        }
    }

    private func verifyJot() {
        waitForFrame("open a jot with Command-J", predicate: { !$0.displays("BeforemAfter") }) { [weak self] _ in
            guard let self else { return }
            self.waitForFrame("type into jot", showing: "Ask Maya") { [weak self] _ in self?.returnFromJot() }
            for character in "Ask Maya" { self.send(String(character)) }
        }
        send("j", keyCode: 38, modifiers: .command)
    }

    private func returnFromJot() {
        waitForFrame("return to source note with Command-J", showing: "BeforemAfter") { [weak self] _ in
            guard let self else { return }
            self.waitForFrame("same insert mode and insertion point", showing: "BeforemqAfter") { [weak self] _ in
                guard let self else { return }
                self.exactReturn = true
                self.send("\u{1b}", keyCode: 53)
                self.send(":")
                self.send("w")
                self.send("\r", keyCode: 36)
                self.verifyFiles()
            }
            self.send("q")
        }
        send("j", keyCode: 38, modifiers: .command)
    }

    private func verifyFiles() {
        guard !finished else { return }
        stage = "write modified origin and captured Markdown to disk"
        let origin = workspace.appendingPathComponent("topic-0/note-0.md")
        let notes = workspace.appendingPathComponent("notes")
        if let stored = try? String(contentsOf: origin, encoding: .utf8), stored == "BeforemqAfter\n",
           let jots = try? FileManager.default.contentsOfDirectory(at: notes, includingPropertiesForKeys: nil),
           jots.contains(where: { (try? String(contentsOf: $0, encoding: .utf8)) == "Ask Maya\n" }),
           indexPasses > 0, indexedFiles >= 10_000 {
            filesVerified = true
            finish()
            return
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.04) { [weak self] in self?.verifyFiles() }
    }

    private func waitForFrame(_ name: String, showing text: String, then: @escaping (TimeInterval) -> Void) {
        waitForFrame(name, predicate: { $0.displays(text) }, then: then)
    }

    private func waitForFrame(_ name: String, predicate: @escaping (EditorGrid) -> Bool,
                              then: @escaping (TimeInterval) -> Void) {
        stage = name
        armTimeout()
        awaitedFrame = AwaitedFrame(predicate: predicate, complete: then)
    }

    private func didDraw() {
        let rendered = now
        guard let grid, let frame = awaitedFrame, frame.predicate(grid) else { return }
        awaitedFrame = nil
        // AppKit is still inside draw(_:). Dispatch the next keystroke on the following run-loop turn.
        DispatchQueue.main.async { [weak self] in
            guard self?.finished == false else { return }
            frame.complete(rendered)
        }
    }

    private static let keyCodes: [String: UInt16] = [
        "a": 0, "s": 1, "f": 3, "x": 7, "q": 12, "w": 13, "y": 16,
        "0": 29, "i": 34, "j": 38, "k": 40, ":": 41, "m": 46, " ": 49
    ]

    private func send(_ key: String, keyCode: UInt16? = nil, modifiers: NSEvent.ModifierFlags = []) {
        var flags = modifiers
        if key.lowercased() != key || key == ":" { flags.insert(.shift) }
        guard !finished, let window = grid?.window,
              let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags,
                                           timestamp: now, windowNumber: window.windowNumber, context: nil,
                                           characters: key, charactersIgnoringModifiers: key, isARepeat: false,
                                           keyCode: keyCode ?? Self.keyCodes[key.lowercased()] ?? 0) else { return }
        if flags.contains(.command) {
            if !window.performKeyEquivalent(with: event) && NSApp.mainMenu?.performKeyEquivalent(with: event) != true {
                finish(error: "the application menu did not handle Command-" + key)
            }
        } else {
            window.sendEvent(event)
        }
    }

    private func armTimeout() {
        timeout?.cancel()
        let item = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.finish(error: "timed out during " + self.stage)
        }
        timeout = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 12, execute: item)
    }

    private func finish(error: String? = nil) {
        guard !finished else { return }
        finished = true
        indexTask?.cancel()
        timeout?.cancel()
        let sorted = latencies.sorted()
        let p95 = sorted.isEmpty ? nil : sorted[Int(ceil(Double(sorted.count) * 0.95)) - 1]
        var report: [String: Any] = [
            "samples": latencies.count, "visibleCardsAtStart": visibleCards, "restoredCards": 6, "fixtureMarkdownFiles": 10_000,
            "indexPassesCompleted": indexPasses, "lastIndexCount": indexedFiles,
            "exactInsertReturn": exactReturn, "savedOriginAndJot": filesVerified,
            "latencyMetric": "NSEvent dispatch to end of AppKit grid drawing, with repeated background workspace index scans",
            "latencyTargetMs": 16, "launchTargetMs": 1000,
            "os": ProcessInfo.processInfo.operatingSystemVersionString, "launchPhasesMs": launchMilestones,
            "success": error == nil
        ]
        if let p95 {
            report["keyToDrawP95Ms"] = p95
            report["latencyTargetMet"] = p95 < 16
        }
        if let launchToWritable {
            report["launchToWritableMs"] = launchToWritable
            report["launchTargetMet"] = launchToWritable < 1000
        }
        if let readyAt { report["appEntryToWritableMs"] = (readyAt - started) * 1000 }
        if let error {
            report["error"] = error
            report["firstResponderIsEditor"] = grid?.window?.firstResponder === grid
            if visibleCards > 0 {
                report["lastGrid"] = grid?.accessibilityValue() as? String
                let store = WorkspaceStore(root: workspace, stateDirectory: Self.stateDirectory(in: workspace))
                if let state = try? store.load() {
                    report["lastDeskCardCount"] = state.cards.count
                    report["jotActive"] = state.jotReturnID != nil
                    report["statuses"] = state.cards.map { [ "path": $0.snapshot.path, "text": $0.snapshot.lines, "mode": $0.snapshot.mode ] }
                }
                report["activeWindow"] = grid?.window?.isKeyWindow ?? false
            }
        }
        do {
            let data = try JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys])
            try data.write(to: output, options: .atomic)
            FileHandle.standardOutput.write(data + Data("\n".utf8))
        } catch {
            FileHandle.standardError.write(Data("Cannot write benchmark result: \(error)\n".utf8))
            exit(EXIT_FAILURE)
        }
        exit(error == nil ? EXIT_SUCCESS : EXIT_FAILURE)
    }
}
