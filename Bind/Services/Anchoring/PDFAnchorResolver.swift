import CoreGraphics
import Foundation

/// Per-page text for PDF resolution. Tests and the index supply their own; the app backs it with a background document.
nonisolated public protocol PageTextSource {
    var pageCount: Int { get }
    func pageText(_ index: Int) -> String?
}

nonisolated public struct PDFAnchorResolution: Sendable, Equatable {
    public let pageIndex: Int?
    /// Range into that page's text (`page.string`). Zero-length when resolved through stored quads.
    public let resolution: AnchorResolution
    /// Stored page quads are still valid (fingerprint unchanged); no text search happened.
    public let usedStoredQuads: Bool
    public static let orphaned = PDFAnchorResolution(pageIndex: nil, resolution: .orphaned, usedStoredQuads: false)
}

nonisolated public struct PDFAnchorResolver {
    public let source: PageTextSource

    public init(source: PageTextSource) { self.source = source }

    /// `fingerprintUnchanged`: the PDF is byte-identical in size/mtime to when the anchor was captured.
    public func resolve(_ anchor: Anchor, fingerprintUnchanged: Bool) -> PDFAnchorResolution {
        var page: (index: Int, quads: [CGRect])?
        var quote: (exact: String, prefix: String, suffix: String)?
        var position: NSRange?
        for selector in anchor.selectors {
            switch selector {
            case let .pdfPage(index, _, quads): if page == nil { page = (index, quads) }
            case let .textQuote(e, p, s): if quote == nil { quote = (e, p, s) }
            case let .textPosition(start, end): if position == nil, end >= start { position = NSRange(location: start, length: end - start) }
            default: break
            }
        }
        // Unchanged file: the stored page and quads are the answer (also the only answer for scanned pages).
        if fingerprintUnchanged, let page, !page.quads.isEmpty, page.index >= 0, page.index < source.pageCount {
            return PDFAnchorResolution(pageIndex: page.index, resolution: .exact(NSRange(location: 0, length: 0)), usedStoredQuads: true)
        }
        guard let quote, !quote.exact.isEmpty else { return .orphaned }

        let stored = page?.index ?? 0
        var order: [Int] = []
        func add(_ i: Int) { if i >= 0, i < source.pageCount, !order.contains(i) { order.append(i) } }
        add(stored)
        for d in 1...2 { add(stored - d); add(stored + d) }
        for i in 0..<source.pageCount { add(i) }

        for index in order {
            guard let text = source.pageText(index) else { continue }
            let anchorOnPage = Anchor(sourceID: anchor.sourceID, selectors: [
                .textQuote(exact: quote.exact, prefix: quote.prefix, suffix: quote.suffix)
            ] + (index == stored ? position.map { [AnchorSelector.textPosition(start: $0.location, end: NSMaxRange($0))] } ?? [] : []))
            let result = TextAnchorResolver(text: text, profile: .pdf).resolve(anchorOnPage)
            if result != .orphaned { return PDFAnchorResolution(pageIndex: index, resolution: result, usedStoredQuads: false) }
        }
        return .orphaned
    }
}
