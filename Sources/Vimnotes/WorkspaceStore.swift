import CoreGraphics
import CryptoKit
import Foundation

/// A single window on a buffer. Two cards may show the same path at different lines.
struct DeskSnapshot: Codable, Equatable, Sendable {
    var id: String
    var path: String
    var title: String
    var lines: [String]
    var excerpt: [String]
    var line: Int
    var column: Int
    var topline: Int
    var leftcol: Int
    var mode: String
    var modified: Bool
    var totalLines: Int
    /// Neovim's wrapped document height, capped at the largest card.
    var wrappedRows: Int?
    /// Visible text rows after wrapping and tab expansion, including a scrolled top line.
    var screenLines: [String]?
    /// Lowercase Vim marks use one-based rows and zero-based UTF-8 byte columns.
    var marks: [String: [Int]]?
    var markOrder: String?
    var featuredMark: String?
    var markedLine: String?
    var markFileStamp: String?
    var view: [String: Int]

    init(id: String, path: String = "") {
        self.id = id
        self.path = path
        title = path.isEmpty ? "" : URL(fileURLWithPath: path).deletingPathExtension().lastPathComponent
        lines = []
        excerpt = []
        line = 1
        column = 0
        topline = 1
        leftcol = 0
        mode = "n"
        modified = false
        totalLines = 1
        view = [:]
    }

    init(payload: [String: Any]) {
        self.init(id: payload["id"] as? String ?? "", path: payload["path"] as? String ?? "")
        title = payload["title"] as? String ?? title
        lines = payload["lines"] as? [String] ?? []
        line = max(1, payload["line"] as? Int ?? 1)
        column = max(0, payload["column"] as? Int ?? 0)
        topline = max(1, payload["topline"] as? Int ?? 1)
        leftcol = max(0, payload["leftcol"] as? Int ?? 0)
        mode = payload["mode"] as? String ?? "n"
        modified = payload["modified"] as? Bool ?? false
        totalLines = max(1, payload["totalLines"] as? Int ?? lines.count)
        wrappedRows = payload["wrappedRows"] as? Int
        screenLines = payload["screenLines"] as? [String]
        marks = payload["marks"] as? [String: [Int]]
        markOrder = payload["markOrder"] as? String
        featuredMark = payload["featuredMark"] as? String
        markedLine = payload["markedLine"] as? String
        markFileStamp = payload["markFileStamp"] as? String
        let start = min(lines.count, max(0, line - topline - 1))
        excerpt = payload["excerpt"] as? [String] ?? Array(lines.dropFirst(start).prefix(3))
        view = payload["view"] as? [String: Int] ?? [:]
        for key in ["curswant", "skipcol", "topfill", "coladd"] {
            if let value = payload[key] as? Int { view[key] = value }
        }
    }

    var restore: [String: Any] {
        var fields: [String: Any] = view
        fields["view"] = view
        fields["line"] = line
        fields["column"] = column
        fields["topline"] = topline
        fields["leftcol"] = leftcol
        fields["mode"] = mode
        fields["marks"] = marks
        fields["markOrder"] = markOrder
        fields["featuredMark"] = featuredMark
        fields["markFileStamp"] = markFileStamp
        return fields
    }

    var featuredPassage: (mark: String, text: String)? {
        guard let featuredMark, let row = marks?[featuredMark]?.first, let markedLine else { return nil }
        let text = markedLine.trimmingCharacters(in: .whitespacesAndNewlines)
        return (featuredMark, text.isEmpty ? "Line \(row)" : text)
    }
}

struct JotSource: Codable, Equatable, Sendable {
    let id: String
    var path: String
    let row: Int
    let column: Int
    let quote: String

    var label: String {
        let name = path.isEmpty ? "Untitled" : ((path as NSString).lastPathComponent as NSString).deletingPathExtension
        return "\(name) · \(row)"
    }
}

struct DeskCard: Codable, Identifiable, Equatable, Sendable {
    static let width: CGFloat = 530
    static let maximumHeight: CGFloat = 69 + 16 * 21
    var id: String { snapshot.id }
    var x: CGFloat
    var y: CGFloat
    var snapshot: DeskSnapshot
    // A margin is anchored to a page until its jots are moved out individually.
    var marginID: String?
    var jumpSlot: Int?
    // Covers are view settings. Markdown stays portable across machines.
    var cover: String?
    var source: JotSource?
    static let coverHeight: CGFloat = 78
    var coverInset: CGFloat { !isJot && cover != nil ? Self.coverHeight : 0 }
    static let jotWidth: CGFloat = 348
    static let marginGap: CGFloat = 44
    static let marginHeader: CGFloat = 43
    static let jotGap: CGFloat = 4
    var isJot: Bool { marginID != nil }

    var frame: CGRect {
        let contentRows = max(1, snapshot.wrappedRows ?? snapshot.totalLines)
        if isJot {
            let rows = min(9, contentRows)
            return CGRect(x: x, y: y, width: Self.jotWidth, height: 14 + 21 * CGFloat(max(2, rows)))
        }
        let rows = min(15, contentRows) + 1 // One extra Neovim grid row for its command line.
        return CGRect(x: x, y: y, width: Self.width, height: 69 + CGFloat(rows) * 21 + coverInset)
    }
}

struct DeskState: Codable, Equatable, Sendable {
    var cards: [DeskCard] = []
    var activeID: String?
    var jotReturnID: String?
    var viewportX: CGFloat = 0
    var viewportY: CGFloat = 0
    // Optional on disk so desks saved before zoom keep their layout.
    private var zoomScale: CGFloat?
    static let zoomRange: ClosedRange<CGFloat> = 0.5...2.5
    static let defaultZoom: CGFloat = 1.25
    var zoom: CGFloat {
        get { Self.clampedZoom(zoomScale ?? Self.defaultZoom) }
        set { zoomScale = Self.clampedZoom(newValue) }
    }

    static func clampedZoom(_ scale: CGFloat) -> CGFloat {
        guard scale.isFinite else { return defaultZoom }
        return min(zoomRange.upperBound, max(zoomRange.lowerBound, scale))
    }

    private static let gutter: CGFloat = 32

    @discardableResult
    mutating func add(path: String = "", beside id: String? = nil) -> String {
        let snapshot = DeskSnapshot(id: UUID().uuidString.lowercased(), path: path)
        let anchor = cards.first { $0.id == (id ?? activeID) } ?? cards.last
        let position = anchor.map { freePosition(toRightOf: $0) } ?? .zero
        cards.append(DeskCard(x: position.x, y: position.y, snapshot: snapshot, jumpSlot: nextSlot()))
        return snapshot.id
    }

    // Assignments survive closing an unrelated view and reopening the desk.
    private func nextSlot() -> Int {
        let taken = Set(cards.enumerated().map { $0.element.jumpSlot ?? $0.offset })
        return (0...cards.count).first { !taken.contains($0) } ?? cards.count
    }

    @discardableResult
    mutating func addJot(beside id: String, snapshot: DeskSnapshot? = nil) -> String {
        guard let anchor = cards.first(where: { $0.id == id }) else { return add() }
        let jot = snapshot ?? DeskSnapshot(id: UUID().uuidString.lowercased())
        let preferredX = anchor.frame.maxX + DeskCard.marginGap
        let shared = cards.first { $0.isJot && abs($0.x - preferredX) < 1 }
        let owner = anchor.marginID ?? shared?.marginID ?? anchor.id
        let siblings = cards.filter { $0.marginID == owner }
        var x = siblings.first?.x ?? preferredX
        let top = siblings.map(\.y).min() ?? anchor.y + DeskCard.marginHeader
        if siblings.isEmpty {
            // Pre-existing free pages can already be in the preferred spot.
            for other in cards.sorted(by: { $0.x < $1.x }) where other.frame.maxY > anchor.y {
                if other.frame.maxX > x && other.x < x + DeskCard.jotWidth {
                    x = other.frame.maxX + DeskCard.marginGap
                }
            }
        }
        cards.append(DeskCard(x: x, y: top, snapshot: jot, marginID: owner, jumpSlot: nextSlot()))
        reflowMargin(owner, from: top)
        return jot.id
    }

    /// The capture position stays fixed. Older notes move just far enough to
    /// leave room for the actual lines of the new thought.
    private mutating func reflowMargin(_ owner: String, from top: CGFloat) {
        var y = top
        for i in cards.indices.reversed() where cards[i].marginID == owner {
            cards[i].y = y
            y += cards[i].frame.height + DeskCard.jotGap
        }
    }

    mutating func reorderJot(_ id: String, down: Bool) {
        guard let i = cards.firstIndex(where: { $0.id == id }), let owner = cards[i].marginID else { return }
        let stack = cards.indices.reversed().filter { cards[$0].marginID == owner }
        guard let offset = stack.firstIndex(of: i), let first = stack.first else { return }
        let to = offset + (down ? 1 : -1)
        guard stack.indices.contains(to) else { return }
        let top = cards[first].y
        cards.swapAt(i, stack[to])
        reflowMargin(owner, from: top)
    }

    mutating func removeViews(_ ids: Set<String>) {
        var tops: [String: CGFloat] = [:]
        for card in cards where ids.contains(card.id) {
            guard let owner = card.marginID else { continue }
            tops[owner] = min(tops[owner] ?? card.y, card.y)
        }
        cards.removeAll { ids.contains($0.id) }
        for (owner, y) in tops {
            let first = cards.last(where: { $0.marginID == owner })?.y ?? y
            reflowMargin(owner, from: min(first, y))
        }
    }

    @discardableResult
    mutating func addPage(path: String = "", beside id: String? = nil) -> String {
        guard let anchor = cards.first(where: { $0.id == (id ?? activeID) }) else { return add(path: path) }
        let page = cards.first(where: { $0.id == anchor.marginID }) ?? anchor
        let position = pagePosition(below: page)
        let snapshot = DeskSnapshot(id: UUID().uuidString.lowercased(), path: path)
        cards.append(DeskCard(x: position.x, y: position.y, snapshot: snapshot, jumpSlot: nextSlot()))
        return snapshot.id
    }

    private func pagePosition(below page: DeskCard) -> CGPoint {
        var y = page.frame.maxY + Self.gutter
        for other in cards.sorted(by: { $0.y < $1.y }) where
            other.x < page.x + DeskCard.width && other.frame.maxX > page.x &&
            other.y < y + DeskCard.maximumHeight && other.frame.maxY > y {
            y = other.frame.maxY + Self.gutter
        }
        return CGPoint(x: page.x, y: y)
    }

    mutating func makePage(_ id: String, at location: CGPoint? = nil) {
        guard let i = cards.firstIndex(where: { $0.id == id }), let group = cards[i].marginID else { return }
        let first = cards.last(where: { $0.marginID == group })?.y ?? cards[i].y
        let owner = cards.first(where: { $0.id == group }) ?? cards[i]
        let position = location ?? pagePosition(below: owner)
        cards[i].marginID = nil
        cards[i].x = position.x
        cards[i].y = position.y
        reflowMargin(group, from: first)
    }

    mutating func setCover(_ cover: String?, on id: String) {
        guard let index = cards.firstIndex(where: { $0.id == id && !$0.isJot }) else { return }
        let before = cards[index].frame
        cards[index].cover = cover
        accommodateChange(at: index, from: before)
    }

    mutating func apply(_ snapshot: DeskSnapshot) {
        guard let index = cards.firstIndex(where: { $0.id == snapshot.id }) else { return }
        let before = cards[index].frame
        cards[index].snapshot = snapshot
        accommodateChange(at: index, from: before)
    }

    private mutating func accommodateChange(at index: Int, from before: CGRect) {
        let after = cards[index].frame
        guard before.height != after.height else { return }
        if let owner = cards[index].marginID,
           let first = cards.last(where: { $0.marginID == owner }) {
            reflowMargin(owner, from: first.y)
        } else if after.height > before.height {
            // Grow a vertical stack without covering an existing page.
            let column = cards.filter { !$0.isJot && $0.x == before.minX && $0.y >= before.maxY }
            var bottom = after.maxY
            for page in column.sorted(by: { $0.y < $1.y }) {
                guard page.y < bottom + Self.gutter else { break }
                move(id: page.id, to: CGPoint(x: page.x, y: bottom + Self.gutter))
                bottom += Self.gutter + page.frame.height
            }
        }
    }

    mutating func move(id: String, to point: CGPoint) {
        guard point.x.isFinite, point.y.isFinite,
              let index = cards.firstIndex(where: { $0.id == id }) else { return }
        if cards[index].isJot {
            makePage(id, at: point)
            return
        }
        let dx = point.x - cards[index].x, dy = point.y - cards[index].y
        for i in cards.indices where i == index || cards[i].marginID == id {
            cards[i].x += dx
            cards[i].y += dy
        }
    }

    /// Direction follows the card headers, which stay put when a note grows.
    /// The overview supplies its displayed frames because narrow windows can
    /// reflow the same notes into a different arrangement.
    func neighbor(of id: String, direction: String, in frames: [String: CGRect]? = nil) -> String? {
        guard ["h", "j", "k", "l"].contains(direction),
              let source = cards.first(where: { $0.id == id }) else { return nil }
        let origin = frames?[id] ?? source.frame
        let horizontal = direction == "h" || direction == "l"
        let sign: CGFloat = direction == "h" || direction == "k" ? -1 : 1
        var best: (id: String, rank: (Int, CGFloat, CGFloat))?
        for card in cards where card.id != id {
            let rect = frames?[card.id] ?? card.frame
            let dx = rect.midX - origin.midX
            let dy = rect.minY - origin.minY
            let forward = sign * (horizontal ? dx : dy)
            guard forward > 0 else { continue }

            let overlapX = min(rect.maxX, origin.maxX) - max(rect.minX, origin.minX)
            let overlapY = min(rect.maxY, origin.maxY) - max(rect.minY, origin.minY)
            let overlap = horizontal ? overlapY : overlapX
            let axialGap = -(horizontal ? overlapX : overlapY)
            let lateral = abs(horizontal ? dy : dx)
            // A card beyond the facing edge and sharing the same lane can be
            // reached directly. Diagonals must lie within a 45-degree cone.
            guard (overlap > 0 && axialGap >= 0) || lateral <= forward else { continue }
            let edgeDistance = hypot(max(0, axialGap), max(0, -overlap))
            let rank = (overlap > 0 ? 0 : 1, edgeDistance, hypot(forward, lateral))
            if let best, best.rank <= rank { continue }
            best = (card.id, rank)
        }
        return best?.id
    }

    /// Find the closest free slot in the half-plane to the right, reserving vertical
    /// growing room for one-line notes. Existing positions never change.
    private func freePosition(toRightOf anchor: DeskCard) -> CGPoint {
        let preferred = CGPoint(x: anchor.frame.maxX + Self.gutter, y: anchor.y)
        let width = DeskCard.width + Self.gutter
        let height = DeskCard.maximumHeight + Self.gutter
        let obstacles = cards.map { CGRect(x: $0.x, y: $0.y, width: width, height: height) }
        var best = CGPoint(x: max(preferred.x, obstacles.map(\.maxX).max() ?? preferred.x), y: preferred.y)
        var bestDistance = hypot(best.x - preferred.x, best.y - preferred.y)
        let columns = Set([preferred.x] + obstacles.map(\.maxX).filter { $0 >= preferred.x })
        for column in columns.sorted() {
            guard column - preferred.x <= bestDistance else { continue }
            let blocked = obstacles.filter { $0.maxX > column && $0.minX < column + width }
            let rows = Set([preferred.y] + blocked.flatMap { [$0.maxY, $0.minY - height] })
            for row in rows.sorted(by: >) {
                let distance = hypot(column - preferred.x, row - preferred.y)
                guard distance < bestDistance else { continue }
                guard !blocked.contains(where: { $0.maxY > row && $0.minY < row + height }) else { continue }
                best = CGPoint(x: column, y: row)
                bestDistance = distance
            }
        }
        return best
    }
}

/// Desk state belongs to this machine. Neither the index nor the arrangement is
/// written to a user's checkout. Use a separate store for each canonical root.
final class WorkspaceStore: Sendable {
    static var applicationDirectory: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Vimnotes Margins", isDirectory: true)
    }
    let root: URL
    private let stateFile: URL
    var draftDirectory: URL { stateFile.deletingPathExtension().appendingPathExtension("drafts") }

    init(root: URL, stateDirectory: URL? = nil) {
        self.root = root.standardizedFileURL.resolvingSymlinksInPath()
        let directory = stateDirectory ?? Self.applicationDirectory.appendingPathComponent("Desks", isDirectory: true)
        let digest = SHA256.hash(data: Data(self.root.path.utf8))
        let name = digest.map { String(format: "%02x", $0) }.joined()
        stateFile = directory.appendingPathComponent(name).appendingPathExtension("json")
    }

    var hasSavedDesk: Bool { FileManager.default.fileExists(atPath: stateFile.path) }

    private struct RecoveryRecord: Decodable {
        let path: String?
        let lines: [String]?
    }

    /// A crash can happen before the first layout save, or just after the
    /// Markdown write. The per-view record covers both sides of that handoff.
    func recoverDrafts(into state: inout DeskState) throws {
        for (id, record) in try records() {
            let path = record.path ?? ""
            if !path.isEmpty && !FileManager.default.fileExists(atPath: root.appendingPathComponent(path).path) { continue }
            var snapshot = DeskSnapshot(id: id, path: path)
            if let lines = record.lines {
                snapshot.title = lines.first ?? ""
                snapshot.lines = Array(lines.prefix(16))
                snapshot.totalLines = lines.count
                snapshot.modified = true
            }
            if let index = state.cards.firstIndex(where: { $0.id == id }) {
                guard state.cards[index].snapshot.path.isEmpty else { continue }
                snapshot.line = state.cards[index].snapshot.line
                snapshot.column = state.cards[index].snapshot.column
                snapshot.topline = state.cards[index].snapshot.topline
                state.apply(snapshot)
            } else if let origin = state.activeID {
                state.addJot(beside: origin, snapshot: snapshot)
            } else {
                state.cards.append(DeskCard(x: 0, y: 0, snapshot: snapshot, jumpSlot: 0))
                state.activeID = id
            }
        }
    }

    private func records() throws -> [(String, RecoveryRecord)] {
        guard FileManager.default.fileExists(atPath: draftDirectory.path) else { return [] }
        let files = try FileManager.default.contentsOfDirectory(at: draftDirectory, includingPropertiesForKeys: nil)
        return try files.compactMap { url in
            let id = url.deletingPathExtension().lastPathComponent
            guard url.pathExtension == "json", UUID(uuidString: id) != nil else { return nil }
            do {
                return (id, try JSONDecoder().decode(RecoveryRecord.self, from: Data(contentsOf: url)))
            } catch let error as CocoaError where error.code == .fileReadNoSuchFile { return nil }
        }
    }

    func load() throws -> DeskState {
        do {
            return try JSONDecoder().decode(DeskState.self, from: Data(contentsOf: stateFile))
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return DeskState()
        }
    }

    func save(_ state: DeskState) throws {
        try FileManager.default.createDirectory(at: stateFile.deletingLastPathComponent(), withIntermediateDirectories: true)
        let data = try JSONEncoder().encode(state)
        try data.write(to: stateFile, options: .atomic)
        // Clean completed receipts only after the new path is durable.
        for (id, record) in try records() {
            if let path = record.path, state.cards.contains(where: { $0.id == id && $0.snapshot.path == path }) {
                try? FileManager.default.removeItem(at: draftDirectory.appendingPathComponent(id + ".json"))
            }
        }
    }

    func markdownPaths() async -> [String] {
        let root = self.root
        let scan = Task.detached(priority: .utility) {
            Self.scanMarkdown(in: root)
        }
        return await withTaskCancellationHandler {
            await scan.value
        } onCancel: {
            scan.cancel()
        }
    }

    private static func scanMarkdown(in root: URL) -> [String] {
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .isSymbolicLinkKey]
        guard let entries = FileManager.default.enumerator(at: root, includingPropertiesForKeys: Array(keys),
                                                           options: [.skipsHiddenFiles, .skipsPackageDescendants]) else { return [String]() }
        var paths: [String] = []
        for case let file as URL in entries {
            if Task.isCancelled { return [] }
            guard let attributes = try? file.resourceValues(forKeys: keys) else { continue }
            // URL enumeration does not traverse symlinks. Calling skipDescendants on
            // a link may suppress the next real directory on macOS.
            guard attributes.isSymbolicLink != true, attributes.isRegularFile == true,
                  ["md", "markdown"].contains(file.pathExtension.lowercased()) else { continue }
            // Directory enumeration may spell a root differently (e.g. /private/tmp).
            paths.append(file.pathComponents.suffix(entries.level).joined(separator: "/"))
        }
        return paths.sorted()
    }
}
