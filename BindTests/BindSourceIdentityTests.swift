import Foundation
import GRDB
import Testing
@testable import Bind

/// FS-7: every file has a permanent UUID that survives renames, moves, safe-saves and external tools.
@MainActor
struct BindSourceIdentityTests {
    struct Env {
        let store: BindMetadataStore
        let provider: BindStorageProvider
        let reconciler: SourceReconciler
        let folder: BindLinkedFolderRecord
        let root: URL
        let base: URL

        var location: ActiveStorageLocation { .linkedFolder(folder: folder, subpath: nil) }

        func put(_ rel: String, _ text: String = "hello") throws {
            let url = root.appendingPathComponent(rel)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try text.write(to: url, atomically: false, encoding: .utf8)
        }

        func move(_ from: String, _ to: String) throws {
            let dest = root.appendingPathComponent(to)
            try FileManager.default.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
            try FileManager.default.moveItem(at: root.appendingPathComponent(from), to: dest)
        }

        func source(_ rel: String) async throws -> SourceRecord? {
            try await store.fetchSource(linkedFolderID: folder.id, relPath: rel)
        }

        /// The hash is written by a detached task after `readContent` returns; poll briefly.
        func waitForQuickHash(_ id: UUID) async throws {
            for _ in 0..<200 {
                if try await store.fetchSource(id: id)?.quickHash != nil { return }
                try await Task.sleep(for: .milliseconds(10))
            }
            Issue.record("quick hash never written")
        }

        func sync() async throws { try await reconciler.fullReconcile(folder: folder) }

        func cleanup() { try? FileManager.default.removeItem(at: base) }
    }

    private func makeEnv() async throws -> Env {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("BindSourceTest-\(UUID().uuidString)", isDirectory: true)
        let root = base.appendingPathComponent("linked", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let store = BindMetadataStore(inMemory: true)
        let storage = BindContentStorage(baseDirectory: base.appendingPathComponent("support", isDirectory: true))
        let provider = BindStorageProvider(metadataStore: store, contentStorage: storage)
        let bookmark = try BindSecurityScopedBookmark.createBookmark(for: root)
        let folder = try await store.createLinkedFolder(BindLinkedFolderRecord(name: "linked", url: root, bookmarkData: bookmark))
        return Env(store: store, provider: provider, reconciler: SourceReconciler(store: store), folder: folder, root: root, base: base)
    }

    @Test func unreachableRootNeverMarksFilesMissing() async throws {
        let env = try await makeEnv(); defer { env.cleanup() }
        try env.put("a.md"); try env.put("sub/b.md")
        try await env.sync()
        #expect(try await env.source("a.md")?.state == .present)

        // Root gone: the scanner reports failure instead of "empty".
        let gone = env.base.appendingPathComponent("not-there", isDirectory: true)
        #expect(LinkedFolderScanner.scan(root: gone) == nil)
        #expect(LinkedFolderScanner.scanDirectory(root: gone, relDir: "") == nil)

        // Reconcile while the root is away: it throws (bookmark follows the moved folder) or does nothing.
        let moved = env.base.appendingPathComponent("moved-away", isDirectory: true)
        try FileManager.default.moveItem(at: env.root, to: moved)
        try FileManager.default.createDirectory(at: env.root, withIntermediateDirectories: true)
        try FileManager.default.removeItem(at: env.root)
        _ = try? await env.reconciler.fullReconcile(folder: env.folder)
        _ = try? await env.reconciler.verifyDirectory(folder: env.folder, relDir: "")
        try FileManager.default.moveItem(at: moved, to: env.root)
        #expect(try await env.source("a.md")?.state == .present)
        #expect(try await env.source("sub/b.md")?.state == .present)
    }

    @Test func genuinelyEmptyRootAndVanishedSubdirectoryMarkMissing() async throws {
        let env = try await makeEnv(); defer { env.cleanup() }
        try env.put("a.md"); try env.put("sub/b.md")
        try await env.sync()

        // A subdirectory that vanished under a healthy root is a real deletion.
        try FileManager.default.removeItem(at: env.root.appendingPathComponent("sub"))
        #expect(LinkedFolderScanner.scanDirectory(root: env.root, relDir: "sub")?.isEmpty == true)
        _ = try await env.reconciler.verifyDirectory(folder: env.folder, relDir: "sub")
        #expect(try await env.source("sub/b.md")?.state == .missing)

        // An empty root is valid and marks everything missing.
        try FileManager.default.removeItem(at: env.root.appendingPathComponent("a.md"))
        try await env.sync()
        #expect(try await env.source("a.md")?.state == .missing)
    }

    @Test func renameKeepsSourceID() async throws {
        let env = try await makeEnv(); defer { env.cleanup() }
        try env.put("a.md")
        let items = try await env.provider.listItems(in: env.location)
        let item = try #require(items.first)
        let id = try #require(item.sourceID)
        #expect(item.id == id.uuidString)

        let renamed = try await env.provider.renameItem(item, to: "b")
        #expect(renamed.sourceID == id)
        #expect(renamed.linkedRelativePath == "b.md")
        #expect(try await env.source("a.md") == nil)
        #expect(try await env.source("b.md")?.id == id)
    }

    @Test func externalRenameKeepsSourceID() async throws {
        let env = try await makeEnv(); defer { env.cleanup() }
        try env.put("a.md")
        try await env.sync()
        let id = try #require(try await env.source("a.md")?.id)

        try env.move("a.md", "renamed.md")
        // A watcher batch carries both halves of the rename.
        try await env.reconciler.apply(folder: env.folder, urls: [env.root.appendingPathComponent("a.md"), env.root.appendingPathComponent("renamed.md")])
        #expect(try await env.source("renamed.md")?.id == id)
        #expect(try await env.source("a.md") == nil)
    }

    @Test func moveAcrossSubfoldersKeepsSourceID() async throws {
        let env = try await makeEnv(); defer { env.cleanup() }
        try env.put("one/a.md"); try env.put("two/keep.md")
        try await env.sync()
        let id = try #require(try await env.source("one/a.md")?.id)

        try env.move("one/a.md", "two/a.md")
        try await env.sync()
        let moved = try #require(try await env.source("two/a.md"))
        #expect(moved.id == id)
        #expect(moved.parentRelPath == "two")
    }

    @Test func directoryMoveRewritesDescendantPaths() async throws {
        let env = try await makeEnv(); defer { env.cleanup() }
        try env.put("d/x.md"); try env.put("d/y/z.md")
        try await env.sync()
        let ids = try await ["d", "d/x.md", "d/y", "d/y/z.md"].asyncMap { try #require(try await env.source($0)?.id) }

        try env.move("d", "e")
        // Only the directory itself appears in the event batch; descendants must follow it.
        try await env.reconciler.apply(folder: env.folder, urls: [env.root.appendingPathComponent("d"), env.root.appendingPathComponent("e")])
        let after = try await ["e", "e/x.md", "e/y", "e/y/z.md"].asyncMap { try await env.source($0)?.id }
        #expect(after == ids)
        #expect(try await env.source("e/y/z.md")?.parentRelPath == "e/y")
        #expect(try await env.source("d/x.md") == nil)
    }

    @Test func atomicSafeSaveKeepsSourceID() async throws {
        let env = try await makeEnv(); defer { env.cleanup() }
        try env.put("note.md", "v1")
        try await env.sync()
        let id = try #require(try await env.source("note.md")?.id)

        try Data("version two".utf8).write(to: env.root.appendingPathComponent("note.md"), options: .atomic)
        try await env.sync()
        #expect(try await env.source("note.md")?.id == id)
        #expect(try await env.source("note.md")?.size == 11)
    }

    @Test func gitStyleDeleteRecreateSamePathKeepsSourceID() async throws {
        let env = try await makeEnv(); defer { env.cleanup() }
        try env.put("src.md", "before")
        try await env.sync()
        let id = try #require(try await env.source("src.md")?.id)

        try FileManager.default.removeItem(at: env.root.appendingPathComponent("src.md"))
        try env.put("src.md", "after checkout")
        try await env.sync()
        let row = try #require(try await env.source("src.md"))
        #expect(row.id == id)
        #expect(row.state == .present)
    }

    @Test func deleteThenRecreateWithSameContentElsewhereRelinksByHash() async throws {
        let env = try await makeEnv(); defer { env.cleanup() }
        let text = String(repeating: "same bytes ", count: 500)
        try env.put("orig.md", text)
        let item = try #require(try await env.provider.listItems(in: env.location).first)
        _ = try await env.provider.readContent(of: item) // opening schedules the quick hash (off the open path)
        let id = try #require(item.sourceID)
        try await env.waitForQuickHash(id)

        try FileManager.default.removeItem(at: env.root.appendingPathComponent("orig.md"))
        try env.put("elsewhere/copy.md", text) // new inode, same size and content
        try await env.sync()
        #expect(try await env.source("elsewhere/copy.md")?.id == id)
        #expect(try await env.source("orig.md") == nil)
    }

    @Test func openingResolvesTheBookmarkOnceAndDoesNotWaitForTheHash() async throws {
        let env = try await makeEnv(); defer { env.cleanup() }
        try env.put("a.md"); try env.put("b.md")
        let items = try await env.provider.listItems(in: env.location)
        for item in items + items { _ = try await env.provider.readContent(of: item) }
        #expect(await env.provider.bookmarkResolutions == 1)
        for item in items { try await env.waitForQuickHash(try #require(item.sourceID)) }   // eventually set
    }

    @Test func savingResolvesTheBookmarkOnceAndSkipsIdenticalContent() async throws {
        let env = try await makeEnv(); defer { env.cleanup() }
        try env.put("a.md", "one")
        let item = try #require(try await env.provider.listItems(in: env.location).first)
        let first = try await env.provider.writeContent(Data("two".utf8), to: item)
        let second = try await env.provider.writeContent(Data("two".utf8), to: item)
        #expect(first.wasModified && !second.wasModified)
        #expect(try String(contentsOf: env.root.appendingPathComponent("a.md"), encoding: .utf8) == "two")
        #expect(await env.provider.bookmarkResolutions == 1)
    }

    @Test func savingAfterTheRootMovedFollowsTheBookmarkAndLeavesNoGhostFolder() async throws {
        let env = try await makeEnv(); defer { env.cleanup() }
        try env.put("sub/a.md", "one")
        try await env.sync()
        let source = try #require(try await env.source("sub/a.md"))
        let item = try #require(await env.provider.item(forSourceID: source.id))     // caches the resolved root
        let moved = env.base.appendingPathComponent("moved-away", isDirectory: true)
        try FileManager.default.moveItem(at: env.root, to: moved)

        _ = try await env.provider.writeContent(Data("two".utf8), to: item)
        #expect(try String(contentsOf: moved.appendingPathComponent("sub/a.md"), encoding: .utf8) == "two")
        #expect(!FileManager.default.fileExists(atPath: env.root.path))
    }

    @Test func managedRowsCarrySizeAndMtimeSoTheIndexCanSeeASave() async throws {
        let env = try await makeEnv(); defer { env.cleanup() }
        let item = try await env.provider.createDocument(name: "Note", kind: .markdown, initialContent: Data("one".utf8), in: .rootLibrary)
        let id = try #require(item.sourceID)
        let created = try #require(try await env.store.fetchSource(id: id))
        #expect(created.size == 3 && created.mtime != nil)

        _ = try await env.provider.writeContent(Data("three".utf8), to: item)
        let saved = try #require(try await env.store.fetchSource(id: id))
        #expect(saved.size == 5)
        #expect(IndexingService.fingerprint(saved, url: nil) != IndexingService.fingerprint(created, url: nil))
    }

    @Test func deletedFileBecomesMissingNotDeleted() async throws {
        let env = try await makeEnv(); defer { env.cleanup() }
        try env.put("gone.md")
        try await env.sync()
        let id = try #require(try await env.source("gone.md")?.id)

        try FileManager.default.removeItem(at: env.root.appendingPathComponent("gone.md"))
        try await env.sync()
        let row = try #require(try await env.store.fetchSource(id: id))
        #expect(row.state == .missing)
        #expect(try await env.store.fetchSources(linkedFolderID: env.folder.id, parentRelPath: "").isEmpty)
    }

    @Test func ignoredDirectoriesAreNotIndexed() async throws {
        let env = try await makeEnv(); defer { env.cleanup() }
        try env.put("node_modules/pkg/index.js"); try env.put(".git/config"); try env.put("build/out.txt")
        try env.put("DerivedData/x"); try env.put(".hidden.md"); try env.put("real/doc.md")
        try await env.sync()
        let paths = Set(try await env.store.fetchAllSources(linkedFolderID: env.folder.id).compactMap(\.relPath))
        #expect(paths == ["real", "real/doc.md"])
    }

    @Test func noChangeReconcileWritesNothing() async throws {
        let env = try await makeEnv(); defer { env.cleanup() }
        try env.put("a.md"); try env.put("sub/b.md")
        try await env.sync()
        let before = try await env.store.fetchAllSources(linkedFolderID: env.folder.id)
        try await env.sync()
        let after = try await env.store.fetchAllSources(linkedFolderID: env.folder.id)
        #expect(Set(before) == Set(after))
    }

    @Test func listItemsLinkedReadsFromDatabase() async throws {
        let env = try await makeEnv(); defer { env.cleanup() }
        try env.put("stays.md")
        _ = try await env.provider.listItems(in: env.location)

        try FileManager.default.removeItem(at: env.root.appendingPathComponent("stays.md"))
        let items = try await env.provider.listItems(in: env.location) // no reconcile in between
        #expect(items.map(\.name) == ["stays"])
    }

    @Test func recentsIncludesLinkedFilesOrderedByLastOpened() async throws {
        let env = try await makeEnv(); defer { env.cleanup() }
        let managed = try await env.provider.createDocument(name: "Managed", kind: .markdown, initialContent: Data(), in: .rootLibrary)
        try env.put("linked.md")
        let linked = try #require(try await env.provider.listItems(in: env.location).first)

        try await env.store.markOpened(sourceID: try #require(linked.sourceID))
        try await Task.sleep(for: .milliseconds(5))
        try await env.store.markOpened(sourceID: try #require(managed.sourceID))
        var recents = try await env.provider.recentItems()
        #expect(recents.map(\.name) == ["Managed", "linked"])
        #expect(recents.last?.isLinked == true)
        #expect(recents.last?.fileURL?.lastPathComponent == "linked.md")

        try await Task.sleep(for: .milliseconds(5))
        try await env.store.markOpened(sourceID: try #require(linked.sourceID))
        recents = try await env.provider.recentItems()
        #expect(recents.map(\.name) == ["linked", "Managed"])
    }

    @Test func openingLinkedItemTwiceSelectsExistingTab() async throws {
        let env = try await makeEnv(); defer { env.cleanup() }
        try env.put("a.md")
        let item = try #require(try await env.provider.listItems(in: env.location).first)
        let layout = LayoutState()
        let before = layout.tabs.count
        let first = layout.openTab(for: item)
        let second = layout.openTab(for: item)
        #expect(first.id == item.sourceID)
        #expect(second.id == first.id)
        #expect(layout.tabs.count == before + 1)
    }

    @Test func importCopiesFilesIntoManagedLibrary() async throws {
        let env = try await makeEnv(); defer { env.cleanup() }
        let src = env.base.appendingPathComponent("incoming.pdf")
        try Data("%PDF-fake".utf8).write(to: src)

        let items = try await env.provider.importFiles([src], into: .rootLibrary)
        let item = try #require(items.first)
        #expect(item.kind == .pdf)
        #expect(item.name == "incoming")
        #expect(item.fileURL?.pathExtension == "pdf")
        #expect(FileManager.default.fileExists(atPath: try #require(item.fileURL).path))
        #expect(FileManager.default.fileExists(atPath: src.path)) // originals are never moved
        #expect(try await env.provider.readContent(of: item) == Data("%PDF-fake".utf8))
    }

    @Test func importIntoLinkedFolderCopiesOnDisk() async throws {
        let env = try await makeEnv(); defer { env.cleanup() }
        let src = env.base.appendingPathComponent("paper.md")
        try Data("# hi".utf8).write(to: src)

        let first = try await env.provider.importFiles([src], into: env.location)
        let second = try await env.provider.importFiles([src], into: env.location)
        #expect(FileManager.default.fileExists(atPath: env.root.appendingPathComponent("paper.md").path))
        #expect(FileManager.default.fileExists(atPath: env.root.appendingPathComponent("paper 2.md").path))
        #expect(first.first?.sourceID != nil)
        #expect(first.first?.sourceID != second.first?.sourceID)
        #expect(try await env.source("paper 2.md") != nil)
    }

    @Test func importedImagesKeepTheirExtensionAndKind() async throws {
        let env = try await makeEnv(); defer { env.cleanup() }
        let src = env.base.appendingPathComponent("shot.png")
        try Data([0x89, 0x50, 0x4E, 0x47]).write(to: src)

        let managed = try #require(try await env.provider.importFiles([src], into: .rootLibrary).first)
        #expect(managed.kind == .image)
        #expect(managed.fileURL?.pathExtension == "png")
    }

    @Test func linkedImportCreatesMissingFolder() async throws {
        let env = try await makeEnv(); defer { env.cleanup() }
        let src = env.base.appendingPathComponent("shot.png")
        try Data([0x89, 0x50, 0x4E, 0x47]).write(to: src)

        let into = ActiveStorageLocation.linkedFolder(folder: env.folder, subpath: "notes/attachments")
        let item = try #require(try await env.provider.importFiles([src], into: into).first)
        #expect(FileManager.default.fileExists(atPath: env.root.appendingPathComponent("notes/attachments/shot.png").path))
        #expect(item.kind == .image)
        #expect(try await env.source("notes/attachments/shot.png")?.kind == .image)
    }

    @Test func reconcilerMovesPngFromOtherToImage() async throws {
        let env = try await makeEnv(); defer { env.cleanup() }
        let url = env.root.appendingPathComponent("pic.png")
        try Data([0x89, 0x50, 0x4E, 0x47]).write(to: url)
        try await env.sync()
        let id = try #require(try await env.source("pic.png")).id
        // A row classified before images existed.
        try await env.store.dbWriter.write { db in
            try db.execute(sql: "UPDATE source SET kind = 'other' WHERE id = ?", arguments: [id.uuidString])
        }
        try await env.sync()
        #expect(try await env.source("pic.png")?.kind == .image)
    }

    @Test func managedPayloadRenamedToRealExtensionIdempotent() async throws {
        let store = BindMetadataStore(inMemory: true)
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("BindPayloadTest-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let md = try await store.createDocument(BindDocumentRecord(name: "n", documentKind: .markdown, fileExtension: "md"))
        let both = try await store.createDocument(BindDocumentRecord(name: "b", documentKind: .pdf, fileExtension: "pdf"))
        let generic = try await store.createDocument(BindDocumentRecord(name: "g", documentKind: .artifact, fileExtension: "binddoc"))
        func file(_ id: UUID, _ ext: String) -> URL { dir.appendingPathComponent("\(id.uuidString).\(ext)") }
        try Data("md".utf8).write(to: file(md.id, "binddoc"))
        try Data("old".utf8).write(to: file(both.id, "binddoc"))
        try Data("keep".utf8).write(to: file(both.id, "pdf"))
        try Data("g".utf8).write(to: file(generic.id, "binddoc"))

        try await ManagedPayloadMigration.runIfNeeded(store: store, filesDirectory: dir)
        try await ManagedPayloadMigration.runIfNeeded(store: store, filesDirectory: dir)

        #expect(FileManager.default.fileExists(atPath: file(md.id, "md").path))
        #expect(!FileManager.default.fileExists(atPath: file(md.id, "binddoc").path))
        #expect(try Data(contentsOf: file(both.id, "pdf")) == Data("keep".utf8)) // never overwritten
        #expect(FileManager.default.fileExists(atPath: file(generic.id, "binddoc").path))
    }

    @Test func v2MigrationConvertsDocumentsAndCheckpoints() async throws {
        let queue = try DatabaseQueue()
        let docID = UUID().uuidString, trashedID = UUID().uuidString, cpID = UUID().uuidString
        try BindMigrations.migrator.migrate(queue, upTo: "v1_library")
        try await queue.write { db in
            for (id, kind, trash) in [(docID, "markdown", 0), (trashedID, "pdf", 1)] {
                try db.execute(sql: """
                    INSERT INTO document (id, name, document_kind, created_at, updated_at, visited_at, rank, in_trash, folder_id)
                    VALUES (?, 'n', ?, '2026-01-01 00:00:00.000', '2026-01-02 00:00:00.000', '2026-01-03 00:00:00.000', 3, ?, NULL)
                    """, arguments: [id, kind, trash])
            }
            try db.execute(sql: "INSERT INTO checkpoint (id, document_id, source, created_at) VALUES (?, ?, 'user', '2026-01-01 00:00:00.000')", arguments: [cpID, docID])
        }
        try BindMigrations.migrator.migrate(queue)

        try await queue.read { db in
            let rows = try Row.fetchAll(db, sql: "SELECT id, storage, kind, ext, state, rank, last_opened_at FROM source ORDER BY kind")
            #expect(rows.count == 2)
            let md = try #require(rows.first { $0["id"] == docID })
            #expect(md["storage"] == "managed" && md["ext"] == "md" && md["state"] == "present" && md["rank"] == 3)
            #expect(md["last_opened_at"] == nil as String?)
            let pdf = try #require(rows.first { $0["id"] == trashedID })
            #expect(pdf["state"] == "trashed" && pdf["ext"] == "pdf")
            #expect(try String.fetchOne(db, sql: "SELECT source_id FROM checkpoint WHERE id = ?", arguments: [cpID]) == docID)
            #expect(try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM sqlite_master WHERE name = 'document'") == 0)
        }
    }
}

private extension Sequence {
    func asyncMap<T>(_ transform: (Element) async throws -> T) async rethrows -> [T] {
        var out: [T] = []
        for e in self { out.append(try await transform(e)) }
        return out
    }
}
