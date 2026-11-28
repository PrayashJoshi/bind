import Foundation
import GRDB
import os
import PDFKit
import Testing
@testable import Bind

/// PDF group, Part E: the agent reads readable text with printed labels and chapters, searches near the reader
/// first, sees the outline, and its citations show printed pages and group.
struct BindPDFAgentTests {
    typealias Env = BindIndexTests.Env

    static func registry() -> CitationSourceRegistry {
        CitationSourceRegistry(sessionId: UUID(), directory: FileManager.default.temporaryDirectory)
    }

    static func target(_ url: URL, _ id: UUID, pages: Int, readerPage: Int? = nil) -> DocumentToolTarget {
        var target = DocumentToolTarget(itemId: "tab", title: "Book", kind: .pdf, filePath: url.path, sourceID: id, totalPages: pages)
        target.readerPage = readerPage
        return target
    }

    static func read(_ env: Env, _ target: DocumentToolTarget, cap: Int = ToolOutput.characterCap, _ input: ToolInput,
                     sources: CitationSourceRegistry = registry()) async throws -> ToolOutput {
        let tool = ReadDocumentTool(targets: WorkspaceTargets(fixed: .init(active: target, all: [target])), sources: sources,
                                    reader: ReadableText(database: env.database), books: BookInfoCache(database: env.database), characterCap: cap)
        return try await tool.run(input: input, context: ToolExecutionContext())
    }

    /// The 12-page book with the nested outline from Part D, indexed.
    static func outlinedBook(_ env: Env) async throws -> (URL, UUID, IndexingService) {
        let record = try await BindPDFTextTests.add(env, "outlined.pdf") { BindPDFOutlineTests.book($0) }
        let service = BindPDFTextTests.service(env, brokenText: false)
        await service.enqueue(record.id, .open)
        await service.waitUntilIdle()
        return (try #require(env.urls.withLock { $0[record.id] }), record.id, service)
    }

    static let entries = BookOutline.ranged(BindPDFOutlineTests.nested.compactMap { e in e.2.map { (e.0, e.1, $0) } }, pageCount: 12)

    // MARK: read

    @Test func readGivesRecognizedTextAndOnlyANoteBeforeRecognition() async throws {
        let env = try Env()
        let record = try await BindPDFTextTests.add(env, "book.pdf") { url in
            BindPDFTextTests.makeImagePDF(pages: [(["A plain opening page"], BindPDFTextTests.clean), (BindPDFTextTests.visible, BindPDFTextTests.garbled)], at: url)
        }
        let service = BindPDFTextTests.service(env, brokenText: false)
        await service.enqueue(record.id, .open)
        await service.waitUntilIdle()
        let url = try #require(env.urls.withLock { $0[record.id] })
        let target = Self.target(url, record.id, pages: 2)

        let before = try await Self.read(env, target, ["pages": "2"])
        #expect(before.content.contains(ReadDocumentTool.unreliableNote))
        #expect(!before.content.contains("[1]"))                       // unreliable text is never numbered

        await service.recognizeText(record.id)
        await service.waitUntilIdle()
        let after = try await Self.read(env, target, ["pages": "2"])
        #expect(!after.content.contains(ReadDocumentTool.unreliableNote))
        #expect(after.content.lowercased().contains("lantern"))
        #expect(after.content.contains("[1]"))
    }

    @Test func readTakesAChapterAndSaysHowToContinueWhenCut() async throws {
        let env = try Env()
        let (url, id, _) = try await Self.outlinedBook(env)
        let target = Self.target(url, id, pages: 12)

        let chapter = try await Self.read(env, target, ["chapter": "2"])
        #expect(chapter.content.hasPrefix("2. Data: pages 5–7."))
        #expect(chapter.content.contains("--- Page 5 of 12 ---") && chapter.content.contains("--- Page 7 of 12 ---"))
        #expect(!chapter.content.contains("Page 8 of 12"))
        #expect(try await Self.read(env, target, ["chapter": "closures"]).content.contains("--- Page 9 of 12 ---"))
        #expect(try await Self.read(env, target, ["chapter": "nothing like it"]).isError)

        let cut = try await Self.read(env, target, cap: 120, ["chapter": "Basics"])
        #expect(cut.content.contains("not shown; pass pages: \""))
        #expect(cut.content.contains("-7\""))
        #expect(ReadDocumentTool.continuation([229, 230, 231, 240]) == "Pages 230–232,241 not shown; pass pages: \"230-232,241\"")
    }

    // MARK: search_document

    static func hit(_ source: UUID, _ id: Int64, page: Int) -> SearchHit {
        SearchHit(sourceID: source, passageID: id, pageIndex: page, heading: nil, snippet: "about \u{2039}closures\u{203A} \(id)", score: 1,
                  anchor: Anchor(sourceID: source, selectors: []))
    }

    static func search(near: [Int], wide: [Int], readerPage: Int = 8, book: BookInfo?) async throws -> (String, CitationSourceRegistry) {
        let source = UUID()
        let target = Self.target(URL(fileURLWithPath: "/nonexistent.pdf"), source, pages: 12, readerPage: readerPage)
        let sources = registry()
        let tool = SearchDocumentTool(targets: WorkspaceTargets(fixed: .init(active: target, all: [target])), sources: sources,
                                      indexSearch: { _, _, limit, pages in
                                          let wanted = pages == nil ? wide : near.filter { pages!.contains($0) }
                                          return Array(wanted.enumerated().map { Self.hit(source, Int64($0.offset + (pages == nil ? 100 : 1)), page: $0.element) }.prefix(limit))
                                      }, bookInfo: { _ in book })
        let output = try await tool.run(input: ["query": "closures"], context: ToolExecutionContext())
        return (output.content, sources)
    }

    @Test func nearSearchPutsTheChapterFirstAndWidensWhenItFindsLittle() async throws {
        let book = BookInfo(labels: PageLabels((0..<12).map { String($0 + 1) }), outline: Self.entries)
        // Page 8 is in "3. Closures" (3 pages, too short to be a chapter), so near is "II. Advanced", pages 7 to 10.
        let (few, _) = try await Self.search(near: [9], wide: [9, 2, 11], book: book)
        let here = try #require(few.range(of: "In this chapter (II. Advanced)"))
        let elsewhere = try #require(few.range(of: "Elsewhere in the book"))
        #expect(here.lowerBound < elsewhere.lowerBound)
        #expect(few.contains("Page 3 of 12") && few.contains("Page 12 of 12"))
        #expect(few.components(separatedBy: "Page 10 of 12").count == 2)            // the near hit isn't repeated

        let (many, _) = try await Self.search(near: [7, 8, 9, 10], wide: [1, 7, 8], book: book)
        #expect(many.contains("In this chapter") && !many.contains("Elsewhere"))

        let (none, _) = try await Self.search(near: [], wide: [2], book: book)
        #expect(none.contains("Nothing in this chapter (II. Advanced). Elsewhere in the book"))

        // Before the first entry there is no chapter: ±5% of the book around the page.
        let (window, _) = try await Self.search(near: [0, 1], wide: [0, 1, 5], readerPage: 0, book: book)
        #expect(window.contains("In the pages around the reader (1–2)"))
    }

    @MainActor @Test func searchShowsPrintedLabelsAndCitationsKeepThem() async throws {
        let labels = ["i", "ii", "iii"] + (1...9).map(String.init)
        let book = BookInfo(labels: PageLabels(labels), outline: [])
        let (output, sources) = try await Self.search(near: [1], wide: [1], readerPage: 1, book: book)
        #expect(output.contains("Page ii (2 of 12)"))
        let cited = try #require((1...4).compactMap { sources.source(for: $0) }.first { $0.page == 1 })
        #expect(cited.pageLabel == "ii")
        #expect(CitationHoverCard.locationLabel(for: CitationAnchor(page: 1, pageLabel: "ii")) == "p. ii")
        #expect(CitationHoverCard.locationLabel(for: CitationAnchor(page: 4)) == "p. 5")
    }

    @Test func thePageFilterKeepsASearchInsideTheRange() async throws {
        let env = try Env()
        let (_, id, _) = try await Self.outlinedBook(env)
        let hits = try await env.search.search("lanterns", filters: SearchFilters(sourceIDs: [id], pages: 4...6), limit: 20)
        #expect(Set(hits.compactMap(\.pageIndex)) == [4, 5, 6])
    }

    // MARK: outline

    @Test func theOutlineToolListsChaptersWithPagesAndWhereTheReaderIs() async throws {
        let labels = ["i", "ii"] + (1...10).map(String.init)
        let book = BookInfo(labels: PageLabels(labels), outline: Self.entries)
        let target = Self.target(URL(fileURLWithPath: "/x.pdf"), UUID(), pages: 12, readerPage: 5)
        let tool = OutlineTool(targets: WorkspaceTargets(fixed: .init(active: target, all: [target])), bookInfo: { _ in book })
        let two = try await tool.run(input: [:], context: ToolExecutionContext()).content
        #expect(two.contains("I. Basics — pp. 1–5 [3-7]  ← reader is here"))
        #expect(two.contains("  2. Data — pp. 3–5 [5-7]  ← reader is here"))
        #expect(two.contains("Index — p. 10 [12]"))
        #expect(!two.contains("2.1 Lists"))
        #expect(try await tool.run(input: ["depth": "3"], context: ToolExecutionContext()).content.contains("    2.1 Lists"))
        #expect(!(try await tool.run(input: ["depth": "1"], context: ToolExecutionContext()).content.contains("1. Start")))

        let bare = OutlineTool(targets: WorkspaceTargets(fixed: .init(active: target, all: [target])), bookInfo: { _ in BookInfo(labels: PageLabels(labels), outline: []) })
        #expect(try await bare.run(input: [:], context: ToolExecutionContext()).content.contains("has no outline"))
    }

    @Test func aChapterIsFoundByNumberOrTitle() {
        let entries = BookOutline.ranged([(0, "Part I. Basics", 0), (1, "Chapter 1. Start", 0), (1, "Chapter 12. Later", 5), (0, "4. Closures", 8)], pageCount: 12)
        #expect(BookOutline.find("1", in: entries)?.title == "Chapter 1. Start")
        #expect(BookOutline.find("12", in: entries)?.title == "Chapter 12. Later")
        #expect(BookOutline.find("4", in: entries)?.title == "4. Closures")
        #expect(BookOutline.find("later", in: entries)?.title == "Chapter 12. Later")
        #expect(BookOutline.find("7", in: entries) == nil)
        // A short section isn't a chapter: the part above it is.
        #expect(BookOutline.chapter(Self.entries, page: 9)?.title == "II. Advanced")
    }

    // MARK: Citations

    @Test func neighbouringCitationsToOneDocumentBecomeOneChip() {
        let pages: [Int: (String, Int?)] = [1: ("doc", 215), 2: ("doc", 216), 3: ("doc", 239), 4: ("other", 216), 5: ("doc", 217)]
        let resolve: CitationGrouping.Resolve = { pages[$0].map { (itemId: $0.0, page: $0.1) } }
        let c = { (n: Int) in "[${BIND-SOURCE}](bind:\(n))" }

        #expect(CitationGrouping.group("A claim.\(c(1))\(c(2))", resolve: resolve) == "A claim.[${BIND-SOURCE}](bind:1+2)")
        #expect(CitationGrouping.group("A claim. \(c(1)), \(c(2)), \(c(5)).", resolve: resolve) == "A claim. [${BIND-SOURCE}](bind:1+2+5).")
        #expect(CitationGrouping.group("\(c(1))\(c(3))", resolve: resolve) == "\(c(1))\(c(3))")                // pages 216 and 240
        #expect(CitationGrouping.group("\(c(1))\(c(4))", resolve: resolve) == "\(c(1))\(c(4))")                // another document
        #expect(CitationGrouping.group("\(c(1)) and \(c(2))", resolve: resolve) == "\(c(1)) and \(c(2))")      // words between
        #expect(CitationGrouping.group("\(c(1))\n\(c(2))", resolve: resolve) == "\(c(1))\n\(c(2))")            // another line
        #expect(CitationGrouping.group("[my words](bind:1)\(c(2))", resolve: resolve) == "[my words](bind:1)\(c(2))")

        let url = URL(string: "bind:1+2+5")!
        #expect(CitationAnchor.sourceIDs(in: url) == [1, 2, 5])
        #expect(CitationAnchor.sourceID(in: url) == 1)
        #expect(CitationAnchor.sourceIDs(in: URL(string: "bind:14")!) == [14])
        #expect(CitationGrouping.label([CitationAnchor(page: 215), CitationAnchor(page: 216)]) == "pp. 216\u{2013}217")
        #expect(CitationGrouping.label([CitationAnchor(page: 10, pageLabel: "xi"), CitationAnchor(page: 10, pageLabel: "xi")]) == "p. xi")
    }

    // MARK: Context block

    @Test func theContextBlockCarriesThePrintedPageAndChapter() {
        let snapshot = WorkspaceContextSnapshot(activeDocument: .init(
            itemId: "tab", title: "Book", kind: .pdf, currentPage: 12, totalPages: 770, currentPageText: "Some text on the page.",
            pageLabel: "xii", chapter: "I. Basics › 2. Data"))
        let sources = Self.registry()
        let xml = LLMContextProvider.renderWorkspaceStateXML(snapshot: snapshot, sources: sources)
        #expect(xml.contains("current-page=\"12\" printed-page=\"xii\" total-pages=\"770\""))
        #expect(xml.contains("chapter=\"I. Basics › 2. Data\""))
        #expect(sources.source(for: 1)?.pageLabel == "xii")
    }
}
