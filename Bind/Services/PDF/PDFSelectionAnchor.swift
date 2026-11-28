import CoreGraphics
import Foundation

/// Builds the anchor of a PDF selection from the page's readable text, and maps between OCR line rects and
/// positions in OCR text. Pure, so the surface can call it on the main thread inside its 2 ms budget.
nonisolated enum PDFSelectionAnchor {
    static let contextLength = 32
    static let maxQuoteLength = 4096

    /// Page selector first, then the quote with up to 32 UTF-16 units either side, then the page-local position.
    static func make(sourceID: UUID, pageIndex: Int, label: String?, quads: [CGRect], text: NSString, range: NSRange) -> Anchor? {
        var range = NSIntersectionRange(range, NSRange(location: 0, length: text.length))
        let spaces = CharacterSet.whitespacesAndNewlines
        while range.length > 0, let s = Unicode.Scalar(text.character(at: range.location)), spaces.contains(s) { range.location += 1; range.length -= 1 }
        while range.length > 0, let s = Unicode.Scalar(text.character(at: NSMaxRange(range) - 1)), spaces.contains(s) { range.length -= 1 }
        guard range.length > 0 else { return nil }
        let exact = NSRange(location: range.location, length: boundary(text, range.location + min(range.length, maxQuoteLength), back: true) - range.location)
        let before = boundary(text, max(0, range.location - contextLength), back: false)
        let after = boundary(text, min(text.length, NSMaxRange(range) + contextLength), back: true)
        return Anchor(sourceID: sourceID, selectors: [
            .pdfPage(index: pageIndex, label: label, quads: quads),
            .textQuote(exact: text.substring(with: exact),
                       prefix: text.substring(with: NSRange(location: before, length: range.location - before)),
                       suffix: text.substring(with: NSRange(location: NSMaxRange(range), length: after - NSMaxRange(range)))),
            .textPosition(start: range.location, end: NSMaxRange(range))
        ])
    }

    /// The nearest composed-character boundary to `index`, moving back or forward off the middle of a cluster.
    private static func boundary(_ text: NSString, _ index: Int, back: Bool) -> Int {
        guard index > 0, index < text.length else { return min(max(index, 0), text.length) }
        let cluster = text.rangeOfComposedCharacterSequence(at: index)
        return cluster.location == index ? index : (back ? cluster.location : NSMaxRange(cluster))
    }

    /// The span of OCR text under a selection's line rects: lines that share a row with a rect, cut in
    /// proportion to where the rect starts and ends along the line, then moved to the nearest word edges.
    static func span(of quads: [CGRect], in page: OCRPage) -> NSRange? {
        var low = Int.max, high = Int.min
        for quad in quads {
            for line in page.lines where line.length > 0 && line.rect.width > 0 {
                let overlap = min(quad.maxY, line.rect.maxY) - max(quad.minY, line.rect.minY)
                guard overlap > 0.5 * min(quad.height, line.rect.height), quad.maxX > line.rect.minX, quad.minX < line.rect.maxX else { continue }
                let from = max(0, min(1, (quad.minX - line.rect.minX) / line.rect.width))
                let to = max(0, min(1, (quad.maxX - line.rect.minX) / line.rect.width))
                low = min(low, line.location + Int((from * CGFloat(line.length)).rounded()))
                high = max(high, line.location + Int((to * CGFloat(line.length)).rounded()))
            }
        }
        guard low < high else { return nil }
        let text = page.text as NSString
        let start = wordEdge(text, near: low, start: true), end = wordEdge(text, near: high, start: false)
        return start < end ? NSRange(location: start, length: end - start) : NSRange(location: low, length: high - low)
    }

    /// One rect per OCR line the range touches, cut in proportion. The inverse of `span`.
    static func rects(of range: NSRange, in page: OCRPage) -> [CGRect] {
        page.lines.compactMap { line in
            let hit = NSIntersectionRange(range, NSRange(location: line.location, length: line.length))
            guard hit.length > 0, line.length > 0 else { return nil }
            let from = CGFloat(hit.location - line.location) / CGFloat(line.length)
            let width = CGFloat(hit.length) / CGFloat(line.length)
            return CGRect(x: line.rect.minX + from * line.rect.width, y: line.rect.minY, width: width * line.rect.width, height: line.rect.height)
        }
    }

    /// The closest start (or end) of a word to `index`, looking both ways. Proportional cuts land a letter or two off.
    private static func wordEdge(_ text: NSString, near index: Int, start: Bool) -> Int {
        let spaces = CharacterSet.whitespacesAndNewlines
        func isSpace(_ i: Int) -> Bool { i < 0 || i >= text.length || Unicode.Scalar(text.character(at: i)).map(spaces.contains) ?? false }
        func isEdge(_ i: Int) -> Bool { start ? (isSpace(i - 1) && !isSpace(i)) : (!isSpace(i - 1) && isSpace(i)) }
        for distance in 0...text.length {
            if index - distance >= 0, isEdge(index - distance) { return index - distance }
            if index + distance <= text.length, isEdge(index + distance) { return index + distance }
        }
        return index
    }
}

/// Where a saved mark sits in the file as it is now.
nonisolated enum PDFMarkPlacement: Sendable, Equatable {
    /// Page-space rects to draw: the stored ones, or the lines of recognized text the quote was found in.
    case quads(page: Int, [CGRect])
    /// Found again in a page's text layer; the surface turns the range into rects through PDFKit.
    case range(page: Int, NSRange)
    case orphaned
}

nonisolated enum PDFMarkResolver {
    /// Stored rects while the file is no newer than the mark; otherwise the quote, searched in readable text.
    /// Reads the index and maybe the file, so call it off the main thread.
    static func place(_ marks: [MarkRecord], database: IndexDatabase, sourceID: UUID, url: URL?) async -> [UUID: PDFMarkPlacement] {
        dispatchPrecondition(condition: .notOnQueue(.main))
        // Not `URL.resourceValues`: a URL caches them, and this one may have been read before the file changed.
        let modified = url.flatMap { try? FileManager.default.attributesOfItem(atPath: $0.path)[.modificationDate] as? Date }
        let resolver = PDFAnchorResolver(source: ReadablePageSource(database: database, sourceID: sourceID, url: url))
        var placed: [UUID: PDFMarkPlacement] = [:]
        var found: [(id: UUID, page: Int, range: NSRange)] = []
        for mark in marks {
            // A crop is a region, not words: it stays on its page (the surface orphans it if the page is gone).
            if mark.cropAssetID != nil, let page = mark.anchor.pageIndex,
               case let .pdfPage(_, _, quads)? = mark.anchor.selectors.first(where: { if case .pdfPage = $0 { true } else { false } }) {
                placed[mark.id] = .quads(page: page, quads)
                continue
            }
            let result = resolver.resolve(mark.anchor, fingerprintUnchanged: modified.map { $0 <= mark.createdAt } ?? true)
            guard let page = result.pageIndex else { placed[mark.id] = .orphaned; continue }
            if result.usedStoredQuads, case let .pdfPage(_, _, quads)? = mark.anchor.selectors.first(where: { if case .pdfPage = $0 { true } else { false } }) {
                placed[mark.id] = .quads(page: page, quads)
            } else if let range = result.resolution.range {
                found.append((mark.id, page, range))
            } else {
                placed[mark.id] = .orphaned
            }
        }
        // A quote found on a recognized page is drawn from its OCR lines; PDFKit knows nothing of that text.
        let recognized = (try? await database.ocrPages(sourceID: sourceID, pages: found.map(\.page), fingerprint: nil)) ?? [:]
        let origins = (try? await database.pageTexts(sourceID: sourceID, pages: found.map(\.page))) ?? [:]
        for item in found {
            if origins[item.page]?.origin == .ocr, let ocr = recognized[item.page] {
                placed[item.id] = .quads(page: item.page, PDFSelectionAnchor.rects(of: item.range, in: ocr))
            } else {
                placed[item.id] = .range(page: item.page, item.range)
            }
        }
        return placed
    }
}
