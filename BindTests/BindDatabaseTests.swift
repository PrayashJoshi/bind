import Foundation
import GRDB
import SwiftData
import Testing
@testable import Bind

@Suite("Bind database (FS-6)")
struct BindDatabaseTests {
    @Test func migrationsApplyOnEmptyDatabase() async throws {
        let store = BindMetadataStore(inMemory: true)
        let tables = try await store.dbWriter.read { try String.fetchAll($0, sql: "SELECT name FROM sqlite_master WHERE type='table'") }
        for t in ["app_meta", "folder", "source", "linked_folder", "checkpoint"] { #expect(tables.contains(t)) }
    }

    @Test func uuidsStoredAsUppercaseText() async throws {
        let store = BindMetadataStore(inMemory: true)
        let doc = try await store.createDocument(BindDocumentRecord(name: "A"))
        let raw = try await store.dbWriter.read { try String.fetchOne($0, sql: "SELECT id FROM source") }
        #expect(raw == doc.id.uuidString)
        #expect(raw == raw?.uppercased())
    }

    @Test func deleteFolderRecursiveTrashesSubtree() async throws {
        let store = BindMetadataStore(inMemory: true)
        let root = try await store.createFolder(BindFolderRecord(name: "root"))
        let child = try await store.createFolder(BindFolderRecord(name: "child", parentFolderID: root.id))
        let grand = try await store.createFolder(BindFolderRecord(name: "grand", parentFolderID: child.id))
        let other = try await store.createFolder(BindFolderRecord(name: "other"))
        let d1 = try await store.createDocument(BindDocumentRecord(name: "d1", folderID: grand.id))
        let d2 = try await store.createDocument(BindDocumentRecord(name: "d2", folderID: other.id))

        try await store.deleteFolder(id: root.id, deleteContents: true)

        #expect(try await store.fetchAllFolders().map(\.id) == [BindFolderRecord.inboxID, other.id])
        #expect(try await store.fetchDocument(id: d1.id)?.inTrash == true)
        #expect(try await store.fetchDocument(id: d2.id)?.inTrash == false)
    }

    @Test func deleteFolderWithoutContentsReparents() async throws {
        let store = BindMetadataStore(inMemory: true)
        let root = try await store.createFolder(BindFolderRecord(name: "root"))
        let mid = try await store.createFolder(BindFolderRecord(name: "mid", parentFolderID: root.id))
        let leaf = try await store.createFolder(BindFolderRecord(name: "leaf", parentFolderID: mid.id))
        let doc = try await store.createDocument(BindDocumentRecord(name: "d", folderID: mid.id))

        try await store.deleteFolder(id: mid.id)

        #expect(try await store.fetchFolder(id: leaf.id)?.parentFolderID == root.id)
        #expect(try await store.fetchDocument(id: doc.id)?.folderID == root.id)
    }

    @Test func deleteDocumentCascadesCheckpoints() async throws {
        let store = BindMetadataStore(inMemory: true)
        let doc = try await store.createDocument(BindDocumentRecord(name: "d"))
        try await store.createCheckpoint(BindCheckpointRecord(documentID: doc.id))
        try await store.deleteDocument(id: doc.id)
        #expect(try await store.fetchCheckpoints(for: doc.id).isEmpty)
    }

    @MainActor
    @Test func storeNeverRunsOnMainThread() async throws {
        let store = BindMetadataStore(inMemory: true)
        _ = try await store.createDocument(BindDocumentRecord(name: "x"))
        #expect(try await store.fetchAllDocuments().count == 1)
    }

    @Test func legacyImportCopiesAllRowsAndIsIdempotent() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("bind-legacy-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let legacyURL = dir.appendingPathComponent("Metadata.sqlite")

        let folderID = UUID(), docID = UUID()
        do {
            let schema = LegacySwiftDataImporter.legacySchema
            let container = try ModelContainer(for: schema, configurations: ModelConfiguration(schema: schema, url: legacyURL))
            let ctx = ModelContext(container)
            let now = Date()
            ctx.insert(BindFolder(id: folderID, name: "F", parentFolderID: nil, rank: 1, isDefault: false, createdAt: now, updatedAt: now))
            ctx.insert(BindDocument(id: docID, name: "D", documentKindRaw: "pdf", createdAt: now, updatedAt: now, visitedAt: now, rank: 2, inTrash: true, filePath: nil, folderID: folderID))
            ctx.insert(BindCheckpoint(id: UUID(), documentID: docID, source: "user", createdAt: now, descriptionText: "cp"))
            ctx.insert(BindLinkedFolder(id: UUID(), name: "L", urlString: "file:///tmp/x", bookmarkData: Data([1, 2]), rank: 0, createdAt: now, updatedAt: now))
            try ctx.save()
        }

        let writer = try BindDatabase.inMemory()
        try await LegacySwiftDataImporter.importIfNeeded(from: legacyURL, into: writer)
        try await LegacySwiftDataImporter.importIfNeeded(from: legacyURL, into: writer)

        let counts = try await writer.read { db in
            try ["source", "folder", "checkpoint", "linked_folder"].map { try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM \($0)")! }
        }
        #expect(counts == [1, 2, 1, 1])   // folders: the Inbox plus the imported one
        let kind = try await writer.read { try String.fetchOne($0, sql: "SELECT kind FROM source WHERE id = ?", arguments: [docID.uuidString]) }
        #expect(kind == "pdf")
        #expect(!FileManager.default.fileExists(atPath: legacyURL.path))
        #expect(FileManager.default.fileExists(atPath: legacyURL.path + ".imported"))
    }
}
