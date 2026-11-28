import Foundation
import PDFKit

/// One PDF page as read from its text layer, with the quality verdict that decides whether it needs OCR.
nonisolated struct ExtractedPage: Sendable, Equatable {
    var index: Int
    var label: String?
    var text: String
    var verdict: PageTextQuality.Verdict
}

/// PDF text layer. Uses its own `PDFDocument` (never the displayed one), 40 pages per autoreleasepool batch.
/// Each batch opens a fresh document: PDFKit caches every page read on the document (about 0.3 MB per page),
/// so one long-lived instance reaches hundreds of MB on a big book. Opening costs about 2 ms.
/// The index reads pages (`extractPages`) and cuts passages from each page's readable text itself, because that
/// text may be saved OCR. The passage form below is the same thing for a caller with no OCR store.
nonisolated struct PDFPassageExtractor: PassageExtractor {
    /// 2: every PDF is re-read once for its `page_text`, labels and quality.
    let version = 2
    static let batchSize = 40

    func extract(_ source: SourceRecord, url: URL) async throws -> [ExtractedPassage] {
        let box = Collector()
        try await extract(source, url: url) { await box.add($0) }
        return await box.passages
    }

    /// Near-empty pages yield an empty `ocr` passage (`needsOCR`); broken-text pages keep their layer passages.
    func extract(_ source: SourceRecord, url: URL, emit: @Sendable ([ExtractedPassage]) async throws -> Void) async throws {
        try await extractPages(url: url) { pages in
            try await emit(pages.flatMap { page in
                page.verdict.isEmpty
                    ? [ExtractedPassage(pageIndex: page.index, heading: nil, start: 0, end: 0, origin: .ocr, text: "")]
                    : Self.passages(page: page.index, text: page.text, origin: .text, heading: nil)
            })
        }
    }

    func extractPages(url: URL, emit: @Sendable ([ExtractedPage]) async throws -> Void) async throws {
        guard let pageCount = PDFDocument(url: url)?.pageCount else { throw CocoaError(.fileReadCorruptFile) }
        var first = 0
        while first < pageCount {
            try Task.checkCancellation()
            let last = min(first + Self.batchSize, pageCount)
            var batch: [ExtractedPage] = []
            try autoreleasepool {
                guard let document = PDFDocument(url: url) else { throw CocoaError(.fileReadCorruptFile) }
                for index in first..<last {
                    let page = document.page(at: index)
                    let string = page?.string ?? ""
                    batch.append(ExtractedPage(index: index, label: page?.label, text: string, verdict: PageTextQuality.check(string)))
                }
            }
            try await emit(batch)
            first = last
        }
    }

    /// Passages of one page. Offsets are into that page's readable text.
    static func passages(page: Int, text: String, origin: ExtractedPassage.Origin, heading: String?) -> [ExtractedPassage] {
        let ns = text as NSString
        return PassageSplitter.split(ns, in: NSRange(location: 0, length: ns.length)).map {
            ExtractedPassage(pageIndex: page, heading: heading, start: $0.location, end: NSMaxRange($0), origin: origin, text: ns.substring(with: $0))
        }
    }

    private actor Collector {
        var passages: [ExtractedPassage] = []
        func add(_ batch: [ExtractedPassage]) { passages += batch }
    }
}
