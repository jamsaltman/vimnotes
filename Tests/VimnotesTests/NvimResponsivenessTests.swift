import Darwin
import Foundation
import XCTest
@testable import Vimnotes

final class NvimResponsivenessTests: XCTestCase {
    @MainActor
    private func withEditor(_ body: (NvimEngine) async throws -> Void) async throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let vendor = root.appendingPathComponent(".build/vendor")
        let candidates = (try? FileManager.default.contentsOfDirectory(at: vendor, includingPropertiesForKeys: nil)) ?? []
        let provided = ProcessInfo.processInfo.environment["NVIM"].map { URL(fileURLWithPath: $0) }
        guard let executable = provided ?? candidates.map({ $0.appendingPathComponent("bin/nvim") })
            .first(where: { FileManager.default.isExecutableFile(atPath: $0.path) }) else {
            throw XCTSkip("Run scripts/build-app.sh --runtime-only to test the editor.")
        }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let engine = NvimEngine(executable: executable, workspace: directory)
        defer { engine.stop() }
        let ready = expectation(description: "Editor attached")
        engine.onReady = { ready.fulfill() }
        try engine.start()
        await fulfillment(of: [ready], timeout: 5)
        let deadline = Task {
            try await Task.sleep(for: .seconds(5))
            engine.stop()
        }
        defer { deadline.cancel() }
        try await body(engine)
    }

    @MainActor
    private func call(_ engine: NvimEngine, _ code: String) async throws -> Any {
        try await withCheckedThrowingContinuation { continuation in
            engine.lua(code) { continuation.resume(with: $0) }
        }
    }

    @MainActor
    func testDeskCommandsPromptlyRefuseUnfinishedVimMotions() async throws {
        try await withEditor { engine in
            _ = try await call(engine, "vim.bo.swapfile=false")
            for key in ["f", "q", "r"] {
                engine.input(key)
                let result: Result<Any, Error> = await withCheckedContinuation { continuation in
                    engine.luaIfUnblocked("vim.g.incorrect_focus=true") { continuation.resume(returning: $0) }
                }
                switch result {
                case .failure(let error): XCTAssertTrue(error.localizedDescription.contains("pending Vim"))
                case .success: XCTFail("Ran a desk command in the middle of " + key)
                }
                engine.input("<Esc>")
                let changed = try await call(engine, "return vim.g.incorrect_focus ~= nil")
                XCTAssertEqual(changed as? Bool, false)
            }
            engine.input("iRecovered<Esc>")
            let text = try await call(engine, "return vim.api.nvim_get_current_line()")
            XCTAssertEqual(text as? String, "Recovered")
        }
    }

    @MainActor
    func testEscapeCanReleaseAnAlreadyDeferredRPC() async throws {
        try await withEditor { engine in
            engine.input("f")
            let settled = expectation(description: "Suspended Lua call resumed")
            engine.lua("return true") { result in
                XCTAssertEqual(try? result.get() as? Bool, true)
                settled.fulfill()
            }
            let accepted = await withCheckedContinuation { continuation in
                engine.dismissPromptIfBlocked(with: "<CR>", whilePending: { true }) {
                    continuation.resume(returning: $0)
                }
            }
            XCTAssertFalse(accepted, "Return must not choose a pending motion's character")
            let escaped = await withCheckedContinuation { continuation in
                engine.dismissPromptIfBlocked(with: "<Esc>", whilePending: { true }) {
                    continuation.resume(returning: $0)
                }
            }
            XCTAssertTrue(escaped)
            await fulfillment(of: [settled], timeout: 2)
        }
    }

    @MainActor
    func testEditorHasARegularLogFileWithPipedDiagnostics() async throws {
        var path = ""
        try await withEditor { engine in
            let raw = try await call(engine, """
                local path = vim.env.NVIM_LOG_FILE
                assert(vim.uv.fs_stat(path).type == 'file')
                local file = assert(io.open(path, 'a'))
                assert(file:write('test'))
                file:close()
                return path
                """)
            path = try XCTUnwrap(raw as? String)
            let attrs = try FileManager.default.attributesOfItem(atPath: path)
            XCTAssertEqual(attrs[.posixPermissions] as? NSNumber, 0o600)
        }
        for _ in 0..<100 where FileManager.default.fileExists(atPath: path) {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: path))
    }

    @MainActor
    func testShutdownIsIndependentOfABlockedChildInputPipe() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let script = directory.appendingPathComponent("sleeping-editor")
        try "#!/bin/sh\necho $$ > child.pid\nexec /bin/sleep 20\n".write(to: script, atomically: false, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script.path)
        let engine = NvimEngine(executable: script, workspace: directory)
        try engine.start()
        defer { engine.stop() }
        let pidFile = directory.appendingPathComponent("child.pid")
        for _ in 0..<100 where !FileManager.default.fileExists(atPath: pidFile.path) {
            try await Task.sleep(for: .milliseconds(10))
        }
        let pid = try XCTUnwrap(Int32(try String(contentsOf: pidFile, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)))
        defer { if kill(pid, 0) == 0 { kill(pid, SIGTERM) } }
        engine.paste(String(repeating: "a", count: 2_000_000))
        try await Task.sleep(for: .milliseconds(100))
        engine.stop()
        for _ in 0..<100 where kill(pid, 0) == 0 { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertNotEqual(kill(pid, 0), 0, "Child termination was queued behind a full pipe")
    }
}
