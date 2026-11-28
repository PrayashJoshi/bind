import CoreGraphics
import Foundation
import GRDB
import Testing
@testable import Bind

struct MarkStoreTests {
    @Test func marksComeBackInReadingOrder() async throws {
        let store = BindMetadataStore(inMemory: true)
        let loaded = try await MarkFixtures.load(into: store)
        let note = try await store.marks(sourceID: loaded.noteID)
        #expect(note.map(\.quote).first == "Recursion needs a base case.")
        #expect(note.compactMap(\.positionStart) == note.compactMap(\.positionStart).sorted())
        let pdf = try await store.marks(sourceID: loaded.pdfID)
        #expect(pdf.compactMap(\.pageIndex) == [1, 4])
    }

    @Test func fixturesCoverWhatEvalsNeed() async throws {
        let store = BindMetadataStore(inMemory: true)
        let loaded = try await MarkFixtures.load(into: store)
        #expect(Set(loaded.marks.map(\.intent)) == Set(MarkIntent.allCases))
        #expect(Set(loaded.marks.map(\.author)).count == 2)
        #expect(loaded.marks.contains { $0.sourceID == loaded.noteID && !loaded.noteText.contains($0.quote) })
    }

    @Test func anAnchorRoundTripsUnchanged() async throws {
        let store = BindMetadataStore(inMemory: true)
        let id = UUID()
        try await store.insertTestSource(id: id)
        let anchor = Anchor(sourceID: id, selectors: [
            .textQuote(exact: "x", prefix: "a", suffix: "b"),
            .pdfPage(index: 3, label: "iv", quads: [CGRect(x: 1, y: 2, width: 3, height: 4)]),
            .headingPath(["A", "B"]),
        ])
        try await store.addMark(MarkRecord(sourceID: id, anchor: anchor, quote: "x", intent: .note))
        #expect(try await store.marks(sourceID: id).first?.anchor == anchor)
    }

    @Test func deletingASourceRemovesItsMarks() async throws {
        let store = BindMetadataStore(inMemory: true)
        let loaded = try await MarkFixtures.load(into: store)
        try await store.deleteDocument(id: loaded.pdfID)
        #expect(try await store.marks(sourceID: loaded.pdfID).isEmpty)
        #expect(try await !store.marks(sourceID: loaded.noteID).isEmpty)
    }

    @Test func addingAMarkLogsAnEvent() async throws {
        let store = BindMetadataStore(inMemory: true)
        let loaded = try await MarkFixtures.load(into: store)
        #expect(try await store.events(kinds: [.marked]).count == loaded.marks.count)
    }

    @Test func updatesAndArchiveAndLibraryFilters() async throws {
        let store = BindMetadataStore(inMemory: true)
        let loaded = try await MarkFixtures.load(into: store)
        let first = loaded.marks[0]
        try await store.setMarkNote(id: first.id, "added")
        try await store.setMarkIntent(id: first.id, .explain)
        #expect(try await store.marks(sourceID: loaded.noteID).first { $0.id == first.id }?.noteText == "added")
        try await store.archiveMark(id: first.id)
        #expect(try await !store.marks(sourceID: loaded.noteID).contains { $0.id == first.id })
        #expect(try await store.marks(sourceID: loaded.noteID, includeArchived: true).contains { $0.id == first.id })

        let explains = try await store.marks(intents: [.explain], sourceIDs: [loaded.pdfID])
        #expect(explains.map(\.quote) == ["gradient descent"])
        let window = try await store.marks(from: Date(timeIntervalSince1970: 1_800_000_000 + 200))
        #expect(window.count == 2)
    }

    // MARK: v13

    @Test func migrationBackfillsSearchAndKeepsMarks() throws {
        let queue = try DatabaseQueue()
        try BindMigrations.migrator.migrate(queue, upTo: "v12_source_digest")
        try queue.write { db in
            try db.execute(sql: """
                INSERT INTO source(id, storage, kind, name, created_at, updated_at) VALUES ('S', 'managed', 'pdf', 'Algorithms', '2026-01-01', '2026-01-01');
                INSERT INTO mark(id, source_id, anchor_json, quote, intent, author, note_text, status, page_index, pos_start, created_at, updated_at)
                VALUES ('M', 'S', '{"version":1,"sourceID":"S","selectors":[{"type":"headingPath","path":["Recursion"]},{"type":"textQuote","exact":"base case","prefix":"must have a ","suffix":" to stop"}]}',
                        'base case', 'revisit', 'user', 'look again', 'active', 3, 10, '2026-01-01', '2026-01-01');
                """)
        }
        try BindMigrations.migrator.migrate(queue)
        let first = try queue.read { db in try String.fetchOne(db, sql: "SELECT id FROM mark WHERE seq = 1") }
        #expect(first == "M")
        for word in ["base", "again", "recursion", "algorithms", "stop"] {
            let hits = try queue.read { db in try Int.fetchOne(db, sql: "SELECT count(*) FROM mark_fts WHERE mark_fts MATCH ?", arguments: [word]) }
            #expect(hits == 1, "\(word)")
        }
    }

    @Test func repliesCascadeAndFeedSearch() async throws {
        let store = BindMetadataStore(inMemory: true)
        let loaded = try await MarkFixtures.load(into: store)
        let mark = loaded.marks[0]
        let reply = try await store.addReply(markID: mark.id, author: .agent, body: "Trampolines avoid stack growth")
        #expect(try await store.searchMarks("trampolines").map(\.id) == [mark.id])
        #expect(try await store.marks(sourceID: loaded.noteID).first { $0.id == mark.id }?.replyCount == 1)
        try await store.deleteReply(id: reply.id)
        #expect(try await store.searchMarks("trampolines").isEmpty)

        _ = try await store.addReply(markID: mark.id, author: .user, body: "x")
        try await store.deleteDocument(id: loaded.noteID)
        #expect(try await store.replies(markID: mark.id).isEmpty)
    }

    @Test func searchFollowsNoteChangesAndStatus() async throws {
        let store = BindMetadataStore(inMemory: true)
        let loaded = try await MarkFixtures.load(into: store)
        let mark = loaded.marks[0]
        try await store.setMarkNote(id: mark.id, "memoization later")
        #expect(try await store.searchMarks("memoiz").map(\.id) == [mark.id])
        try await store.setMarkNote(id: mark.id, nil)
        #expect(try await store.searchMarks("memoization").isEmpty)
        #expect(try await store.marks(ids: [mark.id]).first?.noteText == nil)

        #expect(try await store.searchMarks("descent").count == 1)
        let pdfMark = loaded.marks.first { $0.quote == "gradient descent" }!
        try await store.archiveMark(id: pdfMark.id)
        #expect(try await store.searchMarks("descent").isEmpty)
        #expect(try await store.searchMarks("descent", statuses: [.archived]).count == 1)
        try await store.restoreMark(id: pdfMark.id)
        #expect(try await store.marks(sourceID: loaded.pdfID).contains { $0.id == pdfMark.id })
    }

    @Test func renamingASourceUpdatesItsSearchRows() async throws {
        let store = BindMetadataStore(inMemory: true)
        let loaded = try await MarkFixtures.load(into: store)
        #expect(try await store.searchMarks("optimisation").count == 2)
        try await store.write { db in try db.execute(sql: "UPDATE source SET name = 'Convex' WHERE id = ?", arguments: [loaded.pdfID.uuidString]) }
        #expect(try await store.searchMarks("optimisation").isEmpty)
        #expect(try await store.searchMarks("convex").count == 2)
    }

    @Test func proposedMarksStayOutUntilAccepted() async throws {
        let store = BindMetadataStore(inMemory: true)
        let id = UUID()
        try await store.insertTestSource(id: id)
        let mark = try await store.addMark(MarkRecord(
            sourceID: id, anchor: Anchor(sourceID: id, selectors: [.textPosition(start: 0, end: 4)]), quote: "heap", intent: .explain,
            author: .agent, status: .proposed))
        #expect(try await store.marks().isEmpty)
        #expect(try await store.searchMarks("heap").isEmpty)
        #expect(try await store.marks(sourceID: id).map(\.status) == [.proposed])
        try await store.orphanMarks(ids: [mark.id])
        #expect(try await store.marks(sourceID: id).map(\.status) == [.proposed], "only active marks orphan")
        try await store.acceptMark(id: mark.id)
        #expect(try await store.marks().map(\.author) == [.agent])
    }

    @Test func resolvedAndOrphanRoundTrip() async throws {
        let store = BindMetadataStore(inMemory: true)
        let loaded = try await MarkFixtures.load(into: store)
        let ids = Array(loaded.marks.prefix(2).map(\.id))
        try await store.setMarkResolved(id: ids[0], true)
        #expect(try await store.marks(ids: [ids[0]]).first?.resolvedAt != nil)
        try await store.setMarkResolved(id: ids[0], false)
        #expect(try await store.marks(ids: [ids[0]]).first?.resolvedAt == nil)

        try await store.orphanMarks(ids: ids)
        #expect(try await store.marks(ids: ids).allSatisfy { $0.status == .orphaned })
        try await store.activateMarks(ids: ids)
        #expect(try await store.marks(ids: ids).allSatisfy { $0.status == .active })
    }

    @Test func reanchorUpdatesOrderingColumns() async throws {
        let store = BindMetadataStore(inMemory: true)
        let loaded = try await MarkFixtures.load(into: store)
        let first = try await store.marks(sourceID: loaded.noteID)[0]
        try await store.reanchorMarks([(id: first.id, anchor: Anchor(sourceID: loaded.noteID, selectors: [.textPosition(start: 9_999, end: 10_020)]), quote: nil)])
        let after = try await store.marks(sourceID: loaded.noteID)
        #expect(after.last?.id == first.id)
        #expect(after.last?.quote == first.quote)
    }

    @Test func attachmentsLinkParagraphsToMarks() async throws {
        let store = BindMetadataStore(inMemory: true)
        let loaded = try await MarkFixtures.load(into: store)
        let synthesis = UUID()
        try await store.insertTestSource(id: synthesis, name: "Synthesis")
        let (a, b, c) = (loaded.marks[0], loaded.marks[4], loaded.marks[5])
        func paragraph(_ start: Int) -> Anchor { Anchor(sourceID: synthesis, selectors: [.textQuote(exact: "p", prefix: "", suffix: ""), .textPosition(start: start, end: start + 40)]) }
        try await store.addAttachment(MarkAttachmentRecord(markID: a.id, noteSourceID: synthesis, anchor: paragraph(0), author: .agent))
        try await store.addAttachment(MarkAttachmentRecord(markID: b.id, noteSourceID: synthesis, anchor: paragraph(0), author: .agent))
        let lone = try await store.addAttachment(MarkAttachmentRecord(markID: c.id, noteSourceID: synthesis, anchor: paragraph(100)))

        #expect(try await store.coAttachedMarkIDs(of: a.id) == [b.id])
        #expect(try await store.coAttachedMarkIDs(of: c.id).isEmpty)
        #expect(try await store.attachments(noteSourceID: synthesis).count == 3)
        #expect(try await store.marks(ids: [a.id]).first?.attachmentCount == 1)

        try await store.resolveAttachments(moved: [(id: lone.id, anchor: paragraph(0))], orphaned: [], found: [])
        #expect(Set(try await store.coAttachedMarkIDs(of: a.id)) == [b.id, c.id])
        try await store.resolveAttachments(moved: [], orphaned: [lone.id], found: [])
        #expect(try await store.coAttachedMarkIDs(of: a.id) == [b.id])

        try await store.deleteDocument(id: synthesis)
        #expect(try await store.attachments(markID: a.id).isEmpty)
    }

    @Test func observationYieldsOnChangeAndStopsOnCancel() async throws {
        let store = BindMetadataStore(inMemory: true)
        let loaded = try await MarkFixtures.load(into: store)
        let stream = store.markChanges(sourceID: loaded.noteID)
        var iterator = stream.makeAsyncIterator()
        let initial = await iterator.next()
        #expect(initial?.count == 4)

        // Another source's write: the note's list doesn't change, so nothing is yielded before ours.
        try await store.setMarkNote(id: loaded.marks[4].id, "elsewhere")
        try await store.setMarkNote(id: loaded.marks[0].id, "here")
        let next = await iterator.next()
        #expect(next?.first { $0.id == loaded.marks[0].id }?.noteText == "here")
        #expect(next?.count == 4)

        let all = store.markChanges(sourceID: nil)
        var allIterator = all.makeAsyncIterator()
        #expect(await allIterator.next()?.count == loaded.marks.count)
    }

    @Test func cancellingObservationEndsTheStream() async throws {
        let store = BindMetadataStore(inMemory: true)
        let loaded = try await MarkFixtures.load(into: store)
        let task = Task {
            var count = 0
            for await _ in store.markChanges(sourceID: loaded.noteID) { count += 1 }
            return count
        }
        try await Task.sleep(for: .milliseconds(50))
        task.cancel()
        let count = await task.value
        #expect(count >= 1)
    }

    @Test func cropAssetIDsAreCollected() async throws {
        let store = BindMetadataStore(inMemory: true)
        let id = UUID(), asset = UUID()
        try await store.insertTestSource(id: id)
        try await store.addMark(MarkRecord(sourceID: id, anchor: Anchor(sourceID: id, selectors: [.crop(rect: .zero, assetID: asset), .pdfPage(index: 0, label: nil, quads: [])]),
                                           quote: "", intent: .note))
        #expect(try await store.cropAssetIDs(sourceID: id) == [asset])
    }

    @Test func reanchoringTwoHundredIsOneTransaction() async throws {
        let store = BindMetadataStore(inMemory: true)
        let id = UUID()
        try await store.insertTestSource(id: id)
        var updates: [(id: UUID, anchor: Anchor, quote: String?)] = []
        for i in 0..<200 {
            let mark = try await store.addMark(MarkRecord(sourceID: id, anchor: Anchor(sourceID: id, selectors: [.textPosition(start: i, end: i + 1)]), quote: "q\(i)", intent: .note))
            updates.append((id: mark.id, anchor: Anchor(sourceID: id, selectors: [.textPosition(start: 1_000 - i, end: 1_001 - i)]), quote: nil))
        }
        let commits = Counter()
        store.dbWriter.add(transactionObserver: commits, extent: .observerLifetime)
        try await store.reanchorMarks(updates)
        #expect(commits.value == 1)
        #expect(try await store.marks(sourceID: id).first?.quote == "q199")
    }
}

private final class Counter: TransactionObserver, @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    var value: Int { lock.withLock { count } }
    func observes(eventsOfKind eventKind: DatabaseEventKind) -> Bool { true }
    func databaseDidChange(with event: DatabaseEvent) {}
    func databaseDidCommit(_ db: Database) { lock.withLock { count += 1 } }
    func databaseDidRollback(_ db: Database) {}
}
