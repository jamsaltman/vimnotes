import AppKit

@main
@MainActor
enum VimnotesMain {
    static func main() {
        let start = ProcessInfo.processInfo.systemUptime
        let args = Array(CommandLine.arguments.dropFirst())
        if args.first == "--prepare-benchmark", args.count == 2 {
            do { try DeskBenchmark.prepare(at: URL(fileURLWithPath: args[1])); return }
            catch { fputs("\(error.localizedDescription)\n", stderr); exit(1) }
        }
        let app = NSApplication.shared
        let delegate = DeskApp(arguments: args, started: start)
        app.delegate = delegate
        app.setActivationPolicy(args.first == "--benchmark" ? .accessory : .regular)
        withExtendedLifetime(delegate) { app.run() }
    }
}

@MainActor
final class DeskApp: NSObject, NSApplicationDelegate, NSMenuItemValidation {
    private let args: [String]
    private let started: TimeInterval
    private let defaults: UserDefaults
    private enum Theme: String, CaseIterable {
        case ink = "Ink", paper = "Paper", system = "Follow System"
        var appearance: NSAppearance? {
            switch self {
            case .ink: return NSAppearance(named: .darkAqua)
            case .paper: return NSAppearance(named: .aqua)
            case .system: return nil
            }
        }
    }
    private var theme: Theme { defaults.string(forKey: "deskAppearance").flatMap(Theme.init(rawValue:)) ?? .ink }
    private var chooser: DeskChooser?
    private var desks: [URL: WorkspaceWindow] = [:]
    private var launched = false
    private var pendingURLs: [URL] = []
    private var terminating = false
    private var benchmark: DeskBenchmark?
    private var resources: (URL, String)?
    private var current: WorkspaceWindow? { NSApp.keyWindow?.windowController as? WorkspaceWindow }

    init(arguments: [String], started: TimeInterval, defaults: UserDefaults = .standard) {
        args = arguments
        self.started = started
        self.defaults = defaults
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        if args.first == "--benchmark", args.count == 3 {
            benchmark = DeskBenchmark(workspace: URL(fileURLWithPath: args[1], isDirectory: true),
                                      output: URL(fileURLWithPath: args[2]), started: started)
            benchmark?.markLaunch("applicationDidFinishLaunching")
        }
        NSApp.appearance = theme.appearance
        installMenu()
        NotificationCenter.default.addObserver(self, selector: #selector(deskBecameKey(_:)),
                                               name: NSWindow.didBecomeKeyNotification, object: nil)
        launched = true
        do {
            resources = try loadEditor()
            if args.first == "--benchmark", args.count == 3 {
                let workspace = URL(fileURLWithPath: args[1], isDirectory: true)
                benchmark?.markLaunch("before workspace window")
                try show(workspace)
                benchmark?.markLaunch("workspace shown")
            } else if args.first == "--example" {
                try show(ExampleDesk.open())
            } else if !pendingURLs.isEmpty {
                for url in pendingURLs { try show(url) }
                pendingURLs = []
            } else if let path = args.first, !path.hasPrefix("-") {
                try show(URL(fileURLWithPath: path))
            } else { try restoreOrChooseDesk() }
            if benchmark == nil { NSApp.activate(ignoringOtherApps: true) }
        } catch { report(error) }
    }

    private func loadEditor() throws -> (URL, String) {
        let fm = FileManager.default
        let resource = Bundle.main.resourceURL
        let cwd = URL(fileURLWithPath: fm.currentDirectoryPath)
        var executables = [resource?.appendingPathComponent("Neovim/bin/nvim")].compactMap { $0 }
        if let override = ProcessInfo.processInfo.environment["VIMNOTES_NVIM"] {
            executables.append(URL(fileURLWithPath: override))
        }
        let vendor = cwd.appendingPathComponent(".build/vendor")
        if !executables.contains(where: { fm.isExecutableFile(atPath: $0.path) }) {
            for dir in (try? fm.contentsOfDirectory(at: vendor, includingPropertiesForKeys: nil)) ?? [] {
                executables.append(dir.appendingPathComponent("bin/nvim"))
            }
        }
        guard let nvim = executables.first(where: { fm.isExecutableFile(atPath: $0.path) }) else {
            throw NvimError(message: "The Neovim runtime is missing. Build the app with scripts/build-app.sh.")
        }
        let bundled = resource?.appendingPathComponent("desk.lua")
        let script = bundled.flatMap { fm.fileExists(atPath: $0.path) ? $0 : nil }
            ?? Bundle.module.url(forResource: "desk", withExtension: "lua")
        guard let script else { throw NvimError(message: "The desk editor configuration is missing.") }
        return (nvim, try String(contentsOf: script, encoding: .utf8))
    }

    private func restoreOrChooseDesk() throws {
        if let last = defaults.url(forKey: "lastWorkspace"), isFolder(last) { try show(last) }
        else if !defaults.bool(forKey: "hasOpenedMargins") {
            try show(ExampleDesk.open())
        } else { showChooser() }
    }

    private func isFolder(_ url: URL) -> Bool {
        (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
    }

    private var recent: [URL] {
        (defaults.stringArray(forKey: "recentWorkspaces") ?? []).map { URL(fileURLWithPath: $0, isDirectory: true) }
    }

    private func remember(_ root: URL) {
        guard benchmark == nil, !terminating else { return }
        defaults.set(true, forKey: "hasOpenedMargins")
        defaults.set(root, forKey: "lastWorkspace")
        let paths = [root.path] + recent.map(\.path).filter { $0 != root.path }
        defaults.set(Array(paths.prefix(6)), forKey: "recentWorkspaces")
    }

    @objc private func deskBecameKey(_ notification: Notification) {
        guard let desk = (notification.object as? NSWindow)?.windowController as? WorkspaceWindow else { return }
        remember(desk.workspace)
    }

    private func showChooser() {
        if let chooser { chooser.window?.makeKeyAndOrderFront(nil); return }
        let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
        let personal = documents?.appendingPathComponent("Vimnotes").resolvingSymlinksInPath().path
        let folders = recent.filter { isFolder($0) && $0.path != personal }
        let chooser = DeskChooser(recent: folders,
            chooseFolder: { [weak self] in self?.chooseFolder() },
            openPersonal: { [weak self] in self?.openPersonalDesk() },
            openRecent: { [weak self] url in
                do { try self?.show(url) } catch { self?.report(error) }
            })
        self.chooser = chooser
        chooser.showWindow(nil)
        chooser.window?.makeKeyAndOrderFront(nil)
    }

    @objc private func openExampleDesk() {
        do { try show(ExampleDesk.open()) } catch { report(error) }
    }

    @objc private func openPersonalDesk() {
        do {
            let docs = try FileManager.default.url(for: .documentDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
            let root = docs.appendingPathComponent("Vimnotes", isDirectory: true)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            try show(root)
        } catch { report(error) }
    }

    private func deskClosed(_ root: URL) {
        desks.removeValue(forKey: root)
        guard !terminating, benchmark == nil else { return }
        if desks.isEmpty {
            defaults.removeObject(forKey: "lastWorkspace")
            DispatchQueue.main.async { [weak self] in
                guard let self, desks.isEmpty, !terminating else { return }
                showChooser()
            }
        } else if let next = NSApp.orderedWindows.compactMap({ $0.windowController as? WorkspaceWindow })
            .first(where: { desks[$0.workspace] != nil }) ?? desks.values.first {
            remember(next.workspace)
        }
    }

    private func show(_ input: URL) throws {
        guard let (executable, lua) = resources else { return }
        let url = input.standardizedFileURL.resolvingSymlinksInPath()
        let file = try url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory != true
        if file && !["md", "markdown"].contains(url.pathExtension.lowercased()) {
            throw NvimError(message: "Choose a folder or a Markdown note.")
        }
        var root = url
        if file {
            root = url.deletingLastPathComponent()
            var ancestor = root
            while ancestor.path != "/" {
                if desks[ancestor] != nil || FileManager.default.fileExists(atPath: ancestor.appendingPathComponent(".git").path) {
                    root = ancestor
                    break
                }
                ancestor.deleteLastPathComponent()
            }
        }
        let relative = file ? String(url.path.dropFirst(root.path == "/" ? 1 : root.path.count + 1)) : nil
        if let existing = desks[root] {
            existing.showWindow(nil)
            existing.window?.makeKeyAndOrderFront(nil)
            if let relative { existing.requestNote(relative) }
            return
        }
        let desk = try WorkspaceWindow(root: root, engineURL: executable, lua: lua, benchmark: benchmark)
        desks[root] = desk
        desk.didClose = { [weak self] in self?.deskClosed(root) }
        do { try desk.start() }
        catch { desks.removeValue(forKey: root); throw error }
        chooser?.close()
        chooser = nil
        if let relative { desk.requestNote(relative) }
        desk.showWindow(nil)
        desk.window?.makeKeyAndOrderFront(nil)
        remember(root)
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        guard launched else { pendingURLs += urls; return }
        for url in urls {
            do { try show(url) } catch { report(error) }
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        if !hasVisibleWindows {
            if let desk = desks.values.first { desk.window?.deminiaturize(nil); desk.window?.makeKeyAndOrderFront(nil) }
            else { showChooser() }
        }
        return true
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard !desks.isEmpty else { return .terminateNow }
        guard !terminating else { return .terminateLater }
        terminating = true
        var remaining = desks.count
        var saved = true
        for desk in desks.values {
            desk.flushForExit { [weak self] ok in
                saved = saved && ok
                remaining -= 1
                if remaining == 0 {
                    DispatchQueue.main.async {
                        if !saved { self?.terminating = false }
                        sender.reply(toApplicationShouldTerminate: saved)
                    }
                }
            }
        }
        return .terminateLater
    }

    @objc private func closeNoteOrWindow() {
        if let desk = current { desk.removeFromDesk() }
        else { NSApp.keyWindow?.performClose(nil) }
    }

    @objc private func closeDesk() { current?.window?.performClose(nil) }

    @objc private func chooseTheme(_ sender: NSMenuItem) {
        guard let value = sender.representedObject as? String, let selected = Theme(rawValue: value) else { return }
        defaults.set(selected.rawValue, forKey: "deskAppearance")
        NSApp.appearance = selected.appearance
    }

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        switch menuItem.action {
        case #selector(chooseTheme(_:)):
            menuItem.state = (menuItem.representedObject as? String) == theme.rawValue ? .on : .off
            return true
        case #selector(closeNoteOrWindow):
            menuItem.title = current == nil ? "Close Window" : "Close Note"
            return NSApp.keyWindow?.attachedSheet == nil && NSApp.keyWindow != nil
        case #selector(closeDesk):
            return current != nil && current?.window?.attachedSheet == nil
        default: return true
        }
    }

    @objc private func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.prompt = "Open Desk"
        if panel.runModal() == .OK, let url = panel.url {
            do { try show(url) } catch { report(error) }
        }
    }

    @objc private func help() {
        let alert = NSAlert()
        alert.messageText = "Writing on your desk"
        alert.informativeText = """
        ⌘J    Write in the margin. Press it again to return to the same character.
        ⌥Return    Jump from a jot to the line it came from.
        ⌘N    Start a page. Drag any jot out by its dot to turn it into a page.
        ⌘P    Place a Markdown file on this desk. ⌘D opens today’s note.
        ⌘K    Search files, headings, text and marks. ⌘2 opens your tasks.
        ⇧⌘J    Capture a task. Space x makes or toggles a task at the cursor.
        ⌘Return    Write in full screen. Press again to restore the desk and its previous window size.
        Ctrl-Tab    Jump back to the last note you used. Repeat to alternate.

        In Normal mode, hold Space and press h, j, k, or l to move between notes. Release Space to move the text cursor again. ⌥h/j/k/l and Ctrl-W then h/j/k/l also move between notes. Hold Shift too to move the note. Press i to write.

        Open the map with ⌘1 or Space Space. Use h/j/k/l to select a card and Return to open it, or type its letter label. Esc returns to your note. To mark a passage, use ma in Normal mode. Its line appears on the map, and opening the card takes you there. Inside the file, 'a jumps to the line and `a to the exact position.

        Pinch or use ⌘+ / ⌘− to zoom the canvas. In a maximized note, ⌘+ / ⌘− adjust the writing font for all desks and future launches. ⌘0 restores 18 pt there, or 100% on the canvas.

        Return on a # heading creates or opens its topic. ⌘W closes the current note and keeps its file. ⇧⌘W closes the desk. Use the note’s ••• menu to rename its file or move it to Trash.
        """
        alert.runModal()
    }

    private func report(_ error: Error) {
        NSLog("Vimnotes: %@", error.localizedDescription)
        let alert = NSAlert(error: error)
        alert.runModal()
    }

    private func installMenu() {
        let bar = NSMenu()
        func menu(_ title: String) -> NSMenu {
            let item = bar.addItem(withTitle: title, action: nil, keyEquivalent: "")
            let submenu = NSMenu(title: title)
            item.submenu = submenu
            return submenu
        }
        @discardableResult
        func item(_ menu: NSMenu, _ title: String, _ action: Selector, _ key: String = "", _ target: AnyObject? = nil) -> NSMenuItem {
            let item = menu.addItem(withTitle: title, action: action, keyEquivalent: key)
            item.target = target
            return item
        }
        let app = menu("Vimnotes")
        item(app, "About Vimnotes Margins", #selector(NSApplication.orderFrontStandardAboutPanel(_:)))
        app.addItem(.separator())
        item(app, "Hide Vimnotes Margins", #selector(NSApplication.hide(_:)), "h")
        item(app, "Quit Vimnotes Margins", #selector(NSApplication.terminate(_:)), "q")
        let file = menu("File")
        item(file, "Open Workspace…", #selector(chooseFolder), "o", self)
        item(file, "Open Example Desk", #selector(openExampleDesk), "", self)
        item(file, "Today’s Note", #selector(WorkspaceWindow.today), "d")
        item(file, "New Page", #selector(WorkspaceWindow.newPage), "n")
        item(file, "Place a Note…", #selector(WorkspaceWindow.placeNote), "p")
        item(file, "Place Another View of This Note", #selector(WorkspaceWindow.duplicateView))
        file.addItem(.separator())
        item(file, "Save Notes", #selector(WorkspaceWindow.saveNotes), "s")
        item(file, "Set Page Cover…", #selector(WorkspaceWindow.chooseCover))
        item(file, "Rename File…", #selector(WorkspaceWindow.renameNote))
        item(file, "Move File to Trash…", #selector(WorkspaceWindow.trashNote))
        item(file, "Show Workspace in Finder", #selector(WorkspaceWindow.revealFolder))
        file.addItem(.separator())
        item(file, "Close Note", #selector(closeNoteOrWindow), "w", self)
        item(file, "Close Desk", #selector(closeDesk), "w", self).keyEquivalentModifierMask = [.command, .shift]
        let edit = menu("Edit")
        item(edit, "Undo", Selector(("undo:")), "z")
        item(edit, "Redo", Selector(("redo:")), "Z")
        edit.addItem(.separator())
        item(edit, "Cut", #selector(NSText.cut(_:)), "x")
        item(edit, "Copy", #selector(NSText.copy(_:)), "c")
        item(edit, "Paste", #selector(NSText.paste(_:)), "v")
        item(edit, "Select All", #selector(NSResponder.selectAll(_:)), "a")
        let desk = menu("Desk")
        item(desk, "Search Workspace…", #selector(WorkspaceWindow.findInWorkspace), "k")
        item(desk, "Review Open Tasks", #selector(WorkspaceWindow.reviewTasks), "2")
        desk.addItem(.separator())
        item(desk, "New Task in Margin", #selector(WorkspaceWindow.newTask), "j").keyEquivalentModifierMask = [.command, .shift]
        item(desk, "Jot Beside or Return", #selector(WorkspaceWindow.jot), "j")
        desk.addItem(.separator())
        item(desk, "Jump to Source Line", #selector(WorkspaceWindow.jumpToSource), "\r").keyEquivalentModifierMask = .option
        item(desk, "Make Jot a Page", #selector(WorkspaceWindow.promoteJot))
        item(desk, "Last Used Note", #selector(WorkspaceWindow.previousActiveNote), "\t").keyEquivalentModifierMask = .control
        item(desk, "Previous Note", #selector(WorkspaceWindow.previousNote), "[")
        item(desk, "Next Note", #selector(WorkspaceWindow.nextNote), "]")
        let view = menu("View")
        item(view, "Maximize Note", #selector(WorkspaceWindow.toggleMaximized), "\r")
        item(view, "Desk Overview", #selector(WorkspaceWindow.toggleOverview), "1")
        view.addItem(.separator())
        item(view, "Zoom In", #selector(WorkspaceWindow.zoomIn), "+")
        item(view, "Zoom Out", #selector(WorkspaceWindow.zoomOut), "-")
        item(view, "Actual Size", #selector(WorkspaceWindow.actualSize), "0")
        view.addItem(.separator())
        let appearanceMenu = NSMenu(title: "Appearance")
        view.addItem(withTitle: "Appearance", action: nil, keyEquivalent: "").submenu = appearanceMenu
        for option in Theme.allCases {
            item(appearanceMenu, option.rawValue, #selector(chooseTheme(_:)), "", self).representedObject = option.rawValue
        }
        let window = menu("Window")
        item(window, "Minimize", #selector(NSWindow.performMiniaturize(_:)), "m")
        item(window, "Zoom Window", #selector(NSWindow.performZoom(_:)))
        item(window, "Bring All to Front", #selector(NSApplication.arrangeInFront(_:)))
        NSApp.windowsMenu = window
        let helpMenu = menu("Help")
        item(helpMenu, "Writing on Your Desk", #selector(help), "", self)
        NSApp.helpMenu = helpMenu
        NSApp.mainMenu = bar
    }
}
