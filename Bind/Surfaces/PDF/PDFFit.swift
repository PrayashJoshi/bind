import CoreGraphics
import Foundation

/// Bind's own page scale for PDFs. `PDFView.autoScales` costs about 400 ms on the first draw of a long book;
/// a fixed scale costs about 20 ms, so Bind works the scale out itself.
///
/// MVP: fit page lasts while the tab is open. A saved position holds an explicit scale or nothing (fit width).
nonisolated enum PDFFit {
    enum Mode: Sendable, Equatable {
        /// The page fills the width of the view. The default.
        case width
        /// The whole page is visible.
        case page
        /// The reader zoomed: the scale is theirs and a resize leaves it alone.
        case custom
    }

    /// Fit width goes by the widest of the first few pages, so a book with a wide cover doesn't change scale on page 2.
    static let sampledPages = 8

    /// A page's size as displayed: its crop box with its rotation applied.
    static func displaySize(_ box: CGRect, rotation: Int) -> CGSize {
        abs(rotation) % 180 == 90 ? CGSize(width: box.height, height: box.width) : box.size
    }

    /// Nil for `.custom`, or when there is nothing to measure yet. `margins` is the space PDFKit leaves around a
    /// page (`pageBreakMargins`), counted both scaled and unscaled so the page never spills into a scroller.
    static func scale(_ mode: Mode, view: CGSize, pages: [CGSize], current: CGSize?, margins: CGSize) -> CGFloat? {
        guard mode != .custom, view.width > 0, let widest = pages.map(\.width).max(), widest > 0 else { return nil }
        func fit(_ available: CGFloat, _ length: CGFloat, _ margin: CGFloat) -> CGFloat {
            min(available / (length + margin), (available - margin) / length)
        }
        let byWidth = fit(view.width, widest, margins.width)
        guard mode == .page, let page = current ?? pages.first, page.height > 0, view.height > 0 else { return max(byWidth, 0.05) }
        return max(min(fit(view.width, page.width, margins.width), fit(view.height, page.height, margins.height)), 0.05)
    }
}
