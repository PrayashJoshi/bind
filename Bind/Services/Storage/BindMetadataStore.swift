import Foundation
import GRDB
import os

// MARK: - Bind Metadata Store

/// Library metadata (documents, folders, linked folders, checkpoints) in one SQLite database via GRDB.
///
/// Not an actor: `DatabasePool` is thread-safe and WAL lets reads proceed during writes. Every
/// database closure runs off the main thread. No GRDB types appear in the public API.
nonisolated public final class BindMetadataStore: Sendable {
    public static let shared = BindMetadataStore(runLegacyImport: true)

    private static let logger = Logger(subsystem: "com.bind.app", category: "BindMetadataStore")

    let dbWriter: any DatabaseWriter

    /// Set when the on-disk database could not be opened and an in-memory fallback is in use.
    public let openError: (any Error)?

    /// One-time legacy SwiftData import (only for `shared`); every operation waits for it.
    private let legacyImport: Task<Void, Never>?

    /// - Parameters:
    ///   - inMemory: State lives purely in memory (unit tests).
    ///   - customDirectory: Directory for `Bind.sqlite`. Defaults to `BindStoragePaths.libraryDatabaseFile`.
    public convenience init(inMemory: Bool = false, customDirectory: URL? = nil) {
        self.init(inMemory: inMemory, customDirectory: customDirectory, runLegacyImport: false)
    }

    private init(inMemory: Bool = false, customDirectory: URL? = nil, runLegacyImport: Bool) {
        var writer: (any DatabaseWriter)?
        var failure: (any Error)?
        do {
            if inMemory {
                writer = try BindDatabase.inMemory()
            } else {
                let url = customDirectory?.appendingPathComponent("Bind.sqlite") ?? BindStoragePaths.libraryDatabaseFile
                writer = try BindDatabase.open(at: url)
            }
        } catch {
            Self.logger.fault("Failed to open library database: \(error.localizedDescription, privacy: .public)")
            failure = error
        }
        // Fallback keeps the app alive with an empty, visibly-errored library.
        let resolved = writer ?? ((try? BindDatabase.inMemory()) ?? Self.unreachableFallback())
        self.dbWriter = resolved
        self.openError = failure

        if runLegacyImport, failure == nil {
            let legacyURL = BindStoragePaths.metadataDatabaseFile
            let filesDirectory = BindStoragePaths.filesDirectory
            self.legacyImport = Task.detached(priority: .utility) {
                do {
                    try await LegacySwiftDataImporter.importIfNeeded(from: legacyURL, into: resolved)
                } catch {
                    Self.logger.fault("Legacy import failed: \(error.localizedDescription, privacy: .public)")
                }
                // Runs after the import so imported documents are renamed too. The store is a thin
                // wrapper over `resolved`, so a second instance sharing the writer is safe.
                do {
                    try await ManagedPayloadMigration.runIfNeeded(
                        store: BindMetadataStore(writer: resolved), filesDirectory: filesDirectory)
                } catch {
                    Self.logger.error("Payload migration failed: \(error.localizedDescription, privacy: .public)")
                }
            }
        } else {
            self.legacyImport = nil
        }
    }

    /// Wraps an existing writer (no legacy import); used by startup migrations.
    private init(writer: any DatabaseWriter) {
        self.dbWriter = writer
        self.openError = nil
        self.legacyImport = nil
    }

    private static func unreachableFallback() -> any DatabaseWriter {
        // An empty in-memory queue cannot realistically fail to open; keep the app alive regardless.
        // swiftlint:disable:next force_try
        try! DatabaseQueue()
    }

    // MARK: - Database access

    func read<T: Sendable>(_ body: @escaping @Sendable (Database) throws -> T) async throws -> T {
        await legacyImport?.value
        return try await dbWriter.read { db in
            dispatchPrecondition(condition: .notOnQueue(.main))
            return try body(db)
        }
    }

    func write<T: Sendable>(_ body: @escaping @Sendable (Database) throws -> T) async throws -> T {
        await legacyImport?.value
        let interval = BindSignposts.storage.beginInterval("db.write")
        defer { BindSignposts.storage.endInterval("db.write", interval) }
        return try await dbWriter.write { db in
            dispatchPrecondition(condition: .notOnQueue(.main))
            return try body(db)
        }
    }

    // MARK: - Document Operations (projection over managed, non-directory `source` rows)

    private static func documentSQL(_ tail: String) -> String {
        "SELECT \(DocumentRow.selection) FROM source WHERE \(DocumentRow.managedFilter) AND \(tail)"
    }

    /// Creates and persists a new document metadata record.
    @discardableResult
    public func createDocument(_ record: BindDocumentRecord) async throws -> BindDocumentRecord {
        try await write { db in
            let row = DocumentRow(record)
            try row.insert(db)
            // Return the stored form (dates round-trip at millisecond precision).
            return try DocumentRow.fetchOne(db, sql: Self.documentSQL("id = ?"), arguments: [row.id.uuidString])?.record ?? record
        }
    }

    /// Fetches a document by unique ID.
    public func fetchDocument(id: UUID) async throws -> BindDocumentRecord? {
        try await read { db in
            try DocumentRow.fetchOne(db, sql: Self.documentSQL("id = ?"), arguments: [id.uuidString])?.record
        }
    }

    /// Fetches all documents within a given folder (or root when `folderID == nil`), ordered by rank.
    public func fetchDocuments(in folderID: UUID?, includeTrash: Bool = false) async throws -> [BindDocumentRecord] {
        let interval = BindSignposts.storage.beginInterval("db.fetchFolderContents")
        defer { BindSignposts.storage.endInterval("db.fetchFolderContents", interval) }
        return try await read { db in
            try DocumentRow
                .fetchAll(
                    db,
                    sql: Self.documentSQL("folder_id IS ? AND \(includeTrash ? "1" : "state != 'trashed'") ORDER BY rank, rowid"),
                    arguments: [folderID?.uuidString])
                .map(\.record)
        }
    }

    /// Fetches all documents across the library, newest updated first.
    public func fetchAllDocuments(includeTrash: Bool = false) async throws -> [BindDocumentRecord] {
        let interval = BindSignposts.storage.beginInterval("db.fetchAllDocuments")
        defer { BindSignposts.storage.endInterval("db.fetchAllDocuments", interval) }
        return try await read { db in
            try DocumentRow
                .fetchAll(db, sql: Self.documentSQL("\(includeTrash ? "1" : "state != 'trashed'") ORDER BY updated_at DESC, rowid"))
                .map(\.record)
        }
    }

    /// Fetches all soft-deleted (trashed) documents, newest updated first.
    public func fetchTrashedDocuments() async throws -> [BindDocumentRecord] {
        try await read { db in
            try DocumentRow
                .fetchAll(db, sql: Self.documentSQL("state = 'trashed' ORDER BY updated_at DESC, rowid"))
                .map(\.record)
        }
    }

    /// Updates existing document metadata (no-op when the document does not exist).
    public func updateDocument(_ record: BindDocumentRecord) async throws {
        try await write { db in
            let state = record.inTrash ? SourceRecord.State.trashed : .present
            try db.execute(
                sql: """
                    UPDATE source SET name = ?, kind = ?, ext = COALESCE(?, ext), folder_id = ?, state = ?,
                                      rank = ?, updated_at = ?
                    WHERE id = ? AND storage = 'managed'
                    """,
                arguments: [
                    record.name, record.documentKind.rawValue, record.fileExtension,
                    record.folderID?.uuidString, state.rawValue, record.rank, record.updatedAt,
                    record.id.uuidString,
                ])
        }
    }

    /// Moves a document into or out of the trash.
    public func setTrashStatus(for documentID: UUID, inTrash: Bool) async throws {
        try await write { db in
            try db.execute(
                sql: "UPDATE source SET state = ?, updated_at = ? WHERE id = ? AND storage = 'managed'",
                arguments: [(inTrash ? SourceRecord.State.trashed : .present).rawValue, Date(), documentID.uuidString])
        }
    }

    /// Touches a document to update its `updatedAt` timestamp to now.
    /// Records a managed save. A nil `size` or `mtime` clears the old value, so the index stats the file instead of trusting it.
    public func touchDocument(id: UUID, size: Int64? = nil, mtime: Date? = nil) async throws {
        try await write { db in
            try db.execute(sql: "UPDATE source SET updated_at = ?, size = ?, mtime = ? WHERE id = ?",
                           arguments: [Date(), size, mtime, id.uuidString])
        }
    }

    /// Permanently deletes document metadata record and associated checkpoints. Its marks go by cascade, and the
    /// pictures of its crops with them.
    public func deleteDocument(id: UUID, mediaDirectory: URL = BindStoragePaths.mediaDirectory) async throws {
        let crops = (try? await cropAssetIDs(sourceID: id)) ?? []
        try await write { db in
            try db.execute(sql: "DELETE FROM checkpoint WHERE source_id = ?", arguments: [id.uuidString])
            try db.execute(sql: "DELETE FROM source WHERE id = ? AND storage = 'managed'", arguments: [id.uuidString])
        }
        CropImage.remove(crops, in: mediaDirectory)
    }

    // MARK: - Folder Operations

    /// Creates and persists an internal folder.
    @discardableResult
    public func createFolder(_ record: BindFolderRecord) async throws -> BindFolderRecord {
        try await write { db in
            let row = FolderRow(record)
            try row.insert(db)
            // Return the stored form (dates round-trip at millisecond precision).
            return try FolderRow.fetchOne(db, key: row.id)?.record ?? record
        }
    }

    /// Fetches a folder by unique ID.
    public func fetchFolder(id: UUID) async throws -> BindFolderRecord? {
        try await read { db in try FolderRow.fetchOne(db, key: id)?.record }
    }

    /// Fetches subfolders of a given parent folder (or root folders when `parentFolderID == nil`).
    public func fetchFolders(parentFolderID: UUID?) async throws -> [BindFolderRecord] {
        try await read { db in
            try FolderRow
                .filter(sql: "parent_folder_id IS ?", arguments: [parentFolderID?.uuidString])
                .order(sql: "rank, rowid")
                .fetchAll(db)
                .map(\.record)
        }
    }

    /// Fetches all folders in the library sorted by rank.
    public func fetchAllFolders() async throws -> [BindFolderRecord] {
        try await read { db in try FolderRow.order(sql: "rank, rowid").fetchAll(db).map(\.record) }
    }

    /// Updates existing folder metadata (no-op when the folder does not exist).
    public func updateFolder(_ record: BindFolderRecord) async throws {
        try await write { db in
            let row = FolderRow(record)
            guard let current = try FolderRow.fetchOne(db, key: row.id) else { return }
            if row.id == BindFolderRecord.inboxID,
               row.name != current.name || row.parentFolderId != current.parentFolderId {
                throw BindStorageError.invalidOperation("The Inbox cannot be renamed or moved.")
            }
            try row.update(db)
        }
    }

    /// Deletes a folder and safely handles nested contents.
    ///
    /// - Parameters:
    ///   - id: Unique folder identifier.
    ///   - deleteContents: When `true`, trashes all descendant documents across subfolders and removes the
    ///     whole subtree. When `false`, re-parents child documents and subfolders to the folder's parent.
    public func deleteFolder(id: UUID, deleteContents: Bool = false) async throws {
        try await write { db in
            guard let folder = try FolderRow.fetchOne(db, key: id) else { return }
            let protectedInbox = try Self.subtreeContainsInbox(db, root: id)
            if protectedInbox { throw BindStorageError.invalidOperation("The Inbox cannot be deleted.") }
            let now = Date()
            if deleteContents {
                let subtree = """
                    WITH RECURSIVE sub(id) AS (
                        SELECT id FROM folder WHERE id = ?1
                        UNION
                        SELECT f.id FROM folder f JOIN sub ON f.parent_folder_id = sub.id
                    )
                    """
                try db.execute(
                    sql: subtree + " UPDATE source SET state = 'trashed', updated_at = ?2 WHERE storage = 'managed' AND folder_id IN (SELECT id FROM sub)",
                    arguments: [id.uuidString, now])
                try db.execute(
                    sql: subtree + " DELETE FROM folder WHERE id IN (SELECT id FROM sub)",
                    arguments: [id.uuidString])
            } else {
                let parent = folder.parentFolderId?.uuidString
                try db.execute(
                    sql: "UPDATE source SET folder_id = ?, updated_at = ? WHERE storage = 'managed' AND folder_id = ?",
                    arguments: [parent, now, id.uuidString])
                try db.execute(
                    sql: "UPDATE folder SET parent_folder_id = ?, updated_at = ? WHERE parent_folder_id = ?",
                    arguments: [parent, now, id.uuidString])
                try db.execute(sql: "DELETE FROM folder WHERE id = ?", arguments: [id.uuidString])
            }
        }
    }

    /// True when `root` is the Inbox or an ancestor of it, so deleting it with contents would remove the Inbox.
    private static func subtreeContainsInbox(_ db: Database, root: UUID) throws -> Bool {
        if root == BindFolderRecord.inboxID { return true }
        return try Bool.fetchOne(db, sql: """
            WITH RECURSIVE sub(id) AS (
                SELECT id FROM folder WHERE id = ?1
                UNION
                SELECT f.id FROM folder f JOIN sub ON f.parent_folder_id = sub.id
            )
            SELECT EXISTS(SELECT 1 FROM sub WHERE id = ?2)
            """, arguments: [root.uuidString, BindFolderRecord.inboxID.uuidString]) ?? false
    }

    // MARK: - Linked Folder Operations

    /// Creates and persists an external linked folder record.
    @discardableResult
    public func createLinkedFolder(_ record: BindLinkedFolderRecord) async throws -> BindLinkedFolderRecord {
        try await write { db in
            let row = LinkedFolderRow(record)
            // Linking the same folder twice would index every file twice.
            if let existing = try LinkedFolderRow.filter(sql: "url_string = ?", arguments: [row.urlString]).fetchOne(db) {
                return existing.record
            }
            try row.insert(db)
            return try LinkedFolderRow.fetchOne(db, key: row.id)?.record ?? record
        }
    }

    /// Fetches all linked folder records sorted by rank.
    public func fetchLinkedFolders() async throws -> [BindLinkedFolderRecord] {
        try await read { db in try LinkedFolderRow.order(sql: "rank, rowid").fetchAll(db).map(\.record) }
    }

    /// Fetches a linked folder record by ID.
    public func fetchLinkedFolder(id: UUID) async throws -> BindLinkedFolderRecord? {
        try await read { db in try LinkedFolderRow.fetchOne(db, key: id)?.record }
    }

    /// Updates an external linked folder record (e.g. refreshed bookmark data).
    public func updateLinkedFolder(_ record: BindLinkedFolderRecord) async throws {
        try await write { db in
            let row = LinkedFolderRow(record)
            if try LinkedFolderRow.exists(db, key: row.id) { try row.update(db) }
        }
    }

    /// Re-resolves a linked folder's bookmark (it follows Finder renames/moves) and persists the new location.
    /// The display name always follows the folder on disk (Bind never renames linked folders).
    public func refreshLinkedFolderLocation(id: UUID) async throws -> BindLinkedFolderRecord? {
        guard var folder = try await fetchLinkedFolder(id: id) else { return nil }
        let resolved = try BindSecurityScopedBookmark.resolveBookmark(from: folder.bookmarkData)
        let moved = folder.url?.standardizedFileURL.path != resolved.url.standardizedFileURL.path
        let diskName = resolved.url.lastPathComponent
        guard moved || resolved.isStale || folder.name != diskName else { return folder }
        folder.name = diskName
        folder.url = resolved.url
        folder.bookmarkData = try BindSecurityScopedBookmark.createBookmark(for: resolved.url)
        try await updateLinkedFolder(folder)
        Self.logger.info("Refreshed linked folder location for \(folder.name, privacy: .public): \(resolved.url.path, privacy: .public)")
        return folder
    }

    /// Deletes a linked folder entry.
    public func deleteLinkedFolder(id: UUID) async throws {
        try await write { db in _ = try LinkedFolderRow.deleteOne(db, key: id) }
    }

    // MARK: - Checkpoint Operations

    /// Creates and persists a checkpoint metadata entry.
    @discardableResult
    public func createCheckpoint(_ record: BindCheckpointRecord) async throws -> BindCheckpointRecord {
        try await write { db in
            let row = CheckpointRow(record)
            try row.insert(db)
            // Return the stored form (dates round-trip at millisecond precision).
            return try CheckpointRow.fetchOne(db, key: row.id)?.record ?? record
        }
    }

    /// Fetches all checkpoints for a specific document, sorted newest first.
    public func fetchCheckpoints(for documentID: UUID) async throws -> [BindCheckpointRecord] {
        try await read { db in
            try CheckpointRow
                .filter(sql: "source_id = ?", arguments: [documentID.uuidString])
                .order(sql: "created_at DESC, rowid DESC")
                .fetchAll(db)
                .map(\.record)
        }
    }

    /// Fetches the newest checkpoint for a document.
    public func fetchLatestCheckpoint(for documentID: UUID) async throws -> BindCheckpointRecord? {
        try await fetchCheckpoints(for: documentID).first
    }

    /// Deletes a specific checkpoint.
    public func deleteCheckpoint(id: UUID) async throws {
        try await write { db in _ = try CheckpointRow.deleteOne(db, key: id) }
    }

    /// Deletes all checkpoints associated with a document.
    public func deleteCheckpoints(for documentID: UUID) async throws {
        try await write { db in
            try db.execute(sql: "DELETE FROM checkpoint WHERE source_id = ?", arguments: [documentID.uuidString])
        }
    }

    // MARK: - App metadata

    func meta(_ key: String) async throws -> String? {
        try await read { db in try String.fetchOne(db, sql: "SELECT value FROM app_meta WHERE key = ?", arguments: [key]) }
    }

    func setMeta(_ key: String, _ value: String) async throws {
        try await write { db in
            try db.execute(sql: "INSERT OR REPLACE INTO app_meta(key, value) VALUES (?, ?)", arguments: [key, value])
        }
    }

    // MARK: - Source Operations

    /// Fetches any source (managed, linked file or linked directory) by its permanent ID.
    public func fetchSource(id: UUID) async throws -> SourceRecord? {
        try await read { db in try SourceRow.fetchOne(db, key: id)?.record }
    }

    /// Present children of one directory of a linked folder (`parentRelPath == ""` for the root).
    public func fetchSources(linkedFolderID: UUID, parentRelPath: String) async throws -> [SourceRecord] {
        let interval = BindSignposts.storage.beginInterval("db.fetchFolderContents")
        defer { BindSignposts.storage.endInterval("db.fetchFolderContents", interval) }
        return try await read { db in
            try SourceRow
                .filter(sql: "linked_folder_id = ? AND parent_rel_path = ? AND state = 'present'",
                        arguments: [linkedFolderID.uuidString, parentRelPath])
                .fetchAll(db)
                .map(\.record)
        }
    }

    /// Every source row of a linked folder in any state (reconciliation input).
    public func fetchAllSources(linkedFolderID: UUID) async throws -> [SourceRecord] {
        try await read { db in
            try SourceRow.filter(sql: "linked_folder_id = ?", arguments: [linkedFolderID.uuidString])
                .fetchAll(db).map(\.record)
        }
    }

    /// Rows an event-driven reconcile needs: those at `relPaths`, any already `missing` (relink candidates),
    /// and rows sharing a `file_id`/`document_id` with a path that just appeared.
    public func fetchReconcileCandidates(
        linkedFolderID: UUID, relPaths: [String], fileIDs: [Int64], documentIDs: [Int64]
    ) async throws -> [SourceRecord] {
        try await read { db in
            var found: [UUID: SourceRecord] = [:]
            let folder = linkedFolderID.uuidString
            func collect(_ clause: String, _ values: [any DatabaseValueConvertible]) throws {
                for chunk in stride(from: 0, to: max(values.count, 1), by: 500) {
                    let slice = Array(values[min(chunk, values.count)..<min(chunk + 500, values.count)])
                    let marks = slice.map { _ in "?" }.joined(separator: ",")
                    let sql = "linked_folder_id = ? AND " + clause.replacingOccurrences(of: "%@", with: marks)
                    let args = StatementArguments([folder] as [any DatabaseValueConvertible] + slice) ?? StatementArguments()
                    for row in try SourceRow.filter(sql: sql, arguments: args).fetchAll(db) { found[row.id] = row.record }
                    if values.isEmpty { break }
                }
            }
            try collect("rel_path IN (%@)", relPaths)
            try collect("file_id IN (%@)", fileIDs.map { $0 as any DatabaseValueConvertible })
            try collect("document_id IN (%@)", documentIDs.map { $0 as any DatabaseValueConvertible })
            for row in try SourceRow.filter(sql: "linked_folder_id = ? AND state = 'missing'", arguments: [folder]).fetchAll(db) {
                found[row.id] = row.record
            }
            return Array(found.values)
        }
    }

    /// Looks up a linked source by its path.
    public func fetchSource(linkedFolderID: UUID, relPath: String) async throws -> SourceRecord? {
        try await read { db in
            try SourceRow
                .filter(sql: "linked_folder_id = ? AND rel_path = ?", arguments: [linkedFolderID.uuidString, relPath])
                .fetchOne(db)?.record
        }
    }

    /// Applies one reconcile chunk in a single transaction. Directory rewrites run first so the
    /// descendant rows are already at their new paths when row updates are written.
    public func apply(_ changes: SourceChangeSet) async throws {
        guard !changes.isEmpty else { return }
        try await write { db in
            for r in changes.dirRewrites {
                let oldLen = r.old.unicodeScalars.count
                try db.execute(
                    sql: """
                        UPDATE source SET rel_path = ?1 || substr(rel_path, ?2)
                        WHERE linked_folder_id = ?3 AND rel_path LIKE ?4 ESCAPE '\\'
                        """,
                    arguments: [r.new, oldLen + 1, r.linkedFolderID.uuidString, Self.likeEscape(r.old) + "/%"])
                try db.execute(
                    sql: """
                        UPDATE source SET parent_rel_path = ?1 || substr(parent_rel_path, ?2)
                        WHERE linked_folder_id = ?3 AND (parent_rel_path = ?5 OR parent_rel_path LIKE ?4 ESCAPE '\\')
                        """,
                    arguments: [r.new, oldLen + 1, r.linkedFolderID.uuidString, Self.likeEscape(r.old) + "/%", r.old])
            }
            let update = try db.cachedStatement(sql: """
                UPDATE source SET kind = ?, is_directory = ?, name = ?, ext = ?, rel_path = ?, parent_rel_path = ?,
                                  file_id = ?, document_id = ?, size = ?, mtime = ?, quick_hash = ?, state = ?,
                                  updated_at = ?
                WHERE id = ?
                """)
            for r in changes.updates {
                let row = SourceRow(r)
                try update.execute(arguments: [
                    row.kind, row.isDirectory, row.name, row.ext, row.relPath, row.parentRelPath,
                    row.fileId, row.documentId, row.size, row.mtime, row.quickHash, row.state,
                    row.updatedAt, row.id.uuidString,
                ])
            }
            for r in changes.inserts { try SourceRow(r).insert(db) }
        }
    }

    private static func likeEscape(_ s: String) -> String {
        s.replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "%", with: "\\%")
            .replacingOccurrences(of: "_", with: "\\_")
    }

    /// Stores the lazily computed quick hash of a source.
    public func setQuickHash(_ hash: String, for sourceID: UUID) async throws {
        try await write { db in
            try db.execute(sql: "UPDATE source SET quick_hash = ? WHERE id = ?", arguments: [hash, sourceID.uuidString])
        }
    }

    /// Stores a file's size and mtime on a row that lacks them. Never overwrites, so a save that lands first wins.
    public func fillFileStamp(size: Int64?, mtime: Date?, for sourceID: UUID) async throws {
        try await write { db in
            try db.execute(sql: "UPDATE source SET size = ?, mtime = ? WHERE id = ? AND (size IS NULL OR mtime IS NULL)",
                           arguments: [size, mtime, sourceID.uuidString])
        }
    }

    /// Records that a source was opened (drives Recents).
    public func markOpened(sourceID: UUID) async throws {
        try await write { db in
            try db.execute(sql: "UPDATE source SET last_opened_at = ? WHERE id = ?", arguments: [Date(), sourceID.uuidString])
        }
    }

    /// Locks or unlocks a source. Unlocking an `agent` source adopts it, once and for good: it becomes `adopted`.
    /// Returns the stored record, or nil when the source doesn't exist.
    @discardableResult
    public func setLocked(_ locked: Bool, sourceID: UUID) async throws -> SourceRecord? {
        try await write { db in
            try db.execute(sql: """
                UPDATE source SET locked = ?1,
                       origin = CASE WHEN ?1 = 0 AND origin = 'agent' THEN 'adopted' ELSE origin END,
                       adopted_at = CASE WHEN ?1 = 0 AND origin = 'agent' THEN ?2 ELSE adopted_at END
                WHERE id = ?3
                """, arguments: [locked, Date(), sourceID.uuidString])
            return try SourceRow.fetchOne(db, key: sourceID)?.record
        }
    }

    /// Marks a source as written by the agent, which also locks it. Nothing creates these yet (agent writing is
    /// branch 5.4); tests use this to stand one up.
    func markAgentGenerated(sourceID: UUID, chatID: String? = nil) async throws {
        try await write { db in
            try db.execute(sql: "UPDATE source SET origin = 'agent', locked = 1, generated_chat_id = ?, adopted_at = NULL WHERE id = ?",
                           arguments: [chatID, sourceID.uuidString])
        }
    }

    /// Remembers where the reader was in a source. Ephemeral sources (no `source` row) are skipped.
    public func saveReadingPosition(_ position: ReadingPosition, sourceID: UUID) async throws {
        let json = String(decoding: try JSONEncoder().encode(position), as: UTF8.self)
        try await write { db in
            try db.execute(sql: """
                INSERT OR REPLACE INTO reading_position (source_id, position_json, updated_at)
                SELECT ?, ?, ? WHERE EXISTS (SELECT 1 FROM source WHERE id = ?)
                """, arguments: [sourceID.uuidString, json, Date(), sourceID.uuidString])
        }
    }

    public func readingPosition(sourceID: UUID) async throws -> ReadingPosition? {
        let json: String? = try await read { db in
            try String.fetchOne(db, sql: "SELECT position_json FROM reading_position WHERE source_id = ?", arguments: [sourceID.uuidString])
        }
        return try json.map { try JSONDecoder().decode(ReadingPosition.self, from: Data($0.utf8)) }
    }

    /// Every non-directory source in any state (managed and linked): input for the search index catch-up.
    public func fetchIndexableSources() async throws -> [SourceRecord] {
        try await read { db in
            try SourceRow.filter(sql: "is_directory = 0 AND storage != 'web'").fetchAll(db).map(\.record)
        }
    }

    /// Every present file (not directory) by name: input for the link name index. Reads only the columns it needs.
    func fetchNamedSources() async throws -> [NamedSource] {
        try await read { db in
            let folderPaths = try Self.folderPaths(db)
            return try Row.fetchAll(db, sql: """
                SELECT id, storage, kind, name, ext, folder_id, linked_folder_id, parent_rel_path, last_opened_at, locked
                FROM source WHERE state = 'present' AND is_directory = 0 AND storage != 'web'
                """).map { row in
                let linked: String? = row["linked_folder_id"]
                let managed = (row["storage"] as String) == "managed"
                return NamedSource(
                    id: row["id"], name: row["name"], ext: row["ext"],
                    kind: DocumentKind(rawValue: row["kind"]) ?? .plainText,
                    folderKey: managed ? (row["folder_id"] as String? ?? "") : "\(linked ?? "")/\(row["parent_rel_path"] as String? ?? "")",
                    rootKey: managed ? "managed" : (linked ?? ""),
                    lastOpenedAt: row["last_opened_at"],
                    path: managed ? (row["folder_id"] as String?).flatMap { folderPaths[$0] } ?? "" : row["parent_rel_path"] as String? ?? "",
                    isLocked: row["locked"])
            }
        }
    }

    /// The most recently opened sources, newest first.
    func fetchRecentlyOpened(limit: Int) async throws -> [(id: UUID, at: Date)] {
        try await read { db in
            try Row.fetchAll(db, sql: """
                SELECT id, last_opened_at FROM source
                WHERE last_opened_at IS NOT NULL AND state = 'present' AND is_directory = 0 AND storage != 'web'
                ORDER BY last_opened_at DESC LIMIT ?
                """, arguments: [limit]).map { (id: $0["id"], at: $0["last_opened_at"]) }
        }
    }

    // MARK: Renames waiting for link repair

    /// Oldest first.
    func fetchPendingRenames() async throws -> [PendingRenameRecord] {
        try await read { db in
            try Row.fetchAll(db, sql: "SELECT * FROM rename_pending ORDER BY created_at, source_id").compactMap { row in
                guard let id = UUID(uuidString: row["source_id"]) else { return nil }
                return PendingRenameRecord(sourceID: id, oldName: row["old_name"], oldExt: row["old_ext"], newName: row["new_name"],
                                           newExt: row["new_ext"], isDeferred: row["is_deferred"])
            }
        }
    }

    func deletePendingRenames(_ ids: [UUID]) async throws {
        try await write { db in
            for id in ids { try db.execute(sql: "DELETE FROM rename_pending WHERE source_id = ?", arguments: [id.uuidString]) }
        }
    }

    /// "Not now": kept, and never offered again by itself.
    func deferPendingRenames(_ ids: [UUID]) async throws {
        try await write { db in
            for id in ids { try db.execute(sql: "UPDATE rename_pending SET is_deferred = 1 WHERE source_id = ?", arguments: [id.uuidString]) }
        }
    }

    func pendingRenameChanges() -> AsyncStream<Void> { changes(tracking: Table("rename_pending")) }

    /// Every present image across managed and linked storage, newest first: Gallery's contents.
    func fetchImages() async throws -> [SourceRecord] {
        try await read { db in
            try SourceRow.filter(sql: "kind = 'image' AND state = 'present' AND is_directory = 0")
                .order(sql: "created_at DESC, rowid").fetchAll(db).map(\.record)
        }
    }

    /// Each managed folder's names from the library root. Folder rows hold only ids, so this is rebuilt per read.
    private static func folderPaths(_ db: Database) throws -> [String: String] {
        var parents: [String: (name: String, parent: String?)] = [:]
        for row in try Row.fetchAll(db, sql: "SELECT id, name, parent_folder_id FROM folder") {
            parents[row["id"]] = (row["name"], row["parent_folder_id"])
        }
        var paths: [String: String] = [:]
        for id in parents.keys {
            var names: [String] = []
            var cursor: String? = id
            while let current = cursor, let folder = parents[current], names.count < 64 {
                names.append(folder.name)
                cursor = folder.parent
            }
            paths[id] = names.reversed().joined(separator: "/")
        }
        return paths
    }

    /// Most recently opened files across managed and linked storage.
    public func fetchRecents(limit: Int = 100) async throws -> [SourceRecord] {
        try await read { db in
            try SourceRow
                .filter(sql: "last_opened_at IS NOT NULL AND state = 'present' AND is_directory = 0")
                .order(sql: "last_opened_at DESC, rowid")
                .limit(limit)
                .fetchAll(db)
                .map(\.record)
        }
    }

    /// Emits (debounced to 100 ms) whenever library tables change. Consumers reload their state.
    /// What a list of files is built from: what exists, where it is, and what was opened lately. An autosave writes only
    /// `size`, `mtime` and `updated_at`, so typing never rebuilds a list. A page that shows those follows `LibraryEventHub` too.
    public func libraryChanges() -> AsyncStream<Void> {
        changes(tracking: Table("source").select(Column("name"), Column("ext"), Column("kind"), Column("is_directory"), Column("state"),
                                                 Column("folder_id"), Column("linked_folder_id"), Column("rel_path"), Column("parent_rel_path"),
                                                 Column("rank"), Column("last_opened_at"), Column("locked"), Column("origin")))
    }

    /// The changes the link name index reads, and folder renames. Autosaves and opening a file aren't among them.
    func linkIndexChanges() -> AsyncStream<Void> {
        changes(tracking: Table("source").select(Column("name"), Column("ext"), Column("kind"), Column("state"), Column("folder_id"),
                                                 Column("linked_folder_id"), Column("parent_rel_path"), Column("locked")))
    }

    /// Opening a file: all that recency needs, without reading every name again.
    func openedChanges() -> AsyncStream<Void> {
        changes(tracking: Table("source").select(Column("last_opened_at")))
    }

    /// Sources appearing, going or changing kind, for the index's catch-up. Edits reach the index as `LibraryEvent`s.
    public func indexableChanges() -> AsyncStream<Void> {
        changes(tracking: Table("source").select(Column("state"), Column("kind")))
    }

    private func changes(tracking source: some DatabaseRegionConvertible) -> AsyncStream<Void> {
        let observation = DatabaseRegionObservation(tracking: source, Table("folder"), Table("linked_folder"))
        let writer = dbWriter
        return AsyncStream(bufferingPolicy: .bufferingNewest(1)) { continuation in
            let pending = OSAllocatedUnfairLock<Task<Void, Never>?>(initialState: nil)
            let cancellable = observation.start(
                in: writer,
                onError: { _ in continuation.finish() },
                onChange: { _ in
                    pending.withLock { task in
                        task?.cancel()
                        task = Task {
                            try? await Task.sleep(for: .milliseconds(100))
                            if !Task.isCancelled { continuation.yield() }
                        }
                    }
                })
            continuation.onTermination = { _ in
                cancellable.cancel()
                pending.withLock { $0?.cancel() }
            }
        }
    }

    // MARK: - AI Knowledge Base Overview

    /// Generates a structured summary of the entire library metadata for AI context awareness.
    public func exportKnowledgeCatalog() async throws -> LibraryCatalogSnapshot {
        LibraryCatalogSnapshot(
            documents: try await fetchAllDocuments(includeTrash: false),
            folders: try await fetchAllFolders(),
            linkedFolders: try await fetchLinkedFolders()
        )
    }
}

// MARK: - Library Catalog Snapshot

/// High-level overview of the library structure for AI tools and context providers.
nonisolated public struct LibraryCatalogSnapshot: Sendable, Codable {
    public let documents: [BindDocumentRecord]
    public let folders: [BindFolderRecord]
    public let linkedFolders: [BindLinkedFolderRecord]

    public var totalDocumentCount: Int {
        documents.count
    }

    public var totalFolderCount: Int {
        folders.count + linkedFolders.count
    }

    /// Formats the catalog as concise XML for AI system prompt or workspace context injection.
    public func toXMLString() -> String {
        var xml = "<bind_library total_documents=\"\(totalDocumentCount)\" total_folders=\"\(totalFolderCount)\">\n"

        for folder in folders {
            let childDocs = documents.filter { $0.folderID == folder.id }
            let escapedName = LLMContextProvider.xmlEscape(folder.name)
            let parentAttr: String
            if let parentID = folder.parentFolderID {
                parentAttr = " parent_id=\"\(parentID.uuidString)\""
            } else {
                parentAttr = ""
            }
            xml += "  <folder id=\"\(folder.id.uuidString)\" name=\"\(escapedName)\"\(parentAttr) documents=\"\(childDocs.count)\">\n"
            for doc in childDocs {
                let docName = LLMContextProvider.xmlEscape(doc.name)
                xml += "    <document id=\"\(doc.id.uuidString)\" name=\"\(docName)\" kind=\"\(doc.documentKind.rawValue)\" updated=\"\(doc.updatedAt.ISO8601Format())\" />\n"
            }
            xml += "  </folder>\n"
        }

        let rootDocs = documents.filter { $0.folderID == nil }
        if !rootDocs.isEmpty {
            xml += "  <unfiled_documents count=\"\(rootDocs.count)\">\n"
            for doc in rootDocs {
                let docName = LLMContextProvider.xmlEscape(doc.name)
                xml += "    <document id=\"\(doc.id.uuidString)\" name=\"\(docName)\" kind=\"\(doc.documentKind.rawValue)\" updated=\"\(doc.updatedAt.ISO8601Format())\" />\n"
            }
            xml += "  </unfiled_documents>\n"
        }

        for linked in linkedFolders {
            let linkedName = LLMContextProvider.xmlEscape(linked.name)
            let linkedPath = LLMContextProvider.xmlEscape(linked.url?.path ?? "")
            xml += "  <linked_folder id=\"\(linked.id.uuidString)\" name=\"\(linkedName)\" path=\"\(linkedPath)\" />\n"
        }

        xml += "</bind_library>"
        return xml
    }
}

// MARK: - Source Change Set

/// One transaction's worth of reconcile output, expressed in records.
nonisolated public struct SourceChangeSet: Sendable {
    public struct DirRewrite: Sendable {
        public var linkedFolderID: UUID
        public var old: String
        public var new: String
        public init(linkedFolderID: UUID, old: String, new: String) {
            self.linkedFolderID = linkedFolderID; self.old = old; self.new = new
        }
    }

    public var inserts: [SourceRecord] = []
    /// Existing rows whose locator/evidence fields (and state) should be rewritten.
    public var updates: [SourceRecord] = []
    public var dirRewrites: [DirRewrite] = []

    public init(inserts: [SourceRecord] = [], updates: [SourceRecord] = [], dirRewrites: [DirRewrite] = []) {
        self.inserts = inserts; self.updates = updates; self.dirRewrites = dirRewrites
    }

    public var isEmpty: Bool { inserts.isEmpty && updates.isEmpty && dirRewrites.isEmpty }
    public var count: Int { inserts.count + updates.count + dirRewrites.count }
}
