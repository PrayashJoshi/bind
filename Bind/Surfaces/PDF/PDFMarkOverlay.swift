import AppKit
import PDFKit

/// Bind's marks over one PDF page: a tint behind the words and a line under them, dashed for the agent's. PDFKit puts
/// one over each page it shows (`PDFPageOverlayViewProvider`); the document is never changed.
///
/// Turned down on the way here: annotations (a press on one is an annotation click, and they're written out with the
/// document), then a `PDFPage` subclass drawing into PDFKit's tiles (a new mark showed only once its tile was drawn
/// again, after a scroll: `annotationsChanged(on:)` doesn't refresh tiles). A view redraws the moment it's told to.
///
@MainActor
final class PDFMarkOverlay: NSView {
    struct Shape: Equatable {
        /// One box per line, in page space.
        var rects: [CGRect]
        var intent: MarkIntent
        var author: MarkAuthor
        /// A crop: a dashed frame around the region, no tint.
        var crop = false

        init(rects: [CGRect], intent: MarkIntent, author: MarkAuthor, crop: Bool = false) {
            self.rects = crop ? rects : Self.lines(rects)
            self.intent = intent
            self.author = author
            self.crop = crop
        }

        /// PDFKit gives a box per text run, so a line has gaps where the runs meet. Boxes on the same line, no more
        /// than a line's height apart, become one.
        static func lines(_ rects: [CGRect]) -> [CGRect] {
            var lines: [CGRect] = []
            for rect in rects.filter({ $0.width > 0 && $0.height > 0 }).sorted(by: { ($0.midY, -$0.minX) > ($1.midY, -$1.minX) }) {
                if let last = lines.last {
                    let shared = min(last.maxY, rect.maxY) - max(last.minY, rect.minY)
                    let gap = rect.minX - last.maxX
                    if shared > 0.5 * min(last.height, rect.height), gap <= max(last.height, rect.height) {
                        lines[lines.count - 1] = last.union(rect)
                        continue
                    }
                }
                lines.append(rect)
            }
            return lines
        }
    }

    private weak var pdfView: PDFView?
    private weak var page: PDFPage?
    var shapes: [Shape] = [] {
        didSet { if shapes != oldValue { needsDisplay = true } }
    }
    /// The region an ⌥-drag is drawing, in page space.
    var pendingCrop: CGRect? {
        didSet { if pendingCrop != oldValue { needsDisplay = true } }
    }

    init(pdfView: PDFView, page: PDFPage) {
        self.pdfView = pdfView
        self.page = page
        super.init(frame: .zero)
        appearance = NSAppearance(named: .aqua)        // drawn on light paper always; `PDFDarkPages` recolours the view
        wantsLayer = true
        layerContentsRedrawPolicy = .duringViewResize
        compositingFilter = CIFilter(name: "CIMultiplyBlendMode")       // the words under a tint stay as dark
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    /// Selection, clicks and the cursor stay PDFKit's.
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func draw(_ dirtyRect: NSRect) {
        guard !shapes.isEmpty || pendingCrop != nil, let pdfView, let page, let context = NSGraphicsContext.current?.cgContext else { return }
        // Page space to this view, from three points: PDFKit's conversion covers the zoom, the crop box and rotation.
        func local(_ point: CGPoint) -> CGPoint { convert(pdfView.convert(point, from: page), from: pdfView) }
        let o = local(.zero), x = local(CGPoint(x: 1, y: 0)), y = local(CGPoint(x: 0, y: 1))
        let pageToView = CGAffineTransform(a: x.x - o.x, b: x.y - o.y, c: y.x - o.x, d: y.y - o.y, tx: o.x, ty: o.y)
        // Window points per view point: 1 unless something between (a magnifying scroll view) scales this view.
        let magnification = max(0.01, convert(NSSize(width: 1, height: 0), to: nil).width)
        context.saveGState()
        defer { context.restoreGState() }
        context.concatenate(pageToView)
        let zoom = hypot(pageToView.a, pageToView.b) * magnification
        Self.draw(shapes, in: context, zoom: zoom)
        if let pendingCrop {
            context.setLineWidth(1 / zoom)
            context.setLineDash(phase: 0, lengths: [4 / zoom, 3 / zoom])
            context.setStrokeColor(NSColor.controlAccentColor.cgColor)
            context.stroke(pendingCrop)
        }
    }

    /// Draws in page space. `zoom` is screen points per page point, so lines keep their width on screen.
    /// One fill per tint and one stroke per line style, not one per mark: 200 marks on a page drew in 7.8 ms mark by
    /// mark (Release, 2x).
    static func draw(_ shapes: [Shape], in context: CGContext, zoom rawZoom: CGFloat) {
        let zoom = max(0.01, rawZoom)
        let width = 1.5 / zoom
        // Rects by style first, in first-seen order so overlaps keep their drawing order; colours resolved once a style.
        var styles: [DecorationStyle] = [], rectsByStyle: [DecorationStyle: [CGRect]] = [:]
        var frames: [(CGColor, [CGRect])] = []
        for shape in shapes where shape.crop {
            NSAppearance(named: .aqua)?.performAsCurrentDrawingAppearance {
                frames.append((BindStyle.Color.markNS(shape.intent).cgColor, shape.rects))
            }
        }
        for shape in shapes where !shape.crop {
            let style = DecorationStyle.mark(intent: shape.intent, author: shape.author)
            if rectsByStyle[style] == nil { styles.append(style) }
            rectsByStyle[style, default: []] += shape.rects
        }
        var tints: [(CGColor, [CGRect])] = [], lines: [(dashed: Bool, color: CGColor, rects: [CGRect])] = []
        NSAppearance(named: .aqua)?.performAsCurrentDrawingAppearance {
            for style in styles {
                let rects = rectsByStyle[style] ?? []
                if style.color != .clear { tints.append((style.color.cgColor, rects)) }
                let dashed = style.underline?.style.contains(.patternDash) ?? false
                lines.append((dashed, (style.underline?.color ?? .labelColor).cgColor, rects))
            }
        }
        context.setBlendMode(.multiply)          // as the layer's filter does on screen
        for (tint, rects) in tints {
            context.setFillColor(tint)
            context.fill(rects)
        }
        context.setBlendMode(.normal)
        context.setLineWidth(width)
        for line in lines {
            context.setLineDash(phase: 0, lengths: line.dashed ? [3 / zoom, 2 / zoom] : [])
            context.setStrokeColor(line.color)
            for rect in line.rects {
                context.move(to: CGPoint(x: rect.minX, y: rect.minY + width))
                context.addLine(to: CGPoint(x: rect.maxX, y: rect.minY + width))
            }
            context.strokePath()
        }
        // Crops: a dashed frame in the intent's colour.
        context.setLineDash(phase: 0, lengths: [4 / zoom, 3 / zoom])
        for (color, rects) in frames {
            context.setStrokeColor(color)
            context.stroke(rects.first ?? .zero)
            for rect in rects.dropFirst() { context.stroke(rect) }
        }
    }
}
