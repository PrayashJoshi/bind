import Foundation
import PDFKit
import SwiftUI
import Synchronization
import Testing
@testable import Bind

@MainActor
struct AgentOpenAndReadTests {
    private func index(_ names: [(String, String?)]) -> SourceNameIndex {
        let index = SourceNameIndex()
        index.replace(with: names.map {
            NamedSource(id: UUID(), name: $0.0, ext: $0.1, kind: .markdown, folderKey: "f", rootKey: "managed", lastOpenedAt: nil)
        })
        return index
    }

    @Test func partOfANameFindsTheDocument() {
        let names = index([("Stanford_SOP", "pdf"), ("Academic_CV", "pdf")])
        #expect(NavigateWorkspaceTool.libraryMatches(for: "SOp", in: names).map(\.name) == ["Stanford_SOP"])
    }

    @Test func aFileNameWithItsExtensionFindsTheDocument() {
        let names = index([("AGENTS", "md"), ("Other", "md")])
        #expect(NavigateWorkspaceTool.libraryMatches(for: "AGENTS.md", in: names).map(\.name) == ["AGENTS"])
    }

    @Test func nothingMatchingOpensNothingAndSaysSo() async throws {
        let layout = LayoutState()
        let before = layout.tabs.count
        let tool = NavigateWorkspaceTool(layoutState: layout, names: index([("Academic_CV", "pdf")]))
        let output = try await tool.execute(input: ["action": "open_tab", "name": "SOp"], context: ToolExecutionContext())
        #expect(output.isError && output.content.contains("library"))
        #expect(layout.tabs.count == before)
    }

    @Test func aLibraryDocumentOpensAsARealTabAndOnlyOnce() async throws {
        let store = BindMetadataStore(inMemory: true)
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("open-\(UUID().uuidString)")
        let layout = LayoutState()
        layout.notes = BindStorageProvider(metadataStore: store, contentStorage: BindContentStorage(baseDirectory: base))
        let doc = try await store.createDocument(BindDocumentRecord(name: "Stanford_SOP", documentKind: .markdown))
        let names = SourceNameIndex()
        names.replace(with: [NamedSource(id: doc.id, name: "Stanford_SOP", ext: "md", kind: .markdown, folderKey: "f", rootKey: "managed", lastOpenedAt: nil)])
        let tool = NavigateWorkspaceTool(layoutState: layout, names: names)

        let output = try await tool.execute(input: ["action": "open_tab", "name": "SOp"], context: ToolExecutionContext())
        #expect(!output.isError)
        #expect(layout.activeTab?.title == "Stanford_SOP")
        #expect(layout.activeTab?.fileURL != nil)

        let count = layout.tabs.count
        _ = try await tool.execute(input: ["action": "open_tab", "name": "SOp"], context: ToolExecutionContext())
        #expect(layout.tabs.count == count)
    }

    @Test func aPathIsNeverOpened() async throws {
        let layout = LayoutState()
        let before = layout.tabs.count
        let tool = NavigateWorkspaceTool(layoutState: layout, names: index([]))
        let output = try await tool.execute(input: ["action": "open_tab", "path": "/etc/hosts", "title": "hosts"], context: ToolExecutionContext())
        #expect(output.isError)
        #expect(!layout.tabs.contains { $0.fileURL?.path == "/etc/hosts" })
        #expect(layout.tabs.count == before)
    }

    @Test func severalMatchesAreListedNotGuessed() async throws {
        let layout = LayoutState()
        let before = layout.tabs.count
        let tool = NavigateWorkspaceTool(layoutState: layout, names: index([("SOP draft", "md"), ("SOP final", "md")]))
        let output = try await tool.execute(input: ["action": "open_tab", "name": "SOP"], context: ToolExecutionContext())
        #expect(!output.isError && output.content.contains("SOP draft") && output.content.contains("source_id"))
        #expect(layout.tabs.count == before)
    }

    @Test func aTabOpenedAfterTheSnapshotCanBeRead() async throws {
        let layout = LayoutState()
        let first = layout.openDocumentTab(title: "First", kind: .markdown, initialText: "first body")
        let snapshot = await LLMContextProvider.buildSnapshot(from: layout)
        let registry = CitationSourceRegistry(sessionId: UUID())
        let targets = WorkspaceTargets(snapshot: snapshot, layout: layout)
        let tool = ReadDocumentTool(targets: targets, sources: registry)

        let url = FileManager.default.temporaryDirectory.appendingPathComponent("later-\(UUID().uuidString).md")
        try "body of the later file".write(to: url, atomically: true, encoding: .utf8)
        let later = layout.openDocumentTab(title: "Later", kind: .markdown, fileURL: url)

        let output = try await tool.execute(input: ["tab_id": .string(later.id.uuidString)], context: ToolExecutionContext())
        #expect(!output.isError)
        #expect(output.content.contains("body of the later file"))
        _ = first
    }

    @Test func anUnknownTabIsRefusedRatherThanReadingAnother() async throws {
        let layout = LayoutState()
        layout.openDocumentTab(title: "Active", kind: .markdown, initialText: "active body")
        let snapshot = await LLMContextProvider.buildSnapshot(from: layout)
        let tool = ReadDocumentTool(targets: WorkspaceTargets(snapshot: snapshot, layout: layout), sources: CitationSourceRegistry(sessionId: UUID()))
        let output = try await tool.execute(input: ["tab_id": "not-a-tab"], context: ToolExecutionContext())
        #expect(output.isError)
        #expect(output.content.contains("Open tabs"))
        #expect(!output.content.contains("active body"))
    }
}

@MainActor
struct AgentPageAndSearchTests {
    private func pdf(pages: Int) throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).pdf")
        let document = PDFDocument()
        for index in 0..<pages { document.insert(PDFPage(), at: index) }
        #expect(document.write(to: url))
        return url
    }

    @Test func jumpMovesToARealPageAndRefusesOneThatIsNot() async throws {
        let layout = LayoutState()
        let url = try pdf(pages: 3)
        defer { try? FileManager.default.removeItem(at: url) }
        let tab = layout.openDocumentTab(title: "Three pages", kind: .pdf, fileURL: url, totalPages: 1)
        let tool = NavigateWorkspaceTool(layoutState: layout)
        let context = ToolExecutionContext(workingDirectory: FileManager.default.temporaryDirectory, sessionId: UUID())

        let moved = try await tool.execute(input: ToolInput(values: ["action": .string("jump_to_page"), "page": .string("3"), "tab_id": .string(tab.id.uuidString)]), context: context)
        #expect(!moved.isError)
        #expect(moved.content.contains("page 3 of 3"))

        let refused = try await tool.execute(input: ToolInput(values: ["action": .string("jump_to_page"), "page": .string("9"), "tab_id": .string(tab.id.uuidString)]), context: context)
        #expect(refused.isError)
        #expect(refused.content.contains("3 pages"))
    }

    private func target(pages: Int) -> DocumentToolTarget {
        DocumentToolTarget(
            itemId: "book", title: "Book", kind: .pdf, totalPages: pages,
            pageTexts: Dictionary(uniqueKeysWithValues: (0..<pages).map { ($0, String(repeating: "A long enough sentence of text. ", count: 40)) })
        )
    }

    private var context: ToolExecutionContext { ToolExecutionContext(workingDirectory: FileManager.default.temporaryDirectory, sessionId: UUID()) }

    private func registry() -> CitationSourceRegistry {
        CitationSourceRegistry(sessionId: UUID(), directory: FileManager.default.temporaryDirectory)
    }

    @Test func readRefusesWhenNoDocumentIsInView() async throws {
        let book = target(pages: 2)
        let tool = ReadDocumentTool(targets: WorkspaceTargets(fixed: .init(active: nil, all: [book])), sources: registry())
        let output = try await tool.execute(input: ToolInput(values: [:]), context: context)
        #expect(output.isError)
        #expect(output.content.contains("\"Book\""))
    }

    @Test func aLongBookMustBeReadByPage() async throws {
        let tool = ReadDocumentTool(targets: WorkspaceTargets(fixed: .init(active: target(pages: 31), all: [])), sources: registry())
        let whole = try await tool.execute(input: ToolInput(values: [:]), context: context)
        #expect(whole.isError)
        #expect(whole.content.contains("31 pages"))
        let some = try await tool.execute(input: ToolInput(values: ["pages": .string("1-2")]), context: context)
        #expect(!some.isError)
    }

    @Test func readCapShrinksWithTheModelsWindow() async throws {
        #expect(LLMContextProvider.readCharCap(contextWindow: 1_000_000) == ToolOutput.characterCap)
        #expect(LLMContextProvider.readCharCap(contextWindow: 32_000) == 19_200)
        #expect(LLMContextProvider.readCharCap(contextWindow: 4_000) == 8_000)

        let sources = registry()
        let tool = ReadDocumentTool(targets: WorkspaceTargets(fixed: .init(active: target(pages: 30), all: [])), sources: sources, characterCap: 8_000)
        let output = try await tool.execute(input: ToolInput(values: [:]), context: context)
        #expect(output.content.contains("[Cut at 8000 characters."))
        #expect(sources.count < 30 * 3, "pages past the cap aren't numbered")
    }

    @Test func searchIgnoresSpacingAndPunctuationBetweenWords() throws {
        let spaced = try #require(TextSearchPattern("Q & A"))
        #expect(spaced.matches("EXPERT Q&A: ALEX LEEDER"))
        #expect(!spaced.matches("a quality answer"))
        #expect(try #require(TextSearchPattern("Alex Leeder")).matches("Alex\nLeeder"))
        let symbols = try #require(TextSearchPattern("C++"))
        #expect(symbols.matches("written in c++ today"))
        #expect(!symbols.matches("a cat"))
        #expect(try #require(TextSearchPattern("&")).matches("Q&A"))
        #expect(TextSearchPattern("   ") == nil)
    }
}

@MainActor
struct LibrarySearchToolTests {
    private let book = NamedSource(id: UUID(), name: "Sleep Handbook", ext: "pdf", kind: .pdf, folderKey: "f", rootKey: "managed", lastOpenedAt: nil)
    private let note = NamedSource(id: UUID(), name: "Study notes", ext: "md", kind: .markdown, folderKey: "f", rootKey: "managed", lastOpenedAt: nil)
    private let context = ToolExecutionContext(workingDirectory: FileManager.default.temporaryDirectory, sessionId: UUID())

    private func registry() -> CitationSourceRegistry {
        CitationSourceRegistry(sessionId: UUID(), directory: FileManager.default.temporaryDirectory)
    }

    private func names() -> SourceNameIndex {
        let index = SourceNameIndex()
        index.replace(with: [book, note])
        return index
    }

    private nonisolated static func hit(_ source: UUID, _ id: Int64, page: Int? = nil, score: Double = 1, text: String = "\u{2026}deep \u{2039}sleep\u{203A} helps\u{2026}") -> SearchHit {
        SearchHit(sourceID: source, passageID: id, pageIndex: page, heading: nil, snippet: text, score: score, anchor: Anchor(sourceID: source, selectors: []))
    }

    @Test func passagesAreGroupedNumberedAndCitable() async throws {
        let sources = registry()
        let hits = [Self.hit(book.id, 1, page: 93), Self.hit(note.id, 2)]
        let tool = SearchLibraryTool(sources: sources, names: names()) { _, _, _ in hits }
        let output = try await tool.execute(input: ["query": "sleep"], context: context)
        #expect(output.content.contains("\"Sleep Handbook\""))
        #expect(output.content.contains("Page 94: [1] deep sleep helps"))
        let cited = try #require(sources.source(for: 1))
        #expect(cited.itemId == book.id.uuidString && cited.page == 93 && cited.text == "deep sleep helps")
    }

    @Test func oneBookCannotFillTheResults() async throws {
        let hits = (0..<10).map { Self.hit(book.id, Int64($0), page: $0, text: "sleep \($0)") } + [Self.hit(note.id, 99, text: "sleep note")]
        let tool = SearchLibraryTool(sources: registry(), names: names()) { _, _, _ in hits }
        let output = try await tool.execute(input: ["query": "sleep"], context: context)
        #expect(output.content.contains("4 passage(s) in 2 document(s)"))
        #expect(output.content.contains("sleep note"))
    }

    @Test func aMissedPhraseFallsBackToItsWords() async throws {
        let id = book.id
        let tool = SearchLibraryTool(sources: registry(), names: names()) { query, _, _ in
            query == "memory" ? [Self.hit(id, 1, text: "memory")] : []
        }
        let output = try await tool.execute(input: ["query": "sleep and memory"], context: context)
        #expect(output.content.contains("No passage holds every word"))
        #expect(output.content.contains("[1] memory"))
    }

    @Test func codeIsLeftOutUnlessAskedFor() async throws {
        let seen = Mutex<[[DocumentKind]?]>([])
        let tool = SearchLibraryTool(sources: registry(), names: names()) { _, _, kinds in
            seen.withLock { $0.append(kinds) }
            return []
        }
        _ = try await tool.execute(input: ["query": "pointer"], context: context)
        _ = try await tool.execute(input: ["query": "pointer", "kind": "code"], context: context)
        let kinds = seen.withLock { $0 }
        #expect(kinds.first??.contains(.code) == false && kinds.first??.contains(.pdf) == true)
        #expect(kinds.last == [.code])
        #expect(try await tool.execute(input: ["query": "x", "kind": "videos"], context: context).isError)
    }

    @Test func trashedDocumentsAndEmptySearchesFindNothing() async throws {
        let tool = SearchLibraryTool(sources: registry(), names: names()) { _, _, _ in [Self.hit(UUID(), 1)] }
        let output = try await tool.execute(input: ["query": "sleep"], context: context)
        #expect(!output.isError && output.content.contains("No indexed passage"))
        #expect(try await tool.execute(input: ["query": "  "], context: context).isError)
    }

    @Test func aCitationToAnOpenDocumentGoesToItsTabEvenWhenAnotherIsInFront() {
        let layout = LayoutState()
        let source = UUID()
        let cited = layout.openDocumentTab(title: "Cited", kind: .pdf, sourceID: source)
        let front = layout.openDocumentTab(title: "Front", kind: .pdf, sourceID: UUID())
        #expect(layout.activeTab?.id == front.id)
        layout.navigateToCitation(itemId: source.uuidString, anchor: CitationAnchor(page: 2))
        #expect(layout.activeTab?.id == cited.id)
    }
}

struct ChatContextSummaryTests {
    private func assistant(usage: TurnUsage? = nil, tools: [ToolUseRecord] = []) -> Turn {
        Turn(role: .assistant, content: "reply", toolUses: tools, usage: usage)
    }

    private func read(path: String) -> ToolUseRecord {
        var record = ToolUseRecord(streamingId: UUID().uuidString, name: "read", input: ToolInput(values: ["path": .string(path)]))
        record.status = .completed
        return record
    }

    private func summary(_ turns: [Turn], window: Int? = 100_000) -> ChatContextSummary {
        ChatContextSummary(turns: turns, documents: [], contextWindow: window)
    }

    @Test func fullnessIsMeasuredAgainstWhereCompactionStarts() {
        let result = summary([assistant(usage: TurnUsage(input: 41_808, output: 0))])
        #expect(result.compactionPoint == 83_616)
        #expect(result.fraction == 0.5)
        #expect(result.level == .middle)
        #expect(summary([assistant(usage: TurnUsage(input: 66_893, output: 0))]).level == .high)
        #expect(summary([assistant(usage: TurnUsage(input: 100, output: 0))]).level == .low)
    }

    @Test func aSmallWindowStillHasACompactionPoint() {
        #expect(summary([], window: 20_000).compactionPoint == 10_000)
        #expect(summary([], window: nil).compactionPoint == nil)
    }

    @Test func compactionVoidsTheLastKnownSizeUntilTheNextReply() {
        var compacted = assistant(usage: TurnUsage(input: 90_000, output: 10))
        compacted.markCompacted()
        #expect(summary([compacted]).fraction == nil)
        #expect(summary([compacted, assistant(usage: TurnUsage(input: 5_000, output: 10))]).contextTokens == 5_010)
    }

    @Test func aMessageWithNoUsageKeepsTheEarlierSize() {
        #expect(summary([assistant(usage: TurnUsage(input: 500, output: 1)), assistant()]).contextTokens == 501)
    }

    @Test func aNewChatHasUsedNothing() {
        #expect(!ChatContextSummary().hasUsedAnything)
        #expect(!summary([]).hasUsedAnything)
    }

    @Test func skillsAreNamedOnceAndPagesBecomeRanges() {
        let turns = [assistant(tools: [read(path: "pdf-tools/SKILL.md"), read(path: "pdf-tools/SKILL.md"), read(path: "writing/SKILL.md")])]
        let result = ChatContextSummary(turns: turns, documents: [("a", "Book", [112, 113, 114, 142]), ("b", nil, [])], contextWindow: nil)
        #expect(result.skills == ["pdf-tools", "writing"])
        #expect(result.documents[0].pageLabel == "p. 113\u{2013}115, 143")
        #expect(result.documents[1].pageLabel == nil)
        let many = ChatContextSummary(turns: [], documents: [("a", "Book", [0, 2, 4, 6, 8])], contextWindow: nil)
        #expect(many.documents[0].pageLabel == "p. 1, 3, 5 +2")
    }

    @Test func aTranscriptCarriesUsageAndCompaction() {
        func entry(_ fields: [String: JSONValue]) -> JSONValue { .object(fields) }
        func message(_ id: String, tokens: Int) -> JSONValue {
            entry(["type": .string("message"), "id": .string(id), "message": entry([
                "role": .string("assistant"), "content": .array([]), "stopReason": .string("stop"),
                "usage": entry(["input": .int(tokens), "output": .int(1)]),
            ])])
        }
        let turns = PiSession.turns(from: [message("a", tokens: 90), entry(["type": .string("compaction")]), message("b", tokens: 10)])
        #expect(turns[0].isCompacted && turns[0].usage == nil)
        #expect(turns[1].usage?.contextTokens == 11)
    }

    @Test func registryListsDocumentsInTheOrderSeen() {
        let sources = CitationSourceRegistry(sessionId: UUID(), directory: FileManager.default.temporaryDirectory)
        sources.register(.init(itemId: "b", title: "Second", page: 4, text: "one"))
        sources.register(.init(itemId: "a", title: "First", page: 1, text: "two"))
        sources.register(.init(itemId: "b", title: "Second", page: 2, text: "three"))
        let documents = sources.documents()
        #expect(documents.map(\.itemId) == ["b", "a"])
        #expect(documents[0].pages == [2, 4] && documents[0].title == "Second")
    }

    @Test func queuedMessagesLeaveFromTheFront() {
        var queue = ChatFollowUpQueue()
        queue.add(QueuedChatMessage(text: "first"))
        queue.add(QueuedChatMessage(text: "second"))
        queue.report(waiting: 2)
        #expect(queue.messages.count == 2)
        queue.report(waiting: 1)
        #expect(queue.messages.map(\.text) == ["second"])
    }

    @Test func aMessageAddedBeforeAReportIsNotLost() {
        var queue = ChatFollowUpQueue()
        queue.report(waiting: 0)
        queue.add(QueuedChatMessage(text: "just sent"))
        queue.report(waiting: 0)
        #expect(queue.messages.map(\.text) == ["just sent"])
    }

    /// The first lip was squeezed to the composer's height and overflowed through it.
    @MainActor @Test func theCardRisesAboveWithItsEdgeTuckedUnder() async throws {
        final class Box { var frame: CGRect? }
        let box = Box()
        let root = Color.clear.frame(width: 300, height: 40)
            .peeking(tuck: 12) {
                VStack { ForEach(0..<8) { Text("Row \($0)") } }
                    .frame(maxWidth: .infinity)
                    .onGeometryChange(for: CGRect.self) { $0.frame(in: .named("root")) } action: { box.frame = $0 }
            }
            .coordinateSpace(.named("root"))
        let host = NSHostingView(rootView: root)
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 300, height: 40), styleMask: .borderless, backing: .buffered, defer: true)
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        for _ in 0..<20 where box.frame == nil {
            try await Task.sleep(for: .milliseconds(20))
            host.layoutSubtreeIfNeeded()
        }
        let frame = try #require(box.frame)
        #expect(frame.height > 80, "the card keeps its full height")
        #expect(abs(frame.maxY - 12) < 1, "only the tuck sits behind the composer")
        window.contentView = nil
    }
}

struct SearchDocumentIndexTests {
    private let id = UUID()

    private func registry() -> CitationSourceRegistry {
        CitationSourceRegistry(sessionId: UUID(), directory: FileManager.default.temporaryDirectory)
    }

    private func targets(sourceID: UUID?, path: String? = nil) -> WorkspaceTargets {
        let book = DocumentToolTarget(itemId: "tab", title: "Book", kind: .pdf, filePath: path, sourceID: sourceID, totalPages: 1000)
        return WorkspaceTargets(fixed: .init(active: book, all: [book]))
    }

    private static func hit(_ source: UUID, id: Int64, page: Int) -> SearchHit {
        SearchHit(sourceID: source, passageID: id, pageIndex: page, heading: nil, snippet: "\u{2026}use \u{2039}dict\u{203A}.get here\u{2026}", score: 1, anchor: Anchor(sourceID: source, selectors: []))
    }

    @Test func anIndexedBookIsAnsweredFromTheIndexInPageOrder() async throws {
        let sources = registry()
        let source = id
        let tool = SearchDocumentTool(targets: targets(sourceID: source), sources: sources) { _, _, _, _ in
            [Self.hit(source, id: 1, page: 200), Self.hit(source, id: 2, page: 9)]
        }
        let output = try await tool.run(input: ["query": "dict.get"], context: ToolExecutionContext())
        let early = try #require(output.content.range(of: "Page 10:"))
        let late = try #require(output.content.range(of: "Page 201:"))
        #expect(early.lowerBound < late.lowerBound)
        #expect(output.content.contains("use dict.get here"))
        #expect(sources.source(for: 1)?.itemId == "tab")
    }

    @Test func anIndexedBookWithNoMatchIsNotScanned() async throws {
        let tool = SearchDocumentTool(targets: targets(sourceID: id, path: "/nonexistent.pdf"), sources: registry()) { _, _, _, _ in [] }
        let output = try await tool.run(input: ["query": "missing"], context: ToolExecutionContext())
        #expect(output.content.contains("No matches"))
    }

    @Test func aBookNotYetIndexedFallsBackToItsPages() async throws {
        let book = DocumentToolTarget(itemId: "tab", title: "Book", kind: .pdf, sourceID: id, totalPages: 1, pageTexts: [0: "a needle in the text"])
        let tool = SearchDocumentTool(targets: WorkspaceTargets(fixed: .init(active: book, all: [book])), sources: registry()) { _, _, _, _ in nil }
        let output = try await tool.run(input: ["query": "needle"], context: ToolExecutionContext())
        #expect(output.content.contains("needle"))
    }
}

/// Nothing an agent tool does may hold up the window, however long it takes.
struct AgentToolIsolationTests {
    private nonisolated struct Probe: AgentTool {
        let name = "probe"
        let description = ""
        var inputSchema: [String: Any] { [:] }
        func execute(input: ToolInput, context: ToolExecutionContext) async throws -> ToolOutput {
            .success(pthread_main_np() != 0 ? "main" : "background")
        }
    }

    @Test func toolsRunOffTheMainThread() async throws {
        let tool: any AgentTool = Probe()
        let output = try await tool.run(input: ToolInput(values: [:]), context: ToolExecutionContext())
        #expect(output.content == "background")
    }
}

struct WebSearchToolTests {
    private func registry() -> CitationSourceRegistry {
        CitationSourceRegistry(sessionId: UUID(), directory: FileManager.default.temporaryDirectory)
    }

    private static let result = WebSearchTool.Result(
        outcomes: [
            .init(query: "bhai tika 2026", text: "It falls on 9 November.", sources: [.init(title: "Panchang", url: "https://example.com/p"), .init(title: nil, url: "https://news.example.org/a")], error: nil),
            .init(query: "tika time", text: "", sources: [], error: "HTTP 503"),
        ],
        elapsedMs: 11_200
    )

    @Test func sourcesAreNumberedAndOpenAsWebPages() async throws {
        let sources = registry()
        let tool = WebSearchTool(sources: sources) { _, _, _ in Self.result }
        let output = try await tool.run(input: ToolInput(values: ["queries": .array([.string("bhai tika 2026"), .string("tika time")])]), context: ToolExecutionContext())
        #expect(output.content.contains("[1] Panchang: https://example.com/p"))
        #expect(output.content.contains("[2] news.example.org: https://news.example.org/a"))
        #expect(output.content.contains("This search failed: HTTP 503"))
        #expect(sources.source(for: 1)?.itemId == "https://example.com/p")
    }

    @Test func itReportsWhatItIsDoingAsItGoes() async throws {
        let statuses = Mutex<[String]>([])
        var context = ToolExecutionContext()
        context.progress = { status in statuses.withLock { $0.append(status) } }
        let tool = WebSearchTool(sources: registry()) { _, _, progress in
            progress(.init(done: 1, total: 2, sources: 2, elapsedMs: 4_000))
            return Self.result
        }
        _ = try await tool.run(input: ToolInput(values: ["queries": .array([.string("a"), .string("b")])]), context: context)
        #expect(statuses.withLock { $0 } == [
            "Searching the web \u{00B7} 2 queries",
            "Searching the web \u{00B7} 1 of 2 done \u{00B7} 2 sources \u{00B7} 4s",
            "Searched the web \u{00B7} 2 queries \u{00B7} 2 sources \u{00B7} 11s",
        ])
    }

    @Test func queriesAreTrimmedAndCapped() async throws {
        let sent = Mutex<[String]>([])
        let tool = WebSearchTool(sources: registry()) { queries, size, _ in
            sent.withLock { $0 = queries + [size] }
            return .init(outcomes: [], elapsedMs: 1)
        }
        let many = ToolInput(values: ["queries": .array((1...7).map { .string(" q\($0) ") }), "search_context_size": "extreme"])
        _ = try await tool.run(input: many, context: ToolExecutionContext())
        #expect(sent.withLock { $0 } == ["q1", "q2", "q3", "q4", "q5", "medium"])
        #expect(try await tool.run(input: ToolInput(values: [:]), context: ToolExecutionContext()).isError)
    }

    @Test func trackingTagsAreDropped() {
        #expect(WebSearchTool.withoutTracking("https://news.ycombinator.com/?utm_source=openai") == "https://news.ycombinator.com/")
        #expect(WebSearchTool.withoutTracking("https://x.com/p?envId=1&utm_source=openai") == "https://x.com/p?envId=1")
        #expect(WebSearchTool.withoutTracking("https://x.com/p?id=2") == "https://x.com/p?id=2")
    }

    @Test func todaysDateIsInThePrompt() {
        let prompt = LLMContextProvider.buildSystemPrompt(basePrompt: "", snapshot: WorkspaceContextSnapshot(), sources: CitationSourceRegistry(sessionId: UUID(), directory: FileManager.default.temporaryDirectory))
        #expect(prompt.contains("<today>") && prompt.contains(TimeZone.current.identifier))
    }

    @Test func stepsSayWhatTheyDidInPlainWords() {
        var read = ToolUseRecord(id: "1", name: "read", input: ToolInput(values: ["pages": "113-119"]), status: .executing)
        #expect(ToolActivity.title(read) == "Reading pages 113-119")
        read.status = .completed
        #expect(ToolActivity.title(read) == "Read pages 113-119")
        let skill = ToolUseRecord(id: "2", name: "read", input: ToolInput(values: ["path": "pdf-tools/SKILL.md"]), status: .completed)
        #expect(ToolActivity.title(skill) == "Loaded skill pdf-tools")
        var web = ToolUseRecord(id: "3", name: "web_search", input: ToolInput(values: ["queries": .array([.string("a"), .string("b")])]), status: .executing)
        #expect(ToolActivity.details(web) == ["a", "b"])
        web.liveStatus = "Searching the web \u{00B7} 1 of 2 done"
        #expect(ToolActivity.title(web) == "Searching the web \u{00B7} 1 of 2 done")
        let jump = ToolUseRecord(id: "4", name: "navigate_workspace", input: ToolInput(values: ["action": "jump_to_page", "page": .int(347)]), status: .completed)
        #expect(ToolActivity.title(jump) == "Went to page 347")
    }
}
