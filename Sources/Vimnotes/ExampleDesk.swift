import Foundation

/// A writable canvas on first launch. Only create the sample when its folder
/// is new, so deletions and edits made while trying the preview stay put.
enum ExampleDesk {
    static var folder: URL {
        WorkspaceStore.applicationDirectory.appendingPathComponent("My canvas", isDirectory: true)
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

        func place(_ note: DeskSnapshot, _ x: CGFloat, _ y: CGFloat, _ width: CGFloat,
                   compact: Bool = false, cover: String? = nil, source: JotSource? = nil) {
            desk.cards.append(DeskCard(x: x, y: y, snapshot: note, jumpSlot: desk.cards.count,
                                       cover: cover, source: source, noteWidth: width, hidesTitle: compact))
        }

        desk.fitOnOpen = true
        var week = try write("This week.md", """
        Mon   Bike shop at 9
        Thu   Pottery class
        Sat   Day trip with Ren

        # [Kamakura](Kamakura.md)
        """)
        week.line = 5
        week.column = 3
        week.excerpt = Array(week.lines.prefix(3))
        place(week, 0, 32, 290)
        desk.activeID = week.id

        let trip = try write("Kamakura.md", """
        Meet at Kita-Kamakura at 10.
        Walk from the temple to the sea.
        Take the little train home.
        """)
        place(trip, 326, 0, 352, cover: PageCover.nightService)
        place(try write("Reading list.md", """
        The Summer Book
        Kitchen
        Ways of Seeing
        The Waves
        """), 720, 50, 242)
        place(try write("notes/ask-ren.md", "- [ ] Ask Ren which train works"), 337, 256, 285, compact: true,
              source: JotSource(id: week.id, path: week.path, row: 3, column: 0, quote: week.lines[2]))
        place(try write("notes/bike-lights.md", "- [x] Charge the bike lights"), 21, 257, 243, compact: true)
        place(try write("Studio.md", """
        Blue bowl, test 03
        Two coats of celadon.
        Fine cracks near the rim.
        """), 0, 351, 287)
        place(try write("notes/glaze.md", "What if I let the kiln cool more slowly next time?"),
              325, 426, 294, compact: true)
        place(try write("On film.md", """
        Finish the roll of HP5.
        Look for long shadows
        by the water.

        Pack the 35mm lens.
        """), 687, 274, 282)
        try fm.moveItem(at: staging, to: directory)
        try WorkspaceStore(root: directory, stateDirectory: stateDirectory).save(desk)
        return directory
    }
}
