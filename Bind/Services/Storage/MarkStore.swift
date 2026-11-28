import Foundation
import GRDB

// MARK: - Records

nonisolated public enum MarkIntent: String, Codable, Sendable, CaseIterable {
    case revisit, explain, note
}

nonisolated public enum MarkAuthor: String, Codable, Sendable {
    case user, agent
}

nonisolated public enum MarkStatus: String, Codable, Sendable, CaseIterable {
    /// Shown and counted.
    case active
    /// Made by the agent and not yet accepted: drawn dashed, left out of queries unless asked for.
    case proposed
    /// Removed by the user. Restorable.
    case archived
    /// The resolver can't find its place any more. Keeps its quote.
    case orphaned
}

/// A flagged place in a source. Never written into the file: a PDF stays byte-identical and a
/// note's text is untouched.
///
/// MVP: no crops on images in notes, no exact-mark links in files (attachments live in the database).
nonisolated public struct MarkRecord: Sendable, Equatable, Identifiable {
    public var id: UUID
    public var sourceID: UUID
    public var anchor: Anchor
    public var quote: String
    public var intent: MarkIntent
    public var author: MarkAuthor
    public var noteText: String?
    public var status: MarkStatus
    /// Where it sits, for people and search: a PDF's chapter title, or a note's heading path. Nil falls back
    /// to the anchor's heading path.
    public var section: String?
    /// A Revisit done or an Explain understood.
    public var resolvedAt: Date?
    public var createdAt: Date
    public var updatedAt: Date
    /// Read-only counts, filled when fetched.
    public var replyCount = 0
    public var attachmentCount = 0

    public init(
        id: UUID = UUID(),
        sourceID: UUID,
        anchor: Anchor,
        quote: String,
        intent: MarkIntent,
        author: MarkAuthor = .user,
        noteText: String? = nil,
        status: MarkStatus = .active,
        section: String? = nil,
        createdAt: Date = Date()
    ) {
        self.id = id
        self.sourceID = sourceID
        self.anchor = anchor
        self.quote = quote
        self.intent = intent
        self.author = author
        self.noteText = noteText
        self.status = status
        self.section = section
        self.createdAt = createdAt
        self.updatedAt = createdAt
    }

    /// Copied out of the anchor into columns, for ordering and filtering.
    var pageIndex: Int? { anchor.pageIndex }
    var positionStart: Int? { anchor.textStart }

    /// The asset id of a crop's image.
    var cropAssetID: UUID? {
        for case .crop(_, let assetID) in anchor.selectors { return assetID }
        return nil
    }
}

nonisolated extension Anchor {
    /// The PDF page, 0-based, if the anchor names one.
    var pageIndex: Int? {
        for case .pdfPage(let index, _, _) in selectors { return index }
        return nil
    }

    /// The start of the text position, if the anchor has one.
    var textStart: Int? {
        for case .textPosition(let start, _) in selectors { return start }
        return nil
    }
}

nonisolated public struct MarkReplyRecord: Sendable, Equatable, Identifiable {
    public var id: UUID
    public var markID: UUID
    public var author: MarkAuthor
    public var body: String
    public var createdAt: Date
}

/// A paragraph of a note attached to a mark: "this paragraph came from, or talks about, that mark". The paragraph
/// side has its own anchor, so it follows typing and is re-found like a mark. Many-to-many.
///
/// MVP: per paragraph in the UI; the anchor can hold any range later without a migration.
nonisolated public struct MarkAttachmentRecord: Sendable, Equatable, Identifiable {
    public enum Status: String, Sendable { case active, orphaned }

    public var id: UUID
    public var markID: UUID
    public var noteSourceID: UUID
    public var anchor: Anchor
    public var author: MarkAuthor
    public var status: Status
    public var createdAt: Date
    public var updatedAt: Date

    public init(id: UUID = UUID(), markID: UUID, noteSourceID: UUID, anchor: Anchor, author: MarkAuthor = .user, createdAt: Date = Date()) {
        self.id = id
        self.markID = markID
        self.noteSourceID = noteSourceID
        self.anchor = anchor
        self.author = author
        self.status = .active
        self.createdAt = createdAt
        self.updatedAt = createdAt
    }

    var positionStart: Int? { anchor.textStart }
}

/// How text is matched against marks. The UI filter types word by word (every word, last one a prefix); the agent
/// writes questions, so any word counts and BM25 ranks.
nonisolated public enum MarkSearchMatching: Sendable {
    case allWords, anyWord
}

// MARK: - Store

nonisolated extension BindMetadataStore {
    private static let markSelect = """
        SELECT mark.*,
               (SELECT count(*) FROM mark_reply r WHERE r.mark_id = mark.id) AS reply_count,
               (SELECT count(*) FROM mark_attachment a WHERE a.mark_id = mark.id) AS attachment_count
        FROM mark
        """

    private static func encode(_ anchor: Anchor) throws -> String {
        String(decoding: try JSONEncoder().encode(anchor), as: UTF8.self)
    }

    @discardableResult
    public func addMark(_ mark: MarkRecord) async throws -> MarkRecord {
        let anchorJSON = try Self.encode(mark.anchor)
        return try await write { db in
            try db.execute(
                sql: """
                    INSERT INTO mark(id, source_id, anchor_json, quote, intent, author, note_text, status, section, page_index, pos_start,
                                     resolved_at, created_at, updated_at)
                    VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                    """,
                arguments: [
                    mark.id.uuidString, mark.sourceID.uuidString, anchorJSON, mark.quote, mark.intent.rawValue,
                    mark.author.rawValue, mark.noteText, mark.status.rawValue, mark.section, mark.pageIndex, mark.positionStart,
                    mark.resolvedAt, mark.createdAt, mark.updatedAt,
                ]
            )
            try Self.insertEvents([ActivityEventRecord(time: mark.createdAt, kind: .marked, sourceID: mark.sourceID, ref: mark.id.uuidString)], db)
            return mark
        }
    }

    // MARK: Edits

    /// Sets or clears the note. An empty or blank note clears it.
    public func setMarkNote(id: UUID, _ note: String?) async throws {
        let note = note.flatMap { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : $0 }
        try await updateMarkColumns(id: id, "note_text = ?", [note])
    }

    public func setMarkIntent(id: UUID, _ intent: MarkIntent) async throws {
        try await updateMarkColumns(id: id, "intent = ?", [intent.rawValue])
    }

    public func setMarkSection(id: UUID, _ section: String?) async throws {
        try await updateMarkColumns(id: id, "section = ?", [section])
    }

    /// A Revisit done, an Explain understood; false reopens it.
    public func setMarkResolved(id: UUID, _ resolved: Bool) async throws {
        try await updateMarkColumns(id: id, "resolved_at = ?", [resolved ? Date() : nil])
    }

    /// Replaces a mark's anchor and quote: a PDF page's text arrived after the mark was made.
    public func updateMark(id: UUID, anchor: Anchor, quote: String) async throws {
        try await reanchorMarks([(id: id, anchor: anchor, quote: quote)])
    }

    /// New places found by the resolver, in one transaction. A nil quote keeps the stored one.
    public func reanchorMarks(_ updates: [(id: UUID, anchor: Anchor, quote: String?)]) async throws {
        guard !updates.isEmpty else { return }
        let encoded = try updates.map { update in
            (update.id.uuidString, try Self.encode(update.anchor), update.quote, update.anchor.pageIndex, update.anchor.textStart)
        }
        try await write { db in
            let now = Date()
            for (id, anchor, quote, page, position) in encoded {
                try db.execute(
                    sql: "UPDATE mark SET anchor_json = ?, quote = coalesce(?, quote), page_index = ?, pos_start = ?, updated_at = ? WHERE id = ?",
                    arguments: [anchor, quote, page, position, now, id]
                )
            }
        }
    }

    public func orphanMark(id: UUID) async throws {
        try await orphanMarks(ids: [id])
    }

    /// Only active marks become orphaned; a removed mark stays removed.
    public func orphanMarks(ids: [UUID]) async throws {
        try await setStatus(of: ids, to: .orphaned, from: [.active])
    }

    /// Re-found after being orphaned (an undo, a paste elsewhere): active again.
    public func activateMarks(ids: [UUID]) async throws {
        try await setStatus(of: ids, to: .active, from: [.orphaned])
    }

    public func archiveMark(id: UUID) async throws {
        try await setStatus(of: [id], to: .archived, from: [.active, .proposed, .orphaned])
    }

    public func restoreMark(id: UUID) async throws {
        try await setStatus(of: [id], to: .active, from: [.archived])
    }

    /// The user accepts an agent's proposed mark. It stays authored by the agent.
    public func acceptMark(id: UUID) async throws {
        try await setStatus(of: [id], to: .active, from: [.proposed])
    }

    private func setStatus(of ids: [UUID], to status: MarkStatus, from: Set<MarkStatus>) async throws {
        guard !ids.isEmpty else { return }
        let fromList = from.map { "'\($0.rawValue)'" }.joined(separator: ",")
        let idList = try Self.jsonList(ids)
        try await write { db in
            try db.execute(
                sql: "UPDATE mark SET status = ?, updated_at = ? WHERE id IN (SELECT value FROM json_each(?)) AND status IN (\(fromList))",
                arguments: [status.rawValue, Date(), idList]
            )
        }
    }

    private func updateMarkColumns(id: UUID, _ assignment: String, _ values: [(any DatabaseValueConvertible)?]) async throws {
        let arguments = StatementArguments(values + [Date(), id.uuidString])
        try await write { db in
            try db.execute(sql: "UPDATE mark SET \(assignment), updated_at = ? WHERE id = ?", arguments: arguments)
        }
    }

    private static func jsonList(_ ids: some Collection<UUID>) throws -> String {
        String(decoding: try JSONEncoder().encode(ids.map(\.uuidString)), as: UTF8.self)
    }

    // MARK: Reads

    /// A source's marks in reading order. Archived marks are left out unless asked for; proposed ones are in,
    /// because the surface draws them (dashed).
    public func marks(sourceID: UUID, includeArchived: Bool = false) async throws -> [MarkRecord] {
        try await read { db in
            try Row.fetchAll(db, sql: Self.sourceMarksSQL, arguments: [sourceID.uuidString, includeArchived]).compactMap(Self.mark)
        }
    }

    private static let sourceMarksSQL = """
        \(markSelect) WHERE source_id = ? AND (? OR status != 'archived')
        ORDER BY page_index, pos_start, created_at
        """

    /// Across the library, newest first. Archived and proposed marks are left out unless `statuses` names them.
    public func marks(
        intents: Set<MarkIntent>? = nil,
        statuses: Set<MarkStatus> = [.active, .orphaned],
        from: Date? = nil,
        to: Date? = nil,
        sourceIDs: Set<UUID>? = nil,
        limit: Int = 500
    ) async throws -> [MarkRecord] {
        let sourceList = try sourceIDs.map(Self.jsonList)
        return try await read { db in
            var clauses = ["status IN (\(statuses.map { "'\($0.rawValue)'" }.joined(separator: ",")))"]
            var arguments: [any DatabaseValueConvertible] = []
            if let from { clauses.append("created_at >= ?"); arguments.append(from) }
            if let to { clauses.append("created_at < ?"); arguments.append(to) }
            if let intents {
                clauses.append("intent IN (\(Array(repeating: "?", count: intents.count).joined(separator: ",")))")
                arguments += intents.map(\.rawValue)
            }
            if let sourceList {
                clauses.append("source_id IN (SELECT value FROM json_each(?))")
                arguments.append(sourceList)
            }
            arguments.append(limit)
            return try Row.fetchAll(
                db,
                sql: "\(Self.markSelect) WHERE \(clauses.joined(separator: " AND ")) ORDER BY created_at DESC LIMIT ?",
                arguments: StatementArguments(arguments)
            ).compactMap(Self.mark)
        }
    }

    public func marks(ids: [UUID]) async throws -> [MarkRecord] {
        let idList = try Self.jsonList(ids)
        return try await read { db in
            try Row.fetchAll(db, sql: "\(Self.markSelect) WHERE id IN (SELECT value FROM json_each(?))", arguments: [idList]).compactMap(Self.mark)
        }
    }

    /// Full-text search over quote, note, replies, context (section, headings, words around the quote) and the
    /// source's name, best first by BM25. Archived and proposed marks are left out unless `statuses` names them.
    public func searchMarks(
        _ query: String,
        sourceID: UUID? = nil,
        statuses: Set<MarkStatus> = [.active, .orphaned],
        matching: MarkSearchMatching = .allWords,
        limit: Int = 50
    ) async throws -> [MarkRecord] {
        try await searchMarks(query, sourceID: sourceID, statuses: statuses, matching: matching, contextual: true, limit: limit)
    }

    /// `contextual: false` searches the quote and note only: the baseline in the retrieval tests.
    func searchMarks(
        _ query: String, sourceID: UUID?, statuses: Set<MarkStatus>, matching: MarkSearchMatching, contextual: Bool, limit: Int
    ) async throws -> [MarkRecord] {
        guard let words = Self.markMatch(query, matching: matching) else { return [] }
        let match = contextual ? words : "{quote note} : (\(words))"
        let statusList = statuses.map { "'\($0.rawValue)'" }.joined(separator: ",")
        return try await read { db in
            var sql = """
                SELECT mark.*,
                       (SELECT count(*) FROM mark_reply r WHERE r.mark_id = mark.id) AS reply_count,
                       (SELECT count(*) FROM mark_attachment a WHERE a.mark_id = mark.id) AS attachment_count
                FROM mark_fts JOIN mark ON mark.seq = mark_fts.rowid
                WHERE mark_fts MATCH ? AND mark.status IN (\(statusList))
                """
            var arguments: [any DatabaseValueConvertible] = [match]
            if let sourceID { sql += " AND mark.source_id = ?"; arguments.append(sourceID.uuidString) }
            // Column weights: quote, note, replies, context, source.
            sql += " ORDER BY bm25(mark_fts, 3.0, 2.0, 1.0, 1.0, 1.5) LIMIT ?"
            arguments.append(limit)
            return try Row.fetchAll(db, sql: sql, arguments: StatementArguments(arguments)).compactMap(Self.mark)
        }
    }

    /// Sanitized FTS5 query: every word quoted. `allWords` ANDs them with the last as a prefix (as the library
    /// search does); `anyWord` ORs them, leaving out a few words that carry no meaning.
    static func markMatch(_ query: String, matching: MarkSearchMatching) -> String? {
        switch matching {
        case .allWords:
            return FTSQuery.match(query)
        case .anyWord:
            let words = query.split(whereSeparator: { !($0.isLetter || $0.isNumber) }).map { $0.lowercased() }
                .filter { $0.count > 1 && !Self.stopWords.contains($0) }
            guard !words.isEmpty else { return nil }
            return Array(Set(words)).sorted().map { "\"\($0)\"" }.joined(separator: " OR ")
        }
    }

    private static let stopWords: Set<String> = [
        "the", "and", "or", "of", "to", "in", "on", "for", "is", "are", "was", "it", "this", "that", "with", "as", "at", "by",
        "an", "be", "what", "which", "who", "how", "why", "did", "do", "does", "my", "me", "about", "from", "any", "all", "where",
        "when", "there", "their", "they", "you", "your", "we", "our", "have", "has", "had", "can", "marks", "marked", "mark",
    ]

    /// The current marks of one source (nil: every source), then the list again after every change that alters it.
    /// Archived marks are left out unless asked for. Ends when the consumer's task is cancelled.
    public func markChanges(sourceID: UUID?, includeArchived: Bool = false) -> AsyncStream<[MarkRecord]> {
        let observation = ValueObservation.tracking { db -> [MarkRecord] in
            if let sourceID {
                return try Row.fetchAll(db, sql: Self.sourceMarksSQL, arguments: [sourceID.uuidString, includeArchived]).compactMap(Self.mark)
            }
            return try Row.fetchAll(
                db,
                sql: "\(Self.markSelect) WHERE (? OR status != 'archived') ORDER BY source_id, page_index, pos_start, created_at",
                arguments: [includeArchived]
            ).compactMap(Self.mark)
        }.removeDuplicates()
        let writer = dbWriter
        return AsyncStream(bufferingPolicy: .bufferingNewest(1)) { continuation in
            let cancellable = observation.start(
                in: writer,
                scheduling: .async(onQueue: DispatchQueue(label: "com.bind.marks.observation", qos: .userInitiated)),
                onError: { _ in continuation.finish() },
                onChange: { continuation.yield($0) }
            )
            continuation.onTermination = { _ in cancellable.cancel() }
        }
    }

    /// The image ids of a source's crops, collected before the source is deleted for good so their PNGs can go too.
    public func cropAssetIDs(sourceID: UUID) async throws -> [UUID] {
        try await marks(sourceID: sourceID, includeArchived: true).compactMap(\.cropAssetID)
    }

    // MARK: Replies

    @discardableResult
    public func addReply(markID: UUID, author: MarkAuthor, body: String, at time: Date = Date()) async throws -> MarkReplyRecord {
        let reply = MarkReplyRecord(id: UUID(), markID: markID, author: author, body: body, createdAt: time)
        try await write { db in
            try db.execute(
                sql: "INSERT INTO mark_reply(id, mark_id, author, body, created_at) VALUES (?, ?, ?, ?, ?)",
                arguments: [reply.id.uuidString, markID.uuidString, author.rawValue, body, time]
            )
        }
        return reply
    }

    public func replies(markID: UUID) async throws -> [MarkReplyRecord] {
        try await read { db in
            try Row.fetchAll(db, sql: "SELECT * FROM mark_reply WHERE mark_id = ? ORDER BY created_at", arguments: [markID.uuidString])
                .compactMap { row in
                    guard let id = UUID(uuidString: row["id"]), let mark = UUID(uuidString: row["mark_id"]),
                          let author = MarkAuthor(rawValue: row["author"]) else { return nil }
                    return MarkReplyRecord(id: id, markID: mark, author: author, body: row["body"], createdAt: row["created_at"])
                }
        }
    }

    public func deleteReply(id: UUID) async throws {
        try await write { db in try db.execute(sql: "DELETE FROM mark_reply WHERE id = ?", arguments: [id.uuidString]) }
    }

    // MARK: Attachments

    @discardableResult
    public func addAttachment(_ attachment: MarkAttachmentRecord) async throws -> MarkAttachmentRecord {
        let anchorJSON = try Self.encode(attachment.anchor)
        try await write { db in
            try db.execute(
                sql: """
                    INSERT INTO mark_attachment(id, mark_id, note_source_id, anchor_json, pos_start, author, status, created_at, updated_at)
                    VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
                    """,
                arguments: [
                    attachment.id.uuidString, attachment.markID.uuidString, attachment.noteSourceID.uuidString, anchorJSON,
                    attachment.positionStart, attachment.author.rawValue, attachment.status.rawValue, attachment.createdAt, attachment.updatedAt,
                ]
            )
        }
        return attachment
    }

    /// The paragraphs built on a mark, across notes.
    public func attachments(markID: UUID) async throws -> [MarkAttachmentRecord] {
        try await read { db in
            try Row.fetchAll(db, sql: "SELECT * FROM mark_attachment WHERE mark_id = ? ORDER BY created_at", arguments: [markID.uuidString])
                .compactMap(Self.attachment)
        }
    }

    /// A note's attachments in reading order.
    public func attachments(noteSourceID: UUID) async throws -> [MarkAttachmentRecord] {
        try await read { db in
            try Row.fetchAll(
                db, sql: "SELECT * FROM mark_attachment WHERE note_source_id = ? ORDER BY pos_start, created_at", arguments: [noteSourceID.uuidString]
            ).compactMap(Self.attachment)
        }
    }

    /// Marks attached to the same paragraph as `markID` (the connections Q2 relies on): every other mark that
    /// shares an active attachment anchored at the same note place.
    public func coAttachedMarkIDs(of markID: UUID) async throws -> [UUID] {
        try await read { db in
            try String.fetchAll(db, sql: """
                SELECT DISTINCT b.mark_id FROM mark_attachment a
                JOIN mark_attachment b ON b.note_source_id = a.note_source_id AND b.pos_start IS a.pos_start AND b.mark_id != a.mark_id
                WHERE a.mark_id = ? AND a.status = 'active' AND b.status = 'active'
                """, arguments: [markID.uuidString]).compactMap(UUID.init(uuidString:))
        }
    }

    public func removeAttachment(id: UUID) async throws {
        try await write { db in try db.execute(sql: "DELETE FROM mark_attachment WHERE id = ?", arguments: [id.uuidString]) }
    }

    /// The resolver's results for a note's attachments, in one transaction.
    public func resolveAttachments(moved: [(id: UUID, anchor: Anchor)], orphaned: [UUID], found: [UUID]) async throws {
        let encoded = try moved.map { (id: $0.id.uuidString, json: try Self.encode($0.anchor), position: $0.anchor.textStart) }
        let orphanList = try Self.jsonList(orphaned), foundList = try Self.jsonList(found)
        try await write { db in
            let now = Date()
            for update in encoded {
                try db.execute(sql: "UPDATE mark_attachment SET anchor_json = ?, pos_start = ?, updated_at = ? WHERE id = ?",
                               arguments: [update.json, update.position, now, update.id])
            }
            try db.execute(sql: "UPDATE mark_attachment SET status = 'orphaned', updated_at = ? WHERE id IN (SELECT value FROM json_each(?))",
                           arguments: [now, orphanList])
            try db.execute(sql: "UPDATE mark_attachment SET status = 'active', updated_at = ? WHERE id IN (SELECT value FROM json_each(?))",
                           arguments: [now, foundList])
        }
    }

    // MARK: Rows

    private static func mark(_ row: Row) -> MarkRecord? {
        guard let id = UUID(uuidString: row["id"]),
              let sourceID = UUID(uuidString: row["source_id"]),
              let anchor = try? JSONDecoder().decode(Anchor.self, from: Data((row["anchor_json"] as String).utf8)),
              let intent = MarkIntent(rawValue: row["intent"]),
              let author = MarkAuthor(rawValue: row["author"]),
              let status = MarkStatus(rawValue: row["status"]) else { return nil }
        var mark = MarkRecord(
            id: id, sourceID: sourceID, anchor: anchor, quote: row["quote"], intent: intent, author: author,
            noteText: row["note_text"], status: status, section: row["section"], createdAt: row["created_at"]
        )
        mark.resolvedAt = row["resolved_at"]
        mark.updatedAt = row["updated_at"]
        mark.replyCount = row["reply_count"] ?? 0
        mark.attachmentCount = row["attachment_count"] ?? 0
        return mark
    }

    private static func attachment(_ row: Row) -> MarkAttachmentRecord? {
        guard let id = UUID(uuidString: row["id"]),
              let markID = UUID(uuidString: row["mark_id"]),
              let noteID = UUID(uuidString: row["note_source_id"]),
              let anchor = try? JSONDecoder().decode(Anchor.self, from: Data((row["anchor_json"] as String).utf8)),
              let author = MarkAuthor(rawValue: row["author"]),
              let status = MarkAttachmentRecord.Status(rawValue: row["status"]) else { return nil }
        var attachment = MarkAttachmentRecord(id: id, markID: markID, noteSourceID: noteID, anchor: anchor, author: author, createdAt: row["created_at"])
        attachment.status = status
        attachment.updatedAt = row["updated_at"]
        return attachment
    }
}
