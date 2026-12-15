import Darwin
import Foundation

struct NvimError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

/// Each workspace owns one private process. Decoding and pipe writes run off the UI thread.
@MainActor
final class NvimEngine {
    typealias Reply = (Result<Any, Error>) -> Void

    var onEvent: ((String, [Any]) -> Void)?
    var onExit: ((String) -> Void)?
    var onReady: (() -> Void)?
    var onError: ((String) -> Void)?
    private(set) var isReady = false

    private let executable: URL
    private let workspace: URL
    private var transport: NvimTransport?
    private var pending: [Int: Reply] = [:]
    private(set) var waitingForInput = false
    private var checkingMode = false
    private var orderedActions: ArraySlice<() -> Void> = []
    private var requestID = 0
    private var generation = 0
    private var columns = 80
    private var rows = 24

    init(executable: URL, workspace: URL) {
        self.executable = executable
        self.workspace = workspace
    }

    func start() throws {
        guard transport == nil else { return }
        generation += 1
        let session = generation
        let connection = NvimTransport()
        connection.onMessage = { [weak self] packet in
            DispatchQueue.main.async {
                guard let self, self.generation == session else { return }
                self.receive(packet.message)
            }
        }
        connection.onDisconnect = { [weak self] reason in
            DispatchQueue.main.async {
                guard let self, self.generation == session else { return }
                self.stop()
                self.onExit?(reason)
            }
        }
        try connection.start(executable: executable, workspace: workspace)
        transport = connection
        request("nvim_ui_attach", [columns, rows, ["rgb": true, "ext_linegrid": true]]) { [weak self] result in
            guard let self else { return }
            switch result {
            case .success:
                isReady = true
                onReady?()
            case .failure(let error):
                guard transport != nil else { return }
                stop()
                onExit?(error.localizedDescription)
            }
        }
    }

    func input(_ keys: String) {
        guard !keys.isEmpty, transport != nil else { return }
        afterInput { [weak self] in self?.sendInput(keys) }
    }

    // The accepted byte count arrives before the next host command is sent. This
    // keeps capacity retries in order when capture or paste follows a keystroke.
    private func sendInput(_ keys: String) {
        guard transport != nil else { return }
        waitingForInput = true
        let currentSession = generation
        request("nvim_input", [keys]) { [weak self] result in
            guard let self, generation == currentSession else { return }
            if case .success(let value) = result, let count = value as? Int, count < keys.utf8.count {
                if count == 0 {
                    // Let the editor drain a full input buffer before trying again.
                    // Keep the ordering barrier in place so later keys cannot overtake it.
                    DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(4)) { [weak self] in
                        guard let self, generation == currentSession else { return }
                        sendInput(keys)
                    }
                } else {
                    let tail = String(decoding: keys.utf8.dropFirst(count), as: UTF8.self)
                    sendInput(tail)
                }
                return
            }
            if case .failure(let error) = result { onError?(error.localizedDescription) }
            waitingForInput = false
            drainOrderedActions()
        }
    }

    private func afterInput(_ action: @escaping () -> Void) {
        if waitingForInput || checkingMode { orderedActions.append(action) }
        else { action() }
    }

    private func drainOrderedActions() {
        while !waitingForInput && !checkingMode, let action = orderedActions.popFirst() { action() }
        if orderedActions.isEmpty { orderedActions = [] }
    }

    func inputMouse(button: String, action: String, modifiers: String, row: Int, column: Int) {
        afterInput { [weak self] in
            self?.request("nvim_input_mouse", [button, action, modifiers, 0, max(0, row), max(0, column)])
        }
    }

    func paste(_ text: String) {
        afterInput { [weak self] in self?.request("nvim_paste", [text, true, -1]) }
    }

    func lua(_ source: String, _ args: [Any] = [], completion: Reply? = nil) {
        afterInput { [weak self] in self?.request("nvim_exec_lua", [source, args], completion: completion) }
    }

    /// Commands that hold the host's focus or save gate must not wait behind Vim's
    /// getchar() loop: the key that would finish the motion would then wait behind us.
    /// nvim_get_mode is a fast RPC and can answer even while normal RPCs are deferred.
    func luaIfUnblocked(_ source: String, _ args: [Any] = [], completion: @escaping Reply) {
        afterInput { [weak self] in
            guard let self else { return }
            let session = generation
            checkingMode = true
            request("nvim_get_mode", []) { [weak self] result in
                guard let self, generation == session else {
                    completion(.failure(NvimError(message: "The editor connection closed.")))
                    return
                }
                do {
                    guard let mode = try result.get() as? [String: Any], let blocked = mode["blocking"] as? Bool else {
                        throw NvimError(message: "Could not read the editor mode.")
                    }
                    if blocked {
                        let detail: String
                        switch mode["mode"] as? String {
                        case "r": detail = "Press Return to dismiss the Vim message, then retry."
                        case "r?", "rm": detail = "Finish the Vim prompt, then retry."
                        default: detail = "Finish the pending Vim command or press Esc, then retry."
                        }
                        throw NvimError(message: detail)
                    }
                    request("nvim_exec_lua", [source, args], completion: completion)
                } catch { completion(.failure(error)) }
                checkingMode = false
                drainOrderedActions()
            }
        }
    }

    /// Esc can cancel a pending Vim command; Return can acknowledge a message.
    /// This fast path remains usable if an RPC already in progress produced the
    /// prompt. Never apply a queued Return to a confirmation with side effects.
    func dismissPromptIfBlocked(with keys: String, whilePending: @escaping () -> Bool,
                                completion: @escaping (Bool) -> Void) {
        guard keys == "<Esc>" || keys == "<CR>", whilePending() else { completion(false); return }
        let session = generation
        request("nvim_get_mode", []) { [weak self] result in
            guard let self, generation == session, whilePending(),
                  case .success(let raw) = result, let mode = raw as? [String: Any],
                  mode["blocking"] as? Bool == true,
                  keys == "<Esc>" || mode["mode"] as? String == "r" else {
                completion(false)
                return
            }
            completion(true)
            request("nvim_input", [keys]) { [weak self] result in
                switch result {
                case .success(let raw):
                    if raw as? Int != keys.utf8.count {
                        self?.onError?("The editor did not accept the prompt key. Try again.")
                    }
                case .failure(let error): self?.onError?(error.localizedDescription)
                }
            }
        }
    }

    func resize(cols: Int, rows: Int) {
        let wantedColumns = max(12, cols)
        let wantedRows = max(1, rows)
        guard wantedColumns != columns || wantedRows != self.rows else { return }
        columns = wantedColumns
        self.rows = wantedRows
        if transport != nil { request("nvim_ui_try_resize", [columns, self.rows]) }
    }

    func stop() {
        generation += 1
        isReady = false
        checkingMode = false
        waitingForInput = false
        let deferred = orderedActions
        orderedActions.removeAll()
        let connection = transport
        transport = nil
        connection?.stop()
        for action in deferred { action() }
        let outstanding = pending
        pending.removeAll()
        for reply in outstanding.values {
            reply(.failure(NvimError(message: "The editor connection closed.")))
        }
    }

    private func request(_ method: String, _ args: [Any], completion: Reply? = nil) {
        guard let transport else {
            completion?(.failure(NvimError(message: "The editor is offline.")))
            return
        }
        requestID += 1
        let id = requestID
        if let completion {
            pending[id] = completion
        } else if onError != nil {
            pending[id] = { [weak self] result in
                if case .failure(let error) = result { self?.onError?(error.localizedDescription) }
            }
        }
        transport.send([0, id, method, args])
    }

    private func receive(_ message: [Any]) {
        switch message.first as? Int {
        case 1 where message.count == 4:
            guard let id = message[1] as? Int, let reply = pending.removeValue(forKey: id) else { return }
            if message[2] is NSNull {
                reply(.success(message[3]))
            } else {
                let details = (message[2] as? [Any])?.last as? String ?? String(describing: message[2])
                reply(.failure(NvimError(message: details)))
            }
        case 2 where message.count == 3:
            guard let method = message[1] as? String, let args = message[2] as? [Any] else { return }
            onEvent?(method, args)
        case 0 where message.count == 4:
            // Always answer reverse requests so a failed rpcrequest cannot stall the editor.
            if let id = message[1] as? Int {
                transport?.send([1, id, [0, "Unknown client method"], NSNull()])
            }
        default: break
        }
    }
}

/// RPC values are immutable Swift values after creation. Only the transport queue mutates the decoder.
private struct NvimPacket: @unchecked Sendable {
    let message: [Any]
}

private final class NvimTransport: @unchecked Sendable {
    var onMessage: (@Sendable (NvimPacket) -> Void)?
    var onDisconnect: (@Sendable (String) -> Void)?
    private let process = Process()
    private let stdin = Pipe()
    private let stdout = Pipe()
    private let stderr = Pipe()
    private let writer = DispatchQueue(label: "vimnotes.nvim.input", qos: .userInteractive)
    private let reader = DispatchQueue(label: "vimnotes.nvim.output", qos: .userInteractive)
    private let diagnosticsLock = NSLock()
    private var diagnostics = Data()
    private var writerClosed = false

    func start(executable: URL, workspace: URL) throws {
        process.executableURL = executable
        process.arguments = ["--embed", "--clean", "-i", "NONE", "--cmd", "set shortmess+=I"]
        process.currentDirectoryURL = workspace
        var environment = ProcessInfo.processInfo.environment
        environment["NVIM_APPNAME"] = "vimnotes"
        // Neovim opens its log by path. With piped stderr, /dev/stderr can
        // trigger a delayed warning that stops a two-row editor at "-- More --".
        let log = FileManager.default.temporaryDirectory
            .appendingPathComponent("vimnotes-editor-" + UUID().uuidString + ".log")
        let logFD = Darwin.open(log.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, S_IRUSR | S_IWUSR)
        guard logFD >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        Darwin.close(logFD)
        environment["NVIM_LOG_FILE"] = log.path
        process.terminationHandler = { _ in try? FileManager.default.removeItem(at: log) }
        environment.removeValue(forKey: "NVIM")
        environment.removeValue(forKey: "VIM")
        environment.removeValue(forKey: "VIMRUNTIME")
        let runtime = executable.deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("share/nvim/runtime")
        if FileManager.default.fileExists(atPath: runtime.path) { environment["VIMRUNTIME"] = runtime.path }
        process.environment = environment
        process.standardInput = stdin
        process.standardOutput = stdout
        process.standardError = stderr
        _ = fcntl(stdin.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
        do { try process.run() } catch {
            try? FileManager.default.removeItem(at: log)
            throw error
        }

        // Close the parent's duplicate child ends so we receive EOF when the child exits.
        try? stdin.fileHandleForReading.close()
        try? stdout.fileHandleForWriting.close()
        try? stderr.fileHandleForWriting.close()
        DispatchQueue.global(qos: .utility).async { [self] in collectDiagnostics() }
        reader.async { [self] in readMessages() }
    }

    func send(_ message: [Any]) {
        let packet = NvimPacket(message: message)
        writer.async { [self] in
            guard !writerClosed else { return }
            do {
                let data = try MessagePack.encode(packet.message)
                try stdin.fileHandleForWriting.write(contentsOf: data)
            } catch {
                writerClosed = true
                onDisconnect?(error.localizedDescription)
            }
        }
    }

    func stop() {
        // A child that is no longer reading stdin can fill its pipe. Termination
        // must be independent of the blocked write; closing that pipe follows it.
        if process.isRunning { process.terminate() }
        writer.async { [self] in
            writerClosed = true
            try? stdin.fileHandleForWriting.close()
        }
    }

    private func readMessages() {
        var decoder = MessagePack.Decoder()
        var chunk = [UInt8](repeating: 0, count: 64 * 1024)
        let fd = stdout.fileHandleForReading.fileDescriptor
        do {
            while true {
                let count = Darwin.read(fd, &chunk, chunk.count)
                if count == 0 { break }
                if count < 0 {
                    if errno == EINTR { continue }
                    throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                }
                decoder.append(Data(chunk.prefix(count)))
                while let frame = try decoder.next() {
                    guard let message = frame as? [Any] else { throw NvimError(message: "Unexpected Neovim RPC frame.") }
                    onMessage?(NvimPacket(message: message))
                }
            }
            diagnosticsLock.lock()
            let detail = String(decoding: diagnostics, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            diagnosticsLock.unlock()
            onDisconnect?(detail.isEmpty ? "Neovim exited." : detail)
        } catch {
            onDisconnect?(error.localizedDescription)
        }
    }

    private func collectDiagnostics() {
        let fd = stderr.fileHandleForReading.fileDescriptor
        var chunk = [UInt8](repeating: 0, count: 2048)
        while true {
            let count = Darwin.read(fd, &chunk, chunk.count)
            if count < 0 && errno == EINTR { continue }
            guard count > 0 else { return }
            diagnosticsLock.lock()
            diagnostics.append(contentsOf: chunk.prefix(count))
            if diagnostics.count > 8192 { diagnostics.removeFirst(diagnostics.count - 8192) }
            diagnosticsLock.unlock()
        }
    }
}
