import AppKit

/// Search, tasks and marks share one keyboard surface. The Neovim view stays
/// alive underneath so dismissing the index never changes the writer's place.
@MainActor
final class IndexView: NSView, NSTableViewDataSource, NSTableViewDelegate, NSSearchFieldDelegate {
    private let title = NSTextField(labelWithString: "Index")
    private let search = NSSearchField()
    private let list = IndexTable()
    private let scroll = NSScrollView()
    private let preview = PassageView()
    private let info = NSTextField(labelWithString: "")
    private let empty = NSTextField(wrappingLabelWithString: "")
    private let toggle = NSButton()
    private let open = NSButton()
    private var filters: [NSButton] = []
    private(set) var scope: IndexScope = .all
    private var index = WorkspaceIndex()
    private var hits: [DeskHit] = []
    private var loading: Task<Void, Never>?
    private var filtering: Task<Void, Never>?
    private var loadingIndex = false
    private var readingFolder = false
    private var savedSelection: String?
    private var openAfterSearch = false
    private var currentJots: [String: JotSource] = [:]
    private var covers: [String: String] = [:]
    private var headerEdge: CGFloat = 0
    private var divideX: CGFloat = 0
    var onCancel: (() -> Void)?
    var onSource: ((String) -> Void)?
    var onOpen: ((DeskHit) -> Void)?
    var onToggle: ((DeskHit) -> Void)?

    override var isFlipped: Bool { true }
    override var isOpaque: Bool { true }
    var selected: DeskHit? { hits.indices.contains(list.selectedRow) ? hits[list.selectedRow] : nil }

    init() {
        super.init(frame: .zero)
        preview.onSource = { [weak self] in
            guard let self, let id = selected?.document.id else { return }
            onSource?(id)
        }
        title.font = pageTypeface(32)
        title.textColor = DeskInk.ink
        search.placeholderString = "Find a phrase, filename or #tag"
        search.sendsSearchStringImmediately = true
        search.controlSize = .large
        search.font = .systemFont(ofSize: 15)
        search.delegate = self
        search.setAccessibilityLabel("Search the workspace")
        info.font = .systemFont(ofSize: 12)
        info.textColor = DeskInk.quiet
        info.lineBreakMode = .byTruncatingTail
        empty.font = .systemFont(ofSize: 15)
        empty.textColor = DeskInk.quiet
        empty.alignment = .center
        for (i, scope) in IndexScope.allCases.enumerated() {
            let button = NSButton(title: scope.rawValue, target: self, action: #selector(selectScope(_:)))
            button.tag = i
            button.isBordered = false
            button.font = .systemFont(ofSize: 13, weight: .medium)
            button.wantsLayer = true
            filters.append(button)
            addSubview(button)
        }
        let column = NSTableColumn(identifier: .init("matches"))
        column.resizingMask = .autoresizingMask
        list.addTableColumn(column)
        list.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
        list.headerView = nil
        list.backgroundColor = .clear
        list.style = .plain
        list.intercellSpacing = .zero
        list.rowHeight = 64
        list.selectionHighlightStyle = .none
        list.allowsEmptySelection = false
        list.dataSource = self
        list.delegate = self
        list.target = self
        list.doubleAction = #selector(openResult)
        list.checkAtRow = { [weak self] row in
            guard let self, hits.indices.contains(row), hits[row].task != nil else { return false }
            select(row)
            toggleTask()
            return true
        }
        list.keyAction = { [weak self] action in self?.perform(action) }
        scroll.documentView = list
        scroll.hasVerticalScroller = true
        scroll.drawsBackground = false
        for view in [title, search, info, scroll, preview, empty, toggle, open] { addSubview(view) }
        open.title = "Open note   ↵"
        open.target = self
        open.action = #selector(openResult)
        open.bezelStyle = .rounded
        toggle.target = self
        toggle.action = #selector(toggleTask)
        toggle.bezelStyle = .rounded
        updateFilters()
        updateSelection()
    }

    required init?(coder: NSCoder) { nil }

    override func layout() {
        super.layout()
        let pad = min(68, max(22, bounds.width * 0.05))
        let top: CGFloat = bounds.height < 500 ? 12 : 30
        title.frame = NSRect(x: pad, y: top, width: 180, height: 44)
        let searchWidth = min(480, bounds.width * 0.5)
        search.frame = NSRect(x: bounds.width - pad - searchWidth, y: top + 5, width: searchWidth, height: 32)
        var x = pad
        for button in filters {
            let width = ceil(button.intrinsicContentSize.width) + 23
            button.frame = NSRect(x: x, y: top + 58, width: width, height: 29)
            x += width + 6
        }
        headerEdge = top + 102
        divideX = floor(bounds.width * 0.43)
        let available = max(40, bounds.height - headerEdge - 56)
        scroll.frame = NSRect(x: pad - 8, y: headerEdge + 10, width: divideX - pad - 12, height: available - 10)
        list.tableColumns.first?.width = scroll.contentSize.width
        info.frame = NSRect(x: pad, y: bounds.height - 34, width: divideX - pad - 14, height: 18)
        preview.frame = NSRect(x: divideX + 16, y: headerEdge + 12, width: bounds.width - divideX - pad + 6, height: available - 14)
        empty.frame = NSRect(x: pad, y: headerEdge + 53, width: scroll.frame.width - 20, height: 58)
        open.frame = NSRect(x: bounds.width - pad - 115, y: bounds.height - 43, width: 120, height: 30)
        toggle.frame = NSRect(x: open.frame.minX - 157, y: open.frame.minY, width: 149, height: 30)
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        DeskInk.desk.setFill()
        dirtyRect.fill()
        DeskInk.line.setFill()
        NSRect(x: divideX, y: headerEdge, width: 0.6, height: max(0, bounds.height - headerEdge)).fill()
        NSRect(x: 0, y: headerEdge, width: bounds.width, height: 0.6).fill()
    }

    func begin(_ scope: IndexScope, focusSearch: Bool) {
        loading?.cancel()
        self.scope = scope
        openAfterSearch = false
        loadingIndex = true
        filtering?.cancel()
        filtering = nil
        updateSelection()
        search.stringValue = ""
        savedSelection = nil
        updateFilters()
        window?.makeFirstResponder(focusSearch ? search : list)
    }

    func load(store: WorkspaceStore, cards: [DeskCard], live: [String: [String]]) {
        loading?.cancel()
        currentJots = Dictionary(uniqueKeysWithValues: cards.compactMap { card in
            card.isJot ? card.source.map { (card.id, $0) } : nil
        })
        covers = Dictionary(uniqueKeysWithValues: cards.compactMap { card in
            card.cover.map { (card.id, $0) }
        })
        let last = selected?.key
        savedSelection = last
        loadingIndex = true
        updateSelection()
        readingFolder = true
        // Results from the current desk are usable while the rest of a
        // large checkout is still being scanned. Esc cancels both phases.
        let read = Task.detached(priority: .userInitiated) {
            WorkspaceIndex.load(root: store.root, paths: [], cards: cards, live: live)
        }
        loading = Task { [weak self] in
            let local = await withTaskCancellationHandler { await read.value } onCancel: { read.cancel() }
            guard !Task.isCancelled else { return }
            self?.index = local
            self?.loadingIndex = false
            self?.filter()
            let paths = await store.markdownPaths()
            guard !Task.isCancelled else { return }
            let remaining = Task.detached(priority: .utility) {
                WorkspaceIndex.load(root: store.root, paths: paths, cards: [], live: live, startingWith: local)
            }
            let content = await withTaskCancellationHandler { await remaining.value } onCancel: { remaining.cancel() }
            guard !Task.isCancelled, let self else { return }
            savedSelection = selected?.key
            index = content
            readingFolder = false
            filter()
        }
    }

    func didChangeTask(id: String, path: String, row: Int, line: String) -> Bool {
        guard !loadingIndex, !readingFolder, !path.isEmpty,
              let i = index.documents.firstIndex(where: { $0.path == path && $0.id == id }),
              index.documents[i].lines.indices.contains(row - 1) else { return false }
        savedSelection = selected?.key
        index.documents[i].lines[row - 1] = line
        filter()
        return true
    }

    func end() {
        loading?.cancel()
        filtering?.cancel()
        loadingIndex = false
        readingFolder = false
        openAfterSearch = false
        filtering = nil
        currentJots.removeAll()
        covers.removeAll()
        index = WorkspaceIndex()
        hits.removeAll()
        list.reloadData()
        preview.show(nil, origin: nil, cover: nil)
    }

    private func updateFilters() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            for button in filters {
                let active = IndexScope.allCases[button.tag] == scope
                button.layer?.cornerRadius = 7
                button.layer?.backgroundColor = (active ? DeskInk.tint : NSColor.clear).cgColor
                button.contentTintColor = active ? DeskInk.accent : DeskInk.quiet
                button.setAccessibilityValue(active ? 1 : 0)
            }
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateFilters()
        needsDisplay = true
    }

    @objc private func selectScope(_ sender: NSButton) {
        scope = IndexScope.allCases[sender.tag]
        savedSelection = nil
        updateFilters()
        filter()
        window?.makeFirstResponder(list)
    }

    private func filter() {
        filtering?.cancel()
        guard !loadingIndex else { return }
        let content = index, scope = scope, query = search.stringValue
        let work = Task.detached(priority: .userInitiated) { content.matches(scope: scope, query: query) }
        filtering = Task { [weak self] in
            let results = await withTaskCancellationHandler { await work.value } onCancel: { work.cancel() }
            guard !Task.isCancelled, let self else { return }
            let position = results.firstIndex { $0.key == self.savedSelection } ?? 0
            savedSelection = nil
            filtering = nil
            hits = results
            list.reloadData()
            select(position)
            updateSelection()
            if openAfterSearch && (!hits.isEmpty || !readingFolder) {
                openAfterSearch = false
                openResult()
            }
        }
    }

    private func select(_ index: Int) {
        guard !hits.isEmpty else { return }
        let row = max(0, min(index, hits.count - 1))
        list.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
        list.scrollRowToVisible(row)
    }

    private func updateSelection() {
        let hit = selected
        let origin = hit.flatMap { $0.document.lines.count == 1 ? currentJots[$0.document.id] : nil }
        preview.show(hit, origin: origin, cover: hit.flatMap { covers[origin?.id ?? $0.document.id] })
        open.isHidden = hit == nil
        toggle.isHidden = hit?.task == nil
        toggle.title = hit?.task?.done == true ? "Reopen task   X" : "Complete task   X"
        toggle.isEnabled = !loadingIndex
        empty.isHidden = !hits.isEmpty || loadingIndex || readingFolder
        empty.stringValue = scope == .marks ? "Use ma in a note to mark a passage." :
            scope == .tasks && search.stringValue.isEmpty ? "No open tasks. Use Space x on a line to make one." : "No matches"
        let count = hits.count == 500 ? "500+" : String(hits.count)
        let tally = count + (hits.count == 1 ? " match" : " matches")
        if loadingIndex { info.stringValue = "Reading notes…" }
        else if readingFolder { info.stringValue = tally + "   ·   Searching folder…" }
        else { info.stringValue = tally + (index.namesOnly == 0 ? "" : "   ·   \(index.namesOnly) by name only") }
        info.toolTip = index.namesOnly == 0 ? nil : "Large, offline or unreadable files are searchable by filename."
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        list.enumerateAvailableRowViews { view, row in
            if let cell = view.view(atColumn: 0) as? HitRow { cell.current = row == self.list.selectedRow }
        }
        updateSelection()
    }

    func numberOfRows(in tableView: NSTableView) -> Int { hits.count }
    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let reuse = NSUserInterfaceItemIdentifier("index-hit")
        let cell = tableView.makeView(withIdentifier: reuse, owner: self) as? HitRow ?? HitRow()
        cell.identifier = reuse
        cell.hit = hits[row]
        cell.current = row == list.selectedRow
        cell.setAccessibilityElement(true)
        cell.setAccessibilityLabel(hits[row].title + ", " + hits[row].location)
        return cell
    }

    @objc private func openResult() {
        if filtering != nil || loadingIndex || (readingFolder && selected == nil) { openAfterSearch = true; return }
        if let hit = selected { onOpen?(hit) }
    }
    @objc private func toggleTask() { if let hit = selected, hit.task != nil, !loadingIndex, filtering == nil { onToggle?(hit) } }
    func controlTextDidChange(_ notification: Notification) {
        openAfterSearch = false
        savedSelection = nil
        filter()
    }
    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        switch selector {
        case #selector(NSResponder.moveDown(_:)): select(list.selectedRow + 1)
        case #selector(NSResponder.moveUp(_:)): select(list.selectedRow - 1)
        case #selector(NSResponder.cancelOperation(_:)): onCancel?()
        case #selector(NSResponder.insertNewline(_:)): openResult()
        case #selector(NSResponder.insertTab(_:)): window?.makeFirstResponder(list)
        default: return false
        }
        return true
    }
    private func perform(_ action: IndexTable.Action) {
        switch action {
        case .previous: select(list.selectedRow - 1)
        case .next: select(list.selectedRow + 1)
        case .open: openResult()
        case .toggle: toggleTask()
        case .close: onCancel?()
        case .find: window?.makeFirstResponder(search)
        }
    }
}

private final class IndexTable: NSTableView {
    enum Action { case previous, next, open, toggle, close, find }
    var keyAction: ((Action) -> Void)?
    var checkAtRow: ((Int) -> Bool)?
    override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        if (8...40).contains(point.x), checkAtRow?(row(at: point)) == true { return }
        super.mouseDown(with: event)
    }
    override func keyDown(with event: NSEvent) {
        guard event.modifierFlags.intersection([.control, .option, .command]).isEmpty else {
            super.keyDown(with: event); return
        }
        switch event.keyCode {
        case 53: keyAction?(.close)
        case 36, 76: keyAction?(.open)
        default:
            switch event.charactersIgnoringModifiers {
            case "j": keyAction?(.next)
            case "k": keyAction?(.previous)
            case "x": keyAction?(.toggle)
            case "/": keyAction?(.find)
            default: super.keyDown(with: event)
            }
        }
    }
}

private final class HitRow: NSView {
    var hit: DeskHit? { didSet { needsDisplay = true } }
    var current = false { didSet { needsDisplay = true } }
    override var isFlipped: Bool { true }
    override func draw(_ dirtyRect: NSRect) {
        guard let hit else { return }
        if current {
            DeskInk.tint.setFill()
            NSBezierPath(roundedRect: bounds.insetBy(dx: 2, dy: 2), xRadius: 8, yRadius: 8).fill()
        }
        let icon: String
        if let task = hit.task { icon = task.done ? "checkmark.square.fill" : "square" }
        else if hit.mark != nil { icon = "bookmark.fill" }
        else if hit.heading { icon = "number" }
        else { icon = hit.row == 0 ? "doc.text" : "text.alignleft" }
        let color = current ? DeskInk.accent : DeskInk.quiet
        drawSymbol(icon, in: CGRect(x: 15, y: 21, width: 17, height: 19), color: color)
        drawLabel(hit.title, in: CGRect(x: 45, y: 10, width: bounds.width - 58, height: 22),
                  font: .systemFont(ofSize: 15, weight: .medium), color: current ? DeskInk.accent : DeskInk.ink)
        let prefix = hit.mark.map { "`" + $0 + "   " } ?? ""
        drawLabel(prefix + hit.location, in: CGRect(x: 45, y: 35, width: bounds.width - 58, height: 17),
                  font: .systemFont(ofSize: 12), color: DeskInk.quiet)
    }
}

private final class PassageView: NSView {
    private var hit: DeskHit?
    private var source: JotSource?
    var onSource: (() -> Void)?
    private var link: CGRect = .zero
    private var photo: NSImage?
    private var coverKey: String?
    private var loader: Task<Void, Never>?
    override var isFlipped: Bool { true }

    func show(_ item: DeskHit?, origin: JotSource?, cover: String?) {
        hit = item
        link = .zero
        source = origin
        needsDisplay = true
        guard cover != coverKey else { return }
        loader?.cancel()
        photo = nil
        coverKey = cover
        if let cover {
            loader = Task { [weak self] in
                let image = await PageCover.image(for: cover)
                guard !Task.isCancelled, self?.coverKey == cover else { return }
                self?.photo = image
                self?.needsDisplay = true
            }
        }
    }

    override func mouseDown(with event: NSEvent) {
        if link.contains(convert(event.locationInWindow, from: nil)) { onSource?() }
        else { super.mouseDown(with: event) }
    }

    override func resetCursorRects() {
        super.resetCursorRects()
        if !link.isEmpty { addCursorRect(link, cursor: .pointingHand) }
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let hit else { return }
        let pad: CGFloat = 20
        let usable = bounds.width - 2 * pad
        let hasImage = bounds.height >= 340 && photo != nil
        let coverHeight = min(168, bounds.height * 0.32)
        var top: CGFloat = 16
        if hasImage, let photo {
            let frame = CGRect(x: pad, y: top, width: usable, height: coverHeight)
            NSGraphicsContext.saveGraphicsState()
            NSBezierPath(roundedRect: frame, xRadius: 10, yRadius: 10).addClip()
            PageCover.draw(photo, in: frame)
            NSGraphicsContext.restoreGraphicsState()
            top = frame.maxY + 20
        }
        if let source {
            let body = hit.task?.body ?? hit.document.lines.first ?? hit.title
            let style = NSMutableParagraphStyle()
            style.lineSpacing = 3
            let rect = NSRect(x: pad, y: top, width: usable, height: max(40, min(96, bounds.height - top - 98)))
            (body as NSString).draw(with: rect, options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine],
                                    attributes: [.font: pageTypeface(23), .foregroundColor: DeskInk.ink, .paragraphStyle: style])
            let bodySize = (body as NSString).boundingRect(with: rect.size, options: .usesLineFragmentOrigin,
                attributes: [.font: pageTypeface(23), .paragraphStyle: style]).height
            let originY = min(rect.minY + min(rect.height, ceil(bodySize)) + 26, bounds.height - 80)
            let sourceLink = originY > top + 48 ? CGRect(x: pad, y: originY - 4, width: usable, height: 25) : .zero
            if sourceLink != link {
                link = sourceLink
                window?.invalidateCursorRects(for: self)
            }
            if !sourceLink.isEmpty {
                drawSymbol("arrow.turn.up.left", in: NSRect(x: pad, y: originY, width: 15, height: 15), color: DeskInk.accent)
                drawLabel(source.label, in: NSRect(x: pad + 24, y: originY, width: usable - 24, height: 19),
                          font: .systemFont(ofSize: 13, weight: .medium), color: DeskInk.accent)
                (source.quote as NSString).draw(with: NSRect(x: pad, y: originY + 25, width: usable, height: max(32, bounds.height - originY - 28)),
                    options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine],
                    attributes: [.font: NSFont.monospacedSystemFont(ofSize: 14, weight: .regular), .foregroundColor: DeskInk.passage])
            }
            return
        }
        let lines = hit.document.lines
        drawLabel(hit.document.name, in: CGRect(x: pad, y: top, width: usable, height: 40),
                  font: pageTypeface(25), color: DeskInk.ink)
        top += 52
        let available = max(1, Int((bounds.height - top - 6) / 25))
        let start = max(0, min(lines.count - available, hit.row - 1 - available / 3))
        if lines.isEmpty {
            drawLabel("Open this file to view its contents.", in: CGRect(x: pad, y: top, width: usable, height: 24),
                      font: .systemFont(ofSize: 14), color: DeskInk.quiet)
        }
        for index in start..<min(lines.count, start + available) {
            let highlight = index == hit.row - 1
            let y = top + CGFloat(index - start) * 25
            if highlight {
                DeskInk.tint.setFill()
                NSBezierPath(roundedRect: CGRect(x: 6, y: y - 3, width: bounds.width - 12, height: 25), xRadius: 4, yRadius: 4).fill()
            }
            drawLabel(String(index + 1), in: CGRect(x: 8, y: y + 1, width: 39, height: 18),
                      font: .monospacedDigitSystemFont(ofSize: 12, weight: .regular),
                      color: highlight ? DeskInk.accent : DeskInk.quiet, alignment: .right)
            drawLabel(lines[index], in: CGRect(x: 63, y: y, width: max(0, bounds.width - 77), height: 21),
                      font: .monospacedSystemFont(ofSize: 14, weight: .regular),
                      color: highlight ? DeskInk.accent : DeskInk.passage)
        }
    }
}
