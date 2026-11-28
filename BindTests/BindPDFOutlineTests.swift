import CoreGraphics
import Foundation
import GRDB
import PDFKit
import Testing
@testable import Bind

/// PDF group, Part D: the book's own outline, chapter paths on passages, and the Outline tab's model.
struct BindPDFOutlineTests {
    typealias Env = BindIndexTests.Env

    /// (level, title, page). Page nil is an entry with no destination, which is skipped.
    static let nested: [(Int, String, Int?)] = [
        (0, "I. Basics", 2), (1, "1. Start", 2), (1, "2. Data", 4), (2, "2.1 Lists", 5),
        (0, "II. Advanced", 7), (1, "Broken link", nil), (1, "3. Closures", 8),
        (0, "Index", 11)
    ]

    /// Adds an outline to a PDF and writes it back.
    static func addOutline(_ entries: [(Int, String, Int?)], to url: URL) {
        // From memory, and written atomically: PDFKit reads a file lazily, so writing over it in place corrupts it.
        let document = PDFDocument(data: try! Data(contentsOf: url))!
        let root = PDFOutline()
        var parents: [PDFOutline] = [root]
        for (level, title, page) in entries {
            let item = PDFOutline()
            item.label = title
            if let page, let target = document.page(at: page) { item.destination = PDFDestination(page: target, at: CGPoint(x: 0, y: 792)) }
            parents = Array(parents.prefix(level + 1))
            parents[level].insertChild(item, at: parents[level].numberOfChildren)
            parents.append(item)
        }
        document.outlineRoot = root
        try! #require(document.dataRepresentation()).write(to: url, options: .atomic)
    }

    static func book(_ url: URL, pages: Int = 12) {
        BindIndexTests.makePDF(pages: (0..<pages).map { "Page \($0) of the book, about lanterns and harbors." }, at: url)
        addOutline(nested, to: url)
    }

    @Test func rangesAreContiguousAndCoverTheBook() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("outline-\(UUID().uuidString).pdf")
        defer { try? FileManager.default.removeItem(at: url) }
        Self.book(url)
        let entries = BookOutline.read(try #require(PDFDocument(url: url)))
        #expect(entries.map(\.title) == ["I. Basics", "1. Start", "2. Data", "2.1 Lists", "II. Advanced", "3. Closures", "Index"])
        #expect(entries.map(\.ordinal) == Array(0..<7))
        #expect(entries.map(\.level) == [0, 1, 1, 2, 0, 1, 0])
        #expect(entries.map { [$0.pageIndex, $0.pageEnd] } == [[2, 6], [2, 3], [4, 6], [5, 6], [7, 10], [8, 10], [11, 11]])
        let top = entries.filter { $0.level == 0 }
        for (a, b) in zip(top, top.dropFirst()) { #expect(a.pageEnd + 1 == b.pageIndex) }
        #expect(top.last?.pageEnd == 11)
    }

    @Test func chapterPathsAndCurrentEntry() {
        let entries = BookOutline.ranged(Self.nested.compactMap { e in e.2.map { (e.0, e.1, $0) } }, pageCount: 12)
        let paths = BookOutline.chapterPaths(entries, pageCount: 12)
        #expect(paths[0] == nil && paths[1] == nil)
        #expect(paths[2] == "I. Basics › 1. Start" && paths[3] == "I. Basics › 1. Start")
        #expect(paths[5] == "I. Basics › 2. Data")
        #expect(paths[7] == "II. Advanced")
        #expect(paths[9] == "II. Advanced › 3. Closures")
        #expect(paths[11] == "Index")
        for page in 0..<12 { #expect(BookOutline.chapterPath(entries, page: page) == paths[page]) }

        #expect(BookOutline.current(entries, page: 1) == nil)
        #expect(BookOutline.current(entries, page: 5)?.title == "2.1 Lists")
        #expect(BookOutline.current(entries, page: 7)?.title == "II. Advanced")
        #expect(BookOutline.ancestors(of: entries[3], in: entries).map(\.title) == ["I. Basics", "2. Data"])
    }

    @Test func currentEntryOn400EntriesIsQuick() {
        let flat = (0..<400).map { i in (i % 4 == 0 ? 0 : 1, "Entry \(i)", i * 2) }
        let entries = BookOutline.ranged(flat, pageCount: 800)
        let clock = ContinuousClock()
        var found = 0
        let elapsed = clock.measure {
            for page in 0..<800 where BookOutline.current(entries, page: page) != nil { found += 1 }
        }
        #expect(found == 800)
        // 800 lookups; the budget is 0.1 ms each in Release, and Debug is several times slower.
        #expect(elapsed < .milliseconds(800 * 0.1 * 5))
    }

    @Test func indexingStoresTheOutlineAndTagsPassagesWithTheirChapter() async throws {
        let env = try Env()
        let record = try await BindPDFTextTests.add(env, "outlined.pdf") { Self.book($0) }
        let service = BindPDFTextTests.service(env, brokenText: false)
        await service.enqueue(record.id, .open)
        await service.waitUntilIdle()

        #expect(try await env.database.outline(sourceID: record.id).map(\.title).count == 7)
        let headings = try await env.database.writer.read { db in
            try Row.fetchAll(db, sql: "SELECT page_index, heading FROM passage WHERE source_id = ? ORDER BY page_index", arguments: [record.id.uuidString])
                .map { ($0["page_index"] as Int, $0["heading"] as String?) }
        }
        #expect(headings.first { $0.0 == 0 }.map { $0.1 == nil } == true)
        #expect(headings.first { $0.0 == 5 }?.1 == "I. Basics › 2. Data")
        #expect(headings.first { $0.0 == 9 }?.1 == "II. Advanced › 3. Closures")
        // The chapter is weighted in search, so its title finds its pages.
        let hits = try await env.search.search("closures", filters: SearchFilters(sourceIDs: [record.id]), limit: 5)
        #expect(Set(hits.compactMap(\.pageIndex)) == [8, 9, 10])
    }

    @Test func aRecognizedPageGetsItsChapterToo() async throws {
        let env = try Env()
        let record = try await BindPDFTextTests.add(env, "scanned.pdf") { url in
            BindPDFTextTests.makeImagePDF(pages: [(["A plain opening page"], BindPDFTextTests.clean), (BindPDFTextTests.visible, nil)], at: url)
            Self.addOutline([(0, "Chapter One", 1)], to: url)
        }
        let service = BindPDFTextTests.service(env, brokenText: false)
        await service.enqueue(record.id, .open)
        await service.waitUntilIdle()
        let heading = try await env.database.writer.read { db in
            try String.fetchOne(db, sql: "SELECT heading FROM passage WHERE source_id = ? AND page_index = 1 AND origin = 'ocr'", arguments: [record.id.uuidString])
        }
        #expect(heading == "Chapter One")
    }

    @MainActor @Test func theTabModelBuildsTheTreeAndFollowsThePage() {
        let model = PDFOutlineModel()
        let entries = BookOutline.ranged(Self.nested.compactMap { e in e.2.map { (e.0, e.1, $0) } }, pageCount: 12)
        model.apply(entries, labels: (0..<12).map { $0 < 2 ? ["i", "ii"][$0] : String($0 - 1) })
        #expect(model.tree.map(\.id) == [0, 4, 6])
        #expect(model.tree[0].children?.map(\.id) == [1, 2])
        #expect(model.tree[0].children?[1].children?.map(\.id) == [3])
        #expect(model.tree[2].children == nil)
        #expect(model.visible(filter: "").map(\.ordinal) == [0, 4, 6])
        #expect(model.labels.display(2) == "1")

        model.follow(page: 5)                                  // deep inside: the path opens and the entry is selected
        #expect(model.selected == 3 && model.expanded == [0, 2])
        #expect(model.visible(filter: "").map(\.ordinal) == [0, 1, 2, 3, 4, 6])
        model.disclose(false)                                  // ← on a leaf goes to its parent
        #expect(model.selected == 2)
        model.disclose(false)
        #expect(!model.expanded.contains(2))
        model.moveSelection(by: 1, filter: "")
        #expect(model.selected == 4)
        #expect(model.visible(filter: "clos").map(\.ordinal) == [5])
    }

    /// The crash in the first build: switching to a book with a shorter outline left rows asking for entries that
    /// were gone. Rows are values now, and nothing the model keeps points past the new outline.
    @MainActor @Test func aShorterOutlineLeavesNothingPointingPastIt() {
        let model = PDFOutlineModel()
        let long = BookOutline.ranged((0..<40).map { ($0 % 3 == 0 ? 0 : 1, "Entry \($0)", $0) }, pageCount: 40)
        model.apply(long, labels: [])
        model.follow(page: 38)
        #expect(model.selected == 38 && !model.expanded.isEmpty)
        let short = BookOutline.ranged([(0, "Only", 0), (1, "Part", 1)], pageCount: 5)
        model.apply(short, labels: [])
        #expect(model.selected == nil)
        #expect(model.expanded.allSatisfy { short.indices.contains($0) })
        #expect(model.tree.map(\.entry.title) == ["Only"] && model.tree[0].children?.map(\.entry.title) == ["Part"])
        #expect(model.visible(filter: "").map(\.title) == ["Only"])
    }

    /// A PDF indexed before outlines were read gets its outline and chapters from a quick job: no text is read
    /// again, so passages keep their rows and recognized pages keep their text.
    @Test func anIndexedBookGetsItsOutlineWithoutBeingReadAgain() async throws {
        let env = try Env()
        let record = try await BindPDFTextTests.add(env, "outlined.pdf") { Self.book($0) }
        let service = BindPDFTextTests.service(env, brokenText: false)
        await service.enqueue(record.id, .open)
        await service.waitUntilIdle()
        // As an index built before this part: no outline, no chapters, no outline version.
        try await env.database.writer.write { db in
            try IndexWriter.applyOutline(db, sourceID: record.id, entries: [], chapters: [])
            try db.execute(sql: "UPDATE index_state SET outline_version = NULL")
        }
        let ids = { try await env.database.writer.read { db in try Int64.fetchAll(db, sql: "SELECT id FROM passage ORDER BY id") } }
        let before = try await ids()
        #expect(try await env.database.outline(sourceID: record.id).isEmpty)
        #expect(try await env.search.search("closures", filters: SearchFilters(sourceIDs: [record.id]), limit: 5).isEmpty)

        await service.catchUp()
        await service.waitUntilIdle()
        #expect(try await ids() == before)
        #expect(try await env.database.outline(sourceID: record.id).count == 7)
        let hits = try await env.search.search("closures", filters: SearchFilters(sourceIDs: [record.id]), limit: 5)
        #expect(Set(hits.compactMap(\.pageIndex)) == [8, 9, 10])
        let version = try await env.database.writer.read { db in try Int.fetchOne(db, sql: "SELECT outline_version FROM index_state") }
        #expect(version == BookOutline.version)

        // Current: a second catch-up queues nothing.
        await service.catchUp()
        await service.waitUntilIdle()
        #expect(try await ids() == before)
    }

    @MainActor @Test func goingToAnEntryRecordsBack() async throws {
        let env = try Env()
        let url = env.dir.appendingPathComponent("book.pdf")
        Self.book(url)
        let (surface, window) = await BindPDFReaderTests.open(url, env: env)
        defer { withExtendedLifetime(window) {} }
        let model = PDFOutlineModel()
        model.apply(BookOutline.read(try #require(PDFDocument(url: url))), labels: [])
        model.open(5, in: surface)
        #expect(BindPDFReaderTests.pageIndex(surface) == 8)
        model.follow(page: 8)                                  // still on the picked entry's page: it stays picked
        #expect(model.selected == 5)
        #expect(surface.goBack() && BindPDFReaderTests.pageIndex(surface) == 0)
    }
}
