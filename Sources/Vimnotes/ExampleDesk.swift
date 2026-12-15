import Foundation

/// A writable desk on first launch. Only create the sample when its folder
/// is new, so deletions and edits made while trying the preview stay put.
enum ExampleDesk {
    static var folder: URL {
        WorkspaceStore.applicationDirectory.appendingPathComponent("My notes", isDirectory: true)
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

        var week = try write("This week.md", """
        Mon   Drop the bike off before work
        Thu   Pottery class at 7
        Sat   Day trip with Ren

        # [Kamakura](Kamakura.md)

        Something to look up
        Why did the blue glaze crack as it cooled?
        """)
        week.line = 5
        week.column = 3
        week.excerpt = Array(week.lines.prefix(3))
        desk.cards.append(DeskCard(x: 0, y: 0, snapshot: week, jumpSlot: 0, cover: PageCover.nightService))
        desk.activeID = week.id
        let trip = try write("Kamakura.md", """
        Meet at Kita-Kamakura around 10.
        Walk to Engaku-ji, then down to the sea.
        Rain plan — café and the art museum.
        """)
        desk.cards.append(DeskCard(x: 0, y: 360, snapshot: trip, jumpSlot: 1))
        let jots = [
            ("ask-ren", "- [ ] Ask Ren which train works for her."),
            ("glaze", "The tiny cracks might be called crazing."),
            ("bike-lights", "- [x] Charge the bike lights."),
            ("camera", "Take the small camera this time."),
            ("studio", "- [ ] Bring the blue bowl to class."),
            ("next-trip", "Save the coastal walk for a quiet weekday.")
        ]
        let sourceRows = [3, 8, 1, 5, 2, 5]
        for (index, entry) in jots.enumerated().reversed() {
            let (name, text) = entry
            let note = try write("notes/\(name).md", text)
            desk.addJot(beside: week.id, snapshot: note)
            desk.cards[desk.cards.count - 1].jumpSlot = index + 2
            let row = sourceRows[index]
            desk.cards[desk.cards.count - 1].source = JotSource(id: week.id, path: week.path, row: row,
                                                               column: 0, quote: week.lines[row - 1])
        }
        try fm.moveItem(at: staging, to: directory)
        try WorkspaceStore(root: directory, stateDirectory: stateDirectory).save(desk)
        return directory
    }
}
