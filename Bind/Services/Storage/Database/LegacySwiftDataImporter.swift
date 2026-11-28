import Foundation
import GRDB
import SwiftData
import os

// MARK: - Legacy SwiftData models
//
// Frozen copies of the pre-FS-6 `@Model` types, kept only so `Metadata.sqlite` can be read once.
// Class and property names must stay identical to the shipped schema. Nothing else may use them
// (tests build fixtures from them).

@Model
final class BindDocument {
    @Attribute(.unique) var id: UUID
    var name: String
    var documentKindRaw: String
    var createdAt: Date
    var updatedAt: Date
    var visitedAt: Date
    var rank: Int64
    var inTrash: Bool
    var filePath: String?
    var folderID: UUID?

    init(id: UUID, name: String, documentKindRaw: String, createdAt: Date, updatedAt: Date,
         visitedAt: Date, rank: Int64, inTrash: Bool, filePath: String?, folderID: UUID?) {
        self.id = id; self.name = name; self.documentKindRaw = documentKindRaw
        self.createdAt = createdAt; self.updatedAt = updatedAt; self.visitedAt = visitedAt
        self.rank = rank; self.inTrash = inTrash; self.filePath = filePath; self.folderID = folderID
    }
}

@Model
final class BindFolder {
    @Attribute(.unique) var id: UUID
    var name: String
    var parentFolderID: UUID?
    var rank: Int64
    var isDefault: Bool
    var createdAt: Date
    var updatedAt: Date

    init(id: UUID, name: String, parentFolderID: UUID?, rank: Int64, isDefault: Bool,
         createdAt: Date, updatedAt: Date) {
        self.id = id; self.name = name; self.parentFolderID = parentFolderID; self.rank = rank
        self.isDefault = isDefault; self.createdAt = createdAt; self.updatedAt = updatedAt
    }
}

@Model
final class BindLinkedFolder {
    @Attribute(.unique) var id: UUID
    var name: String
    var urlString: String?
    var bookmarkData: Data
    var rank: Int64
    var createdAt: Date
    var updatedAt: Date

    init(id: UUID, name: String, urlString: String?, bookmarkData: Data, rank: Int64,
         createdAt: Date, updatedAt: Date) {
        self.id = id; self.name = name; self.urlString = urlString; self.bookmarkData = bookmarkData
        self.rank = rank; self.createdAt = createdAt; self.updatedAt = updatedAt
    }
}

@Model
final class BindCheckpoint {
    @Attribute(.unique) var id: UUID
    var documentID: UUID
    var source: String
    var createdAt: Date
    var descriptionText: String?

    init(id: UUID, documentID: UUID, source: String, createdAt: Date, descriptionText: String?) {
        self.id = id; self.documentID = documentID; self.source = source
        self.createdAt = createdAt; self.descriptionText = descriptionText
    }
}

// MARK: - Importer

/// One-time copy of the old SwiftData `Metadata.sqlite` into the GRDB library database.
nonisolated enum LegacySwiftDataImporter {
    static let doneKey = "legacy_import_done"
    private static let logger = Logger(subsystem: "com.bind.app", category: "LegacyImport")

    static var legacySchema: Schema {
        Schema([BindDocument.self, BindFolder.self, BindLinkedFolder.self, BindCheckpoint.self])
    }

    /// Imports once. On failure the legacy file is left untouched and the import is retried next launch.
    static func importIfNeeded(from legacyURL: URL, into writer: any DatabaseWriter) async throws {
        let alreadyDone = try await writer.read {
            try String.fetchOne($0, sql: "SELECT value FROM app_meta WHERE key = ?", arguments: [doneKey]) != nil
        }
        guard !alreadyDone, FileManager.default.fileExists(atPath: legacyURL.path) else { return }

        let interval = BindSignposts.storage.beginInterval("import.legacy")
        defer { BindSignposts.storage.endInterval("import.legacy", interval) }

        let (docs, folders, linked, checkpoints) = try readLegacy(at: legacyURL)

        try await writer.write { db in
            for r in docs { try DocumentRow(r).insert(db, onConflict: .replace) }
            for r in folders { try FolderRow(r).insert(db, onConflict: .replace) }
            for r in linked { try LinkedFolderRow(r).insert(db, onConflict: .replace) }
            for r in checkpoints { try CheckpointRow(r).insert(db, onConflict: .replace) }
            try db.execute(
                sql: "INSERT OR REPLACE INTO app_meta(key, value) VALUES (?, ?)",
                arguments: [doneKey, Date().ISO8601Format()])
        }

        // Rename (never delete) so a rollback is possible.
        let fm = FileManager.default
        for suffix in ["", "-wal", "-shm"] {
            let src = URL(fileURLWithPath: legacyURL.path + suffix)
            let dst = URL(fileURLWithPath: legacyURL.path + suffix + ".imported")
            guard fm.fileExists(atPath: src.path) else { continue }
            try? fm.removeItem(at: dst)
            try? fm.moveItem(at: src, to: dst)
        }
        logger.info("Imported legacy library: \(docs.count) documents, \(folders.count) folders")
    }

    private static func readLegacy(at url: URL) throws
        -> ([BindDocumentRecord], [BindFolderRecord], [BindLinkedFolderRecord], [BindCheckpointRecord])
    {
        let config = ModelConfiguration(schema: legacySchema, url: url, allowsSave: false)
        let container = try ModelContainer(for: legacySchema, configurations: config)
        let context = ModelContext(container)

        let docs = try context.fetch(FetchDescriptor<BindDocument>()).map {
            BindDocumentRecord(
                id: $0.id, name: $0.name, documentKind: DocumentKind(rawValue: $0.documentKindRaw) ?? .markdown,
                createdAt: $0.createdAt, updatedAt: $0.updatedAt, visitedAt: $0.visitedAt,
                rank: $0.rank, inTrash: $0.inTrash, filePath: $0.filePath, folderID: $0.folderID)
        }
        let folders = try context.fetch(FetchDescriptor<BindFolder>()).map {
            BindFolderRecord(
                id: $0.id, name: $0.name, parentFolderID: $0.parentFolderID, rank: $0.rank,
                isDefault: $0.isDefault, createdAt: $0.createdAt, updatedAt: $0.updatedAt)
        }
        let linked = try context.fetch(FetchDescriptor<BindLinkedFolder>()).map { l -> BindLinkedFolderRecord in
            var row = LinkedFolderRow(BindLinkedFolderRecord(id: l.id, name: l.name))
            row.urlString = l.urlString; row.bookmarkData = l.bookmarkData; row.rank = l.rank
            row.createdAt = l.createdAt; row.updatedAt = l.updatedAt
            return row.record
        }
        let checkpoints = try context.fetch(FetchDescriptor<BindCheckpoint>()).map {
            BindCheckpointRecord(
                id: $0.id, documentID: $0.documentID, source: $0.source,
                createdAt: $0.createdAt, descriptionText: $0.descriptionText)
        }
        return (docs, folders, linked, checkpoints)
    }
}
