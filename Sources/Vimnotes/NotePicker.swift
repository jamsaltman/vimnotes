import AppKit

/// A keyboard-first sheet for placing an existing file on this desk.
@MainActor
final class NotePicker: NSObject, NSTableViewDataSource, NSTableViewDelegate, NSSearchFieldDelegate {
    private let search = NSSearchField()
    private let table = NSTableView()
    private let empty = NSTextField(labelWithString: "")
    private let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 520, height: 340),
                                styleMask: [.titled], backing: .buffered, defer: false)
    private var paths: [String]
    private var filtered: [String] = []
    private var completion: ((String?) -> Void)?
    private var result: String?

    init(paths: [String]) {
        self.paths = paths
        super.init()
        panel.title = "Place a Note"
        search.placeholderString = "Find a Markdown file…"
        search.sendsSearchStringImmediately = true
        search.delegate = self
        search.target = self
        search.action = #selector(refilter)
        let column = NSTableColumn(identifier: .init("path"))
        table.addTableColumn(column)
        table.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
        table.headerView = nil
        table.rowHeight = 30
        table.style = .inset
        table.delegate = self
        table.dataSource = self
        table.target = self
        table.doubleAction = #selector(choose)
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.drawsBackground = false
        scroll.documentView = table
        let place = NSButton(title: "Place on Canvas", target: self, action: #selector(choose))
        place.keyEquivalent = "\r"
        let cancel = NSButton(title: "Cancel", target: self, action: #selector(dismiss))
        cancel.keyEquivalent = "\u{1b}"
        empty.font = .systemFont(ofSize: 12)
        empty.textColor = .secondaryLabelColor
        let actions = NSStackView(views: [empty, NSView(), cancel, place])
        let stack = NSStackView(views: [search, scroll, actions])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 12
        stack.edgeInsets = NSEdgeInsets(top: 16, left: 16, bottom: 14, right: 16)
        panel.contentView = stack
        for view in [search, scroll, actions] {
            view.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -32).isActive = true
        }
        panel.setContentSize(NSSize(width: 520, height: 340))
        refilter()
    }

    func present(in window: NSWindow, completion: @escaping (String?) -> Void) {
        self.completion = completion
        window.beginSheet(panel) { [self] _ in self.completion?(result) }
        panel.makeFirstResponder(search)
    }

    func setPaths(_ paths: [String]) { self.paths = paths; refilter() }

    @objc private func refilter() {
        let terms = search.stringValue.split(separator: " ").map { String($0) }
        filtered = paths.filter { path in terms.allSatisfy { path.localizedCaseInsensitiveContains($0) } }
        table.reloadData()
        if !filtered.isEmpty { table.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false) }
        empty.stringValue = paths.isEmpty ? "No Markdown files in this folder" : filtered.isEmpty ? "No matching files" : ""
    }

    func controlTextDidChange(_ obj: Notification) { refilter() }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        switch selector {
        case #selector(NSResponder.moveDown(_:)), #selector(NSResponder.moveUp(_:)):
            guard !filtered.isEmpty else { return true }
            let delta = selector == #selector(NSResponder.moveDown(_:)) ? 1 : -1
            let row = min(filtered.count - 1, max(0, table.selectedRow + delta))
            table.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
            table.scrollRowToVisible(row)
        case #selector(NSResponder.insertNewline(_:)): choose()
        case #selector(NSResponder.cancelOperation(_:)): dismiss()
        default: return false
        }
        return true
    }

    func numberOfRows(in tableView: NSTableView) -> Int { filtered.count }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let id = NSUserInterfaceItemIdentifier("file")
        let field = tableView.makeView(withIdentifier: id, owner: self) as? NSTextField ?? NSTextField(labelWithString: "")
        field.identifier = id
        field.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        field.lineBreakMode = .byTruncatingMiddle
        field.stringValue = filtered[row]
        return field
    }

    @objc private func choose() {
        guard filtered.indices.contains(table.selectedRow) else { NSSound.beep(); return }
        result = filtered[table.selectedRow]
        dismiss()
    }

    @objc private func dismiss() { panel.sheetParent?.endSheet(panel) }
}
