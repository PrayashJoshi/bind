import AppKit

/// What every format reader implements (PDF, Markdown, code, web, stages). The shell only talks to this.
@MainActor public protocol DocumentSurface: AnyObject {
    var sourceID: UUID { get }
    var viewController: NSViewController { get }
    var selection: AsyncStream<SelectionSnapshot?> { get }
    func reveal(_ anchor: Anchor, flash: Bool)
    func setDecorations(_ decorations: [Decoration])
    /// The source's marks, shared with the pill and the Marks tab. Surfaces that don't draw marks yet ignore it.
    func attach(_ book: MarkBook)
    /// Whether this surface draws its marks and the pill may offer to make one. Both kinds show it when the button
    /// comes up after a mouse selection.
    var marksMode: MarksMode { get }
    /// ⌘' and ⇧⌘': moves to the next (or previous) mark, wrapping, and returns the line its pill goes under.
    func revealMark(forward: Bool) -> (id: UUID, rectInWindow: CGRect)?
    /// The line a mark's pill goes under, if the mark is drawn here.
    func rectInWindow(ofMark id: UUID) -> CGRect?
    /// After a mark is made from the selection, so its colour shows.
    func collapseSelection()
    /// Read-only surfaces: a click on a mark (not a drag) calls `action` with the mark and its rect in the window.
    func onMarkClick(_ action: @escaping (UUID, CGRect) -> Void)
    func readingPosition() -> ReadingPosition
    func citationPosition() -> ReadingPosition          // the place a link to here should name
    func restore(_ position: ReadingPosition)
    func focus()                                        // make the content view first responder
    func prepareForClose() async                        // flush anything pending
}

extension DocumentSurface {
    func citationPosition() -> ReadingPosition { readingPosition() }
    func attach(_ book: MarkBook) {}
    var marksMode: MarksMode { .none }
    func revealMark(forward: Bool) -> (id: UUID, rectInWindow: CGRect)? { nil }
    func rectInWindow(ofMark id: UUID) -> CGRect? { nil }
    func collapseSelection() {}
    func onMarkClick(_ action: @escaping (UUID, CGRect) -> Void) {}
}

/// How a surface takes part in marks.
public enum MarksMode: Sendable {
    /// No marks (images, placeholders).
    case none
    /// Read-only (PDF).
    case reading
    /// Editable (notes, text, code): typing hides the pill, so it never gets in the way of writing.
    case writing
}

nonisolated public struct SelectionSnapshot: Sendable {
    public let text: String
    public let anchor: Anchor
    public let rectInWindow: CGRect
    /// The text came from a PDF text layer that failed the quality check and has not been recognized yet.
    public let textIsUnreliable: Bool
    /// The selection's first and last lines in the window, so the pill can sit under the end the pointer let go at.
    public let edgeLines: [CGRect]
    /// A mark the selection overlaps, the first in reading order. One mark per span: its pill opens instead.
    public let touchingMarkID: UUID?
    public init(text: String, anchor: Anchor, rectInWindow: CGRect, textIsUnreliable: Bool = false, edgeLines: [CGRect] = [], touchingMarkID: UUID? = nil) {
        self.text = text; self.anchor = anchor; self.rectInWindow = rectInWindow; self.textIsUnreliable = textIsUnreliable
        self.edgeLines = edgeLines; self.touchingMarkID = touchingMarkID
    }
}

nonisolated public struct Decoration: Sendable, Hashable {
    public let id: UUID
    public let anchor: Anchor
    public let style: DecorationStyle
    public init(id: UUID = UUID(), anchor: Anchor, style: DecorationStyle) {
        self.id = id; self.anchor = anchor; self.style = style
    }
}

nonisolated public enum DecorationStyle: Sendable, Hashable {
    /// A mark: a tint of the intent's colour and a line under it, dashed when the agent made it.
    case mark(intent: MarkIntent, author: MarkAuthor)
    case flash, searchHit
}

nonisolated public enum ReadingPosition: Codable, Sendable, Hashable {
    case text(utf16Offset: Int)
    case pdf(pageIndex: Int, pointInPage: CGPoint, scale: CGFloat?)
    case web(url: String, scrollY: Double)
}

extension ReadingPosition {
    /// Only long documents are worth remembering across launches. Text positions last for the session.
    var persists: Bool {
        if case .text = self { return false }
        return true
    }
}

extension DecorationStyle {
    /// Shared tint for surfaces that draw backgrounds. A mark's agent version has no tint, only its dashed line.
    var color: NSColor {
        switch self {
        case .flash: return .systemYellow.withAlphaComponent(0.5)
        case .searchHit: return .systemOrange.withAlphaComponent(0.4)
        case .mark(let intent, let author): return author == .agent ? .clear : BindStyle.Color.markTintNS(intent)
        }
    }

    /// The line under a mark, if the style has one.
    var underline: (color: NSColor, style: NSUnderlineStyle)? {
        guard case let .mark(intent, author) = self else { return nil }
        return (BindStyle.Color.markNS(intent), author == .agent ? [.single, .patternDash] : .single)
    }
}
