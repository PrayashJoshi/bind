import CoreGraphics
import CoreText
import Foundation
import GRDB
import PDFKit
import Testing
import os
@testable import Bind

/// FS-9b: extraction, passage index, search. Uses an in-memory (or temp-file) `Index.sqlite` and temp files only.
struct BindIndexTests {
    // MARK: Fixtures

    final class Env: @unchecked Sendable {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("bind-index-\(UUID().uuidString)", isDirectory: true)
        let store = BindMetadataStore(inMemory: true)
        let database: IndexDatabase
        let urls = OSAllocatedUnfairLock<[UUID: URL]>(initialState: [:])
        var service: IndexingService!
        var search: SearchService { service.searchService(store: store) }

        init(onDisk: Bool = false) throws {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            database = try IndexDatabase(path: onDisk ? dir.appendingPathComponent("Index.sqlite") : nil)
            let urls = self.urls
            service = IndexingService(database: database, store: store, locate: { source in urls.withLock { $0[source.id] } })
        }
        deinit { try? FileManager.default.removeItem(at: dir) }

        @discardableResult
        func add(_ kind: DocumentKind, _ name: String, _ data: Data, id: UUID = UUID(), mtime: Date = Date(timeIntervalSince1970: 1_000)) async throws -> SourceRecord {
            let url = dir.appendingPathComponent(name)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: url)
            urls.withLock { $0[id] = url }
            let record = SourceRecord(id: id, storage: .managed, kind: kind, name: name, ext: url.pathExtension,
                                      relPath: kind == .code ? name : nil, size: Int64(data.count), mtime: mtime)
            try await store.apply(SourceChangeSet(inserts: [record]))
            return record
        }

        func index(_ id: UUID) async {
            await service.enqueue(id, .open)
            await service.waitUntilIdle()
        }

        func passageCount(_ id: UUID? = nil) async throws -> Int {
            try await database.writer.read { db in
                if let id { return try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM passage WHERE source_id = ?", arguments: [id.uuidString]) ?? 0 }
                return try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM passage") ?? 0
            }
        }
    }

    static func lorem(_ paragraphs: Int, seed: Int = 1, words: Int = 60) -> String {
        let vocab = "river stone amber quiet lantern orchard signal velvet marble harbor meadow copper falcon thistle window ember canyon willow summit".split(separator: " ")
        var s = UInt64(seed)
        func next(_ n: Int) -> Int { s = s &* 6364136223846793005 &+ 1442695040888963407; return Int((s >> 33) % UInt64(n)) }
        return (0..<paragraphs).map { _ in (0..<words).map { _ in String(vocab[next(vocab.count)]) }.joined(separator: " ") + "." }.joined(separator: "\n\n")
    }

    /// One text line per page (nil → blank page without a text layer).
    static func makePDF(pages: [String?], at url: URL) {
        var box = CGRect(x: 0, y: 0, width: 612, height: 792)
        let ctx = CGContext(url as CFURL, mediaBox: &box, nil)!
        for text in pages {
            ctx.beginPDFPage(nil)
            if let text {
                let font = CTFontCreateWithName("Helvetica" as CFString, 11, nil)
                var y: CGFloat = 740
                for line in text.components(separatedBy: "\n") {
                    let attr = NSAttributedString(string: line, attributes: [.font: font])
                    ctx.textPosition = CGPoint(x: 40, y: y)
                    CTLineDraw(CTLineCreateWithAttributedString(attr), ctx)
                    y -= 14
                    if y < 40 { break }
                }
            }
            ctx.endPDFPage()
        }
        ctx.closePDF()
    }

    // MARK: Splitting

    @Test func markdownSplitterRespectsHeadingsAndFences() {
        let md = """
        intro line

        # One
        alpha

        ```
        # not a heading
        ```

        ## Two
        beta

        # Three
        gamma
        """
        let passages = TextPassageExtractor.markdown(md)
        #expect(passages.map(\.heading) == [nil, "One", "One › Two", "Three"])
        #expect(passages[1].text.contains("# not a heading"))
        let ns = md as NSString
        for p in passages { #expect(ns.substring(with: NSRange(location: p.start, length: p.end - p.start)) == p.text) }
    }

    /// The indexer reads the same normalized text as the editor, so passage offsets slice `session.text` on a CRLF note.
    @MainActor @Test func crlfNotePassagesMatchSessionText() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("BindCRLF-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("n.md")
        try Data("# One\r\nalpha beta\r\n\r\n## Two\r\ngamma delta\r\n".utf8).write(to: url)
        let session = DocumentSession(sourceID: UUID(), kind: .markdown, fileURL: url)
        await session.start(io: FileDocumentIO(url: url))
        #expect(try Extractors.readText(url) == session.text)
        let ns = session.text as NSString
        for p in TextPassageExtractor.markdown(try Extractors.readText(url)) {
            #expect(ns.substring(with: NSRange(location: p.start, length: p.end - p.start)) == p.text)
        }
    }

    @Test func passageSizesStayWithinBounds() {
        let text = Self.lorem(80) + "\n\n" + String(repeating: "x", count: 5_000) + "\n\n" + Self.lorem(3)
        let ns = text as NSString
        let ranges = PassageSplitter.split(ns, in: NSRange(location: 0, length: ns.length))
        #expect(ranges.count > 5)
        for (i, r) in ranges.enumerated() {
            #expect(r.length <= PassageSplitter.maximum)
            if i < ranges.count - 1 { #expect(r.length >= PassageSplitter.minimum) }
        }
    }

    @Test func codeWindowsOverlapAndSkipMinified() {
        let lines = (0..<130).map { "let value\($0) = \($0)" }.joined(separator: "\n")
        let windows = CodePassageExtractor.windows(lines, path: "a/b.swift")
        #expect(windows.count == 3)                                  // 0-59, 50-109, 100-129
        #expect(windows.allSatisfy { $0.heading == "a/b.swift" })
        #expect(CodePassageExtractor.windows(String(repeating: "x", count: 6_000), path: "min.js").isEmpty)
    }

    // MARK: PDF

    @Test func pdfExtractorUsesSeparateDocumentAndBatches() async throws {
        let env = try Env()
        let url = env.dir.appendingPathComponent("book.pdf")
        let pages = (0..<95).map { "Page \($0) talks about thistle harbors and quiet lanterns, in some detail here." as String? }
        Self.makePDF(pages: pages, at: url)
        let record = SourceRecord(storage: .managed, kind: .pdf, name: "book.pdf")
        let passages = try await PDFPassageExtractor().extract(record, url: url)    // 95 pages = 3 batches of 40
        #expect(Set(passages.compactMap(\.pageIndex)).count == 95)
        let doc = try #require(PDFDocument(url: url))
        for p in passages.prefix(10) {
            let index = try #require(p.pageIndex)
            let page = try #require(doc.page(at: index)?.string) as NSString
            #expect(page.substring(with: NSRange(location: p.start, length: p.end - p.start)) == p.text)
        }
    }

    @Test func scannedPageQueuesOCR() async throws {
        let env = try Env()
        let url = env.dir.appendingPathComponent("scan.pdf")
        Self.makePDF(pages: ["A page with a real text layer, long enough to be indexed.", nil, "Another page of real text, also long enough."], at: url)
        let record = SourceRecord(storage: .managed, kind: .pdf, name: "scan.pdf")
        let all = try await PDFPassageExtractor().extract(record, url: url)
        #expect(all.filter(\.needsOCR).compactMap(\.pageIndex) == [1])
        #expect(all.filter { !$0.needsOCR }.count == 2)
    }

    // MARK: Indexing

    @Test func reindexSkipsWhenFingerprintUnchanged() async throws {
        let env = try Env()
        let record = try await env.add(.markdown, "n.md", Data("# Title\n\n\(Self.lorem(6))".utf8))
        await env.index(record.id)
        func state() async throws -> [String] {
            try await env.database.writer.read { try String.fetchAll($0, sql: "SELECT fingerprint || '/' || updated_at || '/' || passage_count FROM index_state") }
        }
        let first = try await state()
        #expect(first.count == 1)
        try await env.database.writer.write { try $0.execute(sql: "UPDATE index_state SET updated_at = 'marker'") }
        await env.index(record.id)
        #expect(try await state().first?.contains("marker") == true)      // skipped: state row untouched

        // A different mtime is a different fingerprint: passages are replaced.
        var changed = record; changed.mtime = Date(timeIntervalSince1970: 2_000)
        try await env.store.apply(SourceChangeSet(updates: [changed]))
        await env.index(record.id)
        let after = try await state()
        #expect(after.first?.contains("marker") == false && after != first)
    }

    /// Emits two batches; the second waits on `gate` so tests can look at the half-indexed state.
    struct TwoBatchExtractor: PassageExtractor {
        let version = 1
        let gate: Gate
        let reached: Gate
        func extract(_ source: SourceRecord, url: URL) async throws -> [ExtractedPassage] { [] }
        func extract(_ source: SourceRecord, url: URL, emit: @Sendable ([ExtractedPassage]) async throws -> Void) async throws {
            func p(_ t: String, _ page: Int) -> ExtractedPassage { ExtractedPassage(pageIndex: page, heading: nil, start: 0, end: t.utf16.count, text: t) }
            try await emit([p("first batch albatross", 0), p("first batch pelican", 1)])
            await reached.open()
            await gate.wait()
            try await emit([p("second batch heron", 2)])
        }
    }

    actor Gate {
        private var isOpen = false
        private var waiters: [CheckedContinuation<Void, Never>] = []
        func open() { isOpen = true; waiters.forEach { $0.resume() }; waiters = [] }
        func wait() async { if isOpen { return }; await withCheckedContinuation { waiters.append($0) } }
    }

    @Test func bigSourceIsSearchableBeforeItFinishesAndCancelLeavesNoDuplicates() async throws {
        let env = try Env()
        let record = try await env.add(.pdf, "big.pdf", Data("%PDF".utf8))
        let gate = Gate(), reached = Gate()
        let urls = env.urls
        let service = IndexingService(database: env.database, store: env.store, locate: { s in urls.withLock { $0[s.id] } },
                                      extractorFor: { _ in TwoBatchExtractor(gate: gate, reached: reached) })
        await service.enqueue(record.id, .open)
        await reached.wait()
        // Mid-job: first batch searchable, no state row yet.
        let hits = try await service.searchService(store: env.store).search("albatross")
        #expect(hits.count == 1)
        #expect(try await env.database.writer.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM index_state") } == 0)

        // Cancel mid-way (rebuild bumps the generation), then let the extractor continue.
        let rebuild = Task { await service.rebuild() }
        try await Task.sleep(for: .milliseconds(100))
        await gate.open()
        await rebuild.value
        await service.waitUntilIdle()
        // After the rebuild's catch-up the source is indexed exactly once: 3 passages, no leftovers or duplicates.
        #expect(try await env.passageCount(record.id) == 3)
        #expect(try await env.database.writer.read { try String.fetchOne($0, sql: "SELECT status FROM index_state") } == "done")
    }

    @Test func pdfExtractorEmitsPerBatchAndMatchesCollectedResult() async throws {
        let env = try Env()
        let url = env.dir.appendingPathComponent("many.pdf")
        Self.makePDF(pages: (0..<95).map { "Page \($0) has plenty of searchable text for the extractor to keep." }, at: url)
        let record = SourceRecord(storage: .managed, kind: .pdf, name: "many.pdf")
        let sizes = OSAllocatedUnfairLock<[Int]>(initialState: [])
        try await PDFPassageExtractor().extract(record, url: url) { batch in sizes.withLock { $0.append(batch.count) } }
        #expect(sizes.withLock { $0.count } == 3)
        #expect(sizes.withLock { $0.reduce(0, +) } == (try await PDFPassageExtractor().extract(record, url: url)).count)
    }

    @Test func partialSourceResumesOnlyPendingOCRAfterRelaunch() async throws {
        let env = try Env(onDisk: true)
        let url = env.dir.appendingPathComponent("scan.pdf")
        Self.makePDF(pages: ["A page with a real text layer, long enough to be indexed.", nil, "Another page of real text, also long enough."], at: url)
        let record = SourceRecord(id: UUID(), storage: .managed, kind: .pdf, name: "scan.pdf", ext: "pdf",
                                  size: Int64((try Data(contentsOf: url)).count), mtime: Date(timeIntervalSince1970: 1_000))
        env.urls.withLock { $0[record.id] = url }
        try await env.store.apply(SourceChangeSet(inserts: [record]))
        await env.index(record.id)
        // Simulate a quit with OCR of page 1 unfinished: text passages are current, one page pending.
        try await env.database.writer.write { db in
            try db.execute(sql: "UPDATE passage SET text = 'MARKERTEXT' WHERE ordinal = 0")
            try db.execute(sql: "INSERT INTO passage_fts(passage_fts) VALUES('rebuild')")
            try db.execute(sql: "UPDATE index_state SET status = 'partial', ocr_pending = '1'")
        }
        // "Relaunch": a fresh service over the same database.
        let urls = env.urls
        let relaunched = IndexingService(database: env.database, store: env.store, locate: { s in urls.withLock { $0[s.id] } })
        await relaunched.catchUp()
        await relaunched.waitUntilIdle()
        let (status, pending, marker) = try await env.database.writer.read { db in
            (try String.fetchOne(db, sql: "SELECT status FROM index_state") ?? "",
             try String.fetchOne(db, sql: "SELECT ocr_pending FROM index_state"),
             try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM passage WHERE text = 'MARKERTEXT'") ?? 0)
        }
        #expect(status == "done")
        #expect(pending == nil)
        #expect(marker == 1)                          // text was not re-extracted

        // A changed file does re-extract.
        var changed = record; changed.mtime = Date(timeIntervalSince1970: 2_000)
        try await env.database.writer.write { try $0.execute(sql: "UPDATE index_state SET status = 'partial', ocr_pending = '1'") }
        try await env.store.apply(SourceChangeSet(updates: [changed]))
        await relaunched.catchUp()
        await relaunched.waitUntilIdle()
        #expect(try await env.database.writer.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM passage WHERE text = 'MARKERTEXT'") } == 0)
    }

    @Test func lazyQuickHashNeverForcesAReindex() async throws {
        let env = try Env()
        let record = try await env.add(.markdown, "n.md", Data("# Title\n\n\(Self.lorem(4))".utf8))
        await env.index(record.id)
        func stamp() async throws -> String {
            try await env.database.writer.read { try String.fetchOne($0, sql: "SELECT updated_at FROM index_state") ?? "" }
        }
        // Opening a file writes quick_hash onto the source row; an old-format stored fingerprint carries a suffix.
        try await env.store.setQuickHash("abc123", for: record.id)
        try await env.database.writer.write {
            try $0.execute(sql: "UPDATE index_state SET fingerprint = fingerprint || '-oldhash', updated_at = 'marker'")
        }
        await env.service.catchUp()
        await env.service.waitUntilIdle()
        #expect(try await stamp() == "marker")                // not re-extracted

        var changed = try #require(try await env.store.fetchSource(id: record.id)); changed.size = (changed.size ?? 0) + 1
        try await env.store.apply(SourceChangeSet(updates: [changed]))
        await env.service.catchUp()
        await env.service.waitUntilIdle()
        #expect(try await stamp() != "marker")                // a changed size does re-extract
    }

    @Test func smallNotesIndexWhileABigFileRunsAndOpenJumpsTheQueue() async throws {
        let env = try Env()
        let big = 9 * 1024 * 1024 as Int64
        var bigs: [SourceRecord] = []
        for i in 0..<3 {
            var r = try await env.add(.plainText, "big\(i).txt", Data("big \(i)".utf8))
            r.size = big; try await env.store.apply(SourceChangeSet(updates: [r])); bigs.append(r)
        }
        var smalls: [SourceRecord] = []
        for i in 0..<50 { smalls.append(try await env.add(.plainText, "s\(i).txt", Data("small \(i)".utf8))) }

        let log = OSAllocatedUnfairLock<[String]>(initialState: [])
        let urls = env.urls
        let busy = Set(bigs.prefix(2).map(\.id))
        let service = IndexingService(database: env.database, store: env.store, locate: { source in
            log.withLock { $0.append("start:\(source.name)") }
            if busy.contains(source.id) {   // stay "busy" until every small note has started (or 10 s)
                for _ in 0..<1000 where log.withLock({ $0.filter { $0.hasPrefix("start:s") }.count }) < 50 { try? await Task.sleep(for: .milliseconds(10)) }
            }
            log.withLock { $0.append("end:\(source.name)") }
            return urls.withLock { $0[source.id] }
        })
        await service.setPaused(true)
        await service.enqueue(bigs[0].id, .catchUp, size: big)
        await service.enqueue(bigs[1].id, .catchUp, size: big)
        await service.enqueue(bigs[2].id, .catchUp, size: big)
        for s in smalls { await service.enqueue(s.id, .catchUp, size: s.size) }
        await service.enqueue(smalls[49].id, .open)            // jumps ahead of everything queued
        await service.setPaused(false)
        await service.waitUntilIdle()

        let events = log.withLock { $0 }
        func at(_ e: String) -> Int { events.firstIndex(of: e) ?? .max }
        #expect(events.prefix(3).contains("start:s49.txt"))                   // .open starts with the first dispatch (workers race to log)
        #expect((0..<50).allSatisfy { at("start:s\($0).txt") < at("end:big0.txt") })      // smalls didn't wait for the big files
        #expect(at("start:big0.txt") < at("end:big1.txt") && at("start:big1.txt") < at("end:big0.txt"))   // two big files run together
        #expect((0..<50).allSatisfy { at("start:s\($0).txt") < at("start:big2.txt") })    // the last worker stayed with the small notes
        let order = events.filter { $0.hasPrefix("start:s") }
        #expect(Set(order.dropFirst().prefix(4)) == Set((0..<4).map { "start:s\($0).txt" }))   // queue order, not dictionary order
    }

    @Test func bigFilesFillEveryWorkerWhenNothingSmallWaits() async throws {
        let env = try Env()
        let big = 9 * 1024 * 1024 as Int64
        var bigs: [SourceRecord] = []
        for i in 0..<3 {
            var r = try await env.add(.plainText, "big\(i).txt", Data("big \(i)".utf8))
            r.size = big; try await env.store.apply(SourceChangeSet(updates: [r])); bigs.append(r)
        }
        let started = OSAllocatedUnfairLock<Set<UUID>>(initialState: [])
        let peak = OSAllocatedUnfairLock(initialState: 0)
        let urls = env.urls
        let service = IndexingService(database: env.database, store: env.store, locate: { source in
            let count = started.withLock { $0.insert(source.id); return $0.count }
            peak.withLock { $0 = max($0, count) }
            for _ in 0..<1000 where started.withLock({ $0.count }) < 3 { try? await Task.sleep(for: .milliseconds(10)) }   // hold until all three run (or 10 s)
            return urls.withLock { $0[source.id] }
        })
        await service.setPaused(true)
        for r in bigs { await service.enqueue(r.id, .catchUp, size: big) }
        await service.setPaused(false)
        await service.waitUntilIdle()
        #expect(peak.withLock { $0 } == 3)
    }

    @Test func aRowWithoutSizeOrMtimeIsFilledOnceAndNotQueuedAgain() async throws {
        let env = try Env()
        let url = env.dir.appendingPathComponent("old.txt")
        try Data("a managed document from before saves stored its size".utf8).write(to: url)
        let record = SourceRecord(storage: .managed, kind: .plainText, name: "old.txt", ext: "txt")
        try await env.store.apply(SourceChangeSet(inserts: [record]))
        let located = OSAllocatedUnfairLock(initialState: 0)
        let service = IndexingService(database: env.database, store: env.store, locate: { _ in
            located.withLock { $0 += 1 }
            return URL(fileURLWithPath: url.path)
        })
        await service.catchUp()
        await service.waitUntilIdle()
        #expect(try await env.passageCount(record.id) > 0)
        let row = try #require(try await env.store.fetchSource(id: record.id))
        #expect(row.size == Int64(try Data(contentsOf: url).count) && row.mtime != nil)

        located.withLock { $0 = 0 }
        await service.catchUp()
        await service.waitUntilIdle()
        #expect(located.withLock { $0 } == 0)                                // nothing queued

        try await env.store.touchDocument(id: record.id, size: 99, mtime: Date(timeIntervalSince1970: 2_000))   // a later save still re-indexes
        await service.catchUp()
        await service.waitUntilIdle()
        #expect(located.withLock { $0 } == 1)
    }

    @Test func indexableChangesIgnoreOpeningAndSaving() async throws {
        let env = try Env()
        let record = try await env.add(.plainText, "note.txt", Data("note".utf8))
        let library = OSAllocatedUnfairLock(initialState: 0), indexable = OSAllocatedUnfairLock(initialState: 0)
        let a = Task { for await _ in env.store.libraryChanges() { library.withLock { $0 += 1 } } }
        let b = Task { for await _ in env.store.indexableChanges() { indexable.withLock { $0 += 1 } } }
        defer { a.cancel(); b.cancel() }
        try await Task.sleep(for: .milliseconds(50))                         // both observations are installed
        func waitFor(_ counter: OSAllocatedUnfairLock<Int>, _ value: Int) async throws {
            for _ in 0..<300 where counter.withLock({ $0 }) < value { try await Task.sleep(for: .milliseconds(10)) }
            #expect(counter.withLock { $0 } >= value)
        }

        try await env.store.markOpened(sourceID: record.id)
        try await env.store.setQuickHash("abc", for: record.id)
        try await waitFor(library, 1)                                        // the sidebar hears it, so the debounce has passed
        try await Task.sleep(for: .milliseconds(200))
        #expect(indexable.withLock { $0 } == 0)

        try await env.store.touchDocument(id: record.id, size: 99, mtime: Date())   // what an autosave writes
        try await Task.sleep(for: .milliseconds(300))
        #expect(library.withLock { $0 } == 1)                                // and a list isn't rebuilt for it
        #expect(indexable.withLock { $0 } == 0)
        var changed = try #require(try await env.store.fetchSource(id: record.id)); changed.state = .missing
        try await env.store.apply(SourceChangeSet(updates: [changed]))
        try await waitFor(indexable, 1)
    }

    @Test func progressReportsTotalAndDoneThenResetsAtIdle() async throws {
        let env = try Env()
        for i in 0..<5 { try await env.add(.plainText, "p\(i).txt", Data("note \(i)".utf8)) }
        let updates = OSAllocatedUnfairLock<[[Int]]>(initialState: [])
        let consumer = Task { for await p in env.service.activity { updates.withLock { $0.append([p.done, p.total]) } } }
        await env.service.catchUp()
        await env.service.waitUntilIdle()
        try await Task.sleep(for: .milliseconds(100))
        consumer.cancel()
        let seen = updates.withLock { $0 }
        #expect(seen.last == [0, 0])                                   // idle ends the line
        #expect(seen.contains { $0[1] > 0 && $0[0] <= $0[1] })           // total and done were reported
    }

    @Test func fingerprintMatchingIgnoresLegacyHashSuffix() {
        #expect(IndexingService.matches(stored: "10-5000-deadbeef", current: "10-5000"))
        #expect(IndexingService.matches(stored: "10-5000", current: "10-5000"))
        #expect(IndexingService.matches(stored: "10-5000", current: "10-5001"))     // a stored mtime can read back 1 ms off
        #expect(IndexingService.matches(stored: "10-5000", current: "10-4999"))
        #expect(!IndexingService.matches(stored: "10-5000", current: "10-5002"))
        #expect(!IndexingService.matches(stored: "11-5000", current: "10-5000"))
        #expect(!IndexingService.matches(stored: "10-50001", current: "10-5000"))
    }

    @Test func reindexReplacesPassagesAndFTSRows() async throws {
        let env = try Env()
        let record = try await env.add(.markdown, "n.md", Data("# A\n\nthe zeppelin docked quietly".utf8))
        await env.index(record.id)
        #expect(try await env.search.search("zeppelin").count == 1)

        try Data("# A\n\nthe barge docked loudly".utf8).write(to: env.urls.withLock { $0[record.id]! })
        var changed = record; changed.size = (changed.size ?? 0) + 1; changed.mtime = Date(timeIntervalSince1970: 3_000)
        try await env.store.apply(SourceChangeSet(updates: [changed]))
        await env.index(record.id)

        #expect(try await env.search.search("zeppelin").isEmpty)
        #expect(try await env.search.search("barge").count == 1)
        // The FTS index agrees with the passage table: no ghost rows.
        try await env.database.writer.write { try $0.execute(sql: "INSERT INTO passage_fts(passage_fts) VALUES('integrity-check')") }
        let p = try await env.database.writer.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM passage") }
        let f = try await env.database.writer.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM passage_fts") }
        #expect(p == f)
    }

    @Test func missingSourceRemovesPassages() async throws {
        let env = try Env()
        let record = try await env.add(.plainText, "n.txt", Data("remember the albatross".utf8))
        await env.index(record.id)
        #expect(try await env.passageCount(record.id) == 1)
        var gone = record; gone.state = .missing
        try await env.store.apply(SourceChangeSet(updates: [gone]))
        await env.service.handle(.missing(record.id))
        await env.service.waitUntilIdle()
        #expect(try await env.passageCount(record.id) == 0)
        #expect(try await env.search.search("albatross").isEmpty)
    }

    @Test func catchUpIndexesPresentSourcesAndSkipsUnsupportedKinds() async throws {
        let env = try Env()
        let a = try await env.add(.plainText, "a.txt", Data("alpha passage text".utf8))
        let b = try await env.add(.excalidraw, "b.excalidraw", Data("{}".utf8))
        await env.service.catchUp()
        await env.service.waitUntilIdle()
        #expect(try await env.passageCount(a.id) == 1)
        #expect(try await env.passageCount(b.id) == 0)
    }

    @Test func kindChangedToOtherRemovesPassagesAndState() async throws {
        let env = try Env()
        let record = try await env.add(.plainText, "pic.png", Data("looks like text".utf8))
        await env.index(record.id)
        #expect(try await env.passageCount(record.id) == 1)
        var changed = record; changed.kind = .other
        try await env.store.apply(SourceChangeSet(updates: [changed]))
        await env.service.catchUp()
        await env.service.waitUntilIdle()
        #expect(try await env.passageCount(record.id) == 0)
        let states = try await env.database.writer.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM index_state") ?? 0 }
        #expect(states == 0)
    }

    @Test func htmlAndCodeAreSearchable() async throws {
        let env = try Env()
        let html = "<html><head><style>.x{color:red}</style><script>var hidden='nope'</script></head><body><h1>Title</h1><p>The kestrel hovered.</p></body></html>"
        let h = try await env.add(.html, "p.html", Data(html.utf8))
        let c = try await env.add(.code, "src/thing.swift", Data("func foo_bar() {\n  let x = a.b()\n}\n".utf8))
        await env.index(h.id); await env.index(c.id)
        #expect(try await env.search.search("kestrel").first?.sourceID == h.id)
        #expect(try await env.search.search("hidden").isEmpty)
        #expect(try await env.search.search("foo_bar").first?.sourceID == c.id)
        #expect(try await env.search.search("a.b()").first?.sourceID == c.id)
    }

    // MARK: Search

    @Test func ftsQueryEscapesUserInput() async throws {
        let env = try Env()
        let record = try await env.add(.plainText, "n.txt", Data("plain words and AND OR NEAR".utf8))
        await env.index(record.id)
        for input in ["\"", "NEAR(", "AND", "*", "-", "\"unbalanced", "foo OR", "a:b", "(((", "", "   "] {
            _ = try await env.search.search(input)               // must not throw
        }
        #expect(FTSQuery.match("say \"hi\" now") == "\"say\" \"hi\" \"now\"*")
        #expect(FTSQuery.match("-") == nil)
    }

    @Test func searchReturnsAnchorsThatResolve() async throws {
        let env = try Env()
        let md = "# Notes\n\n\(Self.lorem(12, seed: 5))\n\n## Later\n\nThe pelican arrived at dawn.\n"
        let record = try await env.add(.markdown, "n.md", Data(md.utf8))
        await env.index(record.id)
        let hits = try await env.search.search("pelican")
        #expect(hits.count == 1)
        let hit = try #require(hits.first)
        #expect(hit.heading == "Notes › Later")
        #expect(hit.snippet.contains("‹pelican›"))
        let resolution = TextAnchorResolver(text: md).resolve(hit.anchor)
        guard case let .exact(range) = resolution else { Issue.record("expected exact, got \(resolution)"); return }
        #expect((md as NSString).substring(with: range).contains("pelican"))
        let byID = try #require(try await env.search.passage(id: hit.passageID))
        #expect(byID.anchor.sourceID == record.id && byID.text.contains("pelican"))
    }

    @Test func searchFiltersBySourceAndKind() async throws {
        let env = try Env()
        let a = try await env.add(.plainText, "a.txt", Data("shared heron text".utf8))
        let b = try await env.add(.markdown, "b.md", Data("shared heron markdown".utf8))
        await env.index(a.id); await env.index(b.id)
        #expect(try await env.search.search("heron").count == 2)
        #expect(try await env.search.search("heron", filters: .init(sourceIDs: [a.id])).map(\.sourceID) == [a.id])
        #expect(try await env.search.search("heron", filters: .init(kinds: [.markdown])).map(\.sourceID) == [b.id])
    }

    @Test func rebuildDeletesAndRecreatesIndex() async throws {
        let env = try Env(onDisk: true)
        let record = try await env.add(.plainText, "n.txt", Data("a durable cormorant".utf8))
        await env.index(record.id)
        let file = env.dir.appendingPathComponent("Index.sqlite")
        #expect(FileManager.default.fileExists(atPath: file.path))
        try await env.database.writer.write { try $0.execute(sql: "INSERT INTO index_state(source_id, fingerprint, extractor_version, status, passage_count, updated_at) VALUES ('stale','x',1,'done',0,'now')") }
        await env.service.rebuild()
        await env.service.waitUntilIdle()
        #expect(FileManager.default.fileExists(atPath: file.path))
        #expect(try await env.search.search("cormorant").count == 1)                 // re-indexed by catch-up
        #expect(try await env.database.writer.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM index_state WHERE source_id = 'stale'") } == 0)
    }
}
