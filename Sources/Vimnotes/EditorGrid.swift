import AppKit
import CoreText

/// A single Neovim line grid. The backing store is cells, including explicit wide-glyph
/// continuations. Buffer positions and byte columns belong to Neovim, never to this view.
@MainActor
final class EditorGrid: NSView, @preconcurrency NSTextInputClient, NSMenuItemValidation {
    var onInput: ((String) -> Void)?
    var onPaste: ((String) -> Void)?
    var onResize: ((Int, Int) -> Void)? {
        didSet { reportSize(force: true) }
    }
    /// button, action, modifiers, row, column. The RPC caller supplies grid 0.
    var onMouse: ((String, String, String, Int, Int) -> Void)?
    var onPointerFocus: (() -> Void)?
    var onKeyboardCursor: ((CGRect) -> Void)?
    var cursorRect: CGRect? {
        guard grid.indices.contains(cursor.row), (0..<columns).contains(cursor.column) else { return nil }
        return rect(row: cursor.row, start: cursor.column, end: cursor.column + 1)
    }
    var afterDraw: (() -> Void)?

    private struct Cell {
        var text = " "
        var style = 0
    }

    private struct Appearance {
        var ink: NSColor?
        var paper: NSColor?
        var special: NSColor?
        var reverse = false
        var bold = false
        var italic = false
        var underline = false
        var strike = false
        var curl = false

        init(_ attrs: [String: Any] = [:]) {
            ink = gridColor(attrs["foreground"])
            paper = gridColor(attrs["background"])
            special = gridColor(attrs["special"])
            reverse = attrs["reverse"] as? Bool == true || attrs["standout"] as? Bool == true
            bold = attrs["bold"] as? Bool == true
            italic = attrs["italic"] as? Bool == true
            underline = ["underline", "underdouble", "underdotted", "underdashed"].contains { attrs[$0] as? Bool == true }
            curl = attrs["undercurl"] as? Bool == true
            strike = attrs["strikethrough"] as? Bool == true
        }
    }

    static let textFont = NSFont.monospacedSystemFont(ofSize: 14, weight: .regular)
    private var fonts = faces(for: textFont)
    var activeFont: NSFont { fonts[0] }
    static let baseCellSize = metrics(for: textFont)
    private(set) var cellSize = baseCellSize

    private static func faces(for font: NSFont) -> [NSFont] {
        let manager = NSFontManager.shared
        let bold = manager.convert(font, toHaveTrait: .boldFontMask)
        return [font, bold, manager.convert(font, toHaveTrait: .italicFontMask),
                manager.convert(bold, toHaveTrait: .italicFontMask)]
    }

    private static func metrics(for font: NSFont) -> NSSize {
        NSSize(width: ("M" as NSString).size(withAttributes: [.font: font]).width,
               height: font.pointSize * 1.5)
    }

    func setTextSize(_ points: CGFloat) {
        configure(frame: frame, textSize: points)
    }

    /// Set both dimensions before reporting them to Neovim. An intermediate small
    /// grid can scroll the cursor while switching out of a full-window note.
    func configure(frame newFrame: CGRect, textSize points: CGFloat) {
        let changesFont = points.isFinite && points > 0 && activeFont.pointSize != points
        if changesFont {
            let font = NSFont.monospacedSystemFont(ofSize: points, weight: .regular)
            fonts = Self.faces(for: font)
            cellSize = Self.metrics(for: font)
            needsDisplay = true
        }
        if frame != newFrame { frame = newFrame }
        if changesFont {
            reportSize()
            if hasMarkedText() { inputContext?.invalidateCharacterCoordinates() }
        }
    }

    private var grid = [[Cell]]()
    private var columns = 0
    private var requestedSize = NSSize.zero
    private var cursor = (row: 0, column: 0)
    private var styles = [Int: Appearance]()
    private var foreground: NSColor?
    private var background: NSColor?
    private var cursorModes = [[String: Any]]()
    private var modeIndex = 0
    private var modeName = "normal"
    private var busy = false
    private var inputAwaitingDraw = false
    var acceptsSpatialShortcut: Bool { modeName == "normal" && !hasMarkedText() }
    private var marked = ""
    private var replacedCharacters = 0
    private var markedSelection = NSRange(location: 0, length: 0)
    private var interpretingEvent: NSEvent?

    override var isFlipped: Bool { true }
    override var isOpaque: Bool { true }
    override var acceptsFirstResponder: Bool { true }
    private var ink: NSColor { foreground ?? DeskInk.ink }
    private var paper: NSColor { background ?? DeskInk.paper }

    override init(frame: NSRect) {
        super.init(frame: frame)
        clipsToBounds = true
        setAccessibilityElement(true)
        setAccessibilityRole(.textArea)
        setAccessibilityLabel("Note editor")
    }

    required init?(coder: NSCoder) { nil }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        reportSize()
    }

    private func reportSize(force: Bool = false) {
        guard let onResize, bounds.width > 0, bounds.height > 0 else { return }
        let size = NSSize(width: max(12, floor(bounds.width / cellSize.width)),
                          height: max(2, floor(bounds.height / cellSize.height)))
        guard force || size != requestedSize else { return }
        requestedSize = size
        onResize(Int(size.width), Int(size.height))
    }

    func consume(_ events: [Any]) {
        var flushed = false
        for object in events {
            guard let batch = object as? [Any], let name = batch.first as? String else { continue }
            if name == "flush" { flushed = true }
            for object in batch.dropFirst() {
                guard let args = object as? [Any] else { continue }
                apply(name, args)
            }
        }
        // Flush only dirty cells of the focused editor as soon as a complete frame
        // arrives. Waiting for the next AppKit invalidation cycle adds a frame of
        // latency to typing; hidden or unfocused notes can follow normal scheduling.
        if flushed, inputAwaitingDraw, let cursorRect { onKeyboardCursor?(cursorRect) }
        if flushed, window?.isKeyWindow == true || inputAwaitingDraw,
           window?.firstResponder === self, !isHiddenOrHasHiddenAncestor, !visibleRect.isEmpty {
            displayIfNeeded()
            layer?.displayIfNeeded()
        }
    }

    private func apply(_ name: String, _ args: [Any]) {
        switch name {
        case "grid_resize":
            guard args.count >= 3, args[0] as? Int == 1, let width = args[1] as? Int,
                  let height = args[2] as? Int, width > 0, height > 0 else { return }
            guard width != columns || height != grid.count else { return }
            // Neovim can reuse unchanged cells after resizing.
            let blank = Array(repeating: Cell(), count: width)
            var resized = Array(repeating: blank, count: height)
            for r in 0..<min(height, grid.count) {
                let end = min(width, columns)
                resized[r].replaceSubrange(0..<end, with: grid[r][0..<end])
            }
            grid = resized
            columns = width
            needsDisplay = true
        case "grid_clear":
            guard args.first as? Int == 1 else { return }
            grid = Array(repeating: Array(repeating: Cell(), count: columns), count: grid.count)
            needsDisplay = true
        case "grid_line":
            guard args.count >= 4, args[0] as? Int == 1, let r = args[1] as? Int,
                  grid.indices.contains(r), var c = args[2] as? Int, c >= 0,
                  let cells = args[3] as? [[Any]] else { return }
            let start = c
            var style = 0
            for item in cells {
                guard c < columns, let text = item.first as? String else { break }
                if item.count > 1 { style = item[1] as? Int ?? style }
                let count = item.count > 2 ? item[2] as? Int ?? 1 : 1
                for _ in 0..<max(0, min(count, columns - c)) {
                    grid[r][c] = Cell(text: text, style: style)
                    c += 1
                }
            }
            invalidate(row: r, start: start, end: c)
        case "grid_scroll":
            guard args.count >= 7, args[0] as? Int == 1, let top = args[1] as? Int,
                  let bottom = args[2] as? Int, let left = args[3] as? Int,
                  let right = args[4] as? Int, let dy = args[5] as? Int, let dx = args[6] as? Int,
                  top >= 0, bottom <= grid.count, left >= 0, right <= columns,
                  top < bottom, left < right else { return }
            let old = grid
            for r in top..<bottom {
                for c in left..<right {
                    let from = (r + dy, c + dx)
                    grid[r][c] = (top..<bottom).contains(from.0) && (left..<right).contains(from.1)
                        ? old[from.0][from.1] : Cell()
                }
                invalidate(row: r, start: left, end: right)
            }
        case "grid_cursor_goto":
            guard args.count >= 3, args[0] as? Int == 1, let r = args[1] as? Int, let c = args[2] as? Int else { return }
            invalidateCursor()
            cursor = (r, c)
            invalidateCursor()
            if !marked.isEmpty { inputContext?.invalidateCharacterCoordinates() }
        case "default_colors_set":
            guard args.count >= 3 else { return }
            foreground = gridColor(args[0]); background = gridColor(args[1])
            needsDisplay = true
        case "hl_attr_define":
            guard args.count >= 2, let id = args[0] as? Int, let attrs = args[1] as? [String: Any] else { return }
            styles[id] = Appearance(attrs)
        case "mode_info_set":
            if args.count >= 2 { cursorModes = args[1] as? [[String: Any]] ?? [] }
            invalidateCursor()
        case "mode_change":
            guard args.count >= 2 else { return }
            modeName = args[0] as? String ?? "normal"
            modeIndex = args[1] as? Int ?? 0
            invalidateCursor()
        case "busy_start", "busy_stop":
            busy = name == "busy_start"
            invalidateCursor()
        case "bell": NSSound.beep()
        default: break
        }
    }

    private func rect(row: Int, start: Int, end: Int) -> NSRect {
        NSRect(x: CGFloat(start) * cellSize.width, y: CGFloat(row) * cellSize.height,
               width: CGFloat(max(0, end - start)) * cellSize.width, height: cellSize.height)
    }

    private func invalidate(row: Int, start: Int, end: Int) {
        setNeedsDisplay(rect(row: row, start: max(0, start - 1), end: end + 1))
    }

    private func invalidateCursor() {
        invalidate(row: cursor.row, start: cursor.column, end: cursor.column + max(2, marked.utf16.count * 2))
    }

    func displays(_ text: String) -> Bool {
        grid.contains { row in row.map(\.text).joined().contains(text) }
    }

    override func draw(_ dirtyRect: NSRect) {
        let dirtyRect = dirtyRect.intersection(bounds)
        guard !dirtyRect.isEmpty else { return }
        paper.setFill()
        dirtyRect.fill()
        if let context = NSGraphicsContext.current?.cgContext, !grid.isEmpty, columns > 0 {
            let top = max(0, Int(floor(dirtyRect.minY / cellSize.height)))
            let bottom = min(grid.count, Int(ceil(dirtyRect.maxY / cellSize.height)))
            if top < bottom {
                for r in top..<bottom {
                    paint(row: r, dirtyRect: dirtyRect, context: context)
                }
            }
            if !busy, grid.indices.contains(cursor.row), grid[cursor.row].indices.contains(cursor.column) {
                paintCursor(context)
            }
        }
        inputAwaitingDraw = false
        afterDraw?()
    }

    private func paint(row r: Int, dirtyRect: NSRect, context: CGContext) {
        let cells = grid[r]
        var c = max(0, Int(floor(dirtyRect.minX / cellSize.width)) - 1)
        let end = min(columns, Int(ceil(dirtyRect.maxX / cellSize.width)) + 1)
        while c < end {
            let start = c
            let id = cells[c].style
            // Core Text shapes plain ASCII runs together. A wide or combining character
            // gets its precise Neovim origin independently of the fallback font's advance.
            var text = cells[c].text
            let simple = isSimple(text)
            c += 1
            if simple {
                while c < end, cells[c].style == id, isSimple(cells[c].text) {
                    text += cells[c].text
                    c += 1
                }
            } else {
                while c < columns && cells[c].text.isEmpty { c += 1 }
            }
            paintRun(text, rect: rect(row: r, start: start, end: c), style: styles[id], context: context)
        }
    }

    private func isSimple(_ text: String) -> Bool {
        text.utf8.count == 1 && (text.utf8.first ?? 0) < 128
    }

    private func paintRun(_ text: String, rect: NSRect, style: Appearance?,
                          context: CGContext, invert: Bool = false) {
        var fg = style?.ink ?? ink
        var bg = style?.paper ?? paper
        if (style?.reverse ?? false) != invert { swap(&fg, &bg) }
        if style?.paper != nil || style?.reverse == true || invert {
            bg.setFill()
            rect.fill()
        }
        if text.contains(where: { $0 != " " }) {
            let face = fonts[(style?.bold == true ? 1 : 0) + (style?.italic == true ? 2 : 0)]
            let string = NSAttributedString(string: text, attributes: [.font: face, .foregroundColor: fg,
                                                                         .ligature: 0, .kern: 0])
            let line = CTLineCreateWithAttributedString(string)
            let baseline = round(rect.midY + (activeFont.ascender + activeFont.descender) / 2)
            context.saveGState()
            context.translateBy(x: rect.minX, y: baseline)
            context.scaleBy(x: 1, y: -1)
            context.textMatrix = .identity
            context.textPosition = .zero
            CTLineDraw(line, context)
            context.restoreGState()
        }
        if style?.underline == true || style?.curl == true || style?.strike == true {
            (style?.special ?? fg).setStroke()
            let path = NSBezierPath()
            path.lineWidth = 1
            let y = style?.strike == true ? rect.midY : rect.maxY - 3
            path.move(to: NSPoint(x: rect.minX, y: y))
            if style?.curl == true {
                var x = rect.minX
                while x < rect.maxX {
                    path.line(to: NSPoint(x: min(x + 2, rect.maxX), y: y - 1.5))
                    x += 4
                    path.line(to: NSPoint(x: min(x, rect.maxX), y: y))
                }
            } else { path.line(to: NSPoint(x: rect.maxX, y: y)) }
            path.stroke()
        }
    }

    private func paintCursor(_ context: CGContext) {
        let r = cursor.row
        let c = cursor.column
        let wide = c + 1 < columns && grid[r][c + 1].text.isEmpty
        let box = rect(row: r, start: c, end: c + (wide ? 2 : 1))
        let mode = cursorModes.indices.contains(modeIndex) ? cursorModes[modeIndex] : [:]
        let attr = mode["attr_id"] as? Int ?? 0
        let cursorStyle = attr == 0 ? nil : styles[attr]
        let cursorColor = cursorStyle?.paper ?? ink
        if window?.isKeyWindow == false || window?.firstResponder !== self {
            cursorColor.withAlphaComponent(0.55).setStroke()
            NSBezierPath(rect: box.insetBy(dx: 0.5, dy: 1.5)).stroke()
        } else if !marked.isEmpty {
            let width = ceil((marked as NSString).size(withAttributes: [.font: activeFont]).width)
            var preeditBox = box; preeditBox.size.width = max(box.width, width)
            var style = Appearance()
            style.paper = paper
            style.underline = true
            paintRun(marked, rect: preeditBox, style: style, context: context)
            let prefix = (marked as NSString).substring(to: min(markedSelection.location, marked.utf16.count))
            let offset = (prefix as NSString).size(withAttributes: [.font: activeFont]).width
            ink.setFill()
            NSRect(x: box.minX + offset, y: box.minY + 2, width: 1, height: box.height - 4).fill()
        } else {
            cursorColor.setFill()
            let percentage = CGFloat(mode["cell_percentage"] as? Int ?? 20) / 100
            switch mode["cursor_shape"] as? String {
            case "vertical":
                NSRect(x: box.minX, y: box.minY + 2, width: max(1.5, cellSize.width * percentage),
                       height: box.height - 4).fill()
            case "horizontal":
                let thickness = max(2, cellSize.height * percentage)
                NSRect(x: box.minX, y: box.maxY - thickness, width: box.width, height: thickness).fill()
            default:
                paintRun(grid[r][c].text, rect: box, style: cursorStyle ?? styles[grid[r][c].style],
                         context: context, invert: cursorStyle == nil)
            }
        }
    }

    override func becomeFirstResponder() -> Bool { invalidateCursor(); return true }
    override func resignFirstResponder() -> Bool {
        inputContext?.discardMarkedText()
        unmarkText()
        invalidateCursor()
        return true
    }

    override func resetCursorRects() { addCursorRect(bounds, cursor: .iBeam) }

    private func sendKeys(_ keys: String) {
        guard let onInput else { return }
        // Input services may send text to a visible first responder before its
        // window becomes key. Its response deserves the same latency as typing.
        inputAwaitingDraw = true
        onInput(keys)
    }

    private func sendLiteral(_ string: String) {
        if !string.isEmpty { sendKeys(string.replacingOccurrences(of: "<", with: "<LT>")) }
    }

    override func keyDown(with event: NSEvent) {
        let mods = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if mods.contains(.command) { super.keyDown(with: event); return }
        if hasMarkedText() {
            interpretingEvent = event
            interpretKeyEvents([event])
            interpretingEvent = nil
            return
        }
        let base = Self.namedKeys[event.keyCode]
        if let base {
            sendKeys("<" + Self.mods(mods) + base + ">")
            return
        }
        if mods.contains(.control) {
            if var chars = event.charactersIgnoringModifiers, !chars.isEmpty {
                if chars == " " { chars = "Space" }
                if chars == "<" { chars = "LT" }
                sendKeys("<" + Self.mods(mods) + chars + ">")
            }
            return
        }
        // A Japanese input method should compose prose in Insert, but hjkl must
        // respond immediately in Normal. Dead-key and Option combinations still go
        // through the input manager so Vim's character arguments can contain accents.
        let editsText = modeName.hasPrefix("insert") || modeName.hasPrefix("replace") || modeName.hasPrefix("cmdline")
        if !editsText, !mods.contains(.option), let text = event.characters, !text.isEmpty {
            sendLiteral(text)
            return
        }
        interpretingEvent = event
        interpretKeyEvents([event])
        interpretingEvent = nil
    }

    private static let namedKeys: [UInt16: String] = [
        36: "CR", 76: "CR", 48: "Tab", 51: "BS", 53: "Esc", 117: "Del",
        115: "Home", 119: "End", 116: "PageUp", 121: "PageDown",
        123: "Left", 124: "Right", 125: "Down", 126: "Up",
        122: "F1", 120: "F2", 99: "F3", 118: "F4", 96: "F5", 97: "F6",
        98: "F7", 100: "F8", 101: "F9", 109: "F10", 103: "F11", 111: "F12"
    ]

    private static func mods(_ flags: NSEvent.ModifierFlags) -> String {
        var value = ""
        if flags.contains(.control) { value += "C-" }
        if flags.contains(.option) { value += "A-" }
        if flags.contains(.shift) { value += "S-" }
        if flags.contains(.command) { value += "D-" }
        return value
    }

    override func doCommand(by selector: Selector) {
        if let event = interpretingEvent {
            if let key = Self.namedKeys[event.keyCode] { sendKeys("<" + key + ">") }
            else if let text = event.characters { sendLiteral(text) }
        } else { super.doCommand(by: selector) }
    }

    private var hasVimSelection: Bool {
        modeName.hasPrefix("visual") || modeName.hasPrefix("select")
    }
    private var inserting: Bool { modeName.hasPrefix("insert") || modeName.hasPrefix("replace") }

    // Using Neovim's system clipboard register keeps visual block/line/character
    // selections correct even when they extend outside the rendered grid.
    @objc func copy(_ sender: Any?) {
        if hasVimSelection { sendKeys("<Esc>gv\"+ygv") }
    }
    @objc func cut(_ sender: Any?) {
        if hasVimSelection { sendKeys("<Esc>gv\"+d") }
    }
    @objc func undo(_ sender: Any?) { sendKeys(inserting ? "<C-O>u" : "<Esc>u") }
    @objc func redo(_ sender: Any?) { sendKeys(inserting ? "<C-O><C-R>" : "<Esc><C-R>") }
    override func selectAll(_ sender: Any?) { sendKeys("<Esc>ggVG") }

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        switch menuItem.action {
        case #selector(copy(_:)), #selector(cut(_:)): return hasVimSelection
        case #selector(paste(_:)): return NSPasteboard.general.availableType(from: [.string]) != nil
        case #selector(undo(_:)), #selector(redo(_:)), #selector(selectAll(_:)): return !modeName.hasPrefix("cmdline")
        default: return true
        }
    }

    @objc func paste(_ sender: Any?) {
        if let text = NSPasteboard.general.string(forType: .string) { onPaste?(text) }
    }

    private func mouse(_ event: NSEvent, button: String, action: String) {
        guard columns > 0, !grid.isEmpty else { return }
        let pt = convert(event.locationInWindow, from: nil)
        let r = min(grid.count - 1, max(0, Int(floor(pt.y / cellSize.height))))
        let c = min(columns - 1, max(0, Int(floor(pt.x / cellSize.width))))
        onMouse?(button, action, Self.mods(event.modifierFlags), r, c)
    }
    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        discardComposition()
        onPointerFocus?()
        mouse(event, button: "left", action: "press")
    }
    override func mouseDragged(with event: NSEvent) { mouse(event, button: "left", action: "drag") }
    override func mouseUp(with event: NSEvent) { mouse(event, button: "left", action: "release") }

    func discardComposition() {
        guard hasMarkedText() else { return }
        inputContext?.discardMarkedText()
        unmarkText()
    }

    // The text input client exposes the visible grid, with empty continuation cells skipped.
    // Input method ranges use NSString offsets (UTF-16), independently of Neovim byte offsets.
    private var visibleLines: [String] { grid.map { $0.map(\.text).joined() } }
    private var insertionOffset: Int {
        guard grid.indices.contains(cursor.row) else { return 0 }
        let prior = grid.prefix(cursor.row).reduce(0) { sum, row in sum + row.reduce(1) { $0 + $1.text.utf16.count } }
        return prior + grid[cursor.row].prefix(max(0, cursor.column)).reduce(0) { $0 + $1.text.utf16.count }
    }

    override func accessibilityValue() -> Any? {
        visibleLines.map { $0.trimmingCharacters(in: .whitespaces) }.joined(separator: "\n")
    }

    func insertText(_ string: Any, replacementRange: NSRange) {
        let text = (string as? NSAttributedString)?.string ?? (string as? String ?? "")
        let count = hasMarkedText() ? replacedCharacters : backspaces(for: replacementRange)
        unmarkText()
        if count > 0 { sendKeys(String(repeating: "<BS>", count: count)) }
        sendLiteral(text)
    }

    // Input methods can reconvert previously committed characters (including the
    // native press-and-hold accent picker). Defer the replacement until commit,
    // so cancelling composition leaves the original characters intact.
    private func backspaces(for replacement: NSRange) -> Int {
        guard inserting || modeName.hasPrefix("cmdline"),
              replacement.location != NSNotFound, replacement.length > 0,
              NSMaxRange(replacement) == insertionOffset, grid.indices.contains(cursor.row) else { return 0 }
        let prefix = grid[cursor.row].prefix(max(0, cursor.column)).map(\.text).joined()
        let string = prefix as NSString
        guard replacement.length <= string.length else { return 0 }
        return string.substring(from: string.length - replacement.length).count
    }

    func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) {
        invalidateCursor()
        if !hasMarkedText() { replacedCharacters = backspaces(for: replacementRange) }
        marked = (string as? NSAttributedString)?.string ?? (string as? String ?? "")
        markedSelection = selectedRange
        invalidateCursor()
    }
    func unmarkText() {
        invalidateCursor()
        marked = ""
        replacedCharacters = 0
        markedSelection = NSRange(location: 0, length: 0)
    }
    func hasMarkedText() -> Bool { !marked.isEmpty }
    func markedRange() -> NSRange {
        hasMarkedText() ? NSRange(location: insertionOffset, length: marked.utf16.count) : NSRange(location: NSNotFound, length: 0)
    }
    func selectedRange() -> NSRange { NSRange(location: insertionOffset + markedSelection.location, length: markedSelection.length) }
    func validAttributesForMarkedText() -> [NSAttributedString.Key] { [] }

    func attributedSubstring(forProposedRange range: NSRange, actualRange: NSRangePointer?) -> NSAttributedString? {
        let text = NSMutableString(string: visibleLines.joined(separator: "\n"))
        text.insert(marked, at: min(insertionOffset, text.length))
        guard range.location != NSNotFound, range.location <= text.length else { return nil }
        let bounded = NSIntersectionRange(range, NSRange(location: 0, length: text.length))
        actualRange?.pointee = bounded
        return NSAttributedString(string: text.substring(with: bounded), attributes: [.font: activeFont])
    }
    func firstRect(forCharacterRange range: NSRange, actualRange: NSRangePointer?) -> NSRect {
        actualRange?.pointee = NSRange(location: insertionOffset, length: 0)
        let box = rect(row: cursor.row, start: cursor.column, end: cursor.column + 1)
        return window?.convertToScreen(convert(box, to: nil)) ?? .zero
    }
    func characterIndex(for point: NSPoint) -> Int {
        guard let window else { return NSNotFound }
        let pt = convert(window.convertPoint(fromScreen: point), from: nil)
        let r = Int(floor(pt.y / cellSize.height)), c = Int(floor(pt.x / cellSize.width))
        guard grid.indices.contains(r), grid[r].indices.contains(c) else { return NSNotFound }
        return grid.prefix(r).reduce(0) { $0 + $1.reduce(1) { $0 + $1.text.utf16.count } }
            + grid[r].prefix(c).reduce(0) { $0 + $1.text.utf16.count }
    }
}

private func gridColor(_ rgb: Any?) -> NSColor? {
    guard let rgb = rgb as? Int, rgb >= 0 else { return nil }
    return NSColor(srgbRed: CGFloat((rgb >> 16) & 255) / 255,
                   green: CGFloat((rgb >> 8) & 255) / 255,
                   blue: CGFloat(rgb & 255) / 255, alpha: 1)
}
