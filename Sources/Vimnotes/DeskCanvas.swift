import AppKit

/// Desk coordinates stay fixed as the viewport moves, including above or left of
/// the first sheet. Overview uses a separate camera and never changes the desk.
final class DeskCanvas: NSView {
    let editor: EditorGrid
    var onCreate: ((CGPoint) -> Void)?
    var onResize: ((String, CGFloat, Bool) -> Void)?
    var onFocus: ((String) -> Void)?
    var onMove: ((String, CGPoint) -> Void)?
    var onPan: ((CGPoint) -> Void)?
    var onZoom: ((CGFloat, CGPoint) -> Void)?
    var onDisplayZoomChange: (() -> Void)?
    var onNoteAction: ((String, DeskNoteAction) -> Void)?
    var onOverviewExit: (() -> Void)?

    private var state = DeskState()
    private var overview = false
    private var maximized = false
    var isAdjustingTextSize: Bool { maximized && !overview }
    private let defaults: UserDefaults
    private static let fontKey = "maximizedWritingFontSize"
    private static let defaultFontSize = 18
    private static let fontRange = 10...36
    private static let fontChanged = Notification.Name("Vimnotes.maximizedWritingFontSizeChanged")
    private(set) var maximizedFontSize: Int
    private var viewport = CGPoint.zero
    private let inset = CGPoint(x: 32, y: 30)
    private var hoveredNote: String?
    private var highlightedPage: String?
    private var connector: (start: CGPoint, end: CGPoint, horizontal: Bool)?
    private var mapZoom: CGFloat = 1
    private var showDirections = false

    func showSpatialKeys(_ visible: Bool) {
        guard visible != showDirections else { return }
        showDirections = visible
        displaySheets()
    }
    private var sheets: [String: DeskCardView] = [:]
    private var overviewFrames: [String: CGRect] = [:]
    private var overviewKeys: [String: String] = [:]
    private var overviewOffset: CGFloat = 0
    private var overviewHeight: CGFloat = 0
    private var overviewPrefix = ""
    private(set) var overviewSelectionID: String?
    private var dragAnchor: CGPoint?
    private var initialViewport = CGPoint.zero
    private var previousSize: CGSize = .zero

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { overview }
    override var isOpaque: Bool { true }

    init(editor: EditorGrid, defaults: UserDefaults = .standard) {
        self.editor = editor
        self.defaults = defaults
        maximizedFontSize = Self.savedFontSize(in: defaults)
        super.init(frame: .zero)
        wantsLayer = true
        layer?.masksToBounds = true
        NotificationCenter.default.addObserver(self, selector: #selector(fontPreferenceChanged),
                                               name: Self.fontChanged, object: nil)
        setAccessibilityRole(.group)
        setAccessibilityLabel("Notes canvas")
        editor.onKeyboardCursor = { [weak self] cell in self?.revealCaret(cell) }
    }

    required init?(coder: NSCoder) { nil }

    func update(state: DeskState, overview: Bool, maximized: Bool = false) {
        let presentationChanged = maximized != self.maximized
        self.maximized = maximized
        if presentationChanged { dragAnchor = nil }
        let enteringOverview = overview && !self.overview
        let leavingOverview = !overview && self.overview
        let focusedAnother = state.activeID != self.state.activeID
        let needsLayout = overview && (enteringOverview || !self.state.cards.elementsEqual(state.cards) {
            $0.id == $1.id && $0.frame == $1.frame && $0.isCompact == $1.isCompact
        })
        self.state = state
        self.overview = overview
        viewport = CGPoint(x: state.viewportX, y: state.viewportY)
        if enteringOverview {
            overviewPrefix = ""
            overviewOffset = 0
        }
        if overview {
            let needsSelection = enteringOverview || !state.cards.contains(where: { $0.id == overviewSelectionID })
            if needsSelection { overviewSelectionID = state.activeID ?? state.cards.first?.id }
            if needsLayout { arrangeOverview() }
            if needsSelection { revealOverviewSelection() }
        } else { overviewSelectionID = nil }
        editor.isHidden = overview
        displaySheets()
        if enteringOverview {
            window?.makeFirstResponder(self)
        } else if !overview && (leavingOverview || focusedAnother) {
            window?.makeFirstResponder(editor)
        }
        if enteringOverview || leavingOverview || presentationChanged { needsDisplay = true }
    }

    override func layout() {
        super.layout()
        if bounds.size != previousSize {
            previousSize = bounds.size
            if overview { arrangeOverview() }
            displaySheets()
        }
    }

    private static let zoomStops: [CGFloat] = [0.05, 0.10, 0.15, 0.25, 0.33, 0.5, 0.67, 0.8, 1, 1.25, 1.5, 1.75, 2, 2.5]
    var displayZoom: CGFloat { overview ? mapZoom : state.zoom }
    var canIncreaseSize: Bool {
        isAdjustingTextSize ? maximizedFontSize < Self.fontRange.upperBound : displayZoom < DeskState.zoomRange.upperBound
    }
    var canDecreaseSize: Bool {
        isAdjustingTextSize ? maximizedFontSize > Self.fontRange.lowerBound : displayZoom > (overview ? 0.8 : DeskState.zoomRange.lowerBound)
    }
    var canResetSize: Bool {
        isAdjustingTextSize ? maximizedFontSize != Self.defaultFontSize : abs(displayZoom - 1) > 0.001
    }

    private static func savedFontSize(in defaults: UserDefaults) -> Int {
        guard let number = defaults.object(forKey: fontKey) as? NSNumber else { return defaultFontSize }
        return min(fontRange.upperBound, max(fontRange.lowerBound, number.intValue))
    }

    private func setFontSize(_ size: Int) {
        guard Self.fontRange.contains(size), maximizedFontSize != size else { return }
        defaults.set(size, forKey: Self.fontKey)
        NotificationCenter.default.post(name: Self.fontChanged, object: nil)
    }

    @objc private func fontPreferenceChanged() {
        let size = Self.savedFontSize(in: defaults)
        guard size != maximizedFontSize else { return }
        maximizedFontSize = size
        if isAdjustingTextSize {
            displaySheets()
            onDisplayZoomChange?()
        }
    }

    var zoomPercent: Int { Int((displayZoom * 100).rounded()) }

    func zoomIn() {
        if isAdjustingTextSize { setFontSize(maximizedFontSize + 1); return }
        if let next = Self.zoomStops.first(where: { $0 > displayZoom + 0.001 }) { setZoom(next) }
    }

    func zoomOut() {
        if isAdjustingTextSize { setFontSize(maximizedFontSize - 1); return }
        if let next = Self.zoomStops.last(where: { $0 < displayZoom - 0.001 }) { setZoom(next) }
    }

    func resetZoom() {
        if isAdjustingTextSize { setFontSize(Self.defaultFontSize) } else { setZoom(1) }
    }

    override func magnify(with event: NSEvent) {
        guard !isAdjustingTextSize else { return }
        setZoom(displayZoom * (1 + event.magnification), anchor: convert(event.locationInWindow, from: nil))
    }

    private func worldPoint(at point: CGPoint) -> CGPoint {
        CGPoint(x: viewport.x + (point.x - inset.x) / state.zoom,
                y: viewport.y + (point.y - inset.y) / state.zoom)
    }

    var visibleWorld: CGRect? {
        guard !overview, !maximized, bounds.width > 32, bounds.height > 32 else { return nil }
        let inner = bounds.insetBy(dx: 16, dy: 16)
        return CGRect(origin: worldPoint(at: inner.origin),
                      size: CGSize(width: inner.width / state.zoom, height: inner.height / state.zoom))
    }

    /// Fit changes only the camera. Every card stays editable at its own coordinates.
    func fitAll() {
        let region = state.extent
        guard !region.isNull, !overview, !maximized, bounds.width > 72, bounds.height > 72 else { return }
        state.zoom = min(1.5, (bounds.width - 72) / region.width, (bounds.height - 72) / region.height)
        viewport = CGPoint(x: region.midX - (bounds.midX - inset.x) / state.zoom,
                           y: region.midY - (bounds.midY - inset.y) / state.zoom)
        state.viewportX = viewport.x
        state.viewportY = viewport.y
        displaySheets()
        needsDisplay = true
        onZoom?(state.zoom, viewport)
    }

    private func screenRect(for world: CGRect) -> CGRect {
        CGRect(x: inset.x + (world.minX - viewport.x) * state.zoom,
               y: inset.y + (world.minY - viewport.y) * state.zoom,
               width: world.width * state.zoom, height: world.height * state.zoom)
    }

    private func setZoom(_ requested: CGFloat, anchor: CGPoint? = nil) {
        let scale = max(overview ? 0.8 : DeskState.zoomRange.lowerBound, DeskState.clampedZoom(requested))
        guard scale != displayZoom else { return }
        if overview {
            mapZoom = scale
            arrangeOverview()
            revealOverviewSelection()
            displaySheets()
            onDisplayZoomChange?()
            return
        }
        // Keyboard zoom keeps the visible portion of the current note in place.
        // Trackpad magnification anchors the exact desk point between the fingers.
        let active = state.cards.first { $0.id == state.activeID }
        let visible = active.map { screenRect(for: $0.frame).intersection(bounds) } ?? .null
        let focusRect = visible.isEmpty || visible.isNull ? bounds : visible
        let caret = overview ? nil : editor.cursorRect.map { editor.convert($0, to: self) }
        let anchorRect = caret.flatMap { bounds.contains($0) ? $0 : nil } ?? focusRect
        let focus = anchor ?? CGPoint(x: anchorRect.midX, y: anchorRect.midY)
        let world = worldPoint(at: focus)
        state.zoom = scale
        viewport = CGPoint(x: world.x - (focus.x - inset.x) / scale,
                           y: world.y - (focus.y - inset.y) / scale)
        state.viewportX = viewport.x
        state.viewportY = viewport.y
        displaySheets()
        needsDisplay = true
        onZoom?(scale, viewport)
    }

    /// Prefer showing both notes when a jot opens. If a note is wider than the
    /// viewport, keep its left text margin reachable at high magnification.
    func reveal(id: String, include otherID: String? = nil) {
        guard !overview, !isAdjustingTextSize, bounds.width > 1, bounds.height > 1,
              let card = state.cards.first(where: { $0.id == id }) else { return }
        var extent = screenRect(for: card.frame)
        if let otherID, let other = state.cards.first(where: { $0.id == otherID }) {
            let both = extent.union(screenRect(for: other.frame))
            if both.width <= bounds.width - 32, both.height <= bounds.height - 32 { extent = both }
        }
        let margin: CGFloat = 16
        func overflow(_ lower: CGFloat, _ upper: CGFloat, available: CGFloat) -> CGFloat {
            if lower < margin || upper - lower > available - 2 * margin { return lower - margin }
            return max(0, upper - (available - margin))
        }
        pan(to: CGPoint(x: viewport.x + overflow(extent.minX, extent.maxX, available: bounds.width) / state.zoom,
                        y: viewport.y + overflow(extent.minY, extent.maxY, available: bounds.height) / state.zoom))
    }

    // A highly magnified sheet can extend beyond the window. Follow a moving
    // keyboard caret only when it would leave the visible desk, leaving panning free.
    private func revealCaret(_ cell: CGRect) {
        guard !overview, !isAdjustingTextSize, bounds.width > 32, bounds.height > 32 else { return }
        let rect = editor.convert(cell, to: self)
        let safe = bounds.insetBy(dx: 12, dy: 12)
        guard !safe.contains(rect) else { return }
        let dx = min(0, rect.minX - safe.minX) + max(0, rect.maxX - safe.maxX)
        let dy = min(0, rect.minY - safe.minY) + max(0, rect.maxY - safe.maxY)
        pan(to: CGPoint(x: viewport.x + dx / state.zoom, y: viewport.y + dy / state.zoom))
    }

    private func pan(to point: CGPoint) {
        guard point != viewport else { return }
        viewport = point
        state.viewportX = point.x
        state.viewportY = point.y
        displaySheets()
        needsDisplay = true
        onPan?(point)
    }

    private func displaySheets() {
        var visibleIDs = Set<String>()
        let expandedBounds = bounds.insetBy(dx: -16, dy: -16)
        let selectedID = overview ? overviewSelectionID : state.activeID
        var directions: [String: String] = [:]
        if showDirections, !overview, !maximized, let selectedID {
            for key in ["h", "j", "k", "l"] {
                if let id = state.neighbor(of: selectedID, direction: key) { directions[id] = key }
            }
        }
        for card in state.cards {
            let isFocus = card.id == selectedID
            let rect: CGRect
            if overview {
                guard let mapped = overviewFrames[card.id] else { continue }
                rect = mapped.offsetBy(dx: 0, dy: -overviewOffset)
            } else if isAdjustingTextSize {
                guard isFocus else { continue }
                rect = bounds
            } else {
                rect = screenRect(for: card.frame)
            }
            let current = sheets[card.id]
            guard isFocus || expandedBounds.intersects(rect) || current?.isBeingDragged == true else { continue }
            visibleIDs.insert(card.id)
            let sheet: DeskCardView
            if let current {
                sheet = current
            } else {
                sheet = DeskCardView(card: card)
                let id = card.id
                sheet.onHover = { [weak self] entered in
                    guard let self else { return }
                    if entered { hoveredNote = id }
                    else if hoveredNote == id { hoveredNote = nil }
                    updateSourceHighlight()
                }
                sheet.onResize = { [weak self] width, done in self?.onResize?(id, width, done) }
                sheet.onSelect = { [weak self] in self?.onFocus?(id) }
                sheet.onNoteAction = { [weak self] action in self?.onNoteAction?(id, action) }
                sheet.onDragEnd = { [weak self] point in
                    guard let self else { return }
                    onMove?(id, worldPoint(at: point))
                }
                sheets[id] = sheet
                addSubview(sheet)
            }
            if (!sheet.isBeingDragged || isAdjustingTextSize) && sheet.frame != rect { sheet.frame = rect }
            // AppKit also transforms text-input, button and drag hit testing.
            // Keeping each sheet in its logical units preserves Neovim's rows/columns.
            let logical: CGSize
            if isAdjustingTextSize { logical = rect.size }
            else if overview { logical = CGSize(width: rect.width / displayZoom, height: rect.height / displayZoom) }
            else { logical = card.frame.size }
            if sheet.bounds.size != logical { sheet.setBoundsSize(logical) }

            let live = isFocus && !overview
            if live {
                let pointSize = isAdjustingTextSize ? CGFloat(maximizedFontSize) : EditorGrid.textFont.pointSize
                sheet.install(editor, expanded: isAdjustingTextSize, textSize: pointSize, jot: card.isCompact, cover: card.coverInset)
            }
            sheet.spatialKey = directions[card.id]
            sheet.configure(card: card, active: isFocus, shortcut: overview ? overviewKeys[card.id] : nil,
                            font: live ? editor.activeFont : EditorGrid.textFont,
                            cellSize: live ? editor.cellSize : EditorGrid.baseCellSize, expanded: isAdjustingTextSize)
        }
        for (id, view) in sheets where !visibleIDs.contains(id) {
            view.removeFromSuperview()
            sheets.removeValue(forKey: id)
        }
        if let active = selectedID.flatMap({ sheets[$0] }), subviews.last !== active {
            addSubview(active, positioned: .above, relativeTo: nil)
        }
        updateSourceHighlight()
    }

    private func updateSourceHighlight() {
        let selected = hoveredNote.flatMap { sheets[$0] == nil ? nil : $0 } ?? state.activeID
        let target = selected.flatMap { sheets[$0] }
        let source = target?.card.source
        let page = source.flatMap { origin -> DeskCardView? in
            if let sheet = sheets[origin.id], origin.path.isEmpty || sheet.card.snapshot.path == origin.path {
                return sheet
            }
            guard !origin.path.isEmpty else { return nil }
            return sheets.values.first { $0.id != selected && $0.card.snapshot.path == origin.path }
        }
        let previous = connector
        connector = nil
        let linked = !overview && !maximized && page != nil
        if highlightedPage != page?.id || !linked {
            highlightedPage.flatMap { sheets[$0] }?.highlight(nil)
            highlightedPage = nil
        }
        if linked, let target, let source, let page {
            highlightedPage = page.id
            page.highlight(source)
            if let start = page.sourceCenter {
                var a = page.convert(start, to: self)
                let card = target.frame
                let parent = page.frame
                var b = CGPoint(x: card.minX, y: card.minY + 24 * state.zoom)
                let horizontal = card.maxX <= parent.minX || card.minX >= parent.maxX
                if card.maxX <= parent.minX {
                    a.x = parent.minX
                    b.x = card.maxX
                } else if card.minX < parent.maxX {
                    let below = card.midY > parent.midY
                    a = CGPoint(x: parent.midX, y: below ? parent.maxY : parent.minY)
                    b = CGPoint(x: card.midX, y: below ? card.minY : card.maxY)
                }
                if !parent.intersects(card), bounds.contains(a), bounds.contains(b) { connector = (a, b, horizontal) }
            }
        }
        if previous?.start != connector?.start || previous?.end != connector?.end { needsDisplay = true }
    }

    /// In overview, cards keep a readable text size at the chosen zoom. The nearest available
    /// slot to each projected desk position preserves neighborhood relationships
    /// without drawing one label on top of another.
    private func arrangeOverview() {
        overviewFrames.removeAll(keepingCapacity: true)
        overviewKeys.removeAll(keepingCapacity: true)
        guard !state.cards.isEmpty, bounds.width > 0, bounds.height > 0 else { return }
        let padding = min(44, max(20, bounds.width * 0.04))
        let keys = jumpKeys(max(state.cards.count, (state.cards.compactMap(\.jumpSlot).max() ?? 0) + 1))
        for (index, card) in state.cards.enumerated() {
            overviewKeys[card.id] = keys[card.jumpSlot ?? index]
        }
        // A small working set reads as a miniature of the actual desk. Use
        // bounded grid placement for dense sets and narrow windows.
        if bounds.width > 580 && state.cards.count <= 48 {
            projectDesk(padding: padding)
            return
        }
        let gap: CGFloat = 20 * displayZoom
        let cardHeight: CGFloat = 145 * displayZoom
        let count = state.cards.count
        let xRange = coordinateRange(state.cards.map(\.x))
        let yRange = coordinateRange(state.cards.map(\.y))
        let maxColumns = min(count, max(1, Int((bounds.width - 2 * padding + gap) / (208 * displayZoom + gap))))
        let visibleRows = max(1, Int((bounds.height - 2 * padding + gap) / (cardHeight + gap)))
        // Preserve empty space as well as order: a triangle on the desk should
        // still read as a triangle when all three cards would fit on one row.
        let naturalColumns = 1 + Int(min(CGFloat(count), (xRange.upperBound - xRange.lowerBound) / 500).rounded())
        let naturalRows = 1 + Int(min(CGFloat(count), (yRange.upperBound - yRange.lowerBound) / 260).rounded())
        let columns = min(maxColumns, max(naturalColumns, (count + visibleRows - 1) / visibleRows))
        let rows = max(min(naturalRows, visibleRows), (count + columns - 1) / columns)
        let width = min(294 * displayZoom, max(80 * displayZoom, (bounds.width - 2 * padding - CGFloat(columns - 1) * gap) / CGFloat(columns)))
        let totalWidth = CGFloat(columns) * (width + gap) - gap
        let totalHeight = CGFloat(rows) * (cardHeight + gap) - gap
        let start = CGPoint(x: max(padding, floor((bounds.width - totalWidth) / 2)),
                            y: max(padding, floor((bounds.height - totalHeight) / 2)))
        overviewHeight = totalHeight + start.y + padding
        overviewOffset = min(overviewOffset, max(0, overviewHeight - bounds.height))
        let (minimumX, maximumX) = (xRange.lowerBound, xRange.upperBound)
        let (minimumY, maximumY) = (yRange.lowerBound, yRange.upperBound)
        var freeRows = Array(repeating: IndexSet(integersIn: 0..<rows), count: columns)
        for card in state.cards {
            let x = maximumX > minimumX ? (card.x - minimumX) / (maximumX - minimumX) * CGFloat(columns - 1) : 0
            let y = maximumY > minimumY ? (card.y - minimumY) / (maximumY - minimumY) * CGFloat(rows - 1) : 0
            // For each column, only the nearest free row above or below the
            // projected point can win. Resolve ties by the original row-major order.
            var slot = Int.max
            var nearest = CGFloat.infinity
            let below = Int(ceil(y))
            let above = Int(floor(y))
            for column in 0..<columns {
                let free = freeRows[column]
                let before = free.integerLessThanOrEqualTo(above)
                let after = free.integerGreaterThanOrEqualTo(below)
                let row: Int
                if let before, let after {
                    row = y - CGFloat(before) <= CGFloat(after) - y ? before : after
                } else if let remaining = before ?? after {
                    row = remaining
                } else { continue }
                let dx = CGFloat(column) - x
                let dy = CGFloat(row) - y
                let distance = dx * dx + dy * dy
                let candidate = row * columns + column
                if distance < nearest || (distance == nearest && candidate < slot) {
                    nearest = distance
                    slot = candidate
                }
            }
            guard slot != Int.max else { break }
            freeRows[slot % columns].remove(slot / columns)
            overviewFrames[card.id] = CGRect(x: start.x + CGFloat(slot % columns) * (width + gap),
                                             y: start.y + CGFloat(slot / columns) * (cardHeight + gap),
                                             width: width, height: cardHeight).integral
        }
    }

    private func projectDesk(padding: CGFloat) {
        let ordered = state.cards.sorted { a, b in
            a.y == b.y ? a.x < b.x : a.y < b.y
        }
        let region = ordered.reduce(CGRect.null) { $0.union($1.frame) }
        let usable = bounds.insetBy(dx: padding, dy: padding)
        let scale = min(1.11, usable.width / region.width, usable.height / region.height)
        let gap = 14 * mapZoom
        var placed: [CGRect] = []
        var area = CGRect.null
        for card in ordered {
            let minimum = card.isCompact ? 254.0 : 286.0
            let width = min(usable.width, max(minimum, card.frame.width * scale) * mapZoom)
            let height = (card.isCompact ? 76 : min(216, max(146, card.frame.height * scale))) * mapZoom
            let x = min(usable.width - width, (card.x - region.minX) * scale * mapZoom)
            var box = CGRect(x: x, y: (card.y - region.minY) * scale * mapZoom, width: width, height: height)
            // Keep adjacent lanes intact as long as they both fit.
            for other in placed where box.intersects(other.insetBy(dx: -gap, dy: -gap)) {
                if other.maxX + gap + width <= usable.width && box.minX > other.minX + 20 {
                    box.origin.x = other.maxX + gap
                }
            }
            for other in placed.sorted(by: { $0.minY < $1.minY }) {
                if other.insetBy(dx: -gap, dy: -gap).intersects(box) { box.origin.y = other.maxY + gap }
            }
            placed.append(box)
            area = area.union(box)
            overviewFrames[card.id] = box
        }
        let dx = bounds.midX - area.midX
        let dy = max(padding, bounds.midY - area.midY)
        for (id, rect) in overviewFrames {
            overviewFrames[id] = rect.offsetBy(dx: dx, dy: dy).integral
        }
        overviewHeight = area.maxY + dy + padding
        overviewOffset = min(overviewOffset, max(0, overviewHeight - bounds.height))
    }

    private func coordinateRange(_ coordinates: [CGFloat]) -> ClosedRange<CGFloat> {
        (coordinates.min() ?? 0)...(coordinates.max() ?? 0)
    }

    /// Expand the least-used end of the alphabet first. Adding a 23rd card
    /// should not suddenly turn the first note's "a" into "aa".
    private func jumpKeys(_ count: Int) -> [String] {
        let letters = Array("asdfgqwertyuiopzxcvbnm")
        let radix = letters.count
        if count <= radix { return letters.prefix(count).map(String.init) }

        var depth = 1
        var capacity = radix
        while capacity < count {
            depth += 1
            capacity *= radix
        }
        let shortCount = (capacity - count) / (radix - 1)
        func prefix(_ index: Int) -> String {
            var value = index
            var code = ""
            for _ in 0..<(depth - 1) {
                code.insert(letters[value % radix], at: code.startIndex)
                value /= radix
            }
            return code
        }
        return (0..<count).map { index in
            if index < shortCount { return prefix(index) }
            let offset = index - shortCount
            return prefix(shortCount + offset / radix) + String(letters[offset % radix])
        }
    }

    func moveOverviewSelection(_ direction: String) {
        guard overview, let current = overviewSelectionID else { return }
        overviewPrefix = ""
        guard let next = state.neighbor(of: current, direction: direction, in: overviewFrames) else { return }
        overviewSelectionID = next
        revealOverviewSelection()
        displaySheets()
    }

    private func revealOverviewSelection() {
        guard let id = overviewSelectionID, let frame = overviewFrames[id] else { return }
        if frame.minY < overviewOffset || frame.height >= bounds.height {
            overviewOffset = frame.minY
        } else if frame.maxY > overviewOffset + bounds.height {
            overviewOffset = frame.maxY - bounds.height
        }
        overviewOffset = min(max(0, overviewOffset), max(0, overviewHeight - bounds.height))
    }

    // Use the current layout's displayed letter when it produces a Latin key.
    // A non-Latin input source can still address the printed hints by position.
    private static let latinKeyPositions: [UInt16: String] = [
        0:"a", 1:"s", 2:"d", 3:"f", 4:"h", 5:"g", 6:"z", 7:"x", 8:"c", 9:"v",
        11:"b", 12:"q", 13:"w", 14:"e", 15:"r", 16:"y", 17:"t", 31:"o", 32:"u",
        34:"i", 35:"p", 37:"l", 38:"j", 40:"k", 45:"n", 46:"m"
    ]

    private static func overviewLetter(_ event: NSEvent) -> String? {
        if let letter = event.charactersIgnoringModifiers?.lowercased(),
           letter.utf8.count == 1, let byte = letter.utf8.first {
            return (97...122).contains(byte) ? letter : nil
        }
        return latinKeyPositions[event.keyCode]
    }

    static func isOverviewDirection(_ event: NSEvent) -> Bool {
        guard let key = overviewLetter(event) else { return false }
        return ["h", "j", "k", "l"].contains(key)
    }

    @discardableResult
    func handleOverviewKey(_ event: NSEvent, allowingCommand: Bool) -> Bool {
        guard overview, event.type == .keyDown else { return false }
        let modifiers = event.modifierFlags.intersection([.command, .control, .option])
        guard modifiers.isEmpty || (allowingCommand && modifiers == .command) else { return false }

        if modifiers.isEmpty {
            switch event.keyCode {
            case 53:
                onOverviewExit?()
                return true
            case 36, 76:
                if !event.isARepeat, let selected = overviewSelectionID { onFocus?(selected) }
                return true
            default: break
            }
        }
        guard let key = Self.overviewLetter(event) else { return false }
        if Self.isOverviewDirection(event) {
            guard modifiers.isEmpty else { return false }
            moveOverviewSelection(key)
            return true
        }

        if event.isARepeat { return true }
        let prefix = overviewPrefix + key
        if let selection = overviewKeys.first(where: { $0.value == prefix }) {
            overviewPrefix = ""
            onFocus?(selection.key)
            return true
        }
        if overviewKeys.values.contains(where: { $0.hasPrefix(prefix) }) {
            overviewPrefix = prefix
            return true
        }
        // Unrelated Command shortcuts retain the standard menu behavior.
        if modifiers.contains(.command) { return false }
        overviewPrefix = ""
        NSSound.beep()
        return true
    }

    override func keyDown(with event: NSEvent) {
        if !handleOverviewKey(event, allowingCommand: false) { super.keyDown(with: event) }
    }

    override func scrollWheel(with event: NSEvent) {
        guard !isAdjustingTextSize else { return }
        let unit: CGFloat = event.hasPreciseScrollingDeltas ? 1 : 19
        var dx = -event.scrollingDeltaX * unit
        var dy = -event.scrollingDeltaY * unit
        if event.modifierFlags.contains(.shift) && abs(dx) < 0.01 { swap(&dx, &dy) }
        if overview {
            overviewOffset = max(0, min(max(0, overviewHeight - bounds.height), overviewOffset + dy))
            displaySheets()
        } else {
            pan(to: CGPoint(x: viewport.x + dx / state.zoom, y: viewport.y + dy / state.zoom))
        }
    }

    override func mouseDown(with event: NSEvent) {
        let local = convert(event.locationInWindow, from: nil)
        if event.clickCount == 2, !overview, !maximized {
            dragAnchor = nil
            onCreate?(worldPoint(at: local))
            return
        }
        dragAnchor = local
        initialViewport = viewport
    }

    override func mouseDragged(with event: NSEvent) {
        guard !overview, !isAdjustingTextSize, let anchor = dragAnchor else { return }
        let now = convert(event.locationInWindow, from: nil)
        pan(to: CGPoint(x: initialViewport.x - (now.x - anchor.x) / state.zoom,
                        y: initialViewport.y - (now.y - anchor.y) / state.zoom))
    }

    override func mouseUp(with event: NSEvent) { dragAnchor = nil }

    override func draw(_ dirtyRect: NSRect) {
        (isAdjustingTextSize ? DeskInk.paper : DeskInk.desk).setFill()
        dirtyRect.fill()
        if !overview && !maximized {
            // Thin out the grid when zooming out so the number of dots is bounded by the window.
            var step = state.zoom * 24
            while step < 17 { step *= 2 }
            let origin = screenRect(for: .zero).origin
            let x0 = origin.x + floor((dirtyRect.minX - origin.x) / step) * step
            let y0 = origin.y + floor((dirtyRect.minY - origin.y) / step) * step
            DeskInk.quiet.withAlphaComponent(0.19).setFill()
            var dots: [CGRect] = []
            for x in stride(from: x0, through: dirtyRect.maxX, by: step) {
                for y in stride(from: y0, through: dirtyRect.maxY, by: step) {
                    dots.append(CGRect(x: x.rounded(), y: y.rounded(), width: 1.25, height: 1.25))
                }
            }
            NSGraphicsContext.current?.cgContext.fill(dots)
        }
        if let (start, end, horizontal) = connector {
            let path = NSBezierPath()
            let dx = end.x - start.x, dy = end.y - start.y
            let bendX: CGFloat = horizontal ? dx * 0.5 : 0
            let bendY: CGFloat = horizontal ? 0 : dy * 0.5
            path.move(to: start)
            path.curve(to: end, controlPoint1: CGPoint(x: start.x + bendX, y: start.y + bendY),
                       controlPoint2: CGPoint(x: end.x - bendX, y: end.y - bendY))
            path.lineWidth = 1
            DeskInk.accent.withAlphaComponent(0.65).setStroke()
            path.stroke()
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }
}
