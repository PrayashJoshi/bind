import Foundation
import GRDB

// Internal GRDB row types. Public API only ever sees the `*Record` value types.

/// Managed-document projection over the `source` table (`storage = 'managed' AND is_directory = 0`).
nonisolated struct DocumentRow: FetchableRecord, PersistableRecord {
    static let databaseTableName = "source"

    /// Column list matching `init(row:)`; `visited_at` is derived from `last_opened_at`.
    static let selection = """
        id, name, kind, ext, created_at, updated_at, COALESCE(last_opened_at, updated_at) AS visited_at,
        rank, state, folder_id
        """
    static let managedFilter = "storage = 'managed' AND is_directory = 0"

    var id: UUID
    var name: String
    var documentKind: String
    var ext: String?
    var createdAt: Date
    var updatedAt: Date
    var visitedAt: Date
    var rank: Int64
    var inTrash: Bool
    var folderId: UUID?

    // Hand-written decoding: avoids Codable key-conversion overhead on the hottest fetch path.
    init(row: Row) {
        id = row["id"]; name = row["name"]; documentKind = row["kind"]; ext = row["ext"]
        createdAt = row["created_at"]; updatedAt = row["updated_at"]; visitedAt = row["visited_at"]
        rank = row["rank"]; folderId = row["folder_id"]
        let state: String = row["state"]
        inTrash = state == SourceRecord.State.trashed.rawValue
    }

    init(_ r: BindDocumentRecord) {
        id = r.id; name = r.name; documentKind = r.documentKind.rawValue; ext = r.payloadExtension
        createdAt = r.createdAt; updatedAt = r.updatedAt; visitedAt = r.visitedAt
        rank = r.rank; inTrash = r.inTrash; folderId = r.folderID
    }

    /// Insert-only: `last_opened_at` is never written through this row (see `markOpened`).
    func encode(to container: inout PersistenceContainer) {
        container["id"] = id.uuidString
        container["storage"] = SourceRecord.Storage.managed.rawValue
        container["kind"] = documentKind
        container["is_directory"] = false
        container["name"] = name
        container["ext"] = ext
        container["folder_id"] = folderId?.uuidString
        container["state"] = (inTrash ? SourceRecord.State.trashed : .present).rawValue
        container["rank"] = rank
        container["created_at"] = createdAt
        container["updated_at"] = updatedAt
    }

    var record: BindDocumentRecord {
        BindDocumentRecord(
            id: id, name: name, documentKind: DocumentKind(rawValue: documentKind) ?? .markdown,
            createdAt: createdAt, updatedAt: updatedAt, visitedAt: visitedAt,
            rank: rank, inTrash: inTrash, filePath: nil, folderID: folderId, fileExtension: ext)
    }
}

nonisolated struct SourceRow: Codable, FetchableRecord, PersistableRecord {
    static let databaseTableName = "source"
    static let databaseColumnDecodingStrategy = DatabaseColumnDecodingStrategy.convertFromSnakeCase
    static let databaseColumnEncodingStrategy = DatabaseColumnEncodingStrategy.convertToSnakeCase
    static func databaseUUIDEncodingStrategy(for column: String) -> DatabaseUUIDEncodingStrategy { .uppercaseString }

    var id: UUID
    var storage: String
    var kind: String
    var isDirectory: Bool
    var name: String
    var ext: String?
    var folderId: UUID?
    var linkedFolderId: UUID?
    var relPath: String?
    var parentRelPath: String?
    var url: String?
    var fileId: Int64?
    var documentId: Int64?
    var size: Int64?
    var mtime: Date?
    var quickHash: String?
    var state: String
    var rank: Int64
    var createdAt: Date
    var updatedAt: Date
    var lastOpenedAt: Date?
    var origin: String
    var locked: Bool
    var generatedChatId: String?
    var adoptedAt: Date?

    /// Linked directories are stored with kind `folder`.
    static let directoryKind = "folder"

    // Hand-written decoding: reconcile loads tens of thousands of rows, so skip Codable key conversion.
    init(row: Row) {
        id = row["id"]; storage = row["storage"]; kind = row["kind"]; isDirectory = row["is_directory"]
        name = row["name"]; ext = row["ext"]; folderId = row["folder_id"]; linkedFolderId = row["linked_folder_id"]
        relPath = row["rel_path"]; parentRelPath = row["parent_rel_path"]; url = row["url"]
        fileId = row["file_id"]; documentId = row["document_id"]; size = row["size"]; mtime = row["mtime"]
        quickHash = row["quick_hash"]; state = row["state"]; rank = row["rank"]
        createdAt = row["created_at"]; updatedAt = row["updated_at"]; lastOpenedAt = row["last_opened_at"]
        origin = row["origin"]; locked = row["locked"]; generatedChatId = row["generated_chat_id"]; adoptedAt = row["adopted_at"]
    }

    init(_ r: SourceRecord) {
        id = r.id; storage = r.storage.rawValue
        kind = r.isDirectory ? Self.directoryKind : r.kind.rawValue
        isDirectory = r.isDirectory; name = r.name; ext = r.ext; folderId = r.folderID
        linkedFolderId = r.linkedFolderID; relPath = r.relPath; parentRelPath = r.parentRelPath
        url = r.url; fileId = r.fileID; documentId = r.documentID; size = r.size; mtime = r.mtime
        quickHash = r.quickHash; state = r.state.rawValue; rank = r.rank
        createdAt = r.createdAt; updatedAt = r.updatedAt; lastOpenedAt = r.lastOpenedAt
        origin = r.origin.rawValue; locked = r.locked; generatedChatId = r.generatedChatID; adoptedAt = r.adoptedAt
    }

    var record: SourceRecord {
        SourceRecord(
            id: id, storage: SourceRecord.Storage(rawValue: storage) ?? .managed,
            kind: isDirectory ? .plainText : (DocumentKind(rawValue: kind) ?? .plainText),
            isDirectory: isDirectory, name: name, ext: ext, folderID: folderId,
            linkedFolderID: linkedFolderId, relPath: relPath, parentRelPath: parentRelPath, url: url,
            fileID: fileId, documentID: documentId, size: size, mtime: mtime, quickHash: quickHash,
            state: SourceRecord.State(rawValue: state) ?? .present, rank: rank,
            createdAt: createdAt, updatedAt: updatedAt, lastOpenedAt: lastOpenedAt,
            origin: SourceRecord.Origin(rawValue: origin) ?? .user, locked: locked,
            generatedChatID: generatedChatId, adoptedAt: adoptedAt)
    }
}

nonisolated struct FolderRow: Codable, FetchableRecord, PersistableRecord {
    static let databaseTableName = "folder"
    static let databaseColumnDecodingStrategy = DatabaseColumnDecodingStrategy.convertFromSnakeCase
    static let databaseColumnEncodingStrategy = DatabaseColumnEncodingStrategy.convertToSnakeCase
    static func databaseUUIDEncodingStrategy(for column: String) -> DatabaseUUIDEncodingStrategy { .uppercaseString }

    var id: UUID
    var name: String
    var parentFolderId: UUID?
    var rank: Int64
    var isDefault: Bool
    var createdAt: Date
    var updatedAt: Date

    init(_ r: BindFolderRecord) {
        id = r.id; name = r.name; parentFolderId = r.parentFolderID; rank = r.rank
        isDefault = r.isDefault; createdAt = r.createdAt; updatedAt = r.updatedAt
    }

    var record: BindFolderRecord {
        BindFolderRecord(
            id: id, name: name, parentFolderID: parentFolderId, rank: rank,
            isDefault: isDefault, createdAt: createdAt, updatedAt: updatedAt)
    }
}

nonisolated struct LinkedFolderRow: Codable, FetchableRecord, PersistableRecord {
    static let databaseTableName = "linked_folder"
    static let databaseColumnDecodingStrategy = DatabaseColumnDecodingStrategy.convertFromSnakeCase
    static let databaseColumnEncodingStrategy = DatabaseColumnEncodingStrategy.convertToSnakeCase
    static func databaseUUIDEncodingStrategy(for column: String) -> DatabaseUUIDEncodingStrategy { .uppercaseString }

    var id: UUID
    var name: String
    var urlString: String?
    var bookmarkData: Data
    var rank: Int64
    var createdAt: Date
    var updatedAt: Date

    init(_ r: BindLinkedFolderRecord) {
        id = r.id; name = r.name; urlString = r.url?.absoluteString
        bookmarkData = r.bookmarkData; rank = r.rank; createdAt = r.createdAt; updatedAt = r.updatedAt
    }

    var record: BindLinkedFolderRecord {
        // Legacy rows may hold plain paths rather than URL strings.
        let url: URL? = urlString.flatMap { s in
            s.isEmpty ? nil : (s.contains("://") ? URL(string: s) : URL(fileURLWithPath: s))
        }
        return BindLinkedFolderRecord(
            id: id, name: name, url: url, bookmarkData: bookmarkData,
            rank: rank, createdAt: createdAt, updatedAt: updatedAt)
    }
}

nonisolated struct CheckpointRow: Codable, FetchableRecord, PersistableRecord {
    static let databaseTableName = "checkpoint"
    static let databaseColumnDecodingStrategy = DatabaseColumnDecodingStrategy.convertFromSnakeCase
    static let databaseColumnEncodingStrategy = DatabaseColumnEncodingStrategy.convertToSnakeCase
    static func databaseUUIDEncodingStrategy(for column: String) -> DatabaseUUIDEncodingStrategy { .uppercaseString }

    var id: UUID
    var sourceId: UUID
    var source: String
    var createdAt: Date
    var descriptionText: String?

    init(_ r: BindCheckpointRecord) {
        id = r.id; sourceId = r.documentID; source = r.source
        createdAt = r.createdAt; descriptionText = r.descriptionText
    }

    var record: BindCheckpointRecord {
        BindCheckpointRecord(
            id: id, documentID: sourceId, source: source,
            createdAt: createdAt, descriptionText: descriptionText)
    }
}
