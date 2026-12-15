import AppKit
import UniformTypeIdentifiers

@MainActor
final class WorkspaceWindow: NSWindowController, NSWindowDelegate, NSToolbarDelegate, NSMenuItemValidation {
    let workspace: URL
    private let store: WorkspaceStore
    private lazy var stateWriter = DeskStateWriter(write: { [store] snapshot in try store.save(snapshot) })
    var state: DeskState
    private let editor = EditorGrid(frame: .zero)
    private lazy var canvas = DeskCanvas(editor: editor)
    let engine: NvimEngine
    private let luaSource: String
    private let benchmark: DeskBenchmark?
    private var overview = false
    private var overviewGeneration = 0
    private let noteFullScreen = NoteFullScreen()
    private var revealAfterFullScreenExit: String?
    // Remember which sheet was expanded so returning to it preserves the map camera.
    private var expandedFromID: String?
    private var maximized: Bool { expandedFromID != nil }
    private var recentViewIDs: [String] = []
    private var expandItem: NSToolbarItem?
    private let presentation = DeskSwitcher()
    private let indexView = IndexView()
    var isIndexVisible: Bool { !indexView.isHidden }
    private var ready = false
    private var closing = false
    private var offline = false
    private var exitCompletions: [(Bool) -> Void] = []
    private var savingForExit = false
    private var draining = false
    private var indexing: Task<Void, Never>?
    private var pendingSave: DispatchWorkItem?
    private var markdownPaths: [String] = []
    private var picker: NotePicker?
    private lazy var reconnect = NSButton(title: "Reopen Saved Notes", target: self, action: #selector(reconnectEditor))
    private let modeLabel = NSTextField(labelWithString: "")
    private let hint = NSTextField(labelWithString: "")
    private let countLabel = NSTextField(labelWithString: "")
    private lazy var previousButton = control("chevron.left", "Previous Note  ⌘[", #selector(previousNote))
    private lazy var nextButton = control("chevron.right", "Next Note  ⌘]", #selector(nextNote))
    private lazy var fitButton = control("viewfinder", "Fit Canvas  ⌘9", #selector(fitCanvas))
    private lazy var smallerButton = control("minus", "Zoom Out  ⌘−", #selector(zoomOut))
    private lazy var largerButton = control("plus", "Zoom In  ⌘+", #selector(zoomIn))
    private lazy var zoomLevel: NSButton = {
        let button = NSButton(title: "125%", target: self, action: #selector(actualSize))
        button.isBordered = false
        button.font = .monospacedDigitSystemFont(ofSize: 12, weight: .medium)
        button.toolTip = "Actual Size  ⌘0"
        button.setAccessibilityLabel("Reset zoom to actual size")
        button.widthAnchor.constraint(greaterThanOrEqualToConstant: 43).isActive = true
        return button
    }()
    private var appearanceObservation: NSKeyValueObservation?
    private var focusTransaction: UInt64 = 0
    var changingFocus = false { didSet { if changingFocus != oldValue { focusTransaction &+= 1 } } }
    private var queuedActions: [(run: () -> Void, reject: (() -> Void)?)] = []
    private var pendingPaths: [String] = []
    var lastError: String?
    var didClose: (() -> Void)?

    init(root: URL, engineURL: URL, lua: String, benchmark: DeskBenchmark? = nil, stateDirectory: URL? = nil) throws {
        workspace = root
        store = WorkspaceStore(root: root, stateDirectory: stateDirectory ?? (benchmark == nil ? nil : DeskBenchmark.stateDirectory(in: root)))
        state = try store.load()
        try store.recoverDrafts(into: &state)
        self.benchmark = benchmark
        engine = NvimEngine(executable: engineURL, workspace: root)
        luaSource = lua
        if state.cards.isEmpty {
            let readme = root.appendingPathComponent("README.md")
            state.activeID = state.add(path: !store.hasSavedDesk && FileManager.default.fileExists(atPath: readme.path) ? "README.md" : "")
        }
        let savedActive = state.activeID
        if !state.cards.contains(where: { $0.id == savedActive }) {
            state.activeID = state.cards.first?.id
        }
        let usable = NSScreen.main?.visibleFrame.size ?? NSSize(width: 1360, height: 800)
        let window = DeskWindow(contentRect: NSRect(x: 0, y: 0, width: min(1320, usable.width * 0.94),
                                                 height: min(820, usable.height * 0.89)),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                              backing: .buffered, defer: false)
        super.init(window: window)
        window.minSize = NSSize(width: 610, height: 380)
        window.title = root.lastPathComponent
        window.representedURL = root
        window.isReleasedWhenClosed = false
        window.delegate = self
        noteFullScreen.attach(to: window)
        noteFullScreen.onReturnToDesk = { [weak self] in self?.returnToDesk() }
        window.center()
        window.backgroundColor = DeskInk.desk
        window.titlebarAppearsTransparent = true
        window.titlebarSeparatorStyle = .none
        window.toolbarStyle = .unified
        let toolbar = NSToolbar(identifier: "Vimnotes.Desk")
        toolbar.centeredItemIdentifiers = [.init("presentation")]
        toolbar.delegate = self
        toolbar.displayMode = .iconOnly
        window.toolbar = toolbar
        buildContent(in: window)
        wireEvents()
        window.makeFirstResponder(editor)
        render()
        if state.fitOnOpen == true {
            window.contentView?.layoutSubtreeIfNeeded()
            state.fitOnOpen = nil
            canvas.fitAll()
        }
        benchmark?.attach(grid: editor)
        appearanceObservation = window.observe(\.effectiveAppearance, options: [.new]) { [weak self] _, _ in
            DispatchQueue.main.async { self?.updatePalette() }
        }
    }

    required init?(coder: NSCoder) { fatalError("Use init(root:engineURL:lua:)") }

    func start() throws {
        try engine.start()
        startIndex()
    }

    private func control(_ symbol: String, _ label: String, _ action: Selector) -> NSButton {
        let button = NSButton(image: NSImage(systemSymbolName: symbol, accessibilityDescription: label)!, target: self, action: action)
        button.image = button.image?.withSymbolConfiguration(.init(pointSize: 12, weight: .medium))
        button.isBordered = false
        button.toolTip = label
        button.setAccessibilityLabel(label)
        button.widthAnchor.constraint(equalToConstant: 25).isActive = true
        button.heightAnchor.constraint(equalToConstant: 26).isActive = true
        return button
    }

    private func buildContent(in window: NSWindow) {
        let root = NSView()
        let navigation = NSStackView(views: [previousButton, countLabel, nextButton])
        navigation.spacing = 2
        let magnification = NSStackView(views: [fitButton, smallerButton, zoomLevel, largerButton])
        magnification.spacing = 0
        let footer = NSView()
        reconnect.bezelStyle = .accessoryBarAction
        reconnect.isHidden = true
        for part in [modeLabel, hint, reconnect, navigation, magnification] {
            part.translatesAutoresizingMaskIntoConstraints = false
            footer.addSubview(part)
            part.centerYAnchor.constraint(equalTo: footer.centerYAnchor).isActive = true
        }
        NSLayoutConstraint.activate([
            modeLabel.leadingAnchor.constraint(equalTo: footer.leadingAnchor, constant: 20),
            modeLabel.heightAnchor.constraint(equalToConstant: 17),
            hint.leadingAnchor.constraint(equalTo: modeLabel.trailingAnchor, constant: 18),
            hint.heightAnchor.constraint(equalToConstant: 17),
            reconnect.leadingAnchor.constraint(equalTo: hint.leadingAnchor),
            hint.trailingAnchor.constraint(lessThanOrEqualTo: navigation.leadingAnchor, constant: -12),
            navigation.trailingAnchor.constraint(equalTo: magnification.leadingAnchor, constant: -18),
            magnification.trailingAnchor.constraint(equalTo: footer.trailingAnchor, constant: -16)
        ])
        for label in [modeLabel, countLabel, hint] {
            label.font = .systemFont(ofSize: 12, weight: .regular)
            label.textColor = DeskInk.quiet
            label.lineBreakMode = .byTruncatingTail
            label.maximumNumberOfLines = 1
        }
        modeLabel.font = .monospacedSystemFont(ofSize: 11.5, weight: .medium)
        modeLabel.textColor = DeskInk.accent
        countLabel.font = .monospacedDigitSystemFont(ofSize: 12, weight: .regular)
        modeLabel.setContentCompressionResistancePriority(.required, for: .horizontal)
        countLabel.setContentCompressionResistancePriority(.required, for: .horizontal)
        window.contentView = root
        let line = NSBox()
        line.boxType = .separator
        indexView.isHidden = true
        for v in [canvas, line, footer, indexView] {
            v.translatesAutoresizingMaskIntoConstraints = false
            root.addSubview(v)
        }
        NSLayoutConstraint.activate([
            indexView.leadingAnchor.constraint(equalTo: canvas.leadingAnchor),
            indexView.trailingAnchor.constraint(equalTo: canvas.trailingAnchor),
            indexView.topAnchor.constraint(equalTo: canvas.topAnchor),
            indexView.bottomAnchor.constraint(equalTo: canvas.bottomAnchor),
            canvas.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            canvas.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            canvas.topAnchor.constraint(equalTo: root.safeAreaLayoutGuide.topAnchor),
            canvas.bottomAnchor.constraint(equalTo: line.topAnchor),
            line.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            line.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            line.bottomAnchor.constraint(equalTo: footer.topAnchor),
            footer.heightAnchor.constraint(equalToConstant: 39),
            footer.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            footer.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            footer.bottomAnchor.constraint(equalTo: root.bottomAnchor)
        ])
    }

    private func wireEvents() {
        editor.onInput = { [weak self] keys in self?.sendEditorInput(keys) }
        editor.onPaste = { [weak self] text in self?.whenFocused { self?.engine.paste(text) } }
        editor.onResize = { [weak self] cols, rows in self?.engine.resize(cols: cols, rows: rows) }
        editor.onMouse = { [weak self] button, action, modifiers, row, col in
            self?.whenFocused { self?.engine.inputMouse(button: button, action: action, modifiers: modifiers, row: row, column: col) }
        }
        editor.onPointerFocus = { [weak self] in
            self?.whenFocused { self?.engine.lua("Desk.pointerNormal()") }
        }
        canvas.onZoom = { [weak self] scale, point in
            guard let self else { return }
            state.zoom = scale
            state.viewportX = point.x
            state.viewportY = point.y
            updateControls()
            saveSoon()
        }
        canvas.onDisplayZoomChange = { [weak self] in self?.updateControls() }
        canvas.onNoteAction = { [weak self] id, action in self?.performCardAction(action, on: id) }
        canvas.onFocus = { [weak self] id in
            guard let self else { return }
            select(id, jumpToMark: overview)
        }
        presentation.onSelection = { [weak self] mode in
            guard let self else { return }
            if mode == .index { findInWorkspace() }
            else {
                closeIndex()
                setOverview(mode == .map)
            }
        }
        indexView.onCancel = { [weak self] in self?.closeIndex() }
        indexView.onOpen = { [weak self] hit in self?.openHit(hit) }
        indexView.onSource = { [weak self] id in
            guard let self else { return }
            closeIndex()
            if overview { setOverview(false) }
            followSource(of: id)
        }
        indexView.onToggle = { [weak self] hit in
            self?.changeTask(id: hit.document.id, path: hit.document.path, row: hit.row, text: hit.source)
        }
        canvas.onCreate = { [weak self] point in self?.newNote(at: point) }
        canvas.onResize = { [weak self] id, width, finished in
            guard let self else { return }
            state.resize(id: id, width: width)
            canvas.update(state: state, overview: overview, maximized: maximized)
            if finished {
                updatePreviewWidth(id)
                saveSoon()
            }
        }
        canvas.onOverviewExit = { [weak self] in self?.setOverview(false) }
        canvas.onMove = { [weak self] id, point in
            guard let self else { return }
            state.move(id: id, to: point)
            render()
            saveSoon()
        }
        canvas.onPan = { [weak self] point in
            self?.state.viewportX = point.x
            self?.state.viewportY = point.y
            self?.saveSoon()
        }
        engine.onReady = { [weak self] in self?.configureEditor() }
        engine.onEvent = { [weak self] name, args in self?.receive(name, args) }
        engine.onError = { [weak self] message in self?.showError(message) }
        engine.onExit = { [weak self] message in
            guard let self, !closing else { return }
            editorStopped(message)
        }
    }

    private func sendEditorInput(_ keys: String) {
        guard !offline, !closing, !savingForExit else { return }
        if changingFocus && (keys == "<Esc>" || keys == "<CR>") {
            // A native Vim prompt may be the reason a focus request hasn't
            // returned. Let its cancellation/acknowledgement reach the engine.
            let transaction = focusTransaction
            var deliveredToPrompt = false
            whenFocused(onReject: { [weak self] in
                if keys == "<Esc>" && !deliveredToPrompt { self?.engine.input(keys) }
            }) { [weak self] in
                if !deliveredToPrompt { self?.engine.input(keys) }
            }
            engine.dismissPromptIfBlocked(with: keys, whilePending: { [weak self] in
                self?.changingFocus == true && self?.focusTransaction == transaction
            }) { handled in deliveredToPrompt = handled }
        } else { whenFocused { [weak self] in self?.engine.input(keys) } }
    }

    private func editorStopped(_ message: String) {
        ready = false
        offline = true
        reconnect.isEnabled = true
        changingFocus = false
        rejectPendingActions()
        render()
        showError(message)
        reconnect.toolTip = message + " Reopen the last saved files from disk."
    }

    @objc private func reconnectEditor() {
        guard offline, !closing, reconnect.isEnabled else { return }
        reconnect.isEnabled = false
        lastError = nil
        render()
        do {
            try store.recoverDrafts(into: &state)
            try engine.start()
        } catch { editorStopped(error.localizedDescription) }
    }

    private func configureEditor() {
        engine.lua(luaSource) { [weak self] result in
            guard let self else { return }
            if case .failure(let error) = result { engine.stop(); editorStopped(error.localizedDescription); return }
            ready = true
            let cardTextWidth = DeskCard.regularWidth - 2 * DeskCardView.horizontalTextInset
            engine.lua("local width, folder = ...; Desk.setPreviewWidth(width); Desk.enableRecovery(folder)",
                       [Int(cardTextWidth / EditorGrid.baseCellSize.width), store.draftDirectory.path])
            updatePalette()
            guard let id = state.activeID else { return }
            var refusedPath: String?
            @MainActor func didOpen() {
                if offline {
                    offline = false
                    reconnect.isEnabled = true
                    render()
                }
                window?.makeFirstResponder(overview ? canvas : editor)
                benchmark?.ready()
                let paths = pendingPaths
                pendingPaths.removeAll()
                for path in paths { openNote(path) }
                refreshRestoredCards(skipping: refusedPath)
            }
            activate(id, reveal: false, returnID: state.jotReturnID, normalFocus: true,
                     onFailure: { [weak self] error in
                // A locked or externally removed file stays on the map. Give
                // the editor a real writable buffer instead of exposing the
                // internal startup buffer as if it belonged to that file.
                guard let self, engine.isReady else { return }
                refusedPath = state.cards.first(where: { $0.id == id })?.snapshot.path
                let blank = state.add(beside: id)
                activate(blank, newCard: true, normalFocus: true, onFailure: { [weak self] retryError in
                    self?.engine.stop()
                    self?.editorStopped(retryError.localizedDescription)
                }) {
                    didOpen()
                    self.showError(error.localizedDescription)
                }
            }, completion: didOpen)
        }
    }

    private func updateControls() {
        let writing = canvas.isAdjustingTextSize
        presentation.selected = isIndexVisible ? .index : overview ? .map : .desk
        zoomLevel.title = writing ? "\(canvas.maximizedFontSize) pt" : "\(canvas.zoomPercent)%"
        zoomLevel.toolTip = writing ? "Default Text Size  ⌘0" : "Actual Size  ⌘0"
        zoomLevel.setAccessibilityLabel(writing ? "Reset full-screen text size" : "Reset canvas zoom")
        let smaller = writing ? "Decrease Text Size  ⌘−" : "Zoom Out  ⌘−"
        let larger = writing ? "Increase Text Size  ⌘+" : "Zoom In  ⌘+"
        smallerButton.toolTip = smaller
        smallerButton.setAccessibilityLabel(smaller)
        largerButton.toolTip = larger
        largerButton.setAccessibilityLabel(larger)
        zoomLevel.setAccessibilityValue(zoomLevel.title)
        for control in [previousButton, nextButton, smallerButton, largerButton, zoomLevel] { control.isHidden = isIndexVisible }
        countLabel.isHidden = isIndexVisible
        let multiple = state.cards.count > 1
        previousButton.isEnabled = multiple && ready
        nextButton.isEnabled = multiple && ready
        fitButton.isHidden = isIndexVisible || maximized || overview
        smallerButton.isEnabled = canvas.canDecreaseSize
        largerButton.isEnabled = canvas.canIncreaseSize
        zoomLevel.isEnabled = canvas.canResetSize
        if !overview, multiple, let index = state.cards.firstIndex(where: { $0.id == state.activeID }) {
            countLabel.stringValue = "\(index + 1) of \(state.cards.count)"
        } else { countLabel.stringValue = state.cards.count == 1 ? "1 note" : "\(state.cards.count) notes" }
        countLabel.toolTip = "Previous and next note  ⌘[  ⌘]    Last used note  ⌃Tab"
        if let item = expandItem, item.label != expandTitle {
            item.label = expandTitle
            item.toolTip = expandTitle + "  ⌘↩"
            let symbol = maximized && !overview ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right"
            item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: expandTitle)
        }
    }

    private func updatePalette() {
        guard ready else { return }
        let dark = window?.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
        engine.lua("Desk.appearance(...)", [dark])
    }

    private func receive(_ name: String, _ args: [Any]) {
        if name == "redraw" { editor.consume(args); return }
        guard name == "desk", let event = args.first as? String else { return }
        let payload = args.count > 1 ? args[1] as? [String: Any] ?? [:] : [:]
        switch event {
        case "snapshot": applySnapshot(payload)
        case "source":
            if let jot = payload["jot"] as? String, let i = state.cards.firstIndex(where: { $0.id == jot }),
               let id = payload["id"] as? String, let path = payload["path"] as? String,
               let row = payload["row"] as? Int, let column = payload["column"] as? Int,
               let quote = payload["quote"] as? String {
                state.cards[i].source = JotSource(id: id, path: path, row: row, column: column, quote: quote)
            }
        case "open":
            if let path = payload["path"] as? String { openNote(path, newlyCreated: payload["created"] as? Bool == true) }
        case "newPage": newPage()
        case "task": newTask()
        case "daily": today()
        case "search": findInWorkspace()
        case "maximize": toggleMaximized()
        case "alternate": previousActiveNote()
        case "move":
            if let direction = payload["direction"] as? String { movePage(direction) }
        case "navigate":
            if !overview, let direction = payload["direction"] as? String { moveFocus(direction) }
        case "overview": setOverview(true)
        case "closeNote":
            if let id = payload["id"] as? String { whenFocused { [weak self] in self?.closeView(id) } }
        case "quit": window?.performClose(nil)
        case "error": showError(payload["message"] as? String ?? "Unable to update note.")
        default: break
        }
    }

    private func applySnapshot(_ payload: [String: Any]) {
        let snapshot = DeskSnapshot(payload: payload)
        guard let old = state.cards.first(where: { $0.id == snapshot.id })?.snapshot, old != snapshot else { return }
        state.apply(snapshot)
        render()
        saveSoon()
    }

    // Keep type-ahead on the destination side of a focus transition. A rejected
    // file switch must never send the new note's first characters into the old one.
    func whenFocused(onReject: (() -> Void)? = nil, _ action: @escaping () -> Void) {
        guard !offline, !closing, !savingForExit else { onReject?(); return }
        if changingFocus || !ready { queuedActions.append((action, onReject)) }
        else { action() }
    }

    func drainActions() {
        guard !draining else { return }
        draining = true
        let actions = queuedActions
        queuedActions.removeAll(keepingCapacity: true)
        for item in actions { whenFocused(onReject: item.reject, item.run) }
        draining = false
        startExitSaveIfReady()
    }

    private func rejectPendingActions(refuseExit: Bool = true) {
        let actions = queuedActions
        queuedActions.removeAll(keepingCapacity: true)
        for item in actions { item.reject?() }
        if refuseExit && !savingForExit { completeExitRequests(false) }
    }

    func activate(_ id: String, insert: Bool = false, reveal: Bool = true,
                          include: String? = nil, returnID: String? = nil, newCard: Bool = false, normalFocus: Bool = false, jumpToMark: Bool = false,
                          target: [String: Any] = [:],
                          onFailure: ((Error) -> Void)? = nil, completion: (() -> Void)? = nil) {
        guard ready, let card = state.cards.first(where: { $0.id == id }) else { return }
        let anchorID = state.activeID
        let startingOverviewGeneration = overviewGeneration
        changingFocus = true
        engine.luaIfUnblocked("return Desk.focus(...)", [id, card.snapshot.path, card.snapshot.restore, insert, normalFocus, jumpToMark, previewWidth(for: card), target]) { [weak self] result in
            guard let self else { return }
            changingFocus = false
            switch result {
            case .success(let raw):
                lastError = nil
                if recentViewIDs.first != id {
                    recentViewIDs.removeAll { $0 == id }
                    recentViewIDs.insert(id, at: 0)
                }
                state.activeID = id
                state.jotReturnID = returnID
                // A focus reply belongs to the view from which it was requested.
                // Keep a newer overview open so its first label reaches the map.
                if overviewGeneration == startingOverviewGeneration { overview = false }
                if let payload = raw as? [String: Any] { state.apply(DeskSnapshot(payload: payload)) }
                if newCard, !card.snapshot.path.isEmpty, let anchorID {
                    state.placeLoadedFile(id, beside: anchorID, visible: canvas.visibleWorld)
                }
                let previousSize = editor.bounds.size
                render()
                if editor.bounds.size != previousSize {
                    engine.lua("Desk.didResizeView(...)", [id])
                }
                if reveal { canvas.reveal(id: id, include: include) }
                window?.makeFirstResponder(overview ? canvas : editor)
                completion?()
                drainActions()
            case .failure(let error):
                if newCard { state.removeViews([id]) }
                rejectPendingActions()
                if jumpToMark && startingOverviewGeneration == overviewGeneration { setOverview(true) }
                else { render() }
                showError(error.localizedDescription)
                onFailure?(error)
            }
            saveSoon()
        }
    }

    private func select(_ id: String, jumpToMark: Bool = false) {
        // Close the map on the keystroke. Further typing then uses the normal
        // focus barrier and reaches the selected note after the RPC completes.
        let committedFromMap = jumpToMark && overview
        if committedFromMap { setOverview(false) }
        let generation = overviewGeneration
        whenFocused(onReject: { [weak self] in
            if let self, committedFromMap && generation == overviewGeneration { setOverview(true) }
        }) { [weak self] in
            guard let self else { return }
            let origin = id == state.activeID ? state.jotReturnID : nil
            editor.discardComposition()
            activate(id, returnID: origin, normalFocus: true, jumpToMark: jumpToMark)
        }
    }

    private func cycle(_ offset: Int) {
        let generation = overviewGeneration
        whenFocused { [weak self] in
            guard let self, generation == overviewGeneration, state.cards.count > 1,
                  let position = state.cards.firstIndex(where: { $0.id == self.state.activeID }) else { return }
            let next = (position + offset + state.cards.count) % state.cards.count
            select(state.cards[next].id)
        }
    }

    private var expandTitle: String { maximized && !overview ? "Return to Canvas" : "Maximize Note" }

    func handleDirectionalShortcut(_ direction: String) -> Bool {
        guard ready, window?.attachedSheet == nil else { return false }
        guard !isIndexVisible else { return false }
        if overview {
            guard window?.firstResponder === canvas else { return false }
            canvas.moveOverviewSelection(direction)
            return true
        }
        guard window?.firstResponder === editor, !engine.waitingForInput, editor.acceptsSpatialShortcut else { return false }
        moveFocus(direction)
        return true
    }

    private func moveFocus(_ direction: String) {
        let generation = overviewGeneration
        whenFocused { [weak self] in
            guard let self, generation == overviewGeneration, let id = state.activeID,
                  let next = state.neighbor(of: id, direction: direction) else { return }
            select(next)
        }
    }

    @objc func toggleMaximized() {
        if isIndexVisible { closeIndex() }
        guard ready, window?.attachedSheet == nil else { return }
        whenFocused { [weak self] in
            guard let self, let active = state.activeID else { return }
            if maximized && !overview {
                returnToDesk()
            } else if overview, let selection = canvas.overviewSelectionID {
                activate(selection, reveal: false, normalFocus: true, jumpToMark: true, completion: { [weak self] in
                    self?.maximize(from: active)
                })
            } else { maximize(from: active) }
        }
    }

    private func maximize(from origin: String) {
        expandedFromID = expandedFromID ?? origin
        revealAfterFullScreenExit = nil
        overview = false
        render()
        window?.makeFirstResponder(editor)
        noteFullScreen.setMaximized(true)
    }

    private func returnToDesk() {
        guard let origin = expandedFromID else { return }
        expandedFromID = nil
        overview = false
        render()
        if let active = state.activeID, active != origin {
            revealAfterFullScreenExit = active
            canvas.reveal(id: active)
        }
        window?.makeFirstResponder(editor)
        noteFullScreen.setMaximized(false)
    }

    func windowDidFailToEnterFullScreen(_ window: NSWindow) { noteFullScreen.failedToEnter() }
    func windowDidFailToExitFullScreen(_ window: NSWindow) { noteFullScreen.failedToExit() }
    func windowDidExitFullScreen(_ notification: Notification) {
        if let id = revealAfterFullScreenExit, !maximized, state.activeID == id { canvas.reveal(id: id) }
        revealAfterFullScreenExit = nil
    }

    @objc func previousActiveNote() {
        guard ready, window?.attachedSheet == nil else { return }
        let generation = overviewGeneration
        whenFocused { [weak self] in
            guard let self, generation == overviewGeneration, let current = state.activeID, state.cards.count > 1 else { return }
            if let last = recentViewIDs.first(where: { $0 != current }) {
                select(last)
            } else { cycle(1) }
        }
    }

    @objc func nextNote() { cycle(1) }
    @objc func previousNote() { cycle(-1) }
    @objc func fitCanvas() { canvas.fitAll() }
    @objc func zoomIn() { canvas.zoomIn() }
    @objc func zoomOut() { canvas.zoomOut() }
    @objc func actualSize() { canvas.resetZoom() }

    private func performCardAction(_ action: DeskNoteAction, on id: String) {
        whenFocused { [weak self] in
            guard let self, state.cards.contains(where: { $0.id == id }) else { return }
            if action == .close { closeView(id); return }
            if action == .source { followSource(of: id); return }
            if action == .toggleTask {
                if let note = state.cards.first(where: { $0.id == id })?.snapshot, let line = note.lines.first {
                    changeTask(id: id, path: note.path, row: 1, text: line)
                }
                return
            }
            // Capture the clicked view, including when its menu was opened on an inactive sheet.
            @MainActor func present() {
                switch action {
                case .rename: self.renameNote()
                case .trash: self.trashNote()
                case .toggleTitle: self.toggleNoteTitle()
                case .chooseCover: self.chooseCover()
                case .removeCover: self.setCover(nil, on: id)
                case .source, .toggleTask, .close: break
                }
            }
            if id == state.activeID { present() }
            else { activate(id, normalFocus: true, completion: present) }
        }
    }

    @objc func jot() {
        if isIndexVisible { closeIndex() }
        whenFocused { [weak self] in
            guard let self else { return }
            if let origin = state.jotReturnID, let jot = state.activeID, origin != jot {
                activate(origin, include: jot, completion: { [weak self] in
                    guard let self, let note = state.cards.first(where: { $0.id == jot }),
                          note.snapshot.path.isEmpty, note.snapshot.lines.allSatisfy({ $0.isEmpty }) else { return }
                    engine.lua("Desk.forget(...)", [jot])
                    recentViewIDs.removeAll { $0 == jot }
                    state.removeViews([jot])
                    render()
                })
            } else {
                if let origin = state.activeID { beginJot(beside: origin) }
            }
        }
    }

    private func beginJot(beside page: String, task: Bool = false) {
        let origin = state.activeID
        let id = state.add(beside: page, visible: canvas.visibleWorld, quick: true)
        activate(id, insert: true, include: page, returnID: origin, newCard: true, target: ["task": task, "jot": true])
    }

    @objc func jumpToSource() {
        if let id = state.activeID { followSource(of: id) }
    }

    private func followSource(of id: String) {
        whenFocused { [weak self] in
            guard let self, let origin = state.cards.first(where: { $0.id == id })?.source else { return }
            let existing = state.cards.first(where: { $0.id == origin.id && (origin.path.isEmpty || $0.snapshot.path == origin.path) })
                ?? state.cards.first(where: { !origin.path.isEmpty && $0.snapshot.path == origin.path })
            guard existing != nil || !origin.path.isEmpty else {
                showError("The original draft is no longer open.")
                return
            }
            let page = existing?.id ?? state.add(path: origin.path, visible: canvas.visibleWorld)
            activate(page, newCard: existing == nil, normalFocus: true,
                     target: ["row": origin.row, "column": origin.column, "jotID": id, "quote": origin.quote])
        }
    }

    @objc func newPage() { newNote(at: nil) }

    private func newNote(at point: CGPoint?) {
        if isIndexVisible { closeIndex() }
        whenFocused { [weak self] in
            guard let self else { return }
            let id = state.add(at: point, visible: canvas.visibleWorld)
            activate(id, insert: true, newCard: true)
        }
    }

    private func previewWidth(for card: DeskCard) -> Int {
        let padding = card.isCompact ? DeskCardView.jotPadding : 2 * DeskCardView.horizontalTextInset
        return Int((card.frame.width - padding) / EditorGrid.baseCellSize.width)
    }

    private func updatePreviewWidth(_ id: String) {
        guard let card = state.cards.first(where: { $0.id == id }) else { return }
        engine.lua("Desk.previewColumns(...)", [id, previewWidth(for: card)])
    }

    @objc func toggleNoteTitle() {
        guard let id = state.activeID, let index = state.cards.firstIndex(where: { $0.id == id }),
              state.cards[index].cover == nil else { return }
        state.cards[index].hidesTitle = !state.cards[index].isCompact
        updatePreviewWidth(id)
        render()
        canvas.reveal(id: id)
        saveSoon()
    }

    private func movePage(_ direction: String) {
        guard !overview, !maximized, let card = state.cards.first(where: { $0.id == state.activeID }) else { return }
        let delta: CGFloat = 32
        let dx: CGFloat = direction == "l" ? delta : direction == "h" ? -delta : 0
        let dy: CGFloat = direction == "j" ? delta : direction == "k" ? -delta : 0
        state.move(id: card.id, to: CGPoint(x: card.x + dx, y: card.y + dy))
        render()
        canvas.reveal(id: card.id)
        saveSoon()
    }

    @objc func removeFromDesk() {
        if isIndexVisible { closeIndex(); return }
        whenFocused { [weak self] in
            if let self, let id = state.activeID { closeView(id) }
        }
    }

    private func closeView(_ id: String) {
        guard state.cards.contains(where: { $0.id == id }) else { return }
        // Forget only after the buffer is safely written. A disk conflict leaves
        // the card on the desk so its contents can still be recovered.
        @MainActor func forget() {
            changingFocus = true
            engine.luaIfUnblocked("return Desk.forget(...)", [id]) { [weak self] result in
                guard let self else { return }
                switch result {
                case .success: didRemoveCards(ids: [id])
                case .failure(let error):
                    changingFocus = false
                    showError(error.localizedDescription)
                    drainActions()
                }
            }
        }
        if id != state.activeID { forget(); return }
        if let next = neighborAfterRemoving([id]) {
            activate(next, normalFocus: true, completion: forget)
        } else {
            changingFocus = true
            flush { [weak self] saved in
                guard let self else { return }
                if saved { forget() }
                else { changingFocus = false; drainActions() }
            }
        }
    }

    private func neighborAfterRemoving(_ ids: Set<String>) -> String? {
        let candidates = state.cards.filter { card in
            !ids.contains(card.id) && (card.snapshot.path.isEmpty ||
                FileManager.default.isReadableFile(atPath: workspace.appendingPathComponent(card.snapshot.path).path))
        }
        guard let origin = state.cards.first(where: { $0.id == state.activeID }) else { return candidates.first?.id }
        return candidates.min { hypot($0.x - origin.x, $0.y - origin.y) < hypot($1.x - origin.x, $1.y - origin.y) }?.id
    }

    func didTrashNotes(ids: Set<String>) { didRemoveCards(ids: ids) }

    private func didRemoveCards(ids: Set<String>) {
        let next = neighborAfterRemoving(ids)
        let lostFocus = state.activeID.map { ids.contains($0) } ?? true
        state.removeViews(ids)
        recentViewIDs.removeAll { ids.contains($0) }
        if state.jotReturnID.map({ ids.contains($0) }) == true || lostFocus { state.jotReturnID = nil }
        changingFocus = false
        if state.cards.isEmpty {
            state.activeID = nil
            rejectPendingActions(refuseExit: false)
            window?.performClose(nil)
        } else if lostFocus {
            let nextID = next ?? state.add()
            state.activeID = nextID
            activate(nextID, normalFocus: true)
        } else {
            render()
            saveSoon()
            drainActions()
        }
    }

    func showSpatialKeys(_ visible: Bool) {
        canvas.showSpatialKeys(visible)
    }

    @objc func toggleOverview() {
        if isIndexVisible { closeIndex(); setOverview(true) }
        else { setOverview(!overview) }
    }

    func handleOverviewKey(_ event: NSEvent, allowingCommand: Bool) -> Bool {
        guard !isIndexVisible, overview, window?.attachedSheet == nil else { return false }
        return canvas.handleOverviewKey(event, allowingCommand: allowingCommand)
    }

    private func setOverview(_ enabled: Bool) {
        guard ready else { return }
        if overview != enabled { overviewGeneration &+= 1 }
        overview = enabled
        render()
        window?.makeFirstResponder(enabled ? canvas : editor)
    }

    @objc func duplicateView() {
        guard ready, let card = state.cards.first(where: { $0.id == state.activeID }) else { return }
        engine.luaIfUnblocked("return Desk.flush()") { [weak self] result in
            guard let self else { return }
            switch result {
            case .success(let raw):
                if let payload = raw as? [String: Any] { applySnapshot(payload) }
                guard let snapshot = state.cards.first(where: { $0.id == card.id })?.snapshot, !snapshot.path.isEmpty else { return }
                let newID = state.add(path: snapshot.path, beside: card.id, visible: canvas.visibleWorld)
                var copy = snapshot
                copy.id = newID
                state.apply(copy)
                activate(newID, include: card.id, newCard: true)
            case .failure(let error): showError(error.localizedDescription)
            }
        }
    }

    func requestNote(_ path: String) {
        if ready { openNote(path) } else if !pendingPaths.contains(path) { pendingPaths.append(path) }
    }

    @objc func saveNotes() { flush { _ in } }
    @objc func revealFolder() { NSWorkspace.shared.open(workspace) }

    func openNote(_ path: String, newlyCreated: Bool = false) {
        if isIndexVisible { closeIndex() }
        whenFocused { [weak self] in
            guard let self else { return }
            let existing = state.cards.first(where: { $0.snapshot.path == path })
            let id = existing?.id ?? state.add(path: path, beside: state.activeID, visible: canvas.visibleWorld)
            activate(id, newCard: existing == nil, normalFocus: !newlyCreated)
        }
    }

    private func refreshRestoredCards(skipping refusedPath: String?) {
        let cards = state.cards.filter { $0.id != state.activeID && !$0.snapshot.path.isEmpty && $0.snapshot.path != refusedPath }
        func refresh(_ index: Int) {
            guard index < cards.count, !closing else { return }
            let card = cards[index]
            guard card.id != state.activeID, state.cards.contains(where: { $0.id == card.id }) else {
                DispatchQueue.main.async { refresh(index + 1) }
                return
            }
            engine.lua("return Desk.restore(...)", [card.id, card.snapshot.path, card.snapshot.restore, previewWidth(for: card)]) { [weak self] result in
                guard let self, !closing else { return }
                if case .success(let raw) = result, let payload = raw as? [String: Any], card.id != state.activeID {
                    applySnapshot(payload)
                }
                DispatchQueue.main.async { refresh(index + 1) }
            }
        }
        refresh(0)
    }

    // MARK: Workspace index

    @objc func findInWorkspace() { showIndex(.all, search: true) }
    @objc func reviewTasks() { showIndex(.tasks, search: false) }

    private func showIndex(_ scope: IndexScope, search: Bool) {
        guard ready, let window, window.attachedSheet == nil else { return }
        whenFocused { [weak self] in
            guard let self else { return }
            if indexView.isHidden { overviewGeneration &+= 1 }
            indexView.isHidden = false
            indexView.begin(scope, focusSearch: search)
            loadIndex()
            render()
        }
    }

    func closeIndex() {
        guard isIndexVisible else { return }
        indexView.isHidden = true
        indexView.end()
        overviewGeneration &+= 1
        render()
        window?.makeFirstResponder(overview ? canvas : editor)
    }

    private func loadIndex() {
        guard isIndexVisible else { return }
        let generation = overviewGeneration
        engine.luaIfUnblocked("return Desk.liveEdits()") { [weak self] result in
            guard let self, isIndexVisible, generation == overviewGeneration else { return }
            var live: [String: [String]] = [:]
            if case .success(let raw) = result, let edits = raw as? [[String: Any]] {
                for edit in edits {
                    guard let id = edit["id"] as? String, let path = edit["path"] as? String,
                          let lines = edit["lines"] as? [String] else { continue }
                    live[path.isEmpty ? "draft:" + id : path] = lines
                }
            }
            if case .failure(let error) = result { showError(error.localizedDescription) }
            indexView.load(store: store, cards: state.cards, live: live)
        }
    }

    private func openHit(_ hit: DeskHit) {
        let doc = hit.document
        closeIndex()
        if overview { setOverview(false) }
        whenFocused { [weak self] in
            guard let self else { return }
            let existing = state.cards.first { $0.id == doc.id } ?? state.cards.first {
                !doc.path.isEmpty && $0.snapshot.path == doc.path
            }
            guard existing != nil || !doc.path.isEmpty else { return }
            let id = existing?.id ?? state.add(path: doc.path, beside: state.activeID, visible: canvas.visibleWorld)
            let destination = hit.row == 0 ? [:] : ["row": hit.row, "column": hit.byteColumn]
            activate(id, newCard: existing == nil, normalFocus: true, target: destination)
        }
    }

    private func changeTask(id: String, path: String, row: Int, text: String) {
        whenFocused { [weak self] in
            guard let self else { return }
            changingFocus = true
            engine.luaIfUnblocked("return Desk.toggleTask(...)", [id, path, row, text]) { [weak self] result in
                guard let self else { return }
                changingFocus = false
                switch result {
                case .failure(let error):
                    showError(error.localizedDescription)
                    if isIndexVisible { loadIndex() }
                case .success(let value):
                    lastError = nil
                    if isIndexVisible, let replacement = value as? String {
                        if !indexView.didChangeTask(id: id, path: path, row: row, line: replacement) { loadIndex() }
                    }
                }
                render()
                drainActions()
            }
        }
    }

    @objc func newTask() {
        if isIndexVisible { closeIndex() }
        whenFocused { [weak self] in
            guard let self, let id = state.activeID else { return }
            beginJot(beside: id, task: true)
        }
    }

    @objc func today() {
        if isIndexVisible { closeIndex() }
        whenFocused { [weak self] in
            guard let self else { return }
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.calendar = Calendar(identifier: .gregorian)
            formatter.timeZone = .current
            formatter.dateFormat = "yyyy-MM-dd"
            changingFocus = true
            engine.luaIfUnblocked("return Desk.daily(...)", [formatter.string(from: Date())]) { [weak self] result in
                guard let self else { return }
                changingFocus = false
                if case .success(let raw) = result, let data = raw as? [String: Any], let path = data["path"] as? String {
                    let existing = state.cards.first(where: { $0.snapshot.path == path })
                    let id = existing?.id ?? state.add(path: path, visible: canvas.visibleWorld)
                    let created = data["created"] as? Bool == true
                    activate(id, insert: created, newCard: existing == nil, normalFocus: !created)
                } else {
                    if case .failure(let error) = result { showError(error.localizedDescription) }
                    rejectPendingActions()
                }
            }
        }
    }

    @objc func chooseCover() {
        guard let window, let id = state.activeID else { return }
        let panel = NSOpenPanel()
        panel.title = "Choose a note cover"
        panel.allowedContentTypes = [.image]
        panel.prompt = "Set Cover"
        panel.message = "Keep the original image on this Mac. The cover is local to this canvas."
        panel.beginSheetModal(for: window) { [weak self] response in
            guard response == .OK, let url = panel.url else { return }
            Task { @MainActor in
                guard let self else { return }
                guard await PageCover.image(for: url.path) != nil else {
                    self.showError("Cannot read this image.")
                    return
                }
                self.setCover(url.path, on: id)
            }
        }
    }

    private func setCover(_ key: String?, on id: String) {
        state.setCover(key, on: id)
        updatePreviewWidth(id)
        render()
        if state.activeID == id { canvas.reveal(id: id) }
        saveSoon()
    }

    func startIndex() {
        indexing?.cancel()
        indexing = Task { [weak self, store] in
            let paths = await store.markdownPaths()
            guard !Task.isCancelled, let self else { return }
            markdownPaths = paths
            picker?.setPaths(paths)
        }
    }

    @objc func placeNote() {
        if isIndexVisible { closeIndex() }
        guard ready, let window else { return }
        let sheet = NotePicker(paths: markdownPaths)
        picker = sheet
        sheet.present(in: window) { [weak self] path in
            guard let self else { return }
            picker = nil
            if let path { openNote(path) } else { window.makeFirstResponder(editor) }
        }
        startIndex()
    }

    func render() {
        canvas.update(state: state, overview: overview, maximized: maximized)
        let active = state.cards.first(where: { $0.id == state.activeID })?.snapshot
        let mode = active?.mode.first
        reconnect.isHidden = !offline
        hint.isHidden = offline
        modeLabel.stringValue = offline ? "Editor stopped" : overview ? "Overview" : !ready ? "Opening" :
            mode == "i" ? "Insert" : mode == "R" ? "Replace" :
            ["v", "V", "\u{16}"].contains(mode) ? "Visual" : mode == "c" ? "Command" : "Normal"
        if overview { hint.stringValue = "Type a letter to jump    ·    hjkl  Move    ·    Esc  Back" }
        else if state.jotReturnID != nil { hint.stringValue = "⌘J  Return to previous note" }
        else if maximized { hint.stringValue = "⌘↩  Canvas     ⌃Tab  Last note" }
        else if mode == "n", state.cards.first(where: { $0.id == state.activeID })?.isCompact == true {
            let source = state.cards.first { $0.id == state.activeID }?.source
            hint.stringValue = source.map { "⌥↩  Back to " + $0.label } ?? "Drag the edge to resize     ⌘↩  Focus"
        }
        else if mode == "n", let active, active.lines.indices.contains(active.line - active.topline),
                active.lines[active.line - active.topline].hasPrefix("# ") { hint.stringValue = "↵  Open topic     ⌘J  Quick note     Double-click to add a note" }
        else if mode == "n" {
            hint.stringValue = state.cards.count > 1 ? "Space + hjkl  Move between notes     ⌘↩  Focus" : "i  Edit     Double-click to add a note"
        }
        else { hint.stringValue = "esc  Normal     ⌘J  Quick note" }
        if isIndexVisible && !offline {
            modeLabel.stringValue = "Index"
            hint.stringValue = "↑↓  Select     ↵  Open     Tab  Browse     Esc  Back"
        }
        if let lastError { hint.stringValue = lastError; hint.toolTip = lastError }
        else { hint.toolTip = nil }
        updateControls()
    }

    func saveSoon() {
        pendingSave?.cancel()
        let job = DispatchWorkItem { [weak self] in
            guard let self else { return }
            stateWriter.save(state) { [weak self] result in
                if case .failure(let error) = result { self?.showError(error.localizedDescription) }
            }
        }
        pendingSave = job
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.45, execute: job)
    }

    func showError(_ text: String) {
        hint.stringValue = text.split(separator: "\n").first.map(String.init) ?? text
        lastError = hint.stringValue
        hint.toolTip = text
        NSLog("Vimnotes: %@", text)
    }

    func flush(_ completion: @escaping (Bool) -> Void) {
        pendingSave?.cancel()
        func saveState() {
            pendingSave?.cancel()
            stateWriter.save(state) { [weak self] result in
                switch result {
                case .success: completion(true)
                case .failure(let error): self?.showError(error.localizedDescription); completion(false)
                }
            }
        }
        guard ready else { saveState(); return }
        engine.luaIfUnblocked("return Desk.flush()") { [weak self] result in
            guard let self else { return }
            switch result {
            case .success(let raw):
                if let payload = raw as? [String: Any] { applySnapshot(payload) }
                saveState()
            case .failure(let error):
                showError(error.localizedDescription)
                completion(false)
            }
        }
    }

    // A window or app close must wait for a rename, move or focus change.
    // Return a result even when a queued focus request is rejected.
    func flushForExit(_ completion: @escaping (Bool) -> Void) {
        exitCompletions.append(completion)
        startExitSaveIfReady()
    }

    private func startExitSaveIfReady() {
        guard !exitCompletions.isEmpty, !savingForExit, !changingFocus,
              !draining, queuedActions.isEmpty else { return }
        savingForExit = true
        flush { [weak self] success in
            self?.savingForExit = false
            self?.completeExitRequests(success)
        }
    }

    private func completeExitRequests(_ success: Bool) {
        let completions = exitCompletions
        exitCompletions.removeAll()
        for done in completions { done(success) }
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        if closing { return true }
        flushForExit { [weak self] success in
            guard let self, success, !closing else { return }
            closing = true
            sender.close()
        }
        return false
    }

    func windowWillClose(_ notification: Notification) {
        closing = true
        indexing?.cancel()
        indexView.end()
        pendingSave?.cancel()
        engine.stop()
        didClose?()
    }

    func windowDidBecomeKey(_ notification: Notification) {
        if ready { engine.lua("Desk.checktime()") }
        if isIndexVisible { loadIndex() }
    }

    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        if isIndexVisible {
            let allowed: [Selector] = [#selector(findInWorkspace), #selector(reviewTasks), #selector(toggleOverview),
                #selector(today), #selector(newTask), #selector(newPage), #selector(jot), #selector(saveNotes),
                #selector(revealFolder), #selector(placeNote)]
            return ready && item.action.map { allowed.contains($0) } == true
        }
        switch item.action {
        case #selector(jumpToSource):
            return ready && state.cards.first(where: { $0.id == state.activeID })?.source != nil
        case #selector(fitCanvas): return !overview && !maximized && !state.cards.isEmpty
        case #selector(chooseCover): return ready && state.activeID != nil
        case #selector(toggleNoteTitle):
            guard let note = state.cards.first(where: { $0.id == state.activeID }) else { return false }
            item.title = note.isCompact ? "Show Title" : "Hide Title"
            return ready && note.cover == nil && !overview && !maximized
        case #selector(trashNote):
            guard let note = state.cards.first(where: { $0.id == state.activeID }) else { return false }
            return ready && (!note.snapshot.path.isEmpty || note.snapshot.modified)
        case #selector(toggleMaximized):
            item.title = expandTitle
            return ready && state.activeID != nil && window?.attachedSheet == nil
        case #selector(previousNote), #selector(nextNote), #selector(previousActiveNote):
            return ready && state.cards.count > 1 && window?.attachedSheet == nil
        case #selector(zoomIn):
            item.title = canvas.isAdjustingTextSize ? "Increase Text Size" : "Zoom In"
            return canvas.canIncreaseSize
        case #selector(zoomOut):
            item.title = canvas.isAdjustingTextSize ? "Decrease Text Size" : "Zoom Out"
            return canvas.canDecreaseSize
        case #selector(actualSize):
            item.title = canvas.isAdjustingTextSize ? "Default Text Size" : "Actual Size"
            return canvas.canResetSize
        default: return ready
        }
    }

    private static let toolbarButtons: [(String, String, String, Selector)] = [
        ("jot", "Quick Note or Return  ⌘J", "square.and.pencil", #selector(jot)),
        ("find", "Search Workspace  ⌘K", "magnifyingglass", #selector(findInWorkspace)),
        ("today", "Today’s Note  ⌘D", "calendar", #selector(today)),
        ("expand", "Maximize Note", "arrow.up.left.and.arrow.down.right", #selector(toggleMaximized))
    ]

    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        [.flexibleSpace, .init("presentation"), .flexibleSpace] + Self.toolbarButtons.map { .init($0.0) }
    }
    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        toolbarAllowedItemIdentifiers(toolbar)
    }
    func toolbar(_ toolbar: NSToolbar, itemForItemIdentifier identifier: NSToolbarItem.Identifier,
                 willBeInsertedIntoToolbar flag: Bool) -> NSToolbarItem? {
        if identifier.rawValue == "presentation" {
            let item = NSToolbarItem(itemIdentifier: identifier)
            item.label = "Canvas, Map or Index"
            item.view = presentation
            item.isBordered = false
            return item
        }
        guard let config = Self.toolbarButtons.first(where: { $0.0 == identifier.rawValue }) else { return nil }
        let item = NSToolbarItem(itemIdentifier: identifier)
        item.label = config.1
        item.toolTip = config.1
        item.image = NSImage(systemSymbolName: config.2, accessibilityDescription: config.1)
        item.target = self
        item.action = config.3
        if config.0 == "expand" { expandItem = item; item.toolTip = expandTitle + "  ⌘↩" }
        return item
    }
}
