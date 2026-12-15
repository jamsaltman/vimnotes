import Foundation
import XCTest
@testable import Vimnotes

final class NvimEngineTests: XCTestCase {
    func testStreamWithFragmentedRedrawAndHandleFrames() throws {
        let line: [Any] = ["grid_line", [1, 7, 12, [["é", 6], ["界"], [""]], false] as [Any]]
        let frame = try MessagePack.encode([2, "redraw", [line]])
        var decoder = MessagePack.Decoder()
        for byte in frame.dropLast() {
            decoder.append(Data([byte]))
            XCTAssertNil(try decoder.next())
        }
        // Back-to-back frames include a fixed ext reference for a Neovim buffer.
        decoder.append(Data([frame.last!, 0xd4, 0, 97]))
        let event = try XCTUnwrap(try decoder.next() as? [Any])
        XCTAssertEqual(event[1] as? String, "redraw")
        let redraw = try XCTUnwrap(event[2] as? [[Any]])
        let fields = try XCTUnwrap(redraw[0][1] as? [Any])
        XCTAssertEqual(fields[3] as? [[AnyHashable]], [["é", 6], ["界"], [""]])
        XCTAssertEqual(fields[4] as? Bool, false)
        XCTAssertEqual(try decoder.next() as? Int, 97)
        XCTAssertNil(try decoder.next())
    }

    func testEncodingRoundTripsWireTypesUsedByLuaAndGrid() throws {
        let sizes = [0, 1, 15, 16, 31, 32, 255, 256, 65536]
        for count in sizes {
            var decoder = MessagePack.Decoder()
            let original = String(repeating: "x", count: count)
            let binary = Data(repeating: 0xcd, count: count)
            let blob: [String: Any] = ["string": original, "binary": binary, "float": 0.25,
                                       "integer": -12345678901, "nil": NSNull(), "flag": true]
            decoder.append(try MessagePack.encode(blob))
            let result = try XCTUnwrap(try decoder.next() as? [String: Any])
            XCTAssertEqual(result["string"] as? String, original)
            XCTAssertEqual(result["binary"] as? Data, binary)
            XCTAssertEqual(result["integer"] as? Int, -12345678901)
            XCTAssertEqual(result["float"] as? Double, 0.25)
            XCTAssertEqual(result["flag"] as? Bool, true)
            XCTAssertTrue(result["nil"] is NSNull)
        }
    }

    @MainActor
    func testImmediateCaptureAfterInputAgainstBundledEditor() async throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let vendor = root.appendingPathComponent(".build/vendor")
        let builds = (try? FileManager.default.contentsOfDirectory(at: vendor, includingPropertiesForKeys: nil)) ?? []
        let provided = ProcessInfo.processInfo.environment["NVIM"].map { URL(fileURLWithPath: $0) }
        guard let executable = provided ?? builds.map({ $0.appendingPathComponent("bin/nvim") })
            .first(where: { FileManager.default.isExecutableFile(atPath: $0.path) }) else {
            throw XCTSkip("Run scripts/build-app.sh or set NVIM to exercise the actual editor.")
        }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let note = directory.appendingPathComponent("Thinking.md")
        try "before after\n".write(to: note, atomically: true, encoding: .utf8)

        let engine = NvimEngine(executable: executable, workspace: directory)
        defer { engine.stop() }
        let ready = expectation(description: "Neovim UI attached")
        let firstRedraw = expectation(description: "Received a UI redraw")
        var receivedRedraw = false
        engine.onEvent = { name, _ in
            if name == "redraw", !receivedRedraw {
                receivedRedraw = true
                firstRedraw.fulfill()
            }
        }
        engine.onReady = { ready.fulfill() }
        try engine.start()
        await fulfillment(of: [ready, firstRedraw], timeout: 5)
        guard engine.isReady else { return }
        let deadline = Task {
            try await Task.sleep(for: .seconds(8))
            engine.stop()
        }
        defer { deadline.cancel() }
        func call(_ code: String, _ args: [Any] = []) async throws -> Any {
            try await withCheckedThrowingContinuation { continuation in
                engine.lua(code, args) { continuation.resume(with: $0) }
            }
        }
        let desk = root.appendingPathComponent("Sources/Vimnotes/Resources/desk.lua")
        _ = try await call(String(contentsOf: desk, encoding: .utf8))
        _ = try await call("vim.opt.swapfile = false; vim.opt.undofile = false")
        _ = try await call("return Desk.focus(...)", ["main", "Thinking.md", [String: Any](), false])
        engine.input("0wi")
        engine.input("one ")
        // Mirror a jot invoked immediately after the last keystroke, with no sleeps or polling.
        _ = try await call("return Desk.focus(...)", ["jot", "", [String: Any](), true])
        engine.paste("Ask Maya about 日本")
        _ = try await call("return Desk.focus(...)", ["main", "Thinking.md", [String: Any](), false])
        engine.input("two<Esc>")
        _ = try await call("return Desk.flush()")
        XCTAssertEqual(try String(contentsOf: note, encoding: .utf8), "before one twoafter\n")
        let jots = try FileManager.default.contentsOfDirectory(at: directory.appendingPathComponent("notes"),
                                                               includingPropertiesForKeys: nil)
        XCTAssertEqual(jots.count, 1)
        XCTAssertEqual(try String(contentsOf: XCTUnwrap(jots.first), encoding: .utf8), "Ask Maya about 日本\n")
    }
}
