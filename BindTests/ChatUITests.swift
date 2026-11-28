import Foundation
import Testing
@testable import Bind
import BindMarkdownUI

@MainActor
@Suite(.serialized)
struct ChatUITests {

    // MARK: - CitationAnchor Scheme & Parsing

    @Test func citationAnchorSchemeAndIDParsing() {
        // Direct bind:N scheme
        let u1 = URL(string: "bind:1")!
        #expect(CitationAnchor.sourceID(in: u1) == 1)

        // bind:source:N scheme
        let u2 = URL(string: "bind:source:42")!
        #expect(CitationAnchor.sourceID(in: u2) == 42)

        // Backward compatibility: oak:N scheme
        let u3 = URL(string: "oak:7")!
        #expect(CitationAnchor.sourceID(in: u3) == 7)

        // Backward compatibility: oak:source:N scheme
        let u4 = URL(string: "oak:source:108")!
        #expect(CitationAnchor.sourceID(in: u4) == 108)

        // Invalid or foreign URLs
        #expect(CitationAnchor.sourceID(in: URL(string: "https://example.com")!) == nil)
        #expect(CitationAnchor.sourceID(in: URL(string: "bind:")!) == nil)
        #expect(CitationAnchor.sourceID(in: URL(string: "bind:source:")!) == nil)
        #expect(CitationAnchor.sourceID(in: URL(string: "bind:abc")!) == nil)
        #expect(CitationAnchor.sourceID(in: URL(string: "oak:invalid")!) == nil)
        #expect(CitationAnchor.sourceID(in: URL(string: "file:///tmp/doc.pdf")!) == nil)
    }

    // MARK: - CitationSourceRegistry Persistence & Queries

    @Test func citationSourceRegistryPersistenceRoundTrip() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("BindCitationTest-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let sessionId = UUID()
        let registry = CitationSourceRegistry(sessionId: sessionId, directory: tempDir)

        let src1 = CitationSourceRegistry.Source(
            itemId: "attention.pdf",
            page: 3,
            heading: "Background",
            text: "The dominant sequence transduction models are based on complex recurrent networks."
        )
        let src2 = CitationSourceRegistry.Source(
            itemId: "resnet.pdf",
            page: 5,
            heading: "Residual Learning",
            text: "Deeper neural networks are more difficult to train."
        )

        let id1 = registry.register(src1)
        let id2 = registry.register(src2)

        #expect(id1 == 1)
        #expect(id2 == 2)

        let retrieved1 = registry.source(for: id1)
        #expect(retrieved1?.itemId == "attention.pdf")
        #expect(retrieved1?.page == 3)
        #expect(retrieved1?.heading == "Background")

        let retrieved2 = registry.source(for: id2)
        #expect(retrieved2?.itemId == "resnet.pdf")
        #expect(retrieved2?.text?.contains("Deeper neural networks") == true)

        // Save to disk
        registry.save()

        // Persistence test: Load with a fresh registry instance pointing to same directory
        let secondRegistry = CitationSourceRegistry(sessionId: sessionId, directory: tempDir)

        let reloaded1 = secondRegistry.source(for: id1)
        #expect(reloaded1?.itemId == "attention.pdf")
        #expect(reloaded1?.page == 3)

        let reloaded2 = secondRegistry.source(for: id2)
        #expect(reloaded2?.itemId == "resnet.pdf")

        // Numbering passages helper
        let docText = "# Intro\n\nTransformers dispense with recurrence and rely entirely on self-attention."
        let numbered = secondRegistry.numbered(docText, itemId: "attention.pdf", page: 1)
        #expect(numbered.contains("[3]"))

        // Delete table cleanup
        CitationSourceRegistry.deleteTable(sessionId: sessionId, directory: tempDir)
    }

    // MARK: - ChatDisplayItem Grouping

    @Test func chatDisplayItemGrouping() {
        // Empty turns
        #expect(ChatDisplayItem.build(from: [], isStreaming: false).isEmpty)

        // User Turn
        let userTurn = Turn(
            role: .user,
            content: "Hello",
            attachments: [
                TurnAttachment(type: .imageCapture, label: "chart.png", imageData: Data([0, 1]))
            ]
        )
        let assistantTurn = Turn(role: .assistant, content: "Hi there!", isStreaming: false)

        let items = ChatDisplayItem.build(from: [userTurn, assistantTurn], isStreaming: false)
        #expect(items.count == 2)

        if case .turn(let t) = items[0] {
            #expect(t.role == .user)
            #expect(t.content == "Hello")
            #expect(t.attachments.count == 1)
        } else {
            Issue.record("Expected first item to be user turn")
        }

        if case .turn(let t) = items[1] {
            #expect(t.role == .assistant)
            #expect(t.content == "Hi there!")
            #expect(t.isStreaming == false)
        } else {
            Issue.record("Expected second item to be assistant turn")
        }
    }

    @Test func chatDisplayItemReasoningAndToolUniqueIDs() {
        let toolRecord = ToolUseRecord(
            id: "call-1",
            name: "read_document",
            input: ToolInput(values: ["page": .int(2)]),
            result: "Page 2 content",
            isError: false,
            status: .completed
        )
        let substantiveProse = "Here is the detailed summary of page 2 containing sufficient substantive response prose to exceed the one hundred character threshold for notes."
        let assistantTurn = Turn(
            role: .assistant,
            content: substantiveProse,
            isStreaming: false,
            toolUses: [toolRecord],
            thinking: "Reading page 2 first...",
            thinkingSeconds: 1.2
        )

        let items = ChatDisplayItem.build(from: [assistantTurn], isStreaming: false)
        #expect(items.count == 2)

        // Ensure IDs are strictly unique
        let ids = items.map { $0.id }
        #expect(Set(ids).count == items.count)

        if items.indices.contains(0), case .steps(let id, let steps, let isLive) = items[0] {
            #expect(id == "steps-\(assistantTurn.id.uuidString)")
            #expect(steps.count == 2) // thinking + tool
            #expect(isLive == false)
        } else {
            Issue.record("Expected first item to be steps")
        }

        if items.indices.contains(1), case .turn(let turn) = items[1] {
            #expect(turn.id.uuidString == assistantTurn.id.uuidString)
            #expect(turn.content == substantiveProse)
        } else {
            Issue.record("Expected second item to be prose turn")
        }
    }

    // MARK: - DeltaCoalescer Byte Threshold & Flush Mechanics

    @Test func deltaCoalescerByteThresholdAndFlush() async throws {
        var committedChunks: [String] = []
        let coalescer = DeltaCoalescer(byteThreshold: 256, idleMilliseconds: 33) { chunk in
            committedChunks.append(chunk)
        }

        // Send a small chunk (< 256 bytes)
        let smallChunk = "Hello, world!"
        coalescer.buffer(smallChunk)

        // It shouldn't commit immediately because it hasn't exceeded 256 bytes or timed out
        #expect(committedChunks.isEmpty)

        // Exceed byte threshold with a 300-byte string
        let largeChunk = String(repeating: "A", count: 300)
        coalescer.buffer(largeChunk)

        // Should have flushed immediately on exceeding 256 bytes
        #expect(committedChunks.count == 1)
        #expect(committedChunks[0] == smallChunk + largeChunk)

        // Send another small chunk and force finalize()
        coalescer.buffer("Final thoughts.")
        coalescer.finalize()
        #expect(committedChunks.count == 2)
        #expect(committedChunks[1] == "Final thoughts.")
    }

    // MARK: - DeltaCoalescer Idle Timer Cadence

    @Test func deltaCoalescerIdleTimerEmits() async throws {
        var committedChunks: [String] = []
        let coalescer = DeltaCoalescer(byteThreshold: 256, idleMilliseconds: 33) { chunk in
            committedChunks.append(chunk)
        }

        coalescer.buffer("Tick")
        #expect(committedChunks.isEmpty)

        // The flush runs on the main actor 33 ms later, and in a full parallel run the main actor can be busy for
        // longer, so wait for it instead of sleeping a fixed time. Its task holds the coalescer weakly, so keep it alive.
        try await waitUntil { !committedChunks.isEmpty }
        withExtendedLifetime(coalescer) {}

        #expect(committedChunks == ["Tick"])
    }

    // MARK: - ChatViewModel Session Operations

    @Test func chatViewModelSessionManagement() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("BindChatVMTest-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let store = SessionStore(baseDirectory: tempDir)
        let engine = BackendChatEngine(chatsDirectory: tempDir)

        let vm = ChatViewModel(chatsDirectory: tempDir, engine: engine, store: store)
        await vm.loadSessionList()

        // Fresh session has empty turns
        #expect(vm.turns.isEmpty)
        #expect(vm.isStreaming == false)

        // Add a mock conversation to store and sessionList
        let testSessionId = vm.sessionId
        let meta = ConversationMeta(id: testSessionId, title: "Initial Title", messageCount: 1, snippet: "Hello")
        try await store.saveConversation(meta)
        await vm.loadSessionList()

        #expect(vm.sessionList.contains(where: { $0.id == testSessionId }))

        // Rename session
        vm.renameSession(testSessionId, to: "Custom Title")
        #expect(vm.sessionTitle == "Custom Title")

        // Create new session
        vm.newSession()
        #expect(vm.sessionId != testSessionId)
        #expect(vm.turns.isEmpty)
        #expect(vm.sessionTitle == nil)

        // Switch back to previous session
        vm.loadSession(testSessionId)
        #expect(vm.sessionId == testSessionId)
        #expect(vm.sessionTitle == "Custom Title")

        // Clicking the active session again should dismiss history drawer
        vm.showHistory = true
        vm.loadSession(testSessionId)
        #expect(vm.showHistory == false)

        // Delete session
        vm.deleteSessionFromList(testSessionId)
        // Yield to allow Task in deleteSessionFromList to finish
        try await Task.sleep(nanoseconds: 20_000_000)
        #expect(!vm.sessionList.contains(where: { $0.id == testSessionId }))
    }

    @Test func chatViewModelBootstrapRestoresRecentSession() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("BindChatBootstrapTest-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let store = SessionStore(baseDirectory: tempDir)
        let savedSessionId = UUID()
        let meta = ConversationMeta(
            id: savedSessionId,
            title: "Existing Research Chat",
            createdAt: Date().addingTimeInterval(-3600),
            updatedAt: Date().addingTimeInterval(-1800),
            messageCount: 2,
            snippet: "Important conclusions"
        )
        try await store.saveConversation(meta)

        let vm = ChatViewModel(chatsDirectory: tempDir, store: store)
        #expect(vm.sessionList.isEmpty)

        await vm.bootstrap()

        #expect(vm.sessionList.count == 1)
        #expect(vm.sessionList.first?.id == savedSessionId)
        #expect(vm.sessionId == savedSessionId)
        #expect(vm.sessionTitle == "Existing Research Chat")
    }

    // MARK: - ChatViewModel Attachment Management

    @Test func chatViewModelAttachmentLifecycle() {
        let vm = ChatViewModel()

        #expect(vm.pendingAttachments.isEmpty)

        vm.addImageAttachment(imageData: Data([1, 2, 3]), label: "test1.png")
        vm.addTextAttachment(label: "selection", text: "Important excerpt", pageIndex: 2)
        #expect(vm.pendingAttachments.count == 2)

        let firstId = vm.pendingAttachments[0].id
        let secondId = vm.pendingAttachments[1].id

        #expect(vm.pendingAttachments[0].type == .imageCapture)
        #expect(vm.pendingAttachments[1].type == .textSelection)
        #expect(vm.pendingAttachments[1].textContent == "Important excerpt")

        // Removal
        vm.removeAttachment(firstId)
        #expect(vm.pendingAttachments.count == 1)
        #expect(vm.pendingAttachments[0].id == secondId)

        // Remove remaining
        vm.removeAttachment(secondId)
        #expect(vm.pendingAttachments.isEmpty)
    }

    // MARK: - Streaming Markdown Sanitizer Bind Source Handling

    @Test func markdownSanitizerHandlesBindSources() {
        // Internal scheme verification
        #expect(StreamingMarkdownSanitizer.isInternalScheme("bind:1"))
        #expect(StreamingMarkdownSanitizer.isInternalScheme("oak:42"))
        #expect(!StreamingMarkdownSanitizer.isInternalScheme("https://example.com"))

        // Citation placeholders
        #expect(StreamingMarkdownSanitizer.isCitationPlaceholder("${BIND-SOURCE}"))
        #expect(StreamingMarkdownSanitizer.isCitationPlaceholder("${OAK-SOURCE}"))
        #expect(!StreamingMarkdownSanitizer.isCitationPlaceholder("regular text"))

        // Unclosed streaming link completion
        let incompleteLink = "According to [Ref](bind:1"
        let completed = StreamingMarkdownSanitizer.completeTrailingLink(incompleteLink)
        #expect(completed == "According to [Ref](bind:1)")

        let alreadyComplete = "According to [Ref](bind:1) here is more text"
        #expect(StreamingMarkdownSanitizer.completeTrailingLink(alreadyComplete) == alreadyComplete)
    }
}
