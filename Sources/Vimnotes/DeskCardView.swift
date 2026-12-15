import AppKit

enum DeskNoteAction {
    case close, rename, trash, toggleTitle, chooseCover, removeCover, toggleTask, source
}

enum DeskInk {
    private static func color(_ light: Int, _ dark: Int) -> NSColor {
        func rgb(_ value: Int) -> NSColor {
            NSColor(srgbRed: CGFloat((value >> 16) & 255) / 255,
                    green: CGFloat((value >> 8) & 255) / 255,
                    blue: CGFloat(value & 255) / 255, alpha: 1)
        }
        let day = rgb(light)
        let night = rgb(dark)
        return NSColor(name: nil) { appearance in
            appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? night : day
        }
    }

    static let desk = color(0xF3F1EB, 0x0D0F12)
    static let paper = color(0xFFFEFA, 0x171A1E)
    static let restingPaper = color(0xF9F8F3, 0x13161A)
    static let ink = color(0x262A31, 0xF0F0ED)
    static let passage = color(0x424750, 0xDADEDF)
    static let quiet = color(0x626B75, 0xA1A7AF)
    static let line = color(0xD6D8D7, 0x303338)
    static let focusLine = color(0x9CAFBD, 0x6D5E41)
    static let accent = color(0x3C5D80, 0xFFC078)
    static let actionFill = color(0x3C5D80, 0x785A2D)
    static let tint = color(0xE8EDF3, 0x302820)
    static let completed = color(0x306955, 0x8EB6A4)
    static let cool = color(0x436780, 0x91B6CE)
    static let keyInk = color(0xFFFFFF, 0x251F15)
}

func drawSymbol(_ name: String, in rect: CGRect, color: NSColor) {
    guard let image = NSImage(systemSymbolName: name, accessibilityDescription: nil)?
        .withSymbolConfiguration(.init(paletteColors: [color])) else { return }
    let scale = min(rect.width / image.size.width, rect.height / image.size.height)
    let size = CGSize(width: image.size.width * scale, height: image.size.height * scale)
    image.draw(in: CGRect(x: rect.midX - size.width / 2, y: rect.midY - size.height / 2,
                          width: size.width, height: size.height), from: .zero,
               operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
}

func pageTypeface(_ size: CGFloat) -> NSFont {
    let regular = NSFont.systemFont(ofSize: size, weight: .medium)
    return regular.fontDescriptor.withDesign(.serif).flatMap { NSFont(descriptor: $0, size: size) } ?? regular
}

func drawLabel(_ string: String, in rect: CGRect, font: NSFont, color: NSColor,
                       alignment: NSTextAlignment = .left) {
    let style = NSMutableParagraphStyle()
    style.lineBreakMode = .byTruncatingTail
    style.alignment = alignment
    (string as NSString).draw(in: rect, withAttributes: [.font: font, .foregroundColor: color, .paragraphStyle: style])
}

/// The active sheet hosts the Neovim grid. Neighboring sheets draw bounded snapshots
/// of the same buffers. Their contents can remain legible without extra editor instances.
final class DeskCardView: NSView {
    private static let snapshotHeadingFont = NSFontManager.shared.convert(EditorGrid.textFont, toHaveTrait: .boldFontMask)

    let id: String
    private(set) var card: DeskCard
    private var hasConfiguration = false
    private var photo: NSImage?
    private var photoLoad: Task<Void, Never>?
    private var coverHeight: CGFloat { expanded || shortcut != nil || card.coverInset == 0 ? 0 : card.coverInset + 44 }
    private var task: MarkdownTask? {
        guard shortcut == nil, card.snapshot.topline == 1, card.snapshot.totalLines == 1,
              let line = card.snapshot.lines.first else { return nil }
        return MarkdownTask(line)
    }
    private let taskButton = NSButton()
    private let sourceButton = NSButton()
    private let sourceBand = SourceHighlight()
    var onHover: ((Bool) -> Void)?
    var sourceCenter: CGPoint? {
        guard !sourceBand.isHidden else { return nil }
        return CGPoint(x: bounds.maxX, y: sourceBand.frame.midY)
    }

    func highlight(_ source: JotSource?) {
        guard let source, shortcut == nil, !expanded, !source.quote.isEmpty else {
            sourceBand.isHidden = true
            return
        }
        let rows = card.snapshot.screenLines ?? card.snapshot.lines
        let expected = source.row - card.snapshot.topline
        let row = rows.indices.contains(expected) && rows[expected] == source.quote ? expected :
            rows.firstIndex(where: { !$0.isEmpty && source.quote.hasPrefix($0) })
        guard let row, CGFloat(row + 1) * cellSize.height <= editorFrame.height + 1 else {
            sourceBand.isHidden = true
            return
        }
        sourceBand.frame = CGRect(x: 0, y: editorFrame.minY + CGFloat(row) * cellSize.height,
                                  width: bounds.width, height: cellSize.height)
        sourceBand.isHidden = false
    }
    private var active = false
    private var expanded = false
    private let placeholder = EmptyNoteHint()
    private let actionsButton = NSButton()
    private var hoverArea: NSTrackingArea?
    private var hovering = false
    private var compact: Bool { card.isCompact && !expanded && shortcut == nil }
    private var shortcut: String?
    private var editingFont = NSFont.monospacedSystemFont(ofSize: 14, weight: .regular)
    private var cellSize = CGSize(width: 9, height: 21)
    var spatialKey: String? {
        didSet { if oldValue != spatialKey { needsDisplay = true; updateButton() } }
    }
    var onSelect: (() -> Void)?
    var onNoteAction: ((DeskNoteAction) -> Void)?
    var onDragEnd: ((CGPoint) -> Void)?
    var onResize: ((CGFloat, Bool) -> Void)?
    private var resizing: (x: CGFloat, width: CGFloat, scale: CGFloat)?
    private var dragStart: CGPoint?
    private var initialOrigin = CGPoint.zero
    private var moved = false
    var isBeingDragged: Bool { dragStart != nil && moved }

    override var isFlipped: Bool { true }

    init(card: DeskCard) {
        self.card = card
        id = card.id
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = 6
        layer?.cornerCurve = .continuous
        layer?.masksToBounds = false
        setAccessibilityElement(true)
        addSubview(placeholder)
        placeholder.isHidden = true
        actionsButton.image = NSImage(systemSymbolName: "ellipsis", accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 14, weight: .medium))
        actionsButton.imagePosition = .imageOnly
        actionsButton.isBordered = false
        actionsButton.contentTintColor = DeskInk.quiet
        actionsButton.target = self
        actionsButton.action = #selector(showNoteMenu)
        actionsButton.setAccessibilityRole(.menuButton)
        addSubview(actionsButton)
        taskButton.isBordered = false
        taskButton.imagePosition = .imageOnly
        taskButton.target = self
        taskButton.action = #selector(toggleTask)
        taskButton.setAccessibilityRole(.checkBox)
        taskButton.isHidden = true
        addSubview(taskButton)
        sourceButton.image = NSImage(systemSymbolName: "arrow.turn.up.left", accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 12, weight: .medium))
        sourceButton.imagePosition = .imageOnly
        sourceButton.isBordered = false
        sourceButton.contentTintColor = DeskInk.accent
        sourceButton.target = self
        sourceButton.action = #selector(follow)
        sourceButton.isHidden = true
        addSubview(sourceButton)
        sourceBand.isHidden = true
        addSubview(sourceBand)
        refreshAppearance()
    }

    required init?(coder: NSCoder) { nil }

    func configure(card: DeskCard, active: Bool, shortcut: String?, font: NSFont, cellSize: CGSize, expanded: Bool = false) {
        let changed = !hasConfiguration || self.card != card || self.active != active || self.shortcut != shortcut || self.cellSize != cellSize || self.expanded != expanded
        guard changed else { return }
        let coverChanged = !hasConfiguration || self.card.cover != card.cover
        hasConfiguration = true
        let focusChanged = self.active != active || self.expanded != expanded ||
            self.shortcut != shortcut || self.card.isCompact != card.isCompact
        let needsInk = coverChanged || focusChanged || self.shortcut != shortcut || !active || shortcut != nil ||
            self.card.snapshot.path != card.snapshot.path || self.card.snapshot.modified != card.snapshot.modified
        self.card = card
        self.active = active
        if self.expanded != expanded {
            self.expanded = expanded
            dragStart = nil
            moved = false
            needsLayout = true
            window?.invalidateCursorRects(for: self)
        }
        self.shortcut = shortcut
        if coverChanged {
            photoLoad?.cancel()
            photo = nil
            needsLayout = true
            if let key = card.cover {
                photoLoad = Task { [weak self] in
                    let image = await PageCover.image(for: key)
                    guard let self, !Task.isCancelled, self.card.cover == key else { return }
                    self.photo = image
                    self.needsDisplay = true
                    self.updateButton()
                }
            }
        }
        self.editingFont = font
        if self.cellSize != cellSize { needsLayout = true }
        self.cellSize = cellSize
        placeholder.font = font
        if focusChanged {
            refreshAppearance()
            needsLayout = true
            window?.invalidateCursorRects(for: self)
        }
        if needsInk { needsDisplay = true }
        let empty = card.snapshot.path.isEmpty && card.snapshot.totalLines == 1 &&
            card.snapshot.lines.allSatisfy(\.isEmpty)
        let editing = card.snapshot.mode.hasPrefix("i")
        placeholder.text = editing ? "Jot something down…" : "Press i to add a note…"
        placeholder.isHidden = !active || shortcut != nil || !empty
        let name = card.snapshot.title.isEmpty ? filename : card.snapshot.title
        setAccessibilityLabel(shortcut.map { "\(name), jump key \($0)" } ?? name)
        setAccessibilityRole(shortcut == nil ? .group : .button)
        updateButton()
        taskButton.isHidden = task == nil || !compact
        if let task {
            taskButton.image = NSImage(systemSymbolName: task.done ? "checkmark.square.fill" : "square", accessibilityDescription: nil)?
                .withSymbolConfiguration(.init(pointSize: 13, weight: .medium))
            taskButton.contentTintColor = task.done ? DeskInk.completed : DeskInk.accent
            taskButton.toolTip = task.done ? "Reopen task" : "Complete task"
            taskButton.setAccessibilityLabel(task.body)
            taskButton.setAccessibilityValue(task.done ? 1 : 0)
        }
        actionsButton.toolTip = "Close, rename, or move this note to the Trash"
        actionsButton.setAccessibilityLabel("Actions for " + filename)
        toolTip = card.snapshot.path.isEmpty ? nil : card.snapshot.path
    }

    @objc private func follow() { onNoteAction?(.source) }

    private func updateButton() {
        sourceButton.isHidden = shortcut != nil || (!hovering && !active) || card.source == nil || spatialKey != nil
        if let source = card.source {
            sourceButton.toolTip = "Jump to " + source.label + "   ⌥↩"
            sourceButton.setAccessibilityLabel("Jump to " + source.label)
        }
        actionsButton.isHidden = shortcut != nil || spatialKey != nil || (!active && !hovering)
        actionsButton.contentTintColor = photo != nil && coverHeight > 0 ? .white : hovering ? DeskInk.ink : DeskInk.quiet
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let hoverArea { removeTrackingArea(hoverArea) }
        let area = NSTrackingArea(rect: .zero, options: [.inVisibleRect, .activeInKeyWindow, .mouseEnteredAndExited],
                                  owner: self, userInfo: nil)
        addTrackingArea(area)
        hoverArea = area
    }

    override func mouseEntered(with event: NSEvent) {
        hovering = true
        updateButton()
        needsDisplay = true
        if card.source != nil { onHover?(true) }
    }

    override func mouseExited(with event: NSEvent) {
        hovering = false
        updateButton()
        needsDisplay = true
        onHover?(false)
    }

    private var filename: String {
        let path = card.snapshot.path
        return path.isEmpty ? "Untitled" : (path as NSString).lastPathComponent
    }

    static let horizontalTextInset: CGFloat = 24
    static let jotPadding: CGFloat = 56
    private static let jotInset: CGFloat = 26

    var editorFrame: CGRect { textFrame(expanded: expanded, jot: card.isCompact, cover: card.coverInset) }

    private func textFrame(expanded: Bool, jot: Bool, cover: CGFloat) -> CGRect {
        if jot && !expanded {
            return CGRect(x: Self.jotInset, y: 10, width: max(1, bounds.width - Self.jotPadding),
                          height: max(1, bounds.height - 14))
        }
        let width = max(1, bounds.width - 2 * Self.horizontalTextInset)
        let top: CGFloat = expanded ? 65 : 55 + cover
        return CGRect(x: floor((bounds.width - width) / 2), y: top, width: width,
                      height: max(1, bounds.height - top - 20))
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        refreshAppearance()
    }

    private func refreshAppearance() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            let resting = DeskInk.restingPaper
            layer?.backgroundColor = (active || expanded ? DeskInk.paper : resting).cgColor
            layer?.cornerRadius = expanded ? 0 : compact ? 9 : 12
            layer?.masksToBounds = true
            layer?.borderColor = (active ? DeskInk.focusLine : DeskInk.line).cgColor
            layer?.borderWidth = expanded ? 0 : active ? 1.2 : 0.75
        }
        needsDisplay = true
    }

    func install(_ editor: EditorGrid, expanded: Bool, textSize: CGFloat, jot: Bool = false, cover: CGFloat = 0) {
        if editor.superview !== self { addSubview(editor, positioned: .below, relativeTo: placeholder) }
        editor.configure(frame: textFrame(expanded: expanded, jot: jot, cover: cover), textSize: textSize)
    }

    override func layout() {
        super.layout()
        sourceButton.frame = compact
            ? CGRect(x: bounds.width - 30, y: 30, width: 23, height: 23)
            : CGRect(x: editorFrame.maxX - 55, y: 18, width: 24, height: 23)
        taskButton.frame = CGRect(x: 3, y: active ? 9 : 16, width: 23, height: 24)
        actionsButton.frame = compact
            ? CGRect(x: bounds.width - 30, y: 4, width: 23, height: 26)
            : CGRect(x: editorFrame.maxX - 24, y: 16, width: 32, height: 27)
        let top = floor((cellSize.height - editingFont.ascender + editingFont.descender) / 2)
        placeholder.frame = CGRect(x: editorFrame.minX + cellSize.width + 3, y: editorFrame.minY + top,
                                   width: max(0, editorFrame.width - cellSize.width - 3), height: cellSize.height)
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        if let shortcut {
            drawOverview(shortcut)
            return
        }
        if let key = spatialKey {
            let box = CGRect(x: bounds.maxX - (compact ? 27 : 46), y: compact ? 9 : 17, width: 22, height: 22)
            DeskInk.accent.setFill()
            NSBezierPath(roundedRect: box, xRadius: 4, yRadius: 4).fill()
            drawLabel(key, in: box.insetBy(dx: 1, dy: 2), font: .monospacedSystemFont(ofSize: 13, weight: .bold),
                      color: DeskInk.keyInk, alignment: .center)
        }
        if hovering && !expanded {
            DeskInk.quiet.withAlphaComponent(0.6).setFill()
            NSBezierPath(roundedRect: CGRect(x: bounds.maxX - 5, y: bounds.midY - 9, width: 2, height: 18),
                         xRadius: 1, yRadius: 1).fill()
        }
        if compact {
            drawJot()
            return
        }
        drawFileHeader()
        if !active { drawViewport() }
    }

    private func drawFileHeader() {
        let name = (filename as NSString).deletingPathExtension.replacingOccurrences(of: "-", with: " ")
        let title = card.snapshot.path.isEmpty ? "Untitled" : name.prefix(1).uppercased() + name.dropFirst()
        let hasPhoto = photo != nil && coverHeight > 0
        if hasPhoto, let photo {
            PageCover.draw(photo, in: CGRect(x: 0, y: 0, width: bounds.width, height: coverHeight))
            if !actionsButton.isHidden {
                NSColor.black.withAlphaComponent(0.45).setFill()
                NSBezierPath(roundedRect: actionsButton.frame, xRadius: 8, yRadius: 8).fill()
            }
        }
        let size: CGFloat = hasPhoto ? 30 : expanded ? 24 : 21
        let titleRect = CGRect(x: editorFrame.minX, y: coverHeight > 0 ? coverHeight - 53 : 14,
                               width: max(1, editorFrame.width - (card.source == nil ? 40 : 68)), height: 44)
        let color = hasPhoto ? NSColor.white : active ? DeskInk.ink : DeskInk.passage
        drawLabel(title, in: titleRect, font: pageTypeface(size), color: color)
        if active && !expanded && !hasPhoto {
            DeskInk.accent.setFill()
            NSBezierPath(roundedRect: CGRect(x: 0, y: titleRect.minY + 6, width: 2.5, height: 20),
                         xRadius: 1, yRadius: 1).fill()
        }
        if card.snapshot.modified {
            DeskInk.accent.setFill()
            NSBezierPath(ovalIn: CGRect(x: editorFrame.maxX - 36, y: 27, width: 5, height: 5)).fill()
        }
    }

    private func drawJot() {
        let snapshot = card.snapshot
        let marked = snapshot.featuredPassage
        let check = task
        let text = check?.body ?? marked?.text ?? snapshot.lines.joined(separator: "\n")
        let font = NSFont.systemFont(ofSize: 14.5, weight: .regular)
        let single = !active && !text.contains("\n") && (text as NSString).size(withAttributes: [.font: font]).width <= editorFrame.width
        let top: CGFloat = single ? 17 : 10
        if check == nil {
            if active || marked != nil {
                drawSymbol(marked == nil ? "circle.fill" : "bookmark.fill",
                           in: CGRect(x: 7, y: top + 5, width: 12, height: 12), color: DeskInk.accent)
            } else {
                DeskInk.cool.setFill()
                NSBezierPath(ovalIn: CGRect(x: 11, y: top + 8, width: 6, height: 6)).fill()
            }
        }
        guard !active else { return }
        let view = CGRect(x: Self.jotInset, y: top, width: editorFrame.width, height: editorFrame.height)
        let style = NSMutableParagraphStyle()
        style.minimumLineHeight = 20
        style.maximumLineHeight = 20
        style.lineBreakMode = .byWordWrapping
        let done = check?.done == true
        var attrs: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: done ? DeskInk.quiet : DeskInk.ink,
            .paragraphStyle: style
        ]
        if done { attrs[.strikethroughStyle] = NSUnderlineStyle.single.rawValue }
        let body = text.isEmpty ? "Untitled" : text
        (body as NSString).draw(with: view, options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine], attributes: attrs)
    }

    @objc private func toggleTask() { onNoteAction?(.toggleTask) }

    private func drawViewport() {
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        NSBezierPath(rect: editorFrame).addClip()
        let snapshot = card.snapshot
        let attributes: [NSAttributedString.Key: Any] = [.font: editingFont, .foregroundColor: DeskInk.passage, .ligature: 0]
        let columns = max(1, Int(editorFrame.width / cellSize.width))
        var y = editorFrame.minY + floor((cellSize.height - editingFont.ascender + editingFont.descender) / 2)
        if let screenLines = snapshot.screenLines {
            let heading = "# " + snapshot.title
            var headingAttributes = attributes
            headingAttributes[.font] = Self.snapshotHeadingFont
            headingAttributes[.foregroundColor] = DeskInk.ink
            for line in screenLines {
                (line as NSString).draw(at: CGPoint(x: editorFrame.minX, y: y),
                                        withAttributes: line == heading ? headingAttributes : attributes)
                y += cellSize.height
                if y >= editorFrame.maxY { break }
            }
            return
        }
        // Desks saved by earlier builds retain logical lines only.
        for (index, line) in snapshot.lines.enumerated() {
            var hidden = index == 0 ? max(snapshot.leftcol, snapshot.view["skipcol"] ?? 0) : snapshot.leftcol
            var segment = ""
            var occupied = 0
            var logicalColumn = 0
            func drawSegment() {
                (segment as NSString).draw(at: CGPoint(x: editorFrame.minX, y: y), withAttributes: attributes)
                segment = ""
                occupied = 0
                y += cellSize.height
            }
            for character in line {
                let text: String
                let width: Int
                if character == "\t" {
                    width = 8 - logicalColumn % 8
                    text = String(repeating: " ", count: width)
                } else {
                    text = String(character)
                    width = character.isASCII ? 1 : max(1, min(2, Int(((text as NSString).size(withAttributes: attributes).width / cellSize.width).rounded())))
                }
                logicalColumn += width
                if hidden > 0 { hidden -= width; continue }
                if occupied > 0 && occupied + width > columns {
                    if snapshot.leftcol > 0 { break }
                    drawSegment()
                    if y >= editorFrame.maxY { return }
                }
                segment += text
                occupied += width
            }
            drawSegment()
            if y >= editorFrame.maxY { break }
        }
    }

    private func drawOverview(_ shortcut: String) {
        let pad: CGFloat = 17
        let banner = !card.isCompact && photo != nil && bounds.height >= 168
        if banner, let photo {
            PageCover.draw(photo, in: NSRect(x: 0, y: 0, width: bounds.width, height: 84))
        }
        let keyWidth = max(27, CGFloat(shortcut.count) * 10 + 13)
        let keyBox = CGRect(x: pad, y: card.isCompact ? 16 : banner ? 41 : 18, width: keyWidth, height: 25)
        let cap = NSBezierPath(roundedRect: keyBox, xRadius: 5, yRadius: 5)
        (active ? DeskInk.accent : DeskInk.tint).setFill()
        cap.fill()
        drawLabel(shortcut, in: keyBox.insetBy(dx: 1, dy: 2.5),
                  font: .monospacedSystemFont(ofSize: 14, weight: .semibold),
                  color: active ? DeskInk.keyInk : DeskInk.accent, alignment: .center)
        let snapshot = card.snapshot
        let mark = snapshot.featuredPassage
        let width = bounds.width - keyBox.maxX - pad - 13
        let name = (filename as NSString).deletingPathExtension.replacingOccurrences(of: "-", with: " ")
        if !card.isCompact {
            drawLabel(name, in: CGRect(x: keyBox.maxX + 13, y: banner ? 38 : 15, width: width, height: 30),
                      font: pageTypeface(20), color: banner ? .white : DeskInk.ink)
        }
        let left = card.isCompact ? keyBox.maxX + 13 : pad
        let y: CGFloat = card.isCompact ? 15 : banner ? 99 : 59
        var rect = CGRect(x: left, y: y, width: bounds.width - pad - left, height: bounds.height - y - 10)
        let body: String
        if let mark {
            drawLabel("`\(mark.mark)", in: CGRect(x: left, y: y + 2, width: 22, height: 19),
                      font: .monospacedSystemFont(ofSize: 13, weight: .medium), color: DeskInk.accent)
            rect.origin.x += 25
            rect.size.width -= 25
            body = mark.text
        } else if card.isCompact {
            let text = snapshot.lines.joined(separator: " ")
            if let task = MarkdownTask(text) { body = (task.done ? "☑ " : "☐ ") + task.body }
            else { body = text }
        } else {
            body = snapshot.excerpt.filter { !$0.isEmpty }.joined(separator: "\n")
        }
        let font = card.isCompact ? NSFont.systemFont(ofSize: 15) : NSFont.monospacedSystemFont(ofSize: 13.5, weight: .regular)
        let style = NSMutableParagraphStyle()
        style.minimumLineHeight = 20
        style.lineBreakMode = .byWordWrapping
        ((body.isEmpty ? snapshot.title : body) as NSString).draw(with: rect,
            options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine],
            attributes: [.font: font, .foregroundColor: active ? DeskInk.ink : DeskInk.passage, .paragraphStyle: style])
    }

    override func accessibilityHelp() -> String? {
        if shortcut != nil, let passage = card.snapshot.featuredPassage {
            return "Jump to mark \(passage.mark), \(passage.text)"
        }
        return super.accessibilityHelp()
    }

    override func resetCursorRects() {
        super.resetCursorRects()
        if shortcut != nil || !active { addCursorRect(bounds, cursor: .pointingHand) }
        if shortcut == nil && !expanded {
            if compact { addCursorRect(CGRect(x: 0, y: 0, width: bounds.width - 30, height: 10), cursor: .openHand) }
            let handle = compact ? CGRect(x: 0, y: 0, width: 24, height: bounds.height)
                : CGRect(x: 0, y: 0, width: max(0, bounds.width - 44), height: 48)
            addCursorRect(handle, cursor: .openHand)
            addCursorRect(CGRect(x: bounds.maxX - 9, y: 0, width: 9, height: bounds.height), cursor: .resizeLeftRight)
        }
    }

    override func menu(for event: NSEvent) -> NSMenu? { noteMenu() }

    @objc private func showNoteMenu() {
        noteMenu().popUp(positioning: nil, at: CGPoint(x: actionsButton.frame.minX, y: actionsButton.frame.maxY), in: self)
    }

    private func noteMenu() -> NSMenu {
        let menu = NSMenu(title: "Actions for " + filename)
        menu.autoenablesItems = false
        func item(_ title: String, _ action: DeskNoteAction, symbol: String) -> NSMenuItem {
            let row = NSMenuItem(title: title, action: #selector(performNoteAction(_:)), keyEquivalent: "")
            row.target = self
            row.representedObject = action
            row.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
            return row
        }
        let close = item("Close Note", .close, symbol: "xmark")
        close.toolTip = "Close this view and keep the file in your workspace"
        if let source = card.source {
            menu.addItem(item("Jump to " + source.label, .source, symbol: "arrow.turn.up.left"))
        }
        if let task { menu.addItem(item(task.done ? "Reopen Task" : "Complete Task", .toggleTask, symbol: "checkmark.square")) }
        if card.cover == nil {
            menu.addItem(item(card.isCompact ? "Show Title" : "Hide Title", .toggleTitle, symbol: "textformat"))
        }
        menu.addItem(item(card.cover == nil ? "Add Cover…" : "Change Cover…", .chooseCover, symbol: "photo"))
        if card.cover != nil { menu.addItem(item("Remove Cover", .removeCover, symbol: "photo.badge.minus")) }
        menu.addItem(.separator())
        menu.addItem(close)
        menu.addItem(.separator())
        menu.addItem(item("Rename File…", .rename, symbol: "pencil"))
        let trash = item("Move File to Trash…", .trash, symbol: "trash")
        trash.isEnabled = !card.snapshot.path.isEmpty || card.snapshot.modified
        menu.addItem(trash)
        return menu
    }

    @objc private func performNoteAction(_ sender: NSMenuItem) {
        if let action = sender.representedObject as? DeskNoteAction { onNoteAction?(action) }
    }

    override func mouseDown(with event: NSEvent) {
        let local = convert(event.locationInWindow, from: nil)
        moved = false
        if !expanded, shortcut == nil, local.x >= bounds.maxX - 9 {
            resizing = (event.locationInWindow.x, bounds.width, frame.width / max(1, bounds.width))
            dragStart = nil
            return
        }
        let handle = compact ? !active || local.x < Self.jotInset || local.y < 10 || local.y >= editorFrame.maxY : local.y <= max(48, coverHeight)
        dragStart = !expanded && shortcut == nil && handle ? superview?.convert(event.locationInWindow, from: nil) : nil
        initialOrigin = frame.origin
    }

    override func mouseDragged(with event: NSEvent) {
        if let resizing {
            onResize?(resizing.width + (event.locationInWindow.x - resizing.x) / resizing.scale, false)
            return
        }
        guard let dragStart, let parent = superview else { return }
        let now = parent.convert(event.locationInWindow, from: nil)
        let dx = now.x - dragStart.x
        let dy = now.y - dragStart.y
        guard moved || hypot(dx, dy) >= 3 else { return }
        moved = true
        NSCursor.closedHand.set()
        setFrameOrigin(CGPoint(x: initialOrigin.x + dx, y: initialOrigin.y + dy))
    }

    override func mouseUp(with event: NSEvent) {
        if let start = resizing {
            resizing = nil
            onResize?(start.width + (event.locationInWindow.x - start.x) / start.scale, true)
            window?.invalidateCursorRects(for: self)
            return
        }
        let didMove = moved
        dragStart = nil
        moved = false
        if didMove {
            onDragEnd?(frame.origin)
            window?.invalidateCursorRects(for: self)
        } else {
            onSelect?()
        }
    }

    override func accessibilityPerformPress() -> Bool {
        onSelect?()
        return true
    }
}


private final class SourceHighlight: NSView {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func draw(_ dirtyRect: NSRect) {
        DeskInk.accent.withAlphaComponent(0.10).setFill()
        bounds.fill()
        DeskInk.accent.setFill()
        CGRect(x: bounds.maxX - 2, y: 0, width: 2, height: bounds.height).fill()
    }
}

/// Ghost text never receives a click or appears in the file.
private final class EmptyNoteHint: NSView {
    var font = EditorGrid.textFont {
        didSet { if font != oldValue { needsDisplay = true } }
    }
    var text = "Jot something down…" {
        didSet { if text != oldValue { needsDisplay = true } }
    }
    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override func draw(_ dirtyRect: NSRect) {
        drawLabel(text, in: bounds, font: font,
                  color: DeskInk.quiet.withAlphaComponent(0.75))
    }
}
