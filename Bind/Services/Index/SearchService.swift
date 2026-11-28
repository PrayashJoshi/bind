import Foundation
import GRDB
import os

nonisolated public struct SearchFilters: Sendable {
    public var sourceIDs: [UUID]?
    public var kinds: [DocumentKind]?
    public var linkedFolderID: UUID?
    public var managedFolderID: UUID?
    /// 0-based PDF pages, inclusive. Passages without a page are left out when it is set.
    public var pages: ClosedRange<Int>?
    public init(sourceIDs: [UUID]? = nil, kinds: [DocumentKind]? = nil, linkedFolderID: UUID? = nil, managedFolderID: UUID? = nil,
                pages: ClosedRange<Int>? = nil) {
        self.sourceIDs = sourceIDs; self.kinds = kinds; self.linkedFolderID = linkedFolderID; self.managedFolderID = managedFolderID
        self.pages = pages
    }
}

nonisolated public struct SearchHit: Sendable {
    /// Enough context around a match for the agent to judge it.
    public static let agentSnippetTokens = 40

    public let sourceID: UUID
    public let passageID: Int64
    public let pageIndex: Int?
    public let heading: String?
    /// Matches wrapped in ‹ ›.
    public let snippet: String
    /// Higher is better (negated BM25).
    public let score: Double
    public let anchor: Anchor

    /// The snippet as plain text, with no match marks or cut-off dots.
    public var plainSnippet: String {
        CitationSourceRegistry.normalized(snippet.replacingOccurrences(of: "\u{2039}", with: "").replacingOccurrences(of: "\u{203A}", with: ""))
            .trimmingCharacters(in: CharacterSet(charactersIn: "\u{2026} "))
    }
}

/// Builds the durable anchor of a passage. `exact` is the first ≤ 4,096 units, cut on a character boundary.
nonisolated enum PassageAnchorFactory {
    static func anchor(sourceID: UUID, pageIndex: Int?, start: Int, end: Int, text: String, prefix: String = "", suffix: String = "") -> Anchor {
        let ns = text as NSString
        var length = min(ns.length, 4096)
        if length < ns.length, length > 0 {
            let r = ns.rangeOfComposedCharacterSequence(at: length)
            if r.location < length { length = r.location }
        }
        var selectors: [AnchorSelector] = []
        if let pageIndex { selectors.append(.pdfPage(index: pageIndex, label: nil, quads: [])) }
        selectors.append(.textQuote(exact: ns.substring(to: length), prefix: prefix, suffix: suffix))
        selectors.append(.textPosition(start: start, end: end))
        return Anchor(sourceID: sourceID, selectors: selectors)
    }
}

/// Query API over the passage index for the UI and, later, the agent.
nonisolated public final class SearchService: Sendable {
    private let database: IndexDatabase
    private let store: BindMetadataStore
    /// Above this many allowed sources the filter is applied after the FTS query instead of inside it.
    static let inlineFilterCap = 5_000

    init(database: IndexDatabase, store: BindMetadataStore) {
        self.database = database
        self.store = store
    }

    /// How many distinct notes embed each target (`![[…]]`), keyed by `LinkKey`. The Gallery reads it.
    func embedCounts() async throws -> [String: Int] {
        try await database.writer.read { db in
            dispatchPrecondition(condition: .notOnQueue(.main))
            var counts: [String: Int] = [:]
            for row in try Row.fetchAll(db, sql: "SELECT target_key, COUNT(DISTINCT source_id) AS n FROM link WHERE is_embed = 1 GROUP BY target_key") {
                counts[row["target_key"]] = row["n"]
            }
            return counts
        }
    }

    /// The notes that embed any of these targets (`LinkKey`s), so a delete can say what it would break.
    func embeddingNotes(of keys: [String]) async throws -> [UUID] {
        guard !keys.isEmpty else { return [] }
        return try await database.writer.read { db in
            dispatchPrecondition(condition: .notOnQueue(.main))
            let marks = keys.map { _ in "?" }.joined(separator: ",")
            return try String.fetchAll(db, sql: "SELECT DISTINCT source_id FROM link WHERE is_embed = 1 AND target_key IN (\(marks))",
                                       arguments: StatementArguments(keys)).compactMap(UUID.init(uuidString:))
        }
    }

    /// Whether a source's text has reached the index, so a search that finds nothing means it.
    public func isIndexed(_ sourceID: UUID) async throws -> Bool {
        try await database.writer.read { db in
            dispatchPrecondition(condition: .notOnQueue(.main))
            let status = try String.fetchOne(db, sql: "SELECT status FROM index_state WHERE source_id = ?", arguments: [sourceID.uuidString])
            return status == "done" || status == "partial"
        }
    }

    /// `snippetTokens` is the context around a match, at most 64 (SQLite's limit).
    public func search(_ query: String, filters: SearchFilters = .init(), limit: Int = 20, snippetTokens: Int = 12) async throws -> [SearchHit] {
        let interval = BindSignposts.index.beginInterval("index.search")
        defer { BindSignposts.index.endInterval("index.search", interval) }
        let match = FTSQuery.match(query)
        let code = FTSQuery.codeSubstring(query)
        guard match != nil || code != nil, limit > 0 else { return [] }
        let allowed = try await allowedSources(filters)
        let inline = allowed.flatMap { $0.count <= Self.inlineFilterCap ? $0 : nil }
        let fetchLimit = allowed != nil && inline == nil ? limit * 10 : limit

        let hits: [SearchHit] = try await database.writer.read { db in
            dispatchPrecondition(condition: .notOnQueue(.main))
            var found = try match.map { try Self.run(db, table: "passage_fts", match: $0, allowed: inline, pages: filters.pages, limit: fetchLimit, snippetTokens: snippetTokens) } ?? []
            if let code {
                let seen = Set(found.map(\.passageID))
                found += try Self.run(db, table: "code_fts", match: code, allowed: inline, pages: filters.pages, limit: fetchLimit, snippetTokens: snippetTokens).filter { !seen.contains($0.passageID) }
            }
            return found
        }
        let filtered = inline == nil && allowed != nil ? hits.filter { allowed!.contains($0.sourceID) } : hits
        return Array(filtered.prefix(limit))
    }

    /// Every match of `query` in one source's passage text, in reading order, as page-local ranges. FTS marks the
    /// matched words, so stems and prefixes are found exactly as search finds them.
    func find(_ query: String, in sourceID: UUID, limit: Int = 2_000) async throws -> [PDFFindHit] {
        guard let match = FTSQuery.match(query) else { return [] }
        return try await database.writer.read { db in
            dispatchPrecondition(condition: .notOnQueue(.main))
            var hits: [PDFFindHit] = []
            let rows = try Row.fetchCursor(db, sql: """
                SELECT p.page_index AS page, p.start AS start, highlight(passage_fts, 0, char(1), char(2)) AS marked
                FROM passage_fts JOIN passage p ON p.id = passage_fts.rowid
                WHERE passage_fts MATCH ? AND p.source_id = ? ORDER BY p.page_index, p.start
                """, arguments: ["text : (\(match))", sourceID.uuidString])
            while hits.count < limit, let row = try rows.next() {
                let page: Int = row["page"] ?? 0, start: Int = row["start"]
                var offset = start, open: Int?
                for unit in (row["marked"] as String).utf16 {
                    switch unit {
                    case 1: open = offset
                    case 2: if let from = open { hits.append(PDFFindHit(page: page, range: NSRange(location: from, length: offset - from))); open = nil }
                    default: offset += 1
                    }
                }
            }
            return hits
        }
    }

    public func passage(id: Int64) async throws -> (text: String, anchor: Anchor)? {
        try await database.writer.read { db in
            dispatchPrecondition(condition: .notOnQueue(.main))
            guard let row = try Row.fetchOne(db, sql: """
                SELECT source_id, ordinal, page_index, start, "end", text FROM passage WHERE id = ?
                """, arguments: [id]),
                  let sourceID = UUID(uuidString: row["source_id"]) else { return nil }
            let text: String = row["text"], start: Int = row["start"], end: Int = row["end"]
            let page: Int? = row["page_index"]
            let ordinal: Int = row["ordinal"]
            // Neighbouring text gives the quote its context, but only when the passages touch.
            let prev = try Row.fetchOne(db, sql: """
                SELECT text, "end" FROM passage WHERE source_id = ? AND ordinal = ? AND page_index IS ?
                """, arguments: [sourceID.uuidString, ordinal - 1, page])
            let next = try Row.fetchOne(db, sql: """
                SELECT text, start FROM passage WHERE source_id = ? AND ordinal = ? AND page_index IS ?
                """, arguments: [sourceID.uuidString, ordinal + 1, page])
            var prefix = "", suffix = ""
            if let prev, (prev["end"] as Int) == start { prefix = Self.tail(prev["text"], 32) }
            if let next, (next["start"] as Int) == end { suffix = Self.head(next["text"], 32) }
            return (text, PassageAnchorFactory.anchor(sourceID: sourceID, pageIndex: page, start: start, end: end, text: text, prefix: prefix, suffix: suffix))
        }
    }

    // MARK: Internals

    /// Rank first (ids and BM25 only), then fetch rows and snippets for the top `limit`. `snippet()` inside the
    /// ranked query would run for every match, which is slow for common terms.
    private static func run(_ db: Database, table: String, match: String, allowed: Set<UUID>?, pages: ClosedRange<Int>? = nil,
                            limit: Int, snippetTokens: Int) throws -> [SearchHit] {
        let scoreExpr = table == "passage_fts" ? "bm25(passage_fts, 1.0, 3.0)" : "bm25(code_fts)"
        var sql: String
        var args: [any DatabaseValueConvertible] = [match]
        if allowed != nil || pages != nil {
            if let allowed, allowed.isEmpty { return [] }
            var conditions: [String] = []
            if let allowed {
                conditions.append("p.source_id IN (\(Array(repeating: "?", count: allowed.count).joined(separator: ",")))")
                args += allowed.map(\.uuidString)
            }
            if let pages {
                conditions.append("p.page_index BETWEEN ? AND ?")
                args += [pages.lowerBound, pages.upperBound]
            }
            sql = """
                SELECT \(table).rowid AS id, \(scoreExpr) AS score FROM \(table) JOIN passage p ON p.id = \(table).rowid
                WHERE \(table) MATCH ? AND \(conditions.joined(separator: " AND "))
                ORDER BY score LIMIT ?
                """
        } else {
            sql = "SELECT rowid AS id, \(scoreExpr) AS score FROM \(table) WHERE \(table) MATCH ? ORDER BY score LIMIT ?"
        }
        args.append(limit)
        let ranked = try Row.fetchAll(db, sql: sql, arguments: StatementArguments(args)).map { (id: $0["id"] as Int64, score: $0["score"] as Double) }
        guard !ranked.isEmpty else { return [] }

        let ids = ranked.map(\.id)
        let marks = ids.map { _ in "?" }.joined(separator: ",")
        let idArgs = StatementArguments(ids)
        var snippets: [Int64: String] = [:]
        for row in try Row.fetchAll(db, sql: "SELECT rowid AS id, snippet(\(table), 0, '‹', '›', '…', \(min(max(snippetTokens, 1), 64))) AS snip FROM \(table) WHERE \(table) MATCH ? AND rowid IN (\(marks))",
                                    arguments: StatementArguments([match]) + idArgs) {
            snippets[row["id"]] = row["snip"]
        }
        var rows: [Int64: Row] = [:]
        for row in try Row.fetchAll(db, sql: "SELECT id, source_id, page_index, heading, start, \"end\", text FROM passage WHERE id IN (\(marks))", arguments: idArgs) {
            rows[row["id"]] = row
        }
        return ranked.compactMap { item in
            guard let row = rows[item.id], let sourceID = UUID(uuidString: row["source_id"]) else { return nil }
            let text: String = row["text"], start: Int = row["start"], end: Int = row["end"]
            let page: Int? = row["page_index"]
            return SearchHit(sourceID: sourceID, passageID: item.id, pageIndex: page, heading: row["heading"],
                             snippet: snippets[item.id] ?? "", score: -item.score,
                             anchor: PassageAnchorFactory.anchor(sourceID: sourceID, pageIndex: page, start: start, end: end, text: text))
        }
    }

    /// Source ids allowed by the filters, or nil for "everything".
    private func allowedSources(_ f: SearchFilters) async throws -> Set<UUID>? {
        var allowed: Set<UUID>? = f.sourceIDs.map(Set.init)
        func narrow(_ ids: some Sequence<UUID>) { let s = Set(ids); allowed = allowed.map { $0.intersection(s) } ?? s }
        if let folder = f.managedFolderID { narrow(try await store.fetchDocuments(in: folder).map(\.id)) }
        if let linked = f.linkedFolderID {
            narrow(try await store.fetchAllSources(linkedFolderID: linked).filter { $0.state == .present && !$0.isDirectory }.map(\.id))
        }
        if let kinds = f.kinds {
            narrow(try await store.fetchIndexableSources().filter { kinds.contains($0.kind) }.map(\.id))
        }
        return allowed
    }

    private static func tail(_ s: String, _ n: Int) -> String {
        let ns = s as NSString
        var from = max(0, ns.length - n)
        if from > 0 { let r = ns.rangeOfComposedCharacterSequence(at: from); if r.location < from { from = NSMaxRange(r) } }
        return ns.substring(from: from)
    }

    private static func head(_ s: String, _ n: Int) -> String {
        let ns = s as NSString
        var to = min(ns.length, n)
        if to < ns.length { let r = ns.rangeOfComposedCharacterSequence(at: to); if r.location < to { to = r.location } }
        return ns.substring(to: to)
    }
}
