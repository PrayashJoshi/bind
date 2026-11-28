import Foundation

nonisolated struct ExtractedPassage: Sendable, Equatable {
    enum Origin: String, Sendable { case text, ocr }

    var pageIndex: Int?
    /// Heading path joined with ' › ' (Markdown) or the file's rel_path (code).
    var heading: String?
    /// UTF-16 offsets into the canonical text (PDF: into the readable text of `pageIndex`, its layer or its OCR text).
    var start: Int
    var end: Int
    var origin: Origin = .text
    var text: String

    /// A scanned PDF page without a text layer: an empty `ocr` passage that queues OCR instead of being stored.
    var needsOCR: Bool { origin == .ocr && text.isEmpty }
}

nonisolated protocol PassageExtractor: Sendable {
    var version: Int { get }
    func extract(_ source: SourceRecord, url: URL) async throws -> [ExtractedPassage]
    /// Delivers passages in batches so large sources become searchable while they are still being read.
    /// Single-shot extractors get the default (one batch); `PDFPassageExtractor` emits per page batch.
    func extract(_ source: SourceRecord, url: URL, emit: @Sendable ([ExtractedPassage]) async throws -> Void) async throws
}

extension PassageExtractor {
    func extract(_ source: SourceRecord, url: URL, emit: @Sendable ([ExtractedPassage]) async throws -> Void) async throws {
        try await emit(try await extract(source, url: url))
    }
}

nonisolated enum Extractors {
    /// Kinds that become passages. Excalidraw, artifact, untitled, settings, library and web are skipped.
    static func extractor(for kind: DocumentKind) -> (any PassageExtractor)? {
        switch kind {
        case .pdf: PDFPassageExtractor()
        case .markdown, .plainText: TextPassageExtractor()
        case .code: CodePassageExtractor()
        case .html: HTMLPassageExtractor()
        default: nil
        }
    }

    static func readText(_ url: URL) throws -> String {
        let data = try Data(contentsOf: url)
        let decoded = TextFileCodec.decode(data)
        guard !TextFileCodec.looksBinary(data), !decoded.fidelity.replacedInvalidUTF8 else { throw CocoaError(.fileReadInapplicableStringEncoding) }
        return decoded.text
    }

    static func passages(of text: NSString, in range: NSRange, heading: String?) -> [ExtractedPassage] {
        PassageSplitter.split(text, in: range).map {
            ExtractedPassage(pageIndex: nil, heading: heading, start: $0.location, end: NSMaxRange($0), text: text.substring(with: $0))
        }
    }
}
