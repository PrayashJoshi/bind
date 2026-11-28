import Foundation
import GRDB
import Testing
import os
@testable import Bind

@Suite struct BindLinkRewriterTests {
    private let rename = PendingRenameRecord(sourceID: UUID(), oldName: "Old", oldExt: "pdf", newName: "New", newExt: "pdf")

    private func rewritten(_ text: String) -> (text: String, replaced: Int) { LinkRewriter.rewrite(text, applying: [rename]) }

    @Test func everyFormKeepsItsShape() {
        #expect(rewritten("[[Old]]").text == "[[New]]")
        #expect(rewritten("[[Old.pdf]]").text == "[[New.pdf]]")
        #expect(rewritten("[[Folder/Old]]").text == "[[Folder/New]]")
        #expect(rewritten("[[a/b/Old.pdf]]").text == "[[a/b/New.pdf]]")
        #expect(rewritten("[[Old#Heading]]").text == "[[New#Heading]]")
        #expect(rewritten("[[Old.pdf#page=12]]").text == "[[New.pdf#page=12]]")
        #expect(rewritten("[[Old|Old label]]").text == "[[New|Old label]]")
        #expect(rewritten("![[Old.pdf|200]]").text == "![[New.pdf|200]]")
        #expect(rewritten("[[old]]").text == "[[New]]")
    }

    @Test func manyLinksInALineAndUnrelatedOnes() {
        let result = rewritten("🙂 [[Old]] and [[Other]] and ![[Old.pdf]] end")
        #expect(result.text == "🙂 [[New]] and [[Other]] and ![[New.pdf]] end")
        #expect(result.replaced == 2)
    }

    @Test func codeIsLeftAlone() {
        let text = "```\n[[Old]]\n```\n`[[Old]]`\n"
        #expect(rewritten(text).text == text)
        #expect(rewritten(text).replaced == 0)
    }

    @Test func nothingToDoIsANoOp() {
        #expect(rewritten("plain Old text").replaced == 0)
        #expect(rewritten("[[New]]").replaced == 0)
    }

    @Test func aSpanReversesWhereTheTextStillSaysIt() {
        let before = "[[Old]] x [[Old]]"
        let edits = LinkRewriter.edits(in: before, applying: [rename]) { _, _, natural in "Longer \(natural)" }
        let after = LinkRewriter.applied(edits, to: before)
        #expect(after == "[[Longer New]] x [[Longer New]]")
        let spans = LinkRewriter.spans(of: edits, in: before)
        #expect(LinkRewriter.applied(LinkRewriter.reversal(of: spans, in: after), to: after) == before)
        let touched = after.replacingOccurrences(of: "x [[Longer New]]", with: "x [[Mine]]")
        #expect(LinkRewriter.reversal(of: spans, in: touched).count == 1)
    }

    @Test func aSpanOnlyReversesInsideALink() {
        let span = RepairSpan(location: 4, written: "Essay", original: "Paper")
        #expect(LinkRewriter.reversal(of: [span], in: "the Essay here").isEmpty)
    }

    @Test func twoFilesThatHadTheNameAreNotGuessedBetween() {
        let one = PendingRenameRecord(sourceID: UUID(), oldName: "Old", oldExt: "md", newName: "One", newExt: "md")
        let two = PendingRenameRecord(sourceID: UUID(), oldName: "Old", oldExt: "md", newName: "Two", newExt: "md")
        #expect(LinkRewriter.match("Old", in: [one, two]) == nil)
        #expect(LinkRewriter.match("Old", in: [one])?.natural == "One")
    }

    @Test func aMentionBecomesALink() {
        let same = LinkRewriter.linkEdit(mentioning: "Paper", at: NSRange(location: 4, length: 5), target: "Paper", in: "the Paper here")
        #expect(same?.text == "[[Paper]]")
        let cased = LinkRewriter.linkEdit(mentioning: "Paper", at: NSRange(location: 4, length: 5), target: "Paper", in: "the paper here")
        #expect(cased?.text == "[[Paper|paper]]")
        #expect(LinkRewriter.linkEdit(mentioning: "Paper", at: NSRange(location: 0, length: 5), target: "Paper", in: "xx the Paper") == nil)   // moved: not another one
        #expect(LinkRewriter.linkEdit(mentioning: "Paper", at: NSRange(location: 1, length: 5), target: "Paper", in: "`Paper`") == nil)          // no links in code
        #expect(LinkRewriter.linkEdit(mentioning: "Paper", at: NSRange(location: 0, length: 5), target: "Paper", in: "gone") == nil)
    }
}

@MainActor
@Suite struct BindLinkRepairTests {
    @MainActor final class Env {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("bind-repair-\(UUID().uuidString)", isDirectory: true)
        let store = BindMetadataStore(inMemory: true)
        let index: IndexDatabase
        let names = SourceNameIndex()
        let provider: BindStorageProvider
        let sessions: DocumentSessionStore
        let repair: LinkRepair
        let indexIsCurrent = OSAllocatedUnfairLock(initialState: true)

        init() throws {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            index = try IndexDatabase()
            provider = BindStorageProvider(metadataStore: store, contentStorage: BindContentStorage(baseDirectory: dir))
            let provider = provider
            sessions = DocumentSessionStore(checkpoints: nil, metadataStore: store, resolveIO: { id, _ in
                await provider.item(forSourceID: id).map { ProviderDocumentIO(item: $0, sourceID: id, provider: provider) }
            })
            let current = indexIsCurrent
            repair = LinkRepair(store: store, provider: provider, names: names, backlinks: BacklinkService(database: index, names: names), sessions: sessions,
                                indexIsCurrent: { current.withLock { $0 } })
        }
        isolated deinit { try? FileManager.default.removeItem(at: dir) }

        @discardableResult
        func note(_ name: String, _ text: String = "") async throws -> BindStorageItem {
            let id = UUID()
            let item = try await provider.createManagedDocument(id: id, name: name, kind: .markdown, initialContent: Data(text.utf8), folderID: nil)
            let links = LinkParser.links(in: text)
            try await index.writer.write { try IndexWriter.replaceLinks($0, sourceID: id, links: links) }
            try await sync()
            return item
        }

        func sync() async throws { names.replace(with: try await store.fetchNamedSources()) }

        func text(of item: BindStorageItem) async throws -> String {
            let current = try #require(await provider.item(forSourceID: item.sourceID!))
            return String(decoding: try await provider.readContent(of: current), as: UTF8.self)
        }

        func rename(_ item: BindStorageItem, to name: String) async throws {
            _ = try await provider.renameItem(item, to: name)
            try await sync()
        }
    }

    @Test func aRenameWritesARecordThatCoalesces() async throws {
        let env = try Env()
        let a = try await env.note("A")
        #expect(try await env.store.fetchPendingRenames().isEmpty)
        try await env.rename(a, to: "B")
        let current = try #require(await env.provider.item(forSourceID: a.sourceID!))
        #expect(try await env.store.fetchPendingRenames().map(\.newName) == ["B"])
        try await env.rename(current, to: "C")
        let chained = try await env.store.fetchPendingRenames()
        #expect(chained.map(\.oldName) == ["A"])
        #expect(chained.map(\.newName) == ["C"])
        try await env.rename(current, to: "A")
        #expect(try await env.store.fetchPendingRenames().isEmpty)
    }

    @Test func nothingLinkingDropsTheRecordWithoutASheet() async throws {
        let env = try Env()
        let a = try await env.note("Alone")
        try await env.rename(a, to: "Lonely")
        await env.repair.refresh()
        #expect(env.repair.plan == nil)
        #expect(try await env.store.fetchPendingRenames().isEmpty)
    }

    @Test func anIndexThatIsBehindDropsNothing() async throws {
        let env = try Env()
        let a = try await env.note("Alone")
        try await env.rename(a, to: "Lonely")
        env.indexIsCurrent.withLock { $0 = false }
        await env.repair.refresh()
        #expect(try await env.store.fetchPendingRenames().count == 1)
        env.indexIsCurrent.withLock { $0 = true }
        await env.repair.refresh()
        #expect(try await env.store.fetchPendingRenames().isEmpty)
    }

    @Test func aStaleNameIndexWaits() async throws {
        let env = try Env()
        let a = try await env.note("Paper")
        try await env.note("Reading", "[[Paper]]")
        _ = try await env.provider.renameItem(a, to: "Essay")
        await env.repair.refresh()
        #expect(env.repair.plan == nil)
        #expect(try await env.store.fetchPendingRenames().count == 1)
    }

    @Test func aClosedNoteIsRepairedAndUndone() async throws {
        let env = try Env()
        let paper = try await env.note("Paper")
        let reading = try await env.note("Reading", "See [[Paper#Intro]] and ![[Paper|label]].\n")
        try await env.rename(paper, to: "Essay")
        await env.repair.refresh()
        let plan = try #require(env.repair.plan)
        #expect(plan.notes.map(\.links) == [2])

        let skips = await env.repair.update(plan, notes: Set(plan.notes.map(\.id)))
        #expect(skips.isEmpty)
        #expect(try await env.text(of: reading) == "See [[Essay#Intro]] and ![[Essay|label]].\n")
        #expect(try await env.store.fetchPendingRenames().isEmpty)
        #expect(env.repair.canUndo)

        await env.repair.undoLast()
        #expect(try await env.text(of: reading) == "See [[Paper#Intro]] and ![[Paper|label]].\n")
        #expect(!env.repair.canUndo)
    }

    @Test func anOpenNoteIsRepairedThroughItsSession() async throws {
        let env = try Env()
        let paper = try await env.note("Paper")
        let reading = try await env.note("Reading", "[[Paper]]\n")
        let id = try #require(reading.sourceID)
        let session = env.sessions.retain(sourceID: id, tabID: UUID(), kind: .markdown, fileURL: nil)
        await session.opened()
        session.edit("typed first [[Paper]]\n")                  // unsaved, and the rewrite must see it
        try await env.rename(paper, to: "Essay")
        await env.repair.refresh()
        let plan = try #require(env.repair.plan)
        #expect(await env.repair.update(plan, notes: [id]).isEmpty)
        #expect(session.text == "typed first [[Essay]]\n")
        #expect(try await env.text(of: reading) == "typed first [[Essay]]\n")
    }

    @Test func aLockedNoteIsListedAndSkipped() async throws {
        let env = try Env()
        let paper = try await env.note("Paper")
        let reading = try await env.note("Reading", "[[Paper]]\n")
        try await env.store.setLocked(true, sourceID: reading.sourceID!)
        try await env.sync()
        try await env.rename(paper, to: "Essay")
        await env.repair.refresh()
        let plan = try #require(env.repair.plan)
        #expect(plan.notes.first?.isLocked == true)
        let skips = await env.repair.update(plan, notes: Set(plan.notes.map(\.id)))
        #expect(skips.map(\.reason) == ["locked"])
        #expect(try await env.text(of: reading) == "[[Paper]]\n")
        #expect(try await env.store.fetchPendingRenames().map(\.isDeferred) == [true])     // still owed, without asking again
    }

    @Test func anotherFileHoldingTheOldNameKeepsTheLinks() async throws {
        let env = try Env()
        let paper = try await env.note("Paper")
        try await env.note("Paper")
        try await env.note("Broken", "[[Elsewhere]]")
        let reading = try await env.note("Reading", "[[Paper]]\n")
        try await env.rename(paper, to: "Essay")
        await env.repair.refresh()
        #expect(env.repair.plan == nil)                          // the link still resolves: nothing to do
        #expect(try await env.text(of: reading) == "[[Paper]]\n")
    }

    @Test func aFormThatWouldBeAmbiguousGetsFolders() throws {
        let names = SourceNameIndex()
        let target = NamedSource(id: UUID(), name: "New", ext: "md", kind: .markdown, folderKey: "a", rootKey: "managed", lastOpenedAt: nil, path: "a")
        let rival = NamedSource(id: UUID(), name: "New", ext: "md", kind: .markdown, folderKey: "b", rootKey: "managed", lastOpenedAt: nil, path: "b")
        let note = NamedSource(id: UUID(), name: "Note", ext: "md", kind: .markdown, folderKey: "c", rootKey: "managed", lastOpenedAt: nil, path: "c")
        names.replace(with: [target, rival, note])
        #expect(names.repairTarget(typed: "Old", natural: "New", sourceID: target.id, from: note.id) == "a/New")
        #expect(names.repairTarget(typed: "Wrong/Old", natural: "Wrong/New", sourceID: target.id, from: note.id) == nil)
        #expect(names.repairTarget(typed: "a/Old", natural: "a/New", sourceID: target.id, from: note.id) == "a/New")
    }

    @Test func notNowKeepsTheRecordAndNeverPromptsAgain() async throws {
        let env = try Env()
        let paper = try await env.note("Paper")
        try await env.note("Reading", "[[Paper]]\n")
        try await env.rename(paper, to: "Essay")
        await env.repair.refresh()
        let plan = try #require(env.repair.plan)
        await env.repair.notNow(plan)
        try await Task.sleep(for: .milliseconds(50))
        await env.repair.refresh()
        #expect(env.repair.plan == nil)
        #expect(env.repair.waiting[paper.sourceID!]?.plan.notes.count == 1)
        env.repair.review(paper.sourceID!)
        #expect(env.repair.plan != nil)
    }

    @Test func aMentionBecomesALinkAndUndoes() async throws {
        let env = try Env()
        let paper = try await env.note("Paper")
        let reading = try await env.note("Reading", "the paper here\n")
        let mention = InboundLink(range: NSRange(location: 4, length: 5), snippet: "", anchor: Anchor(sourceID: reading.sourceID!, selectors: []))
        await env.repair.link(mention, in: LinkingNote(id: reading.sourceID!, name: "Reading", links: [mention]), to: paper.sourceID!)
        #expect(try await env.text(of: reading) == "the [[Paper|paper]] here\n")
        await env.repair.undoLast()
        #expect(try await env.text(of: reading) == "the paper here\n")
    }

    @Test func aPathFormThatNeverFitIsNotCounted() async throws {
        let env = try Env()
        let paper = try await env.note("Paper")
        for i in 0..<20 { try await env.note("N\(i)", "[[Paper]] and [[Folder/Paper]]") }
        try await env.rename(paper, to: "Essay")
        await env.repair.refresh()
        #expect(env.repair.plan?.notes.count == 20)
        #expect(env.repair.plan?.notes.first?.links == 1)        // `Folder/Paper` never fit this file
    }
}

/// Renames made on disk: the reconciler's path into the same trigger.
@MainActor
@Suite struct BindRenameReconcileTests {
    @Test func aFinderRenameLeavesARecordAndAClosedLinkedNoteIsRewritten() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("BindRepairLinked-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = BindMetadataStore(inMemory: true)
        let reconciler = SourceReconciler(store: store)
        let bookmark = try BindSecurityScopedBookmark.createBookmark(for: root)
        let folder = try await store.createLinkedFolder(BindLinkedFolderRecord(name: "linked", url: root, bookmarkData: bookmark))
        try "# Paper\n".write(to: root.appendingPathComponent("Paper.md"), atomically: false, encoding: .utf8)
        let note = root.appendingPathComponent("Reading.md")
        try "[[Paper]]\n".write(to: note, atomically: false, encoding: .utf8)
        try await reconciler.fullReconcile(folder: folder)
        let paper = try #require(try await store.fetchSource(linkedFolderID: folder.id, relPath: "Paper.md"))

        try FileManager.default.moveItem(at: root.appendingPathComponent("Paper.md"), to: root.appendingPathComponent("Essay.md"))
        try await reconciler.fullReconcile(folder: folder)
        let pending = try await store.fetchPendingRenames()
        #expect(pending.map(\.sourceID) == [paper.id])
        #expect(pending.first?.oldName == "Paper")
        #expect(pending.first?.newName == "Essay")

        let provider = BindStorageProvider(metadataStore: store)
        let reading = try #require(try await store.fetchSource(linkedFolderID: folder.id, relPath: "Reading.md"))
        let item = try #require(await provider.item(forSourceID: reading.id))
        let rename = try #require(pending.first)
        let result = try await provider.rewriteText(of: item) { LinkRewriter.edits(in: $0, applying: [rename]) { _, _, natural in natural } }
        guard case .written(let spans) = result else { Issue.record("not written"); return }
        #expect(spans.count == 1)
        #expect(try String(contentsOf: note, encoding: .utf8) == "[[Essay]]\n")

        let again = try await provider.rewriteText(of: item) { _ in [] }
        guard case .unchanged = again else { Issue.record("wrote nothing new"); return }
    }

    @Test func aRecordSurvivesARelaunchInTheDatabaseFile() async throws {
        let queue = try DatabaseQueue()
        try BindMigrations.migrator.migrate(queue)
        let id = UUID().uuidString
        try await queue.write { db in
            try db.execute(sql: """
                INSERT INTO source(id, storage, kind, name, ext, is_directory, state, created_at, updated_at)
                VALUES (?, 'managed', 'markdown', 'A', 'md', 0, 'present', '2026', '2026')
                """, arguments: [id])
            try db.execute(sql: "UPDATE source SET name = 'B' WHERE id = ?", arguments: [id])
            try db.execute(sql: "UPDATE source SET name = 'B', size = 3 WHERE id = ?", arguments: [id])
        }
        #expect(try await queue.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM rename_pending") } == 1)
        try await queue.write { try $0.execute(sql: "DELETE FROM source WHERE id = ?", arguments: [id]) }
        #expect(try await queue.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM rename_pending") } == 0)
    }
}
