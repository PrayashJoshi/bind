import Foundation
import Testing
@testable import Bind

/// 4.9: the agent's read-only mark tools, `find_marks` and `open_marks`, and Q2's eval of co-attachment against a
/// typed relation table.
@MainActor
struct MarkToolsTests {

    /// A store with marks in two files, one orphaned, one with a reply, and a note paragraph attaching two of them.
    static func library() async throws -> (BindMetadataStore, pdf: UUID, note: UUID, agentNote: UUID, marks: [String: MarkRecord], names: [UUID: String]) {
        let store = BindMetadataStore(inMemory: true)
        let pdf = UUID(), note = UUID(), agentNote = UUID()
        let names = [pdf: "Algorithms.pdf", note: "Recursion notes", agentNote: "Connections"]
        for (id, name) in names { try await store.insertTestSource(id: id, name: name) }
        func add(_ key: String, _ quote: String, _ source: UUID, _ intent: MarkIntent, page: Int? = nil, heading: String? = nil,
                 note text: String? = nil, status: MarkStatus = .active) async throws -> (String, MarkRecord) {
            var selectors: [AnchorSelector] = [.textQuote(exact: quote, prefix: "before the ", suffix: " after it")]
            if let page { selectors.append(.pdfPage(index: page, label: nil, quads: [])) }
            if let heading { selectors.append(.headingPath(["Recursion", heading])) }
            let mark = try await store.addMark(MarkRecord(sourceID: source, anchor: Anchor(sourceID: source, selectors: selectors), quote: quote,
                                                          intent: intent, noteText: text, status: status))
            return (key, mark)
        }
        var marks: [String: MarkRecord] = [:]
        for made in [
            try await add("base", "A recursive method must have a base case that stops it.", pdf, .revisit, page: 40),
            try await add("stack", "Each call adds a frame to the stack.", pdf, .explain, page: 41, note: "why does the stack grow?"),
            try await add("tail", "Tail calls can reuse the frame.", note, .note, heading: "Cost", note: "compilers differ"),
            try await add("lost", "A sentence that was deleted.", note, .revisit, status: .orphaned),
        ] { marks[made.0] = made.1 }
        _ = try await store.addReply(markID: marks["stack"]!.id, author: .agent, body: "Every call keeps its locals until it returns.")
        let paragraph = "The frame cost explains why tail calls matter: they reuse it."
        for key in ["stack", "tail"] {
            _ = try await store.addAttachment(MarkAttachmentRecord(markID: marks[key]!.id, noteSourceID: agentNote, anchor: Anchor(sourceID: agentNote, selectors: [
                .textQuote(exact: paragraph, prefix: "", suffix: ""), .textPosition(start: 10, end: 10 + paragraph.utf16.count)])))
        }
        return (store, pdf, note, agentNote, marks, names)
    }

    static func run(_ tool: some AgentTool, _ input: ToolInput, session: UUID) async throws -> String {
        try await tool.execute(input: input, context: ToolExecutionContext(sessionId: session)).content
    }

    @Test func findMarksListsFiltersGroupsAndPages() async throws {
        let (store, pdf, _, _, marks, names) = try await Self.library()
        let session = UUID()
        let find = FindMarksTool(store: store, inView: { pdf }, names: { names[$0] ?? "?" })

        let all = try await Self.run(find, [:], session: session)
        #expect(all.hasPrefix("4 marks, newest first"))
        #expect(all.contains("## Algorithms.pdf (2)") && all.contains("## Recursion notes (2)"))
        #expect(all.contains("Explain · Algorithms.pdf p. 42") && all.contains("note: why does the stack grow?") && all.contains("1 reply"))
        #expect(all.contains("Note · Recursion notes § Cost") && all.contains("attached in 1 note paragraph"))
        #expect(all.contains("place lost"), "orphaned marks are shown, and say so")

        let words = try await Self.run(find, ["query": "why does recursion grow the stack"], session: session)
        #expect(words.contains("best match first") && words.components(separatedBy: "\n").dropFirst(3).first?.contains("Explain") == true, "\(words)")
        #expect(try await Self.run(find, ["intent": "note"], session: session).hasPrefix("1 mark"))
        #expect(try await Self.run(find, ["in_view": true], session: session).hasPrefix("2 marks"))
        #expect(try await Self.run(find, ["status": "orphaned"], session: session).contains("A sentence that was deleted."))
        #expect(try await Self.run(find, ["file": "recursion"], session: session).hasPrefix("2 marks"))
        #expect(try await Self.run(find, ["query": "zebra"], session: session).contains("No marks match \"zebra\""))
        let byIntent = try await Self.run(find, ["group_by": "intent"], session: session)
        #expect(byIntent.contains("## Revisit (2)"))

        // Handles are stable in a chat, and another chat starts its own.
        let handle = MarkHandles.shared.handle(marks["stack"]!.id, session: session)
        #expect(all.contains("\(handle) · Explain"))
        #expect(MarkHandles.shared.markID(handle, session: session) == marks["stack"]!.id)
        #expect(MarkHandles.shared.markID(handle, session: UUID()) == nil)
    }

    @Test func findMarksPagesWithACursor() async throws {
        let store = BindMetadataStore(inMemory: true), source = UUID()
        try await store.insertTestSource(id: source, name: "Long.pdf")
        for i in 0..<25 {
            _ = try await store.addMark(MarkRecord(sourceID: source, anchor: Anchor(sourceID: source, selectors: [.pdfPage(index: i, label: nil, quads: [])]),
                                                   quote: "line \(i)", intent: .revisit))
        }
        let find = FindMarksTool(store: store, inView: { nil }, names: { _ in "Long.pdf" })
        let first = try await Self.run(find, [:], session: UUID())
        #expect(first.contains("showing 1–20") && first.hasSuffix("More: cursor=20"))
        let second = try await Self.run(find, ["cursor": 20], session: UUID())
        #expect(second.contains("showing 21–25") && !second.contains("More:"))
    }

    @Test func openMarksGivesTheQuoteInContextRepliesAndConnections() async throws {
        let (store, pdf, _, _, marks, names) = try await Self.library()
        let session = UUID()
        _ = try await Self.run(FindMarksTool(store: store, inView: { pdf }, names: { names[$0] ?? "?" }), [:], session: session)
        let open = OpenMarksTool(store: store, names: { names[$0] ?? "?" })
        let stack = MarkHandles.shared.handle(marks["stack"]!.id, session: session)
        let tail = MarkHandles.shared.handle(marks["tail"]!.id, session: session)
        let out = try await Self.run(open, ["handles": .array([.string(stack), .string("m99")])], session: session)
        #expect(out.contains("…before the [Each call adds a frame to the stack.] after it…"))
        #expect(out.contains("Note: why does the stack grow?"))
        #expect(out.contains("- agent: Every call keeps its locals until it returns."))
        #expect(out.contains("- Connections: \"The frame cost explains why tail calls matter"))
        #expect(out.contains("also attaches: \(tail) (Note · Recursion notes § Cost"))
        #expect(out.contains("Unknown handles: m99"))
        #expect(try await Self.run(open, ["handles": .string("\(stack), \(tail)")], session: session).components(separatedBy: "### ").count == 3,
                "a comma list works too")
        #expect(try await open.execute(input: [:], context: ToolExecutionContext(sessionId: session)).isError)
    }
}
