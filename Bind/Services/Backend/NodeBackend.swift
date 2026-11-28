import Darwin
import Foundation
import OSLog

public enum NodeBackendError: LocalizedError, Sendable {
    case scriptNotFound
    case notRunning
    case crashed
    case timedOut
    case protocolMismatch(expected: Int, actual: Int)
    case commandFailed(String)

    public var errorDescription: String? {
        switch self {
        case .scriptNotFound:
            return "The AI backend executable is missing (bind-backend)."
        case .notRunning:
            return "AI backend is not running."
        case .crashed:
            return "AI backend exited unexpectedly."
        case .timedOut:
            return "AI backend stopped responding."
        case .protocolMismatch(let expected, let actual):
            return "AI backend protocol mismatch (expected \(expected), got \(actual))."
        case .commandFailed(let message):
            return message
        }
    }
}

/// Actor managing the standalone Mach-O `bind-backend` sidecar process over stdio JSON-RPC 2.0.
public actor NodeBackend {
    public static let shared = NodeBackend()

    private static let log = Logger(subsystem: "com.bind.Bind", category: "NodeBackend")
    private static let maxSpawnAttempts = 3
    private static let writeQueue = DispatchQueue(label: "com.bind.NodeBackend.stdin")
    private static let requestTimeout = Duration.seconds(30)

    private var process: Process?
    private var stdinHandle: FileHandle?
    private var stdoutHandle: FileHandle?
    private var stderrHandle: FileHandle?
    private var nextId = 0
    private var spawnAttempts = 0
    private var handshaken = false
    private var lastSpawnError: Error?

    public private(set) var backendInfo: String?
    public private(set) var protocolVersion: Int = 0

    /// Requests we sent awaiting response.
    private var pending: [String: CheckedContinuation<JSONValue?, Error>] = [:]
    /// Streaming calls fed by notifications carrying the request id token.
    private var progress: [String: AsyncThrowingStream<RPCStreamEvent, Error>.Continuation] = [:]

    /// Coalesces concurrent startup callers behind a single flight.
    private var starting: Task<Bool, Never>?

    public init() {
        signal(SIGPIPE, SIG_IGN)
    }

    private func nextRequestId() -> String {
        nextId += 1
        return "c\(nextId)"
    }

    // MARK: - Lifecycle

    /// Ensures the sidecar is running and has completed the ping v2 handshake.
    public func ensureRunning() async -> Bool {
        if handshaken, process?.isRunning == true { return true }
        if let starting { return await starting.value }

        guard spawnAttempts < Self.maxSpawnAttempts else { return false }
        let task = Task { await self.start() }
        starting = task
        let started = await task.value
        starting = nil
        return started
    }

    private func start() async -> Bool {
        spawnAttempts += 1
        do {
            try spawn()
            lastSpawnError = nil
        } catch {
            lastSpawnError = error
            Self.log.error("sidecar spawn failed: \(error.localizedDescription)")
            return false
        }

        handshaken = await pingHandshake()
        if handshaken {
            spawnAttempts = 0
            lastSpawnError = nil
            Self.log.info("sidecar handshake succeeded: \(self.backendInfo ?? "ok")")
        } else {
            Self.log.error("sidecar handshake failed")
            terminate(reason: NodeBackendError.crashed)
        }
        return handshaken
    }

    public func shutdown() {
        terminate(reason: NodeBackendError.notRunning)
        spawnAttempts = 0
        lastSpawnError = nil
    }

    /// Shuts down the current sidecar instance (if any) and initiates a fresh spawn and handshake.
    public func restart() async -> Bool {
        shutdown()
        return await ensureRunning()
    }

    // MARK: - RPC Invocation

    /// Performs a request expecting a single typed result.
    public func call<P: Encodable & Sendable, R: Decodable & Sendable>(
        _ method: String,
        params: P,
        as responseType: R.Type
    ) async throws -> R {
        guard await ensureRunning() else {
            throw lastSpawnError ?? NodeBackendError.notRunning
        }
        let id = nextRequestId()
        let deadline = Task {
            try await Task.sleep(for: Self.requestTimeout)
            self.failPending(id: id, with: NodeBackendError.timedOut)
        }
        defer { deadline.cancel() }
        let result = try await send(id: id, method: method, params: params)
        return try RPCCoding.decode(R.self, from: result)
    }

    /// Performs a request whose outcome is success (empty) or error.
    public func call<P: Encodable & Sendable>(_ method: String, params: P) async throws {
        _ = try await call(method, params: params, as: RPCEmpty.self)
    }

    /// Performs a request whose notifications and reverse requests are delivered via a stream.
    public func stream<P: Encodable & Sendable>(
        _ method: String,
        params: P
    ) async -> AsyncThrowingStream<RPCStreamEvent, Error> {
        guard await ensureRunning() else {
            let err = lastSpawnError ?? NodeBackendError.notRunning
            return AsyncThrowingStream { $0.finish(throwing: err) }
        }
        let id = nextRequestId()
        return AsyncThrowingStream { continuation in
            let task = Task {
                self.attachProgress(id: id, continuation: continuation)
                do {
                    _ = try await self.send(id: id, method: method, params: params)
                    self.finishProgress(id: id, error: nil)
                } catch {
                    self.finishProgress(id: id, error: error)
                }
            }
            continuation.onTermination = { [weak self] termination in
                task.cancel()
                if case .cancelled = termination {
                    Task { [weak self] in
                        await self?.cancel(id: id)
                    }
                }
            }
        }
    }

    /// Responds to a reverse call from the sidecar.
    public func respond<R: Encodable>(to id: String, with result: R) {
        guard let fragment = try? RPCCoding.fragment(result) else {
            respondError(to: id, code: RPCErrorCode.internalError, message: "Could not encode result")
            return
        }
        try? write(.response(id: id, result: fragment))
    }

    /// Responds to a reverse call with a JSON-RPC error.
    public func respondError(to id: String, code: Int, message: String) {
        try? write(.failure(id: id, code: code, message: message))
    }

    /// Sends a fire-and-forget notification without an id.
    public func notify<P: Encodable & Sendable>(_ method: String, params: P) async {
        guard let fragment = try? RPCCoding.fragment(params) else { return }
        try? write(.notification(method: method, params: fragment))
    }

    // MARK: - Internal Transport

    private func send<P: Encodable & Sendable>(id: String, method: String, params: P) async throws -> JSONValue? {
        let fragment = try RPCCoding.fragment(params)
        return try await withCheckedThrowingContinuation { continuation in
            pending[id] = continuation
            do {
                try write(.request(id: id, method: method, params: fragment))
            } catch {
                pending.removeValue(forKey: id)
                continuation.resume(throwing: error)
            }
        }
    }

    private func attachProgress(
        id: String,
        continuation: AsyncThrowingStream<RPCStreamEvent, Error>.Continuation
    ) {
        progress[id] = continuation
    }

    private func finishProgress(id: String, error: Error?) {
        guard let continuation = progress.removeValue(forKey: id) else { return }
        if let error {
            continuation.finish(throwing: error)
        } else {
            continuation.finish()
        }
    }

    private func failPending(id: String, with error: Error) {
        pending.removeValue(forKey: id)?.resume(throwing: error)
    }

    private func cancel(id: String) async {
        guard pending[id] != nil || progress[id] != nil else { return }
        await notify(RPCMethod.cancelRequest, params: CancelRequestParams(id: id))
    }

    private func pingHandshake() async -> Bool {
        do {
            let id = nextRequestId()
            let deadline = Task {
                try await Task.sleep(for: .seconds(5))
                self.failPending(id: id, with: NodeBackendError.timedOut)
            }
            defer { deadline.cancel() }
            let raw = try await send(id: id, method: RPCMethod.ping, params: PingParams())
            let result = try RPCCoding.decode(PingResult.self, from: raw)
            if result.protocolVersion != BackendProtocol.version {
                Self.log.error("protocol mismatch: sidecar \(result.protocolVersion), shell \(BackendProtocol.version)")
                return false
            }
            self.protocolVersion = result.protocolVersion
            self.backendInfo = result.backend
            return true
        } catch {
            Self.log.error("ping handshake failed: \(error.localizedDescription)")
            return false
        }
    }

    private func handleWriteFailure(_ error: Error) {
        Self.log.error("stdin write failed: \(error.localizedDescription)")
        processDied()
    }

    private func write(_ envelope: RPCEnvelope) throws {
        guard let stdinHandle else { throw NodeBackendError.notRunning }
        var data = try JSONEncoder().encode(envelope)
        data.append(0x0A)
        let handle = stdinHandle
        // Write off-actor on a dedicated serial queue using POSIX write so that:
        // 1. Full pipe buffers (64KB) never block the actor from reading incoming responses.
        // 2. Broken pipes (EPIPE) return clean error codes instead of throwing uncatchable
        //    Objective-C NSFileHandleOperationException or triggering terminating SIGPIPE.
        Self.writeQueue.async { [weak self] in
            let fd = handle.fileDescriptor
            guard fd >= 0 else {
                Task { [weak self] in
                    await self?.handleWriteFailure(NodeBackendError.notRunning)
                }
                return
            }

            var remaining = data
            var writeFailed = false
            while !remaining.isEmpty {
                let written = remaining.withUnsafeBytes { ptr in
                    Darwin.write(fd, ptr.baseAddress, ptr.count)
                }
                if written > 0 {
                    remaining.removeSubrange(0..<written)
                } else if written < 0 {
                    let err = errno
                    if err == EINTR { continue }
                    writeFailed = true
                    break
                } else {
                    writeFailed = true
                    break
                }
            }

            if writeFailed {
                Task { [weak self] in
                    await self?.handleWriteFailure(NodeBackendError.notRunning)
                }
            }
        }
    }

    // MARK: - Incoming Message Dispatch

    private func dispatch(_ envelope: RPCEnvelope) {
        switch envelope.kind {
        case .response(let id):
            pending.removeValue(forKey: id)?.resume(returning: envelope.result)

        case .failure(let id, let error):
            pending.removeValue(forKey: id)?.resume(throwing: error)

        case .notification(let method):
            guard case .object(let fields)? = envelope.params,
                  case .string(let token)? = fields["token"],
                  let continuation = progress[token] else {
                return
            }
            continuation.yield(.notification(method: method, params: envelope.params))

        case .request(let id, let method):
            if case .object(let fields)? = envelope.params,
               case .string(let token)? = fields["token"],
               let continuation = progress[token] {
                let yieldResult = continuation.yield(.request(id: id, method: method, params: envelope.params))
                if case .terminated = yieldResult {
                    try? write(.failure(id: id, code: RPCErrorCode.internalError, message: "stream terminated"))
                }
                return
            }
            try? write(.failure(id: id, code: RPCErrorCode.methodNotFound, message: "no handler for \(method)"))

        case .malformed:
            Self.log.error("malformed RPC envelope")
        }
    }

    private func receive(_ lines: [Data]) {
        for line in lines {
            guard let envelope = try? JSONDecoder().decode(RPCEnvelope.self, from: line) else {
                Self.log.error("undecodable envelope: \(String(data: line, encoding: .utf8) ?? "?")")
                continue
            }
            dispatch(envelope)
        }
    }

    // MARK: - Process Lifecycle & Environment Isolation

    private func spawn() throws {
        terminate()
        try BindStoragePaths.ensureDirectoriesExist()

        guard let binary = Self.findBinary() else {
            throw NodeBackendError.scriptNotFound
        }

        let proc = Process()
        proc.executableURL = binary

        var args = [
            "--data-dir", BindStoragePaths.agentDirectory.path,
            "--chats-dir", BindStoragePaths.chatsDirectory.path,
            "--skills", BindStoragePaths.skillsDirectory.path,
        ]

        if let prompts = Self.findPromptsDir() {
            args.append(contentsOf: ["--prompts", prompts.path])
        }

        proc.arguments = args
        // Set working directory strictly to Bind's isolated agent directory so cwd never points to repo root or ~/.pi
        proc.currentDirectoryURL = BindStoragePaths.agentDirectory

        // Scrub environment variables that could leak outside Bind's sandbox
        var env = ProcessInfo.processInfo.environment
        for key in env.keys {
            if key.hasPrefix("PI_") || key.hasPrefix("NODE_") || key.hasPrefix("BUN_") {
                env.removeValue(forKey: key)
            }
        }
        // pi's harness resolves everything it might look for from these.
        try? FileManager.default.createDirectory(at: BindStoragePaths.harnessDirectory, withIntermediateDirectories: true)
        let harness = BindStoragePaths.harnessDirectory.path
        env["HOME"] = harness
        env["PI_CODING_AGENT_DIR"] = harness
        env["PI_PACKAGE_DIR"] = harness
        env["PI_OFFLINE"] = "1"
        env["PI_SKIP_VERSION_CHECK"] = "1"
        env["PI_TELEMETRY"] = "0"
        proc.environment = env

        let stdin = Pipe()
        let stdout = Pipe()
        let stderr = Pipe()
        proc.standardInput = stdin
        proc.standardOutput = stdout
        proc.standardError = stderr

        let outHandle = stdout.fileHandleForReading
        let errHandle = stderr.fileHandleForReading
        stdoutHandle = outHandle
        stderrHandle = errHandle

        // LineAssembler attached directly to readabilityHandler serial queue
        // Splits strictly on 0x0A before hopping onto the actor
        let assembler = LineAssembler()
        outHandle.readabilityHandler = { [weak self] handle in
            let lines = assembler.take(handle.availableData)
            guard let self, !lines.isEmpty else { return }
            Task { await self.receive(lines) }
        }

        let errAssembler = LineAssembler()
        errHandle.readabilityHandler = { handle in
            let lines = errAssembler.take(handle.availableData)
            for line in lines {
                if let str = String(data: line, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines), !str.isEmpty {
                    Self.log.debug("\(str)")
                }
            }
        }

        proc.terminationHandler = { [weak self] _ in
            guard let self else { return }
            Task { await self.processDied() }
        }

        try proc.run()
        process = proc
        stdinHandle = stdin.fileHandleForWriting
        Self.log.info("sidecar spawned: \(binary.path)")
    }

    private func cleanupHandles() {
        stdoutHandle?.readabilityHandler = nil
        stderrHandle?.readabilityHandler = nil
        try? stdinHandle?.close()
        try? stdoutHandle?.close()
        try? stderrHandle?.close()
        stdinHandle = nil
        stdoutHandle = nil
        stderrHandle = nil
    }

    private func processDied() {
        cleanupHandles()
        process = nil
        handshaken = false

        let waiting = pending
        pending = [:]
        for (_, continuation) in waiting {
            continuation.resume(throwing: NodeBackendError.crashed)
        }

        let streams = progress
        progress = [:]
        for (_, continuation) in streams {
            continuation.finish(throwing: NodeBackendError.crashed)
        }
        Self.log.error("sidecar exited")
    }

    private func terminate(reason: Error = NodeBackendError.notRunning) {
        cleanupHandles()
        if let process {
            process.terminationHandler = nil
            if process.isRunning {
                process.terminate()
            }
            self.process = nil
        }
        handshaken = false

        let waiting = pending
        pending = [:]
        for (_, continuation) in waiting {
            continuation.resume(throwing: reason)
        }

        let streams = progress
        progress = [:]
        for (_, continuation) in streams {
            continuation.finish(throwing: reason)
        }
    }

    // MARK: - Binary Resolution

    public static func findBinary() -> URL? {
        if let custom = ProcessInfo.processInfo.environment["BIND_BACKEND_PATH"], !custom.isEmpty {
            let url = URL(fileURLWithPath: custom)
            if FileManager.default.isExecutableFile(atPath: url.path) {
                return url
            }
        }

        if let bundleAux = Bundle.main.url(forAuxiliaryExecutable: "bind-backend"),
           FileManager.default.isExecutableFile(atPath: bundleAux.path) {
            return bundleAux
        }

        let helperURL = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/bind-backend")
        if FileManager.default.isExecutableFile(atPath: helperURL.path) {
            return helperURL
        }

        let macosURL = Bundle.main.bundleURL.appendingPathComponent("Contents/MacOS/bind-backend")
        if FileManager.default.isExecutableFile(atPath: macosURL.path) {
            return macosURL
        }

        #if DEBUG
        var dir = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        for _ in 0..<5 {
            let candidate = dir.appendingPathComponent("backend/dist/bind-backend")
            if FileManager.default.isExecutableFile(atPath: candidate.path) {
                return candidate
            }
            dir = dir.deletingLastPathComponent()
        }

        let cwdCandidate = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
            .appendingPathComponent("backend/dist/bind-backend")
        if FileManager.default.isExecutableFile(atPath: cwdCandidate.path) {
            return cwdCandidate
        }
        #endif

        return nil
    }

    public static func findPromptsDir() -> URL? {
        if let url = Bundle.main.url(forResource: "prompts", withExtension: nil) {
            return url
        }
        #if DEBUG
        var dir = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        for _ in 0..<5 {
            let candidate = dir.appendingPathComponent("backend/prompts")
            var isDir: ObjCBool = false
            if FileManager.default.fileExists(atPath: candidate.path, isDirectory: &isDir), isDir.boolValue {
                return candidate
            }
            dir = dir.deletingLastPathComponent()
        }

        let cwdPrompts = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
            .appendingPathComponent("backend/prompts")
        var isDirCwd: ObjCBool = false
        if FileManager.default.fileExists(atPath: cwdPrompts.path, isDirectory: &isDirCwd), isDirCwd.boolValue {
            return cwdPrompts
        }
        #endif
        return nil
    }
}

// MARK: - LineAssembler

/// Synchronous line assembler owned by FileHandle.readabilityHandler.
/// Strictly splits on 0x0A (LF). Never splits on Unicode U+2028 or U+2029.
nonisolated public final class LineAssembler: @unchecked Sendable {
    private var buffer = Data()

    public init() {
        signal(SIGPIPE, SIG_IGN)
    }

    public func take(_ data: Data) -> [Data] {
        guard !data.isEmpty else { return [] }
        buffer.append(data)

        var lines: [Data] = []
        var searchStart = buffer.startIndex
        var lastConsumedIndex = buffer.startIndex

        while let newline = buffer[searchStart...].firstIndex(of: 0x0A) {
            var line = buffer.subdata(in: lastConsumedIndex..<newline)
            if line.last == 0x0D {
                line.removeLast()
            }
            if !line.isEmpty {
                lines.append(line)
            }
            searchStart = newline + 1
            lastConsumedIndex = searchStart
        }

        if lastConsumedIndex > buffer.startIndex {
            buffer.removeSubrange(buffer.startIndex..<lastConsumedIndex)
        }
        return lines
    }

    public func flush() -> [Data] {
        guard !buffer.isEmpty else { return [] }
        var line = buffer
        buffer.removeAll()
        if line.last == 0x0D {
            line.removeLast()
        }
        return line.isEmpty ? [] : [line]
    }
}
