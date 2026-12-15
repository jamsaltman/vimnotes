import AppKit

/// Opening a workspace is always an explicit choice after the last desk is closed.
@MainActor
final class DeskChooser: NSWindowController {
    private let recent: [URL]
    private let openRecent: (URL) -> Void
    private let chooseFolder: () -> Void
    private let openPersonal: () -> Void

    init(recent: [URL], chooseFolder: @escaping () -> Void, openPersonal: @escaping () -> Void,
         openRecent: @escaping (URL) -> Void) {
        self.recent = recent
        self.openRecent = openRecent
        self.chooseFolder = chooseFolder
        self.openPersonal = openPersonal
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 468, height: 140),
                              styleMask: [.titled, .closable, .miniaturizable],
                              backing: .buffered, defer: false)
        super.init(window: window)
        window.title = "Workspaces"
        window.isReleasedWhenClosed = false
        window.titlebarAppearsTransparent = true
        window.backgroundColor = DeskInk.desk
        let choose = NSButton(title: "Open Folder…", target: self, action: #selector(chooseFolderAction))
        choose.image = NSImage(systemSymbolName: "folder", accessibilityDescription: nil)
        choose.imagePosition = .imageLeading
        choose.keyEquivalent = "\r"
        choose.controlSize = .large
        choose.bezelColor = DeskInk.actionFill
        let personal = NSButton(title: "Open Personal Canvas", target: self, action: #selector(openPersonalAction))
        personal.controlSize = .large
        personal.toolTip = "~/Documents/Vimnotes"
        let actions = NSStackView(views: [choose, personal])
        actions.spacing = 10
        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 17
        let heading = NSTextField(labelWithString: "Open a folder of notes")
        heading.font = .systemFont(ofSize: 23, weight: .semibold)
        heading.textColor = DeskInk.ink
        stack.addArrangedSubview(heading)
        stack.addArrangedSubview(actions)
        if !recent.isEmpty {
            let label = NSTextField(labelWithString: "Recent folders")
            label.font = .systemFont(ofSize: 13, weight: .medium)
            label.textColor = DeskInk.quiet
            let line = NSBox()
            line.boxType = .separator
            stack.setCustomSpacing(22, after: actions)
            stack.addArrangedSubview(line)
            line.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
            stack.addArrangedSubview(label)
            stack.setCustomSpacing(6, after: label)
            let list = NSStackView()
            list.alignment = .leading
            list.orientation = .vertical
            list.spacing = 3
            stack.addArrangedSubview(list)
            list.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
            for (index, url) in recent.enumerated() {
                let button = NSButton(title: url.lastPathComponent, target: self, action: #selector(chooseRecent(_:)))
                let path = (url.path as NSString).abbreviatingWithTildeInPath
                let name = NSMutableAttributedString(string: url.lastPathComponent + "   ", attributes: [
                    .font: NSFont.systemFont(ofSize: 13, weight: .medium), .foregroundColor: DeskInk.ink
                ])
                let parent = (url.deletingLastPathComponent().path as NSString).abbreviatingWithTildeInPath
                name.append(NSAttributedString(string: parent, attributes: [
                    .font: NSFont.monospacedSystemFont(ofSize: 11.5, weight: .regular), .foregroundColor: DeskInk.quiet
                ]))
                button.attributedTitle = name
                button.alignment = .left
                button.lineBreakMode = .byTruncatingMiddle
                button.bezelStyle = .accessoryBarAction
                button.showsBorderOnlyWhileMouseInside = true
                button.image = NSImage(systemSymbolName: "folder", accessibilityDescription: nil)
                button.imagePosition = .imageLeading
                button.toolTip = path
                button.tag = index
                button.setAccessibilityLabel("Open " + path)
                list.addArrangedSubview(button)
                button.widthAnchor.constraint(equalTo: list.widthAnchor).isActive = true
                button.heightAnchor.constraint(equalToConstant: 28).isActive = true
            }
        }
        let root = ChooserSurface()
        window.contentView = root
        stack.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 26),
            stack.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -26),
            stack.topAnchor.constraint(equalTo: root.topAnchor, constant: 20)
        ])
        window.setContentSize(NSSize(width: 468, height: recent.isEmpty ? 124 : 194 + 31 * CGFloat(recent.count)))
        window.center()
    }

    required init?(coder: NSCoder) { nil }

    @objc private func chooseFolderAction() { chooseFolder() }
    @objc private func openPersonalAction() { openPersonal() }

    @objc private func chooseRecent(_ sender: NSButton) {
        guard recent.indices.contains(sender.tag) else { return }
        openRecent(recent[sender.tag])
    }
}

private final class ChooserSurface: NSView {
    override var isOpaque: Bool { true }
    override func draw(_ dirtyRect: NSRect) {
        DeskInk.desk.setFill()
        dirtyRect.fill()
    }
}
