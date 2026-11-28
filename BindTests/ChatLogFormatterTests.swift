import XCTest
@testable import Bind

final class ChatLogFormatterTests: XCTestCase {
    func testFormatMarkdownIncludesThinkingAndToolCalls() {
        let sid = UUID(uuidString: "11111111-2222-3333-4444-555555555555")!
        let userTurn = Turn(
            role: .user,
            content: "what is this app about"
        )

        let toolRecord1 = ToolUseRecord(
            id: "call_abc123",
            name: "search_document",
            input: ["query": .string("app info")],
            result: "Found 2 results in Library.",
            isError: false,
            status: .completed
        )

        let toolRecord2 = ToolUseRecord(
            id: "call_err456",
            name: "read_document",
            input: ["tabIndex": .int(99)],
            result: "Error: Tab index out of bounds.",
            isError: true,
            status: .completed
        )

        let assistantTurn = Turn(
            role: .assistant,
            content: "This app is Bind, a native macOS workspace.",
            error: nil,
            toolUses: [toolRecord1, toolRecord2],
            thinking: "The user wants to know about the current app. Let me check the open tabs and documents.",
            thinkingSeconds: 2.6
        )

        let markdown = ChatLogFormatter.formatMarkdown(
            turns: [userTurn, assistantTurn],
            sessionTitle: "what is this app about",
            sessionId: sid,
            modelLabel: "hf.co/HauhauCS/Qwen2.5-2B-Uncensored"
        )

        // Verifications
        XCTAssertTrue(markdown.contains("# Chat Log: what is this app about"))
        XCTAssertTrue(markdown.contains("11111111-2222-3333-4444-555555555555"))
        XCTAssertTrue(markdown.contains("hf.co/HauhauCS/Qwen2.5-2B-Uncensored"))

        // User turn
        XCTAssertTrue(markdown.contains("what is this app about"))

        // Assistant reasoning
        XCTAssertTrue(markdown.contains("💭 Thought (2.6s)"))
        XCTAssertTrue(markdown.contains("> The user wants to know about the current app."))

        // Tool calls
        XCTAssertTrue(markdown.contains("`search_document` · [completed]"))
        XCTAssertTrue(markdown.contains("call_abc123"))
        XCTAssertTrue(markdown.contains("\"query\" : \"app info\""))
        XCTAssertTrue(markdown.contains("Found 2 results in Library."))

        XCTAssertTrue(markdown.contains("`read_document` · [failed]"))
        XCTAssertTrue(markdown.contains("call_err456"))
        XCTAssertTrue(markdown.contains("Error: Tab index out of bounds."))

        // Final text
        XCTAssertTrue(markdown.contains("This app is Bind, a native macOS workspace."))
    }

    func testRawJSONLFallback() {
        let sid = UUID(uuidString: "22222222-3333-4444-5555-666666666666")!
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let store = SessionStore(baseDirectory: tempDir)

        let turn = Turn(role: .user, content: "Hello fallback")
        let raw = ChatLogFormatter.formatRawJSONL(sessionId: sid, store: store, turns: [turn])

        XCTAssertTrue(raw.contains("Hello fallback"))
    }
}
