import XCTest
@testable import Vimnotes

final class WorkspaceIndexTests: XCTestCase {
    func testSearchPrefersLiveBufferAndFindsExactByteColumns() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try Data("Old text\n".utf8).write(to: root.appendingPathComponent("writing.md"))
        try Data("Document\n日本語 train\n".utf8).write(to: root.appendingPathComponent("trip.md"))
        var desk = DeskState()
        let original = desk.add(path: "writing.md")
        _ = desk.add(path: "writing.md")
        let jot = desk.add(beside: original, quick: true)
        let index = WorkspaceIndex.load(root: root, paths: ["writing.md", "trip.md"], cards: desk.cards,
            live: ["writing.md": ["New draft"], "draft:" + jot: ["Find this thought"]])
        XCTAssertEqual(index.documents.count, 3)
        XCTAssertEqual(index.matches(scope: .all, query: "thought").first?.document.id, jot)
        XCTAssertEqual(index.matches(scope: .all, query: "writing new").first?.document.id, original)
        XCTAssertTrue(index.matches(scope: .all, query: "old text").isEmpty)
        let hit = try XCTUnwrap(index.matches(scope: .all, query: "TRAIN").first)
        XCTAssertEqual(hit.row, 2)
        XCTAssertEqual(hit.byteColumn, "日本語 ".utf8.count)
        XCTAssertEqual(hit.document.path, "trip.md")
    }

    func testTasksHeadingsMarksAndCodeFences() {
        var index = WorkspaceIndex()
        index.documents = [
            IndexDocument(id: "a", path: "Test.md",
                          lines: ["# Chapter", "  * [ ] Read it", "+ [X] Written", "```md", "- [ ] Example", "## Example", "```", "More"],
                          marks: ["a": [8, 2]])
        ]
        XCTAssertEqual(index.matches(scope: .tasks, query: "").map(\.title), ["Read it"])
        XCTAssertEqual(index.matches(scope: .done, query: "").map(\.title), ["Written"])
        XCTAssertEqual(index.matches(scope: .headings, query: "").map(\.title), ["Chapter"])
        XCTAssertEqual(index.matches(scope: .marks, query: "More").first?.byteColumn, 2)
        XCTAssertEqual(index.matches(scope: .all, query: "Example").count, 2)
    }

    func testCoverLeavesNeighborsAndMarkdownUntouched() async throws {
        var desk = DeskState()
        let first = desk.add(path: "one.md")
        let next = desk.add(path: "two.md", beside: first)
        let neighbor = desk.cards[1].frame
        let before = desk.cards[0]
        desk.setCover(PageCover.nightService, on: first)
        XCTAssertEqual(desk.cards[0].snapshot, before.snapshot)
        XCTAssertEqual(desk.cards[0].frame.height - before.frame.height, DeskCard.coverHeight)
        XCTAssertEqual(desk.cards[1].id, next)
        XCTAssertEqual(desk.cards[1].frame, neighbor)
        let restored = try JSONDecoder().decode(DeskState.self, from: JSONEncoder().encode(desk))
        XCTAssertEqual(restored, desk)
        let image = await PageCover.image(for: PageCover.nightService)
        XCTAssertNotNil(image)
    }
}
