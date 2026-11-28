import Foundation
import Testing
@testable import Bind

@Suite(.serialized)
struct ChatBridgeTests {

    // MARK: - Handshake & Process Lifecycle

    @Test func nodeBackendSpawnAndHandshake() async throws {
        let running = await NodeBackend.shared.ensureRunning()
        #expect(running == true, "NodeBackend should successfully spawn bind-backend")

        let version = await NodeBackend.shared.protocolVersion
        #expect(version == BackendProtocol.version, "Protocol version must match v2 handshake")

        let backendInfo = await NodeBackend.shared.backendInfo
        #expect(backendInfo?.contains("bind-backend") == true, "Backend info should identify bind-backend")
    }

    @Test func listProvidersRPC() async throws {
        guard await NodeBackend.shared.ensureRunning() else {
            Issue.record("NodeBackend not running")
            return
        }

        let result = try await NodeBackend.shared.call(
            RPCMethod.providersList,
            params: ProvidersListParams(),
            as: ProvidersListResult.self
        )

        #expect(!result.providers.isEmpty, "Providers list should return at least one provider")

        let providerIds = Set(result.providers.map(\.id))
        #expect(providerIds.contains("openai"), "Providers should contain openai")
        #expect(providerIds.contains("google"), "Providers should contain google")
        #expect(providerIds.contains("ollama"), "Providers should contain ollama")

        // Verify models are populated
        if let openai = result.providers.first(where: { $0.id == "openai" }) {
            #expect(!openai.models.isEmpty, "OpenAI should have default model catalog")
            #expect(openai.auth.kind == "api-key", "OpenAI uses api-key auth")
        }
    }

    @Test func promptsComposeRPC() async throws {
        guard await NodeBackend.shared.ensureRunning() else {
            Issue.record("NodeBackend not running")
            return
        }

        let result = try await NodeBackend.shared.call(
            RPCMethod.promptsCompose,
            params: PromptsComposeParams(mixins: ["citations", "math-formatting"], hasReadTool: true),
            as: PromptsComposeResult.self
        )

        #expect(!result.prompt.isEmpty, "Composed prompt should not be empty")
        #expect(result.prompt.contains("bind:"), "Should contain citations mixin rules")
    }

    @Test func unknownRPCMethodReturnsMethodNotFound() async throws {
        guard await NodeBackend.shared.ensureRunning() else {
            Issue.record("NodeBackend not running")
            return
        }

        do {
            _ = try await NodeBackend.shared.call(
                "invalid/nonexistentMethod",
                params: PingParams(),
                as: RPCEmpty.self
            )
            Issue.record("Should fail with methodNotFound error")
        } catch let err as RPCErrorObject {
            #expect(err.code == RPCErrorCode.methodNotFound, "Error code must be -32601")
        } catch {
            Issue.record("Expected RPCErrorObject but got \(error)")
        }
    }

    // MARK: - Private Pi Isolation

    @Test func piIsolationDoesNotTouchUserPi() async throws {
        let fm = FileManager.default
        let userPiURL = URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent(".pi")
        let piExistedBefore = fm.fileExists(atPath: userPiURL.path)
        let piModDateBefore = (try? fm.attributesOfItem(atPath: userPiURL.path)[.modificationDate]) as? Date

        // Under the test runner the agent folder is redirected to a throwaway folder, never Bind-Dev.
        let agentDir = BindStoragePaths.agentDirectory
        #if DEBUG
        if BindStoragePaths.isUnderTestRunner {
            #expect(!agentDir.path.contains("Application Support/Bind-Dev"), "Tests must not use the live Bind-Dev folder")
        } else {
            #expect(agentDir.path.contains("Bind-Dev"), "Agent directory should be inside Bind-Dev in DEBUG")
        }
        #else
        #expect(agentDir.path.contains("Bind"), "Agent directory should be inside Bind")
        #endif

        // Ensure backend runs
        let running = await NodeBackend.shared.ensureRunning()
        #expect(running == true)

        // Verify user's personal ~/.pi is untouched
        let piExistedAfter = fm.fileExists(atPath: userPiURL.path)
        #expect(piExistedBefore == piExistedAfter, "bind-backend must not create ~/.pi/")

        if piExistedBefore, let beforeDate = piModDateBefore {
            let afterDate = (try? fm.attributesOfItem(atPath: userPiURL.path)[.modificationDate]) as? Date
            #expect(beforeDate == afterDate, "bind-backend must not modify ~/.pi/")
        }
    }

    // MARK: - LineAssembler Deterministic Framing

    @Test func lineAssemblerFragmentedReads() throws {
        let assembler = LineAssembler()

        // Empty read
        #expect(assembler.take(Data()).isEmpty)

        // Split "hello\nworld\n" across 3 byte chunks
        let chunk1 = Data("hel".utf8)
        let chunk2 = Data("lo\nwor".utf8)
        let chunk3 = Data("ld\nfoo".utf8)

        let lines1 = assembler.take(chunk1)
        #expect(lines1.isEmpty)

        let lines2 = assembler.take(chunk2)
        #expect(lines2.count == 1)
        #expect(String(data: lines2[0], encoding: .utf8) == "hello")

        let lines3 = assembler.take(chunk3)
        #expect(lines3.count == 1)
        #expect(String(data: lines3[0], encoding: .utf8) == "world")

        // Flush remaining trailing data without newline
        let flushed = assembler.flush()
        #expect(flushed.count == 1)
        #expect(String(data: flushed[0], encoding: .utf8) == "foo")
    }

    // MARK: - Pi v3 Session JSONL Transcript Decoding & Folding

    @Test func piTranscriptDecodingAndFolding() throws {
        let sampleTranscript = """
        {"type":"session","version":3,"id":"session-uuid-1234","timestamp":"2026-11-02T10:00:00.000Z","cwd":""}
        {"type":"message","id":"u1","parentId":null,"timestamp":"2026-11-02T10:00:01.000Z","message":{"role":"user","content":[{"type":"text","text":"What is Scaled Dot-Product Attention?"}],"timestamp":1730541601000}}
        {"type":"custom","customType":"bind.display","data":{"targetId":"u1","content":"What is Scaled Dot-Product Attention?","metadata":{"sourceDoc":"Attention.pdf"}}}
        {"type":"message","id":"a1","parentId":"u1","timestamp":"2026-11-02T10:00:05.000Z","message":{"role":"assistant","content":[{"type":"thinking","thinking":"Checking Section 3.2 of the paper..."},{"type":"text","text":"Let me read page 4."},{"type":"toolCall","id":"call_read_1","name":"read_document","arguments":{"pages":"4"}}],"api":"anthropic","provider":"anthropic","model":"claude-3-5-sonnet","usage":{},"stopReason":"toolUse","timestamp":1730541605000}}
        {"type":"custom","customType":"bind.display","data":{"targetId":"a1","thinkingSeconds":1.85}}
        {"type":"message","id":"t1","parentId":"a1","timestamp":"2026-11-02T10:00:06.000Z","message":{"role":"toolResult","toolCallId":"call_read_1","toolName":"read_document","content":[{"type":"text","text":"[1] We call our particular attention Scaled Dot-Product Attention."}],"isError":false,"timestamp":1730541606000}}
        {"type":"message","id":"a2","parentId":"t1","timestamp":"2026-11-02T10:00:08.000Z","message":{"role":"assistant","content":[{"type":"text","text":"Scaled Dot-Product Attention computes dot products of queries with keys divided by sqrt(d_k)."}],"api":"anthropic","provider":"anthropic","model":"claude-3-5-sonnet","usage":{},"stopReason":"stop","timestamp":1730541608000}}
        """

        let entries = try PiSession.read(from: Data(sampleTranscript.utf8))
        #expect(entries.count == 7, "Should decode 7 JSONL entries (header + 4 messages + 2 custom displays)")

        let turns = PiSession.turns(from: entries)
        #expect(turns.count == 3, "Should fold into 3 turns: User, Assistant 1 (with folded tool use), Assistant 2")

        // 1. User Turn
        let userTurn = turns[0]
        #expect(userTurn.role == .user)
        #expect(userTurn.content == "What is Scaled Dot-Product Attention?")
        #expect(userTurn.metadata["sourceDoc"] == "Attention.pdf")

        // 2. Assistant Turn 1 (with tool call and tool result folded)
        let assistantTurn1 = turns[1]
        #expect(assistantTurn1.role == .assistant)
        #expect(assistantTurn1.content == "Let me read page 4.")
        #expect(assistantTurn1.thinking == "Checking Section 3.2 of the paper...")
        #expect(assistantTurn1.thinkingSeconds == 1.85)
        #expect(assistantTurn1.toolUses.count == 1)

        let toolUse = assistantTurn1.toolUses[0]
        #expect(toolUse.id == "call_read_1")
        #expect(toolUse.name == "read_document")
        #expect(toolUse.input["pages"] == "4")
        #expect(toolUse.result == "[1] We call our particular attention Scaled Dot-Product Attention.")
        #expect(toolUse.status == .completed)
        #expect(toolUse.isError == false)

        // 3. Assistant Turn 2 (final answer)
        let assistantTurn2 = turns[2]
        #expect(assistantTurn2.role == .assistant)
        #expect(assistantTurn2.content.contains("Scaled Dot-Product Attention computes"))
        #expect(assistantTurn2.toolUses.isEmpty)
    }

    @Test func piTranscriptWithToolDenialFolding() throws {
        let denialTranscript = """
        {"type":"session","version":3,"id":"denial-session","timestamp":"2026-11-02T10:00:00.000Z","cwd":""}
        {"type":"message","id":"u1","parentId":null,"timestamp":"2026-11-02T10:00:01.000Z","message":{"role":"user","content":[{"type":"text","text":"Run shell script"}],"timestamp":1730541601000}}
        {"type":"message","id":"a1","parentId":"u1","timestamp":"2026-11-02T10:00:05.000Z","message":{"role":"assistant","content":[{"type":"toolCall","id":"call_shell_1","name":"bash","arguments":{"command":"rm -rf /"}}],"api":"anthropic","provider":"anthropic","model":"claude-3-5-sonnet","usage":{},"stopReason":"toolUse","timestamp":1730541605000}}
        {"type":"message","id":"t1","parentId":"a1","timestamp":"2026-11-02T10:00:06.000Z","message":{"role":"toolResult","toolCallId":"call_shell_1","toolName":"bash","content":[{"type":"text","text":"User denied tool execution."}],"details":{"denied":true},"isError":true,"timestamp":1730541606000}}
        """

        let entries = try PiSession.read(from: Data(denialTranscript.utf8))
        let turns = PiSession.turns(from: entries)
        #expect(turns.count == 2)

        let assistantTurn = turns[1]
        #expect(assistantTurn.toolUses.count == 1)
        let record = assistantTurn.toolUses[0]
        #expect(record.status == .denied)
        #expect(record.isError == true)
        #expect(record.result == "User denied tool execution.")
    }

    // MARK: - SessionStore Persistence & CRUD

    @Test func sessionStorePersistence() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("BindTestStore-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let store = SessionStore(baseDirectory: tempDir)

        // Initially empty
        let initialList = try await store.loadConversations()
        #expect(initialList.isEmpty)

        // Save conversation
        let sessionId = UUID()
        let meta = ConversationMeta(
            id: sessionId,
            title: "Transformer Attention Discussion",
            messageCount: 4,
            snippet: "What is attention?"
        )
        try await store.saveConversation(meta)

        // Read back
        let savedList = try await store.loadConversations()
        #expect(savedList.count == 1)
        #expect(savedList[0].id == sessionId)
        #expect(savedList[0].title == "Transformer Attention Discussion")
        #expect(savedList[0].messageCount == 4)

        // Update conversation
        var updated = meta
        updated.title = "Updated Attention Notes"
        try await store.saveConversation(updated)

        let updatedList = try await store.loadConversations()
        #expect(updatedList.count == 1)
        #expect(updatedList[0].title == "Updated Attention Notes")

        // Delete conversation
        await store.deleteSession(sessionId)
        let afterDelete = try await store.loadConversations()
        #expect(afterDelete.isEmpty)
    }

    // MARK: - Concurrency: Single-Flight ensureRunning

    @Test func concurrentEnsureRunningSingleFlight() async throws {
        // Fire 10 concurrent tasks calling ensureRunning
        let results = await withTaskGroup(of: Bool.self) { group in
            for _ in 0..<10 {
                group.addTask {
                    await NodeBackend.shared.ensureRunning()
                }
            }
            var collected: [Bool] = []
            for await res in group {
                collected.append(res)
            }
            return collected
        }

        #expect(results.count == 10)
        #expect(results.allSatisfy { $0 == true }, "All concurrent calls must resolve to true without crashing")
    }

    // MARK: - AIProviderCatalog Observable State

    @MainActor
    @Test func aiProviderCatalogSyncAndQueries() async throws {
        let catalog = AIProviderCatalog.shared
        await catalog.refresh()

        #expect(catalog.backendError == nil, "Catalog refresh should succeed without error")
        #expect(!catalog.providers.isEmpty, "Catalog should have providers populated")

        let resolved = catalog.resolvedProviderId(preferred: nil)
        #expect(!resolved.isEmpty)

        let model = catalog.resolvedModelId(providerId: resolved, preferred: nil)
        #expect(!model.isEmpty)
    }

    // MARK: - BackendChatEngine Session Loading

    @Test func backendChatEngineSessionLoading() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("BindEngineTest-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let engine = BackendChatEngine(chatsDirectory: tempDir)
        let testId = UUID()

        // Empty session returns empty turns
        let emptyTurns = try await engine.loadSession(testId)
        #expect(emptyTurns.isEmpty)

        // Delete is safe on non-existent session
        await engine.deleteSession(testId)
    }

    // MARK: - JSONValue Round-Trip

    @Test func jsonValueRoundTrip() throws {
        let original: JSONValue = [
            "string": "hello world",
            "int": 42,
            "double": 3.14159,
            "bool": true,
            "null": nil,
            "array": [1, 2, "three"],
            "nested": ["key": "value"]
        ]

        let data = try JSONEncoder().encode(original)
        let decoded = try JSONDecoder().decode(JSONValue.self, from: data)

        #expect(decoded["string"]?.stringValue == "hello world")
        #expect(decoded["int"]?.intValue == 42)
        #expect(decoded["double"]?.doubleValue == 3.14159)
        #expect(decoded["bool"]?.boolValue == true)
        #expect(decoded["null"]?.isNull == true)
        #expect(decoded["array"]?[0]?.intValue == 1)
        #expect(decoded["nested"]?["key"]?.stringValue == "value")
    }

    // MARK: - Shutdown Mid-Request & Respawn Recovery

    @Test func shutdownCancelsActiveCallsWithoutHanging() async throws {
        let backend = NodeBackend()
        let running = await backend.ensureRunning()
        #expect(running == true)

        // Spawn a stream on isolated backend and immediately trigger shutdown
        let stream = await backend.stream(
            RPCMethod.chatSend,
            params: ChatParams(
                providerId: "anthropic",
                model: "claude-3-5-sonnet",
                sessionId: UUID().uuidString,
                user: .object(["role": .string("user"), "content": .string("hi")]),
                maxTokens: 100,
                maxIterations: 1
            )
        )

        // Shut down isolated backend while stream is active
        await backend.shutdown()

        // Stream must terminate promptly with notRunning or crashed error, NOT hang
        var didCatchError = false
        do {
            for try await _ in stream {
                // Should not receive items
            }
        } catch {
            didCatchError = true
            #expect(error is NodeBackendError)
        }
        #expect(didCatchError, "Stream should fail promptly when backend is shut down")

        // Isolated backend should cleanly respawn on the next call
        let respawned = await backend.ensureRunning()
        #expect(respawned == true, "Backend should respawn successfully after shutdown")
        await backend.shutdown()
    }

    // MARK: - LineAssembler CRLF Parsing & Bulk Performance

    @Test func lineAssemblerCRLFParsingAndBulkPerformance() throws {
        let assembler = LineAssembler()

        // 1. CRLF (\r\n) framing
        let crlfData = Data("{\"a\":1}\r\n{\"b\":2}\r\n\r\n".utf8)
        let lines = assembler.take(crlfData)
        #expect(lines.count == 2, "Should produce 2 non-empty lines, ignoring empty blank lines")
        #expect(String(data: lines[0], encoding: .utf8) == "{\"a\":1}")
        #expect(String(data: lines[1], encoding: .utf8) == "{\"b\":2}")

        // 2. Trailing flush with \r\n
        _ = assembler.take(Data("{\"c\":3}\r".utf8))
        let flushed = assembler.flush()
        #expect(flushed.count == 1)
        #expect(String(data: flushed[0], encoding: .utf8) == "{\"c\":3}")

        // 3. Bulk performance: 2,000 lines in one chunk
        var bulkString = ""
        for i in 0..<2000 {
            bulkString += "{\"line\":\(i)}\n"
        }
        let start = DispatchTime.now().uptimeNanoseconds
        let bulkLines = assembler.take(Data(bulkString.utf8))
        let elapsedMs = Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000.0

        #expect(bulkLines.count == 2000)
        #expect(elapsedMs < 100.0, "Bulk line parsing of 2000 lines took \(elapsedMs)ms, should be < 100ms")
    }

    // MARK: - JSONValue Flexible Accessors & RPCCoding Decoders

    @Test func jsonValueFlexibleTypeAccessors() throws {
        let stringInt: JSONValue = "42"
        #expect(stringInt.intValue == 42)
        #expect(stringInt.doubleValue == 42.0)

        let stringDouble: JSONValue = "3.14159"
        #expect(stringDouble.doubleValue == 3.14159)

        let stringTrue: JSONValue = "true"
        let stringFalse: JSONValue = "FALSE"
        #expect(stringTrue.boolValue == true)
        #expect(stringFalse.boolValue == false)

        // RPCCoding edge cases
        let decodedNull = try RPCCoding.decode(JSONValue.self, from: nil)
        #expect(decodedNull == .null)

        let decodedEmpty = try RPCCoding.decode(RPCEmpty.self, from: nil)
        #expect(type(of: decodedEmpty) == RPCEmpty.self)
    }

    // MARK: - Pi Message ModelText Skill Stripping

    @Test func piModelTextStripsSkillsAnywhere() {
        #expect(PiMessage.modelText(from: "[[skill:summarize]]") == "summarize")
        #expect(PiMessage.modelText(from: "[[skill:code]] /") == "code")
        #expect(PiMessage.modelText(from: "Please [[skill:extract]] the key points") == "Please the key points")
        #expect(PiMessage.modelText(from: "[[skill:doc]] Analyze page 3") == "Analyze page 3")
        #expect(PiMessage.modelText(from: "") == "Go")
        #expect(PiMessage.modelText(from: "/") == "/")
    }

    // MARK: - Tool Execution & Confirmation Contract

    private nonisolated struct MockSearchTool: AgentTool {
        var name: String { "search_document" }
        var description: String { "Searches document" }
        var inputSchema: [String: Any] { ["type": "object"] }

        func category(for input: ToolInput) -> ToolCategory {
            .readOnly
        }

        func execute(input: ToolInput, context: ToolExecutionContext) async throws -> ToolOutput {
            if input["query"] == "fail" {
                return .error("Search failed")
            }
            return .success("Found 3 results")
        }
    }

    @Test func toolExecutionAndCategoryContract() async throws {
        let tool = MockSearchTool()
        #expect(tool.name == "search_document")
        #expect(tool.category(for: ["query": "attention"]) == .readOnly)

        let ctx = ToolExecutionContext(workingDirectory: BindStoragePaths.agentDirectory)
        let successOut = try await tool.execute(input: ["query": "attention"], context: ctx)
        #expect(!successOut.isError)
        #expect(successOut.content == "Found 3 results")

        let failOut = try await tool.execute(input: ["query": "fail"], context: ctx)
        #expect(failOut.isError)
        #expect(failOut.content == "Search failed")

        let deniedOut = ToolOutput.denied()
        #expect(deniedOut.isError && deniedOut.denied)
    }
}
