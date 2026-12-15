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
    private static let legacyWidth: CGFloat = 530
    static let maximumHeight: CGFloat = 69 + 16 * 21
    var id: String { snapshot.id }
    var x: CGFloat
    var y: CGFloat
    var snapshot: DeskSnapshot
    var jumpSlot: Int?
    var cover: String?
    var source: JotSource?
    var noteWidth: CGFloat?
    var hidesTitle: Bool?
    static let coverHeight: CGFloat = 78
    static let regularWidth: CGFloat = 380
    static let quickWidth: CGFloat = 266
    static let widthRange: ClosedRange<CGFloat> = 210...960
    var coverInset: CGFloat { cover == nil ? 0 : Self.coverHeight }
    var isCompact: Bool { hidesTitle == true && cover == nil }

    var frame: CGRect {
        let width = noteWidth ?? Self.legacyWidth
        let rows = max(1, snapshot.wrappedRows ?? snapshot.totalLines)
        let height = isCompact ? 14 + 21 * CGFloat(min(16, max(2, rows)))
            : 69 + CGFloat(min(15, rows) + 1) * 21 + coverInset
        return CGRect(x: x, y: y, width: width, height: height)
    }
}

extension DeskCard {
    // Versions through 0.7 saved an owner on small notes. Import their exact
    // geometry once. Subsequent saves only describe the individual card.
    private enum LegacyKeys: String, CodingKey { case marginID }

    init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        let legacy = try decoder.container(keyedBy: LegacyKeys.self)
        let wasAttached = try legacy.decodeIfPresent(String.self, forKey: .marginID) != nil
        x = try fields.decode(CGFloat.self, forKey: .x)
        y = try fields.decode(CGFloat.self, forKey: .y)
        snapshot = try fields.decode(DeskSnapshot.self, forKey: .snapshot)
        jumpSlot = try fields.decodeIfPresent(Int.self, forKey: .jumpSlot)
        cover = try fields.decodeIfPresent(String.self, forKey: .cover)
        source = try fields.decodeIfPresent(JotSource.self, forKey: .source)
        noteWidth = try fields.decodeIfPresent(CGFloat.self, forKey: .noteWidth) ?? (wasAttached ? 348 : nil)
        hidesTitle = try fields.decodeIfPresent(Bool.self, forKey: .hidesTitle) ?? (wasAttached ? true : nil)
    }
}

struct DeskState: Codable, Equatable, Sendable {
    var cards: [DeskCard] = []
    var activeID: String?
    var jotReturnID: String?
    var viewportX: CGFloat = 0
    var viewportY: CGFloat = 0
    // Only a brand-new example requests a fit. Reopening uses its saved camera.
    var fitOnOpen: Bool?
    private var zoomScale: CGFloat?
    static let zoomRange: ClosedRange<CGFloat> = 0.05...2.5
    static let defaultZoom: CGFloat = 1.25
    var zoom: CGFloat {
        get { Self.clampedZoom(zoomScale ?? Self.defaultZoom) }
        set { zoomScale = Self.clampedZoom(newValue) }
    }

    static func clampedZoom(_ scale: CGFloat) -> CGFloat {
        guard scale.isFinite else { return defaultZoom }
        return min(zoomRange.upperBound, max(zoomRange.lowerBound, scale))
    }

    var extent: CGRect {
        cards.reduce(.null) { $0.union($1.frame) }
    }

    @discardableResult
    mutating func add(path: String = "", beside id: String? = nil, at point: CGPoint? = nil,
                      visible: CGRect? = nil, quick: Bool = false, snapshot: DeskSnapshot? = nil) -> String {
        let note = snapshot ?? DeskSnapshot(id: UUID().uuidString.lowercased(), path: path)
        var card = DeskCard(x: 0, y: 0, snapshot: note, jumpSlot: nextSlot(),
                            noteWidth: quick ? DeskCard.quickWidth : DeskCard.regularWidth,
                            hidesTitle: quick)
        if let point {
            card.x = point.x
            card.y = point.y
        } else if let anchor = cards.first(where: { $0.id == (id ?? activeID) }) ?? cards.last {
            let position = freePosition(for: card.frame.size, near: anchor.frame, visible: visible)
            card.x = position.x
            card.y = position.y
        }
        cards.append(card)
        return card.id
    }

    private func nextSlot() -> Int {
        let taken = Set(cards.enumerated().map { $0.element.jumpSlot ?? $0.offset })
        return (0...cards.count).first { !taken.contains($0) } ?? cards.count
    }

    // A file can be much taller than its empty placeholder. Finalize its position
    // using the first Neovim snapshot, before displaying it. Never reflow on edit.
    mutating func placeLoadedFile(_ id: String, beside anchorID: String, visible: CGRect?) {
        guard let index = cards.firstIndex(where: { $0.id == id }),
              let anchor = cards.first(where: { $0.id == anchorID }), id != anchorID else { return }
        let rect = cards[index].frame
        guard cards.contains(where: { $0.id != id && $0.frame.intersects(rect) }) ||
                visible?.contains(rect) == false else { return }
        var neighbors = self
        neighbors.cards.remove(at: index)
        let point = neighbors.freePosition(for: rect.size, near: anchor.frame, visible: visible)
        move(id: id, to: point)
    }

    // Sweep the occupied vertical intervals at each candidate x. Prefer a
    // fully visible space near the active note, in any direction. No earlier
    // note is moved, even when its neighbor grows or closes.
    private func freePosition(for size: CGSize, near origin: CGRect, visible: CGRect?) -> CGPoint {
        let gap: CGFloat = 20
        let right = origin.maxX + gap
        let left = origin.minX - gap - size.width
        var columns = [right, left, origin.minX, origin.maxX - size.width]
        if let visible {
            columns += [visible.minX, visible.maxX - size.width]
        }
        if cards.count < 100 {
            for card in cards {
                columns += [card.frame.maxX + gap, card.x - size.width - gap, card.x]
            }
        }
        let obstacles = cards.map { $0.frame.insetBy(dx: -gap, dy: -gap) }.sorted { $0.minY < $1.minY }
        var winner = CGPoint(x: right, y: origin.minY)
        var best: (Int, CGFloat, Int, CGFloat) = (Int.max, .infinity, Int.max, .infinity)
        var examined = Set<CGFloat>()
        for x in columns where examined.insert(x).inserted {
            func consider(_ start: CGFloat, _ end: CGFloat) {
                guard end - start >= size.height else { return }
                var y = min(max(origin.minY, start), end - size.height)
                if let visible, x >= visible.minX, x + size.width <= visible.maxX {
                    let top = max(visible.minY, start)
                    let bottom = min(visible.maxY, end)
                    if bottom - top >= size.height { y = min(max(origin.minY, top), bottom - size.height) }
                }
                let box = CGRect(origin: CGPoint(x: x, y: y), size: size)
                let outside = visible.map { $0.contains(box) ? 0 : 1 } ?? 0
                let dx = max(0, max(origin.minX - box.maxX, box.minX - origin.maxX))
                let dy = max(0, max(origin.minY - box.maxY, box.minY - origin.maxY))
                let side = x >= origin.maxX ? 0 : y >= origin.maxY ? 1 : x < origin.minX ? 2 : 3
                let rank = (outside, hypot(dx, dy), side, hypot(x - origin.minX, y - origin.minY))
                if rank < best { best = rank; winner = box.origin }
            }
            var start = -CGFloat.greatestFiniteMagnitude
            for rect in obstacles where rect.maxX > x && rect.minX < x + size.width {
                consider(start, rect.minY)
                start = max(start, rect.maxY)
            }
            consider(start, .greatestFiniteMagnitude)
        }
        return winner
    }

    mutating func removeViews(_ ids: Set<String>) {
        cards.removeAll { ids.contains($0.id) }
    }

    mutating func setCover(_ cover: String?, on id: String) {
        guard let index = cards.firstIndex(where: { $0.id == id }) else { return }
        cards[index].cover = cover
    }

    mutating func apply(_ snapshot: DeskSnapshot) {
        guard let index = cards.firstIndex(where: { $0.id == snapshot.id }) else { return }
        cards[index].snapshot = snapshot
    }

    mutating func move(id: String, to point: CGPoint) {
        guard point.x.isFinite, point.y.isFinite,
              let index = cards.firstIndex(where: { $0.id == id }) else { return }
        cards[index].x = point.x
        cards[index].y = point.y
    }

    mutating func resize(id: String, width: CGFloat) {
        guard width.isFinite, let i = cards.firstIndex(where: { $0.id == id }) else { return }
        let range = DeskCard.widthRange
        cards[i].noteWidth = min(range.upperBound, max(range.lowerBound, width.rounded()))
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
                state.add(beside: origin, quick: true, snapshot: snapshot)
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
