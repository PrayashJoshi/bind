import Foundation
import GRDB
import PDFKit

/// The readable text of PDF pages, for everything that reads a PDF: the agent's tools, the context block, find
/// and anchors. It comes from `page_text` in the index. A source that isn't indexed yet falls back to its text
/// layer for that call, from its own `PDFDocument` (never the displayed one), and says so (`checked == false`).
nonisolated struct ReadableText: Sendable {
    static let shared = ReadableText(database: IndexingService.shared.database)

    let database: IndexDatabase

    @concurrent
    func pages(sourceID: UUID?, url: URL?, indices: [Int]) async -> [Int: PageText] {
        var found = (try? await sourceID.asyncMap { try await database.pageTexts(sourceID: $0, pages: indices) }) ?? [:]
        let missing = indices.filter { found[$0] == nil }
        guard !missing.isEmpty, let url, let document = PDFDocument(url: url) else { return found }
        for index in missing {
            guard let page = document.page(at: index) else { continue }
            found[index] = PageText(pageIndex: index, label: page.label, origin: .layer, quality: nil, failing: false, checked: false, text: page.string ?? "")
        }
        return found
    }

    func page(sourceID: UUID?, url: URL?, index: Int) async -> PageText? {
        await pages(sourceID: sourceID, url: url, indices: [index])[index]
    }

    @concurrent
    func pageCount(sourceID: UUID?, url: URL?) async -> Int {
        if let sourceID, let count = try? await database.pageTextCount(sourceID: sourceID), count > 0 { return count }
        return url.flatMap { PDFDocument(url: $0) }?.pageCount ?? 0
    }
}

private extension Optional {
    nonisolated func asyncMap<T>(_ transform: (Wrapped) async throws -> T) async rethrows -> T? {
        switch self {
        case .some(let value): try await transform(value)
        case .none: nil
        }
    }
}

/// The same text, read synchronously one page at a time, for `PDFAnchorResolver`. Call it off the main thread.
nonisolated final class ReadablePageSource: PageTextSource {
    private let database: IndexDatabase
    private let sourceID: UUID
    private let url: URL?
    private lazy var document: PDFDocument? = url.flatMap { PDFDocument(url: $0) }
    private(set) lazy var pageCount: Int = {
        let indexed = (try? database.writer.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM page_text WHERE source_id = ?", arguments: [sourceID.uuidString]) }) ?? 0
        return indexed > 0 ? indexed : (document?.pageCount ?? 0)
    }()

    init(database: IndexDatabase, sourceID: UUID, url: URL?) {
        self.database = database; self.sourceID = sourceID; self.url = url
    }

    func pageText(_ index: Int) -> String? {
        dispatchPrecondition(condition: .notOnQueue(.main))
        let stored = try? database.writer.read {
            try String.fetchOne($0, sql: "SELECT text FROM page_text WHERE source_id = ? AND page_index = ?", arguments: [sourceID.uuidString, index])
        }
        return stored ?? document?.page(at: index)?.string
    }
}
