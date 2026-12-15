import CoreGraphics
import Foundation
import XCTest
@testable import Vimnotes

final class WorkspaceStoreTests: XCTestCase {
    func testRoundTripPreservesIndependentViewsAndExactInsertReturn() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let root = directory.appendingPathComponent("checkout")
        let store = WorkspaceStore(root: root, stateDirectory: directory.appendingPathComponent("state"))
        var desk = try store.load()
        let origin = desk.add(path: "topic.md")
        let otherView = desk.add(path: "topic.md", beside: origin)
        desk.apply(DeskSnapshot(payload: [
            "id": origin, "path": "topic.md", "title": "Topic", "lines": ["before", "here"],
            "line": 77, "column": 12, "topline": 76, "leftcol": 4,
            "mode": "i", "totalLines": 91, "curswant": 18, "excerpt": ["here"]
        ]))
        desk.jotReturnID = origin
        desk.activeID = otherView
        desk.viewportX = -200
        desk.viewportY = 55
        desk.move(id: origin, to: CGPoint(x: -43, y: 102))

        try store.save(desk)
        let restored = try WorkspaceStore(root: root, stateDirectory: directory.appendingPathComponent("state")).load()
        XCTAssertEqual(restored, desk)
        XCTAssertNotEqual(origin, otherView)
        XCTAssertEqual(restored.cards[1].snapshot.line, 1)
        XCTAssertEqual(restored.cards[0].snapshot.restore["curswant"] as? Int, 18)
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.path))
    }

    func testWrappedProseResizesAndRestoresWhileShortJotsStayCompact() throws {
        let snapshot = DeskSnapshot(payload: [
            "id": "a", "totalLines": 1, "wrappedRows": 5, "screenLines": ["First row", "next row"]
        ])
        var card = DeskCard(x: 0, y: 0, snapshot: snapshot)
        XCTAssertEqual(card.frame.height, 69 + 6 * 21)
        let restored = try JSONDecoder().decode(DeskCard.self, from: JSONEncoder().encode(card))
        XCTAssertEqual(restored, card)
        XCTAssertEqual(restored.snapshot.screenLines, ["First row", "next row"])
        card.snapshot.wrappedRows = 1
        XCTAssertEqual(card.frame.height, 69 + 2 * 21)
        card.snapshot.wrappedRows = 400
        XCTAssertEqual(card.frame.height, DeskCard.maximumHeight)

        // Older desks have only logical line counts and no display snapshot.
        card.snapshot = DeskSnapshot(payload: ["id": "legacy", "totalLines": 3])
        let legacyJSON = try JSONEncoder().encode(card)
        let legacy = try JSONDecoder().decode(DeskCard.self, from: legacyJSON)
        XCTAssertNil(legacy.snapshot.screenLines)
        XCTAssertEqual(legacy.frame.height, 69 + 4 * 21)
    }

    func testNearestOpenRightPlacementAndDirectionalMovement() {
        var desk = DeskState()
        let first = desk.add()
        let right = desk.add(beside: first)
        let belowRight = desk.add(beside: first)
        let before = desk.cards
        _ = desk.add(beside: first)

        XCTAssertEqual(Array(desk.cards.prefix(before.count)), before)
        XCTAssertTrue(desk.cards.dropFirst().allSatisfy { $0.x > desk.cards[0].x })
        for (index, a) in desk.cards.enumerated() {
            for b in desk.cards.dropFirst(index + 1) {
                XCTAssertFalse(a.frame.intersects(b.frame))
            }
        }
        XCTAssertEqual(desk.neighbor(of: first, direction: "l"), right)
        XCTAssertEqual(desk.neighbor(of: right, direction: "h"), first)
        XCTAssertEqual(desk.neighbor(of: right, direction: "j"), belowRight)
        XCTAssertEqual(desk.neighbor(of: belowRight, direction: "k"), right)
        XCTAssertNil(desk.neighbor(of: first, direction: "h"))
    }

    func testMarkdownIndexSkipsHiddenPathsAndLinks() async throws {
        let manager = FileManager.default
        let root = manager.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? manager.removeItem(at: root) }
        for folder in ["sub dir", ".git", ".scratch", "nested/deep"] {
            try manager.createDirectory(at: root.appendingPathComponent(folder), withIntermediateDirectories: true)
        }
        for file in ["top.MD", ".draft.md", "sub dir/Café.markdown", ".git/hidden.md",
                     ".scratch/hidden.md", "nested/deep/日本語.md", "nested/ordinary.txt"] {
            try Data().write(to: root.appendingPathComponent(file))
        }
        try manager.createSymbolicLink(at: root.appendingPathComponent("alias.md"), withDestinationURL: root.appendingPathComponent("top.MD"))
        try manager.createSymbolicLink(at: root.appendingPathComponent("another"), withDestinationURL: root.appendingPathComponent("nested"))
        let paths = await WorkspaceStore(root: root).markdownPaths()
        XCTAssertEqual(paths, ["nested/deep/日本語.md", "sub dir/Café.markdown", "top.MD"])
    }
}
