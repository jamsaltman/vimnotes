import AppKit

enum DeskMode: Int, CaseIterable {
    case desk, map, index

    var title: String {
        switch self {
        case .desk: return "Canvas"
        case .map: return "Map"
        case .index: return "Index"
        }
    }
}

final class DeskSwitcher: NSView {
    private var buttons: [NSButton] = []
    var onSelection: ((DeskMode) -> Void)?
    var selected: DeskMode = .desk {
        didSet { if oldValue != selected { update() } }
    }

    init() {
        super.init(frame: CGRect(x: 0, y: 0, width: 226, height: 32))
        wantsLayer = true
        let tips = ["Back to the canvas", "Jump to a note  ⌘1", "Search notes, tasks and marks  ⌘K"]
        for mode in DeskMode.allCases {
            let button = NSButton(title: mode.title, target: self, action: #selector(choose(_:)))
            button.frame = CGRect(x: 2 + mode.rawValue * 74, y: 2, width: 74, height: 28)
            button.tag = mode.rawValue
            button.isBordered = false
            button.wantsLayer = true
            button.toolTip = tips[mode.rawValue]
            button.setAccessibilityLabel(mode.title)
            buttons.append(button)
            addSubview(button)
        }
        update()
    }

    required init?(coder: NSCoder) { nil }
    override var intrinsicContentSize: NSSize { NSSize(width: 226, height: 32) }

    @objc private func choose(_ sender: NSButton) {
        if let mode = DeskMode(rawValue: sender.tag) { onSelection?(mode) }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        update()
    }

    private func update() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = DeskInk.paper.cgColor
            layer?.cornerRadius = 16
            for button in buttons {
                let active = button.tag == selected.rawValue
                let color = active ? DeskInk.accent : DeskInk.quiet
                button.attributedTitle = NSAttributedString(string: button.title,
                    attributes: [.foregroundColor: color, .font: NSFont.systemFont(ofSize: 13, weight: active ? .semibold : .medium)])
                button.layer?.cornerRadius = 14
                button.layer?.backgroundColor = (active ? DeskInk.tint : .clear).cgColor
                button.setAccessibilityValue(active ? 1 : 0)
            }
        }
    }
}
