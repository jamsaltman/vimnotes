import Foundation

struct MarkdownTask: Equatable, Sendable {
    let body: String
    let done: Bool

    init?(_ line: String) {
        let trimmed = line.drop(while: { $0 == " " || $0 == "\t" })
        guard let bullet = trimmed.first, "-*+".contains(bullet), trimmed.dropFirst().first?.isWhitespace == true else { return nil }
        let box = trimmed.dropFirst().drop(while: { $0.isWhitespace })
        guard box.hasPrefix("[ ]") || box.hasPrefix("[x]") || box.hasPrefix("[X]"),
              box.dropFirst(3).first?.isWhitespace == true else { return nil }
        body = String(box.dropFirst(3).drop(while: { $0.isWhitespace }))
        done = !box.hasPrefix("[ ]")
    }
}

enum IndexScope: String, CaseIterable {
    case all = "Search"
    case tasks = "Open tasks"
    case done = "Completed"
    case marks = "Marks"
    case headings = "Headings"
}

struct IndexDocument: Sendable {
    let id: String
    let path: String
    var lines: [String]
    let marks: [String: [Int]]
    var name: String {
        if path.isEmpty { return "Untitled" }
        return ((path as NSString).lastPathComponent as NSString).deletingPathExtension
    }
}

struct DeskHit: Sendable {
    let document: IndexDocument
    let row: Int
    let byteColumn: Int
    let mark: String?
    let task: MarkdownTask?
    let heading: Bool
    var source: String { row == 0 ? "" : document.lines[row - 1] }
    var title: String {
        if let task { return task.body.isEmpty ? "Untitled task" : task.body }
        if row == 0 { return document.name }
        let text = source.trimmingCharacters(in: .whitespaces)
        if text.isEmpty { return "Line \(row)" }
        return heading ? String(text.drop(while: { $0 == "#" || $0.isWhitespace })) : text
    }
    var location: String {
        let file = document.path.isEmpty ? "Untitled" : document.path
        return row == 0 ? file : "\(file)    ·    \(row)"
    }
    var key: String { "\(document.id)|\(document.path)|\(row)|\(mark ?? "")" }
}

struct WorkspaceIndex: Sendable {
    var documents: [IndexDocument] = []
    private(set) var namesOnly = 0
    private var bytesLeft = 48 * 1024 * 1024
    private var linesLeft = 400_000

    // Read only while the index is in use. Limit memory on large checkouts,
    // retaining filename lookup for remote, unreadable and oversized files.
    static func load(root: URL, paths: [String], cards: [DeskCard], live: [String: [String]],
                     startingWith local: WorkspaceIndex = WorkspaceIndex()) -> WorkspaceIndex {
        var index = local
        var seen = Set(local.documents.map { $0.path.isEmpty ? "draft:" + $0.id : $0.path })
        func add(_ path: String, snapshot: DeskSnapshot?) {
            let id = snapshot?.id ?? ""
            let key = path.isEmpty ? "draft:" + id : path
            guard seen.insert(key).inserted else { return }
            var lines: [String] = []
            if let fresh = live[key] { lines = fresh }
            else if path.isEmpty { lines = snapshot?.lines ?? [] }
            else if index.bytesLeft > 0 && index.linesLeft > 0 {
                let url = root.appendingPathComponent(path)
                let keys: Set<URLResourceKey> = [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey, .ubiquitousItemDownloadingStatusKey]
                if let metadata = try? url.resourceValues(forKeys: keys),
                   metadata.isRegularFile == true, metadata.isSymbolicLink != true,
                   metadata.ubiquitousItemDownloadingStatus != .notDownloaded,
                   let size = metadata.fileSize, size <= min(2 * 1024 * 1024, index.bytesLeft),
                   let text = try? String(contentsOf: url, encoding: .utf8) {
                    index.bytesLeft -= size
                    text.enumerateLines { line, stop in
                        if lines.count == index.linesLeft { stop = true; return }
                        lines.append(line)
                    }
                    if lines.isEmpty { lines = [""] }
                    index.linesLeft -= lines.count
                }
            }
            if lines.isEmpty { index.namesOnly += 1 }
            index.documents.append(IndexDocument(id: id, path: path, lines: lines, marks: snapshot?.marks ?? [:]))
        }
        for card in cards {
            if Task.isCancelled { return index }
            add(card.snapshot.path, snapshot: card.snapshot)
        }
        for path in paths {
            if Task.isCancelled { return index }
            add(path, snapshot: nil)
        }
        return index
    }

    func matches(scope: IndexScope, query: String, limit: Int = 500) -> [DeskHit] {
        let terms = query.split(whereSeparator: { $0.isWhitespace }).map(String.init)
        var results: [DeskHit] = []
        for doc in documents {
            if Task.isCancelled || results.count >= limit { break }
            let remaining = terms.filter { !doc.path.localizedCaseInsensitiveContains($0) }
            if scope == .all && remaining.isEmpty {
                results.append(DeskHit(document: doc, row: 0, byteColumn: 0, mark: nil, task: nil, heading: false))
                if terms.isEmpty || results.count == limit { continue }
            }
            if scope == .marks {
                for letter in doc.marks.keys.sorted() {
                    guard let pos = doc.marks[letter], pos.count == 2, pos[0] > 0, pos[0] <= doc.lines.count else { continue }
                    let line = doc.lines[pos[0] - 1]
                    if remaining.allSatisfy({ line.localizedCaseInsensitiveContains($0) || $0 == letter }) {
                        if results.count == limit { break }
                        results.append(DeskHit(document: doc, row: pos[0], byteColumn: pos[1], mark: letter, task: nil, heading: false))
                    }
                }
                continue
            }
            var fence: (Character, Int)?
            for (offset, line) in doc.lines.enumerated() {
                if Task.isCancelled || results.count >= limit { break }
                let text = line.drop(while: { $0 == " " || $0 == "\t" })
                var inCode = fence != nil
                if let ch = text.first, ch == "`" || ch == "~" {
                    let run = text.prefix(while: { $0 == ch }).count
                    if run >= 3 {
                        if let open = fence {
                            if open.0 == ch, run >= open.1, text.dropFirst(run).allSatisfy(\.isWhitespace) { fence = nil }
                        } else { fence = (ch, run) }
                        inCode = true
                    }
                }
                if inCode && scope != .all { continue }
                let heading = !inCode && text.first == "#" && text.drop(while: { $0 == "#" }).first?.isWhitespace == true
                if scope == .headings && !heading { continue }
                let task = inCode ? nil : MarkdownTask(line)
                if scope == .tasks && task?.done != false { continue }
                if scope == .done && task?.done != true { continue }
                let lineTerms = scope == .all && remaining.isEmpty ? terms : remaining
                guard lineTerms.allSatisfy({ line.localizedCaseInsensitiveContains($0) }) else { continue }
                let match = lineTerms.first.flatMap { line.range(of: $0, options: .caseInsensitive) }
                let column = match.map { line[..<$0.lowerBound].utf8.count } ?? 0
                results.append(DeskHit(document: doc, row: offset + 1, byteColumn: column, mark: nil, task: task, heading: heading))
            }
        }
        return results
    }
}
