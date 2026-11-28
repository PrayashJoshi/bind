import CoreGraphics
import Foundation
import GRDB

/// The readable text of one PDF page: what search, find, the agent, citations and marks all read.
nonisolated struct PageText: Sendable, Equatable {
    enum Origin: String, Sendable { case layer, ocr }
    var pageIndex: Int
    /// The printed page label (`PDFPage.label`), such as "xii".
    var label: String?
    var origin: Origin
    /// The single-letter share from `PageTextQuality`; nil when the page had too little text to judge.
    var quality: Double?
    /// The text layer failed the check and OCR has not run for this page.
    var failing: Bool
    /// False when the source isn't indexed yet and this is the unchecked text layer, read for this call.
    var checked: Bool = true
    var text: String
}

/// One recognized line: its UTF-16 range in the page's OCR text and its rect in page space.
/// MVP: positions inside a line are proportional. Word boxes if highlights look off.
nonisolated struct OCRLine: Codable, Sendable, Equatable {
    var location: Int
    var length: Int
    var rect: CGRect
}

nonisolated struct OCRPage: Sendable, Equatable {
    var text: String
    var lines: [OCRLine]
}

/// A page still waiting for OCR, and why: it had almost no text (a scan), or its text layer is broken.
nonisolated struct PendingPage: Sendable, Equatable {
    var page: Int
    var broken: Bool

    /// `index_state.ocr_pending`: "3,7b,12". A bare number is a scanned page, as before.
    static func decode(_ stored: String?) -> [PendingPage] {
        (stored ?? "").split(separator: ",").compactMap { item in
            let broken = item.hasSuffix("b")
            return Int(broken ? item.dropLast() : item).map { PendingPage(page: $0, broken: broken) }
        }
    }

    static func encode(_ pages: [PendingPage]) -> String? {
        pages.isEmpty ? nil : pages.map { "\($0.page)\($0.broken ? "b" : "")" }.joined(separator: ",")
    }
}

/// How a PDF's text stands, for the Info tab, the row badge and the Recognize Text item.
nonisolated struct PDFTextStatus: Sendable, Equatable {
    var pages: Int
    var failing: Int
    var recognized: Int
    /// A "Recognize Text" run in progress.
    var run: (done: Int, total: Int)?

    /// Every failing page has been recognized: the row gets its badge.
    var isRecognized: Bool { recognized > 0 && failing == 0 }

    static func == (a: Self, b: Self) -> Bool {
        a.pages == b.pages && a.failing == b.failing && a.recognized == b.recognized && a.run?.done == b.run?.done && a.run?.total == b.run?.total
    }
}

nonisolated extension IndexDatabase {
    // MARK: Readable text

    func pageTexts(sourceID: UUID, pages: [Int]) async throws -> [Int: PageText] {
        guard let low = pages.min(), let high = pages.max() else { return [:] }
        let wanted = Set(pages)
        return try await writer.read { db in
            dispatchPrecondition(condition: .notOnQueue(.main))
            var found: [Int: PageText] = [:]
            let rows = try Row.fetchCursor(db, sql: """
                SELECT page_index, label, origin, quality, failing, text FROM page_text
                WHERE source_id = ? AND page_index BETWEEN ? AND ?
                """, arguments: [sourceID.uuidString, low, high])
            while let row = try rows.next() {
                let index: Int = row["page_index"]
                guard wanted.contains(index) else { continue }
                found[index] = PageText(pageIndex: index, label: row["label"], origin: PageText.Origin(rawValue: row["origin"]) ?? .layer,
                                        quality: row["quality"], failing: row["failing"], text: row["text"])
            }
            return found
        }
    }

    /// How many pages of this source have readable text stored. Zero before it is indexed.
    func pageTextCount(sourceID: UUID) async throws -> Int {
        try await writer.read { db in
            try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM page_text WHERE source_id = ?", arguments: [sourceID.uuidString]) ?? 0
        }
    }

    /// A PDF's outline in reading order. Empty when it has none or isn't indexed yet.
    func outline(sourceID: UUID) async throws -> [BookOutline.Entry] {
        try await writer.read { db in
            dispatchPrecondition(condition: .notOnQueue(.main))
            return try IndexWriter.outline(db, sourceID: sourceID)
        }
    }

    /// Printed labels by page position. Empty before the source is indexed.
    func pageLabels(sourceID: UUID) async throws -> [String?] {
        try await writer.read { db in
            dispatchPrecondition(condition: .notOnQueue(.main))
            return try Row.fetchAll(db, sql: "SELECT label FROM page_text WHERE source_id = ? ORDER BY page_index", arguments: [sourceID.uuidString])
                .map { $0["label"] as String? }
        }
    }

    /// Counts for one source, or for every source with recognized or failing pages. Reads only the state index.
    func textStatuses(sourceID: UUID? = nil) async throws -> [UUID: PDFTextStatus] {
        try await writer.read { db in
            dispatchPrecondition(condition: .notOnQueue(.main))
            var result: [UUID: PDFTextStatus] = [:]
            let filter = sourceID == nil ? "" : "WHERE source_id = ?"
            let rows = try Row.fetchAll(db, sql: """
                SELECT source_id, COUNT(*) AS pages, SUM(failing) AS failing, SUM(origin = 'ocr') AS recognized
                FROM page_text \(filter) GROUP BY source_id
                """, arguments: sourceID.map { [$0.uuidString] } ?? [])
            for row in rows {
                guard let id = UUID(uuidString: row["source_id"]) else { continue }
                result[id] = PDFTextStatus(pages: row["pages"], failing: row["failing"], recognized: row["recognized"], run: nil)
            }
            return result
        }
    }

    // MARK: OCR store

    /// Saved OCR for these pages. A row from another version of the file is ignored and deleted.
    func ocrPages(sourceID: UUID, pages: [Int], fingerprint: String?) async throws -> [Int: OCRPage] {
        guard let low = pages.min(), let high = pages.max() else { return [:] }
        return try await ocr.write { db in
            dispatchPrecondition(condition: .notOnQueue(.main))
            var found: [Int: OCRPage] = [:]
            var stale = false
            for row in try Row.fetchAll(db, sql: """
                SELECT page_index, fingerprint, text, lines FROM ocr_page WHERE source_id = ? AND page_index BETWEEN ? AND ?
                """, arguments: [sourceID.uuidString, low, high]) {
                if let fingerprint, !IndexingService.matches(stored: row["fingerprint"], current: fingerprint) { stale = true; continue }
                let lines = (try? JSONDecoder().decode([OCRLine].self, from: Data((row["lines"] as String).utf8))) ?? []
                found[row["page_index"]] = OCRPage(text: row["text"], lines: lines)
            }
            if stale, let fingerprint {
                // Every row of a source shares one fingerprint, so one stale row means the file changed.
                for row in try Row.fetchAll(db, sql: "SELECT DISTINCT fingerprint FROM ocr_page WHERE source_id = ?", arguments: [sourceID.uuidString]) {
                    let stored: String = row["fingerprint"]
                    if !IndexingService.matches(stored: stored, current: fingerprint) {
                        try db.execute(sql: "DELETE FROM ocr_page WHERE source_id = ? AND fingerprint = ?", arguments: [sourceID.uuidString, stored])
                    }
                }
            }
            return found
        }
    }

    func saveOCR(_ page: OCRPage, sourceID: UUID, pageIndex: Int, fingerprint: String) async throws {
        let lines = String(decoding: try JSONEncoder().encode(page.lines), as: UTF8.self)
        try await ocr.write { db in
            try db.execute(sql: "INSERT OR REPLACE INTO ocr_page(source_id, page_index, fingerprint, text, lines) VALUES (?,?,?,?,?)",
                           arguments: [sourceID.uuidString, pageIndex, fingerprint, page.text, lines])
        }
    }

    /// Drops recognized text for sources that no longer exist.
    func pruneOCR(keeping known: Set<String>) async throws {
        try await ocr.write { db in
            for id in try String.fetchAll(db, sql: "SELECT DISTINCT source_id FROM ocr_page") where !known.contains(id) {
                try db.execute(sql: "DELETE FROM ocr_page WHERE source_id = ?", arguments: [id])
            }
        }
    }
}

nonisolated extension IndexWriter {
    static func replaceOutline(_ db: Database, sourceID: UUID, entries: [BookOutline.Entry]) throws {
        let key = sourceID.uuidString
        try db.execute(sql: "DELETE FROM outline WHERE source_id = ?", arguments: [key])
        let insert = try db.cachedStatement(sql: "INSERT INTO outline(source_id, ordinal, level, title, page_index, page_end) VALUES (?,?,?,?,?,?)")
        for e in entries { try insert.execute(arguments: [key, e.ordinal, e.level, e.title, e.pageIndex, e.pageEnd]) }
    }

    static func outline(_ db: Database, sourceID: UUID, maxLevel: Int = BookOutline.maxLevel) throws -> [BookOutline.Entry] {
        try Row.fetchAll(db, sql: """
            SELECT ordinal, level, title, page_index, page_end FROM outline WHERE source_id = ? AND level <= ? ORDER BY ordinal
            """, arguments: [sourceID.uuidString, maxLevel])
            .map { BookOutline.Entry(ordinal: $0["ordinal"], level: $0["level"], title: $0["title"], pageIndex: $0["page_index"], pageEnd: $0["page_end"]) }
    }

    /// An already indexed PDF gets its outline and chapter headings without its text being read again: the outline
    /// is replaced, each passage whose chapter differs is re-headed (FTS5 external content needs the old values to
    /// delete a row), and the state records which outline reader did it.
    static func applyOutline(_ db: Database, sourceID: UUID, entries: [BookOutline.Entry], chapters: [String?]) throws {
        let key = sourceID.uuidString
        try replaceOutline(db, sourceID: sourceID, entries: entries)
        let delete = try db.cachedStatement(sql: "INSERT INTO passage_fts(passage_fts, rowid, text, heading) VALUES('delete', ?, ?, ?)")
        let insert = try db.cachedStatement(sql: "INSERT INTO passage_fts(rowid, text, heading) VALUES (?, ?, ?)")
        let update = try db.cachedStatement(sql: "UPDATE passage SET heading = ? WHERE id = ?")
        let rows = try Row.fetchAll(db, sql: "SELECT id, page_index, text, heading FROM passage WHERE source_id = ?", arguments: [key])
        for row in rows {
            let id: Int64 = row["id"], text: String = row["text"], old: String? = row["heading"]
            let page: Int? = row["page_index"]
            let heading = page.flatMap { chapters.indices.contains($0) ? chapters[$0] : nil }
            guard heading != old else { continue }
            try delete.execute(arguments: [id, text, old])
            try insert.execute(arguments: [id, text, heading])
            try update.execute(arguments: [heading, id])
        }
        try db.execute(sql: "UPDATE index_state SET outline_version = ? WHERE source_id = ?", arguments: [BookOutline.version, key])
    }

    static func insertPages(_ db: Database, sourceID: UUID, pages: [PageText]) throws {
        let insert = try db.cachedStatement(sql: """
            INSERT OR REPLACE INTO page_text(source_id, page_index, label, origin, quality, failing, text) VALUES (?,?,?,?,?,?,?)
            """)
        for p in pages {
            try insert.execute(arguments: [sourceID.uuidString, p.pageIndex, p.label, p.origin.rawValue, p.quality, p.failing, p.text])
        }
    }

    /// OCR landed for one page: its old passages go and the recognized ones come in, with the page's readable text.
    static func replacePage(_ db: Database, sourceID: UUID, pageIndex: Int, text: String, passages: [ExtractedPassage]) throws {
        let key = sourceID.uuidString
        for row in try Row.fetchAll(db, sql: "SELECT id, text, heading FROM passage WHERE source_id = ? AND page_index = ?", arguments: [key, pageIndex]) {
            let id: Int64 = row["id"], old: String = row["text"], heading: String? = row["heading"]
            try db.execute(sql: "INSERT INTO passage_fts(passage_fts, rowid, text, heading) VALUES('delete', ?, ?, ?)", arguments: [id, old, heading])
            try db.execute(sql: "DELETE FROM passage WHERE id = ?", arguments: [id])
        }
        let next = try Int.fetchOne(db, sql: "SELECT COALESCE(MAX(ordinal), -1) + 1 FROM passage WHERE source_id = ?", arguments: [key]) ?? 0
        try insert(db, sourceID: sourceID, isCode: false, passages: passages, firstOrdinal: next)
        try db.execute(sql: "UPDATE page_text SET origin = 'ocr', failing = 0, text = ? WHERE source_id = ? AND page_index = ?",
                       arguments: [text, key, pageIndex])
    }
}
