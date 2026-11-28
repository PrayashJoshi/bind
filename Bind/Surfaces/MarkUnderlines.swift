import AppKit

/// Draws marks' lines under their text in a TextKit 2 text view. `NSTextLayoutManager` draws background rendering
/// attributes but not underline ones (checked off-screen in `MarkPillAndBookTests`), so the tint stays a rendering
/// attribute and the line is drawn here. A transparent subview of the text view: it scrolls with the text, takes no
/// clicks, and never touches the text storage. Only lines in the laid-out viewport are drawn.
///
/// Owned by `TextDecorationLayer`, for text, code and notes.
final class MarkUnderlineView: NSView {
    struct Line: Equatable {
        var range: NSRange
        var color: NSColor
        var dashed: Bool
    }

    private weak var textView: NSTextView?
    var lines: [Line] = [] {
        didSet { if lines != oldValue { needsDisplay = true } }
    }

    init(textView: NSTextView) {
        self.textView = textView
        super.init(frame: textView.bounds)
        autoresizingMask = [.width, .height]
        textView.addSubview(self)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func draw(_ dirtyRect: NSRect) {
        guard let textView, let manager = textView.textLayoutManager, let content = manager.textContentManager, !lines.isEmpty else { return }
        let origin = textView.textContainerOrigin
        let documentStart = manager.documentRange.location
        // The laid-out viewport as character offsets, so lines off screen cost one comparison each.
        let shown = manager.textViewportLayoutController.viewportRange.map { viewport in
            NSRange(location: content.offset(from: documentStart, to: viewport.location), length: content.offset(from: viewport.location, to: viewport.endLocation))
        }
        let thickness: CGFloat = 1.5
        for line in lines {
            if let shown, line.range.location > NSMaxRange(shown) || NSMaxRange(line.range) < shown.location { continue }
            guard let start = content.location(documentStart, offsetBy: line.range.location),
                  let end = content.location(start, offsetBy: line.range.length),
                  let range = NSTextRange(location: start, end: end) else { continue }
            let path = NSBezierPath()
            path.lineWidth = thickness
            if line.dashed { path.setLineDash([3, 2], count: 2, phase: 0) }
            manager.enumerateTextSegments(in: range, type: .standard, options: []) { _, frame, baseline, _ in
                let y = origin.y + frame.minY + baseline + 2.5
                guard frame.width > 0 else { return true }
                path.move(to: NSPoint(x: origin.x + frame.minX, y: y))
                path.line(to: NSPoint(x: origin.x + frame.maxX, y: y))
                return true
            }
            line.color.setStroke()
            path.stroke()
        }
    }
}
