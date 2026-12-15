import Foundation

/// A writable desk on first launch. Only create the sample when its folder
/// is new, so deletions and edits made while trying the preview stay put.
enum ExampleDesk {
    static var folder: URL {
        WorkspaceStore.applicationDirectory.appendingPathComponent("After midnight", isDirectory: true)
    }

    static func open(at directory: URL = folder, stateDirectory: URL? = nil) throws -> URL {
        let fm = FileManager.default
        if fm.fileExists(atPath: directory.path) { return directory }
        let parent = directory.deletingLastPathComponent()
        let staging = parent.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: staging.appendingPathComponent("notes"), withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: staging) }
        var desk = DeskState()
        func write(_ path: String, _ text: String) throws -> DeskSnapshot {
            try Data((text + "\n").utf8).write(to: staging.appendingPathComponent(path))
            let lines = text.components(separatedBy: "\n")
            var snapshot = DeskSnapshot(id: UUID().uuidString.lowercased(), path: path)
            snapshot.lines = lines
            snapshot.excerpt = Array(lines.prefix(4))
            snapshot.title = lines[0]
            snapshot.totalLines = lines.count
            return snapshot
        }

        var draft = try write("The last train.md", """
        At 11:48, the station belongs to the people
        who work there.

        A woman in a navy coat walks the platform,
        folding the yellow flags away. The vending
        machines are suddenly very loud.

        I came here to write about departures.
        I keep watching the people who stay.
        """)
        draft.line = 8
        draft.column = 11
        draft.excerpt = Array(draft.lines.suffix(2))
        desk.cards.append(DeskCard(x: 0, y: 0, snapshot: draft, jumpSlot: 0, cover: PageCover.nightService))
        desk.activeID = draft.id
        let sounds = try write("Field recordings.md", """
        23:16    Coin tray, ticket machine
        23:29    Bicycle bells under the tracks
        23:48    Two whistles, then the river
        """)
        desk.cards.append(DeskCard(x: 0, y: 381, snapshot: sounds, jumpSlot: 1))
        let jots = [
            ("first-line", "Try opening with the sound of the flags."),
            ("ask-ren", "- [ ] Ask Ren who turns the platform lights off."),
            ("blue-hour", "Go back at dawn. Same bench, other direction."),
            ("film", "- [x] Pick up the contact sheets."),
            ("ambient", "- [ ] Record thirty seconds of quiet after the last train."),
            ("ending", "What if the end of the story is the first train of the morning?")
        ]
        let sourceRows = [5, 4, 1, 8, 6, 9]
        for (index, entry) in jots.enumerated().reversed() {
            let (name, text) = entry
            let note = try write("notes/\(name).md", text)
            desk.addJot(beside: draft.id, snapshot: note)
            desk.cards[desk.cards.count - 1].jumpSlot = index + 2
            let row = sourceRows[index]
            desk.cards[desk.cards.count - 1].source = JotSource(id: draft.id, path: draft.path, row: row,
                                                               column: 0, quote: draft.lines[row - 1])
        }
        try fm.moveItem(at: staging, to: directory)
        try WorkspaceStore(root: directory, stateDirectory: stateDirectory).save(desk)
        return directory
    }
}
