import Foundation
import GRDB
import os

/// `Index.sqlite`: derived, rebuildable passage index (FTS5). Separate from `Bind.sqlite`; never ATTACHed.
/// Recognized text lives beside it in `OCR.sqlite`, which `reset()` leaves alone: OCR is slow to redo.
nonisolated final class IndexDatabase: Sendable {
    private let path: URL?
    private let current: OSAllocatedUnfairLock<any DatabaseWriter>
    /// `OCR.sqlite`: one row per recognized PDF page. See `IndexDatabase+PageText.swift`.
    let ocr: any DatabaseWriter
    private let linkListeners = OSAllocatedUnfairLock<[UUID: AsyncStream<Void>.Continuation]>(initialState: [:])
    private let pageTextListeners = OSAllocatedUnfairLock<[UUID: AsyncStream<UUID>.Continuation]>(initialState: [:])

    /// On-disk when `path` is given, in memory otherwise (tests).
    init(path: URL? = nil) throws {
        self.path = path
        current = OSAllocatedUnfairLock(initialState: try Self.open(path))
        ocr = try Self.openOCR(path?.deletingLastPathComponent().appendingPathComponent("OCR.sqlite"))
    }

    /// Emits a source id after its readable text, failing pages or recognition run changed.
    func pageTextChanges() -> AsyncStream<UUID> {
        let token = UUID()
        return AsyncStream(bufferingPolicy: .unbounded) { continuation in
            pageTextListeners.withLock { $0[token] = continuation }
            continuation.onTermination = { [pageTextListeners] _ in pageTextListeners.withLock { _ = $0.removeValue(forKey: token) } }
        }
    }

    /// Call after the transaction commits.
    func pageTextDidChange(_ sourceID: UUID) {
        for listener in pageTextListeners.withLock({ Array($0.values) }) { listener.yield(sourceID) }
    }

    var writer: any DatabaseWriter { current.withLock { $0 } }

    /// Emits after a note's links were replaced or removed. Ends when the consumer stops iterating.
    func linkChanges() -> AsyncStream<Void> {
        let token = UUID()
        return AsyncStream(bufferingPolicy: .bufferingNewest(1)) { continuation in
            linkListeners.withLock { $0[token] = continuation }
            continuation.onTermination = { [linkListeners] _ in linkListeners.withLock { _ = $0.removeValue(forKey: token) } }
        }
    }

    /// A finished source's fingerprint and its first passages, up to `characters`. Nil before it has text.
    func digestInput(sourceID: UUID, characters: Int) async throws -> (fingerprint: String, text: String)? {
        try await writer.read { db in
            guard let fingerprint = try String.fetchOne(
                db, sql: "SELECT fingerprint FROM index_state WHERE source_id = ? AND status != 'failed'", arguments: [sourceID.uuidString]
            ) else { return nil }
            var text = ""
            let passages = try String.fetchCursor(db, sql: "SELECT text FROM passage WHERE source_id = ? ORDER BY ordinal", arguments: [sourceID.uuidString])
            while text.count < characters, let passage = try passages.next() { text += passage + "\n\n" }
            return text.isEmpty ? nil : (fingerprint, String(text.prefix(characters)))
        }
    }

    /// Call after the transaction commits.
    func linksDidChange() {
        for listener in linkListeners.withLock({ Array($0.values) }) { listener.yield() }
    }

    /// Deletes `Index.sqlite` with its `-wal`/`-shm` and creates it again, empty. The index is derived data.
    func reset() throws {
        try current.withLock { writer in
            try? (writer as? DatabasePool)?.close()
            if let path {
                for suffix in ["", "-wal", "-shm"] {
                    try? FileManager.default.removeItem(atPath: path.path + suffix)
                }
            }
            writer = try Self.open(path)
        }
    }

    private static func open(_ path: URL?) throws -> any DatabaseWriter {
        var config = Configuration()
        config.prepareDatabase { db in try db.execute(sql: "PRAGMA synchronous = NORMAL") }
        let writer: any DatabaseWriter
        if let path {
            try FileManager.default.createDirectory(at: path.deletingLastPathComponent(), withIntermediateDirectories: true)
            writer = try DatabasePool(path: path.path, configuration: config)
        } else {
            writer = try DatabaseQueue(configuration: config)
        }
        try migrator.migrate(writer)
        return writer
    }

    static var migrator: DatabaseMigrator {
        var m = DatabaseMigrator()
        m.registerMigration("v1_index") { db in
            try db.execute(sql: """
            CREATE TABLE passage (
              id INTEGER PRIMARY KEY,
              source_id TEXT NOT NULL,
              ordinal INTEGER NOT NULL,
              page_index INTEGER,
              heading TEXT,
              start INTEGER NOT NULL,
              "end" INTEGER NOT NULL,
              origin TEXT NOT NULL DEFAULT 'text' CHECK (origin IN ('text','ocr')),
              text TEXT NOT NULL
            );
            CREATE INDEX passage_source ON passage(source_id, ordinal);
            CREATE VIRTUAL TABLE passage_fts USING fts5(
              text, heading,
              content='passage', content_rowid='id',
              tokenize='porter unicode61 remove_diacritics 2'
            );
            CREATE VIRTUAL TABLE code_fts USING fts5(
              text,
              content='passage', content_rowid='id',
              tokenize='trigram'
            );
            CREATE TABLE index_state (
              source_id TEXT PRIMARY KEY NOT NULL,
              fingerprint TEXT NOT NULL,
              extractor_version INTEGER NOT NULL,
              status TEXT NOT NULL CHECK (status IN ('done','failed','partial')),
              error TEXT,
              passage_count INTEGER NOT NULL DEFAULT 0,
              updated_at TEXT NOT NULL
            );
            """)
        }
        // Pages still waiting for OCR ("3,7,12") so a partial source resumes OCR instead of re-extracting text.
        m.registerMigration("v2_ocr_pending") { db in
            try db.execute(sql: "ALTER TABLE index_state ADD COLUMN ocr_pending TEXT")
        }
        // The link graph: derived from `[[…]]` in notes. Resolved at read time through the name index, so a rename can't leave stale rows.
        m.registerMigration("v3_links") { db in
            try db.execute(sql: """
            CREATE TABLE link (
              source_id TEXT NOT NULL,
              start INTEGER NOT NULL,
              "end" INTEGER NOT NULL,
              target TEXT NOT NULL,
              target_key TEXT NOT NULL,
              heading TEXT,
              page INTEGER,
              is_embed INTEGER NOT NULL DEFAULT 0
            );
            CREATE INDEX link_source ON link(source_id);
            CREATE INDEX link_target ON link(target_key);
            """)
        }
        // One readable text per PDF page: the page's own text layer, or the OCR text once it has run. `quality` is
        // the single-letter share (null when unjudged); `failing` pages still wait for OCR. Passages are cut from `text`.
        m.registerMigration("v4_page_text") { db in
            try db.execute(sql: """
            CREATE TABLE page_text (
              source_id TEXT NOT NULL,
              page_index INTEGER NOT NULL,
              label TEXT,
              origin TEXT NOT NULL CHECK (origin IN ('layer','ocr')),
              quality REAL,
              failing INTEGER NOT NULL DEFAULT 0,
              text TEXT NOT NULL,
              PRIMARY KEY (source_id, page_index)
            );
            CREATE INDEX page_text_state ON page_text(source_id, origin, failing);
            """)
        }
        // A PDF's own outline, flattened in reading order with each entry's page range (`BookOutline`), shaped so
        // Markdown headings could fill it later. `outline_version` says which `BookOutline.version` read it, so a
        // newer reader refreshes outlines and chapter headings without re-reading any text.
        m.registerMigration("v5_book_outline") { db in
            try db.execute(sql: """
            CREATE TABLE IF NOT EXISTS outline (
              source_id TEXT NOT NULL,
              ordinal INTEGER NOT NULL,
              level INTEGER NOT NULL,
              title TEXT NOT NULL,
              page_index INTEGER NOT NULL,
              page_end INTEGER NOT NULL,
              PRIMARY KEY (source_id, ordinal)
            ) WITHOUT ROWID;
            ALTER TABLE index_state ADD COLUMN outline_version INTEGER;
            """)
        }
        return m
    }

    private static func openOCR(_ path: URL?) throws -> any DatabaseWriter {
        let writer: any DatabaseWriter = try path.map { try DatabasePool(path: $0.path) } ?? DatabaseQueue()
        var m = DatabaseMigrator()
        m.registerMigration("v1_ocr") { db in
            try db.execute(sql: """
            CREATE TABLE ocr_page (
              source_id TEXT NOT NULL,
              page_index INTEGER NOT NULL,
              fingerprint TEXT NOT NULL,
              text TEXT NOT NULL,
              lines TEXT NOT NULL,
              PRIMARY KEY (source_id, page_index)
            ) WITHOUT ROWID
            """)
        }
        try m.migrate(writer)
        return writer
    }
}

/// Maintains the FTS tables explicitly, in the same transaction as the passage rows (no triggers).
nonisolated enum IndexWriter {
    /// Replaces every passage of a source. `isCode` also maintains the trigram table.
    static func replace(_ db: Database, sourceID: UUID, isCode: Bool, keepLinks: Bool = false, with passages: [ExtractedPassage]) throws {
        try deletePassages(db, sourceID: sourceID, isCode: isCode, keepLinks: keepLinks)
        try insert(db, sourceID: sourceID, isCode: isCode, passages: passages, firstOrdinal: 0)
    }

    /// `keepLinks` is for a note being re-extracted: its links stay readable until `replaceLinks` swaps them.
    static func deletePassages(_ db: Database, sourceID: UUID, isCode: Bool, keepLinks: Bool = false) throws {
        let key = sourceID.uuidString
        // FTS5 external content: the 'delete' command needs the old values, so read them first.
        let old = try Row.fetchAll(db, sql: "SELECT id, text, heading FROM passage WHERE source_id = ?", arguments: [key])
        for row in old {
            let id: Int64 = row["id"], text: String = row["text"], heading: String? = row["heading"]
            try db.execute(sql: "INSERT INTO passage_fts(passage_fts, rowid, text, heading) VALUES('delete', ?, ?, ?)",
                           arguments: [id, text, heading])
            if isCode {
                try db.execute(sql: "INSERT INTO code_fts(code_fts, rowid, text) VALUES('delete', ?, ?)", arguments: [id, text])
            }
        }
        try db.execute(sql: "DELETE FROM passage WHERE source_id = ?", arguments: [key])
        try db.execute(sql: "DELETE FROM page_text WHERE source_id = ?", arguments: [key])
        try db.execute(sql: "DELETE FROM outline WHERE source_id = ?", arguments: [key])
        if !keepLinks { try db.execute(sql: "DELETE FROM link WHERE source_id = ?", arguments: [key]) }
    }

    /// Replaces the links of a note, in the transaction that records its index state.
    static func replaceLinks(_ db: Database, sourceID: UUID, links: [ParsedLink]) throws {
        let key = sourceID.uuidString
        try db.execute(sql: "DELETE FROM link WHERE source_id = ?", arguments: [key])
        let insert = try db.cachedStatement(sql: """
            INSERT INTO link(source_id, start, "end", target, target_key, heading, page, is_embed) VALUES (?,?,?,?,?,?,?,?)
            """)
        for l in links {
            try insert.execute(arguments: [key, l.range.location, NSMaxRange(l.range), l.target, LinkKey.make(l.target), l.heading, l.page, l.isEmbed])
        }
    }

    static func insert(_ db: Database, sourceID: UUID, isCode: Bool, passages: [ExtractedPassage], firstOrdinal: Int) throws {
        let key = sourceID.uuidString
        let insertPassage = try db.cachedStatement(sql: """
            INSERT INTO passage(source_id, ordinal, page_index, heading, start, "end", origin, text) VALUES (?,?,?,?,?,?,?,?)
            """)
        let insertFTS = try db.cachedStatement(sql: "INSERT INTO passage_fts(rowid, text, heading) VALUES (?,?,?)")
        let insertCode = try db.cachedStatement(sql: "INSERT INTO code_fts(rowid, text) VALUES (?,?)")
        for (i, p) in passages.enumerated() {
            try insertPassage.execute(arguments: [key, firstOrdinal + i, p.pageIndex, p.heading, p.start, p.end, p.origin.rawValue, p.text])
            let id = db.lastInsertedRowID
            try insertFTS.execute(arguments: [id, p.text, p.heading])
            if isCode { try insertCode.execute(arguments: [id, p.text]) }
        }
    }

    /// `outlineVersion` is the `BookOutline.version` that read a PDF's outline; nil for other kinds.
    static func setState(_ db: Database, sourceID: UUID, fingerprint: String, version: Int, status: String,
                         error: String? = nil, ocrPending: [PendingPage] = [], outlineVersion: Int? = nil) throws {
        try db.execute(sql: """
            INSERT OR REPLACE INTO index_state(source_id, fingerprint, extractor_version, status, error, passage_count, updated_at, ocr_pending, outline_version)
            VALUES (?, ?, ?, ?, ?, (SELECT COUNT(*) FROM passage WHERE source_id = ?), ?, ?, ?)
            """, arguments: [sourceID.uuidString, fingerprint, version, status, error, sourceID.uuidString,
                             ISO8601DateFormatter().string(from: Date()),
                             PendingPage.encode(ocrPending), outlineVersion])
    }
}
