import Foundation
import GRDB
import Testing
@testable import Bind

@Suite("Provenance and locks (1.5)")
struct BindProvenanceTests {
    private struct Env {
        let store: BindMetadataStore
        let reconciler: SourceReconciler
        let folder: BindLinkedFolderRecord
        let root: URL
        func note(_ name: String, _ text: String = "# Note\n") async throws -> SourceRecord {
            try text.write(to: root.appendingPathComponent(name), atomically: false, encoding: .utf8)
            try await reconciler.fullReconcile(folder: folder)
            return try #require(try await store.fetchSource(linkedFolderID: folder.id, relPath: name))
        }
        func cleanup() { try? FileManager.default.removeItem(at: root) }
    }

    private func makeEnv() async throws -> Env {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("BindProvenance-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let store = BindMetadataStore(inMemory: true)
        let bookmark = try BindSecurityScopedBookmark.createBookmark(for: root)
        let folder = try await store.createLinkedFolder(BindLinkedFolderRecord(name: "linked", url: root, bookmarkData: bookmark))
        return Env(store: store, reconciler: SourceReconciler(store: store), folder: folder, root: root)
    }

    @Test func migrationAddsProvenanceToAV4Database() async throws {
        let queue = try DatabaseQueue()
        try BindMigrations.migrator.migrate(queue, upTo: "v4_reading_position")
        let id = UUID().uuidString
        try await queue.write { db in
            try db.execute(sql: """
                INSERT INTO source (id, storage, kind, is_directory, name, state, rank, created_at, updated_at)
                VALUES (?, 'managed', 'markdown', 0, 'Old', 'present', 0, '2026-01-01 00:00:00.000', '2026-01-01 00:00:00.000')
                """, arguments: [id])
        }
        try BindMigrations.migrator.migrate(queue)
        try await queue.read { db in
            let row = try #require(try Row.fetchOne(db, sql: "SELECT origin, locked, generated_chat_id, adopted_at FROM source WHERE id = ?", arguments: [id]))
            #expect(row["origin"] == "user" && row["locked"] == 0)
            #expect(row["generated_chat_id"] == nil as String? && row["adopted_at"] == nil as String?)
        }
    }

    @Test func sourcesStartAsTheUsersAndUnlocked() async throws {
        let env = try await makeEnv(); defer { env.cleanup() }
        let note = try await env.note("a.md")
        #expect(note.origin == .user && !note.locked && note.generatedChatID == nil && note.adoptedAt == nil)
    }

    @Test func lockingYourOwnDocumentKeepsItYours() async throws {
        let env = try await makeEnv(); defer { env.cleanup() }
        let note = try await env.note("a.md")
        #expect(try await env.store.setLocked(true, sourceID: note.id)?.locked == true)
        let unlocked = try #require(try await env.store.setLocked(false, sourceID: note.id))
        #expect(!unlocked.locked && unlocked.origin == .user && unlocked.adoptedAt == nil)
    }

    @Test func unlockingAnAgentDocumentAdoptsItForGood() async throws {
        let env = try await makeEnv(); defer { env.cleanup() }
        let note = try await env.note("a.md")
        try await env.store.markAgentGenerated(sourceID: note.id, chatID: "chat-1")
        let generated = try #require(try await env.store.fetchSource(id: note.id))
        #expect(generated.origin == .agent && generated.locked && generated.generatedChatID == "chat-1")

        let adopted = try #require(try await env.store.setLocked(false, sourceID: note.id))
        #expect(!adopted.locked && adopted.origin == .adopted && adopted.adoptedAt != nil)
        // Locking it again doesn't make it the agent's again, and unlocking doesn't move the adoption date.
        let again = try #require(try await env.store.setLocked(true, sourceID: note.id))
        #expect(again.locked && again.origin == .adopted)
        let stamp = adopted.adoptedAt
        #expect(try await env.store.setLocked(false, sourceID: note.id)?.adoptedAt == stamp)
    }

    @Test func aRescanKeepsTheLockAndTheOrigin() async throws {
        let env = try await makeEnv(); defer { env.cleanup() }
        let note = try await env.note("a.md")
        try await env.store.markAgentGenerated(sourceID: note.id)
        // The file changes on disk and is reconciled twice, as a watcher would.
        try "# Changed on disk\n".write(to: env.root.appendingPathComponent("a.md"), atomically: false, encoding: .utf8)
        try await env.reconciler.fullReconcile(folder: env.folder)
        try await env.reconciler.apply(folder: env.folder, urls: [env.root.appendingPathComponent("a.md")])
        let after = try #require(try await env.store.fetchSource(id: note.id))
        #expect(after.locked && after.origin == .agent)
    }

    @Test @MainActor func aLockedSessionRefusesEditsAndRestores() async throws {
        let session = DocumentSession(sourceID: UUID(), kind: .markdown)
        session.startEphemeral(text: "# Fixed\n")
        session.setLocked(true)
        session.edit("# Changed\n")
        #expect(session.text == "# Fixed\n" && !session.isDirty)
        await #expect(throws: BindStorageError.self) { try await session.replaceText("# Restored\n") }
        #expect(session.text == "# Fixed\n")

        session.setLocked(false)
        session.edit("# Changed\n")
        #expect(session.text == "# Changed\n")
    }

    @Test @MainActor func aLockedNoteIsNotRenamedFromItsHeading() async throws {
        let env = try await makeEnv(); defer { env.cleanup() }
        let note = try await env.note("old.md", "# New Title\n")
        let storage = BindContentStorage(baseDirectory: env.root.appendingPathComponent("support", isDirectory: true))
        let provider = BindStorageProvider(metadataStore: env.store, contentStorage: storage)
        // Locked: asked to follow its heading as a new note would, it keeps its name.
        let kept = await LayoutState.renameFromHeading(sourceID: note.id, text: "# New Title\n", isNew: true, locked: true, provider: provider)
        #expect(kept?.renamed == false && kept?.item.name == "old")
        let moved = await LayoutState.renameFromHeading(sourceID: note.id, text: "# New Title\n", isNew: true, locked: false, provider: provider)
        #expect(moved?.renamed == true && moved?.item.name == "New Title")
    }
}
