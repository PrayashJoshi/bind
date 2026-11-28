import AppKit
import Testing
@testable import Bind

/// Marks group, Part 4.5: marks in notes, on the real engine in a window that is never shown. Also the TextKit 2 facts
/// the shared layer rests on.
@MainActor
struct MarkdownMarkTests {
    struct Opened {
        let surface: MarkdownSurface
        let book: MarkBook
        let textView: NSTextView
        let session: DocumentSession
        let window: NSWindow
    }

    static func open(_ text: String, source: UUID, store: BindMetadataStore) async throws -> Opened {
        let session = DocumentSession(sourceID: source, kind: .markdown)
        session.startEphemeral(text: text)
        let surface = MarkdownSurface(session: session)
        let book = MarkBook(sourceID: source, store: store)
        surface.attach(book)                      // before the view, as the surface store does
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 700), styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = surface.view
        surface.view.frame = NSRect(x: 0, y: 0, width: 900, height: 700)
        var found: NSTextView?
        try await waitUntil {
            func find(_ v: NSView) -> NSTextView? { (v as? NSTextView) ?? v.subviews.lazy.compactMap(find).first }
            found = find(surface.view)
            return found?.string == text && book.isLoaded
        }
        return Opened(surface: surface, book: book, textView: try #require(found), session: session, window: window)
    }

    static func mark(_ quote: String, in text: String, source: UUID, intent: MarkIntent = .revisit) -> MarkRecord {
        let range = (text as NSString).range(of: quote)
        return MarkRecord(sourceID: source, anchor: MarkdownSurface.makeAnchor(sourceID: source, text: text, range: range)!, quote: quote, intent: intent)
    }

    /// The background rendering attribute at a character, if any.
    static func tint(_ tv: NSTextView, at offset: Int) -> NSColor? {
        guard let manager = tv.textLayoutManager, let content = manager.textContentManager,
              let location = content.location(manager.documentRange.location, offsetBy: offset) else { return nil }
        var color: NSColor?
        manager.enumerateRenderingAttributes(from: location, reverse: false) { _, attributes, range in
            if range.contains(location) { color = attributes[.backgroundColor] as? NSColor }
            return false
        }
        return color
    }

    static let note = """
    # Recursion

    A recursive method must have a base case that stops it.

    ## Base cases

    The base case returns without calling itself again.

    Every call moves the input closer to the base case.

    ## Cost

    Each call adds a frame to the stack until the base case is reached.
    """

    // MARK: TextKit 2 facts

    /// The layer's design rests on these: rendering attributes move with the text, and an insert inside one leaves a gap.
    @Test func renderingAttributesFollowEdits() {
        let tv = NSTextView.scrollableTextView().documentView as! NSTextView
        tv.string = String(repeating: "word ", count: 100)
        let manager = tv.textLayoutManager!, content = manager.textContentManager!
        let start = content.location(manager.documentRange.location, offsetBy: 100)!
        manager.addRenderingAttribute(.backgroundColor, value: NSColor.red, for: NSTextRange(location: start, end: content.location(start, offsetBy: 10)!)!)
        tv.insertText("x", replacementRange: NSRange(location: 50, length: 0))
        #expect(Self.tint(tv, at: 100) == nil && Self.tint(tv, at: 101) != nil && Self.tint(tv, at: 110) != nil && Self.tint(tv, at: 111) == nil)
        tv.insertText("y", replacementRange: NSRange(location: 105, length: 0))
        #expect(Self.tint(tv, at: 105) == nil, "the inserted character has no tint: the layer repaints it")
        #expect(Self.tint(tv, at: 104) != nil && Self.tint(tv, at: 106) != nil)
    }

    @Test func exactEditsAreUsedOnlyWhenTheyMatchTheStorage() {
        let wide = TextEdit(location: 75, removedLength: 24, insertedLength: 25)
        #expect(TextDecorationLayer.matches(exact: [TextEdit(location: 84, removedLength: 0, insertedLength: 1)], wide: [wide]))
        #expect(!TextDecorationLayer.matches(exact: [TextEdit(location: 84, removedLength: 0, insertedLength: 2)], wide: [wide]), "a different change in length")
        #expect(!TextDecorationLayer.matches(exact: [TextEdit(location: 20, removedLength: 0, insertedLength: 1)], wide: [wide]), "outside the storage's range")
        #expect(!TextDecorationLayer.matches(exact: [], wide: [wide]), "smart input the engine didn't report")
    }

    // MARK: Notes

    @Test func marksDrawAndTypingAtAnEdgeNeverStretchesThem() async throws {
        let store = BindMetadataStore(inMemory: true), source = UUID()
        try await store.insertTestSource(id: source, name: "Recursion")
        let target = Self.mark("base case returns", in: Self.note, source: source, intent: .explain)
        try await store.addMark(target)
        let opened = try await Self.open(Self.note, source: source, store: store)
        #expect(opened.surface.marksMode == .writing)
        let tv = opened.textView
        try await waitUntil { opened.surface.range(of: target.id) != nil }
        var range = try #require(opened.surface.range(of: target.id))
        #expect((tv.string as NSString).substring(with: range) == "base case returns")
        #expect(Self.tint(tv, at: range.location) != nil && Self.tint(tv, at: range.location - 1) == nil)
        let lines = try #require(tv.subviews.compactMap { $0 as? MarkUnderlineView }.first).lines
        #expect(lines.map(\.range) == [range] && lines.first?.dashed == false, "the line under it is drawn over the engine's view")

        tv.insertText("x", replacementRange: NSRange(location: range.location, length: 0))            // at the start
        tv.insertText("y", replacementRange: NSRange(location: NSMaxRange(range) + 1, length: 0))     // at the end
        range = try #require(opened.surface.range(of: target.id))
        #expect((tv.string as NSString).substring(with: range) == "base case returns", "typing at an edge doesn't grow it")
        #expect(Self.tint(tv, at: range.location - 1) == nil && Self.tint(tv, at: NSMaxRange(range)) == nil)
        tv.insertText("Q", replacementRange: NSRange(location: range.location + 4, length: 0))        // inside
        range = try #require(opened.surface.range(of: target.id))
        #expect((tv.string as NSString).substring(with: range) == "baseQ case returns")
        #expect(Self.tint(tv, at: range.location + 4) != nil, "the gap an insert leaves is painted")
        await opened.surface.prepareForClose()
        opened.book.stop()
    }

    @Test func manyRandomEditsKeepEveryUntouchedMarkOnItsWords() async throws {
        let store = BindMetadataStore(inMemory: true), source = UUID()
        try await store.insertTestSource(id: source, name: "Long")
        var paragraphs: [String] = []
        for i in 0..<1_000 { paragraphs.append("Paragraph \(i) speaks of amber signal \(i) and the quiet harbor where lantern \(i) waits.") }
        let text = paragraphs.joined(separator: "\n\n")         // about 200 KB
        var marks: [MarkRecord] = []
        for i in stride(from: 10, to: 1_000, by: 20) { marks.append(Self.mark("amber signal \(i) ", in: text, source: source)) }
        for mark in marks { try await store.addMark(mark) }
        let opened = try await Self.open(text, source: source, store: store)
        let tv = opened.textView
        try await waitUntil { marks.allSatisfy { opened.surface.range(of: $0.id) != nil } }

        var rng = SystemRandomNumberGenerator()
        for step in 0..<500 {
            let ns = tv.string as NSString
            let ranges = marks.compactMap { opened.surface.range(of: $0.id) }
            func outside(_ at: Int, _ length: Int) -> Bool {
                ranges.allSatisfy { at + length <= $0.location || at >= NSMaxRange($0) }
            }
            var at = Int.random(in: 0..<ns.length, using: &rng)
            while !outside(at, 0) || ranges.contains(where: { at == $0.location || at == NSMaxRange($0) }) { at = Int.random(in: 0..<ns.length, using: &rng) }
            if step % 3 == 2, at + 3 <= ns.length, outside(at, 3) {
                tv.insertText("", replacementRange: NSRange(location: at, length: 3))
            } else {
                tv.insertText(step % 7 == 0 ? " and so " : "e", replacementRange: NSRange(location: at, length: 0))
            }
        }
        let final = tv.string as NSString
        for mark in marks {
            let range = try #require(opened.surface.range(of: mark.id))
            #expect(final.substring(with: range) == mark.quote)
            #expect(Self.tint(tv, at: range.location) != nil && Self.tint(tv, at: NSMaxRange(range) - 1) != nil)
        }
        await opened.surface.prepareForClose()
        opened.book.stop()
    }

    @Test func aCutAndPastedSentenceTakesItsMarkAlong() async throws {
        let store = BindMetadataStore(inMemory: true), source = UUID()
        try await store.insertTestSource(id: source, name: "Recursion")
        let sentence = "The base case returns without calling itself again."
        let target = Self.mark("returns without calling", in: Self.note, source: source, intent: .note)
        try await store.addMark(target)
        let opened = try await Self.open(Self.note, source: source, store: store)
        let tv = opened.textView
        try await waitUntil { opened.surface.range(of: target.id) != nil }

        let cut = (tv.string as NSString).range(of: sentence + "\n\n")
        tv.insertText("", replacementRange: cut)
        #expect(opened.surface.range(of: target.id) == nil, "cut: the mark stops drawing")
        let pasteAt = NSMaxRange((tv.string as NSString).range(of: "## Cost\n\n"))
        tv.insertText(sentence + "\n\n", replacementRange: NSRange(location: pasteAt, length: 0))
        try await waitUntil { opened.surface.range(of: target.id) != nil }           // found again after a pause
        let moved = try #require(opened.surface.range(of: target.id))
        #expect(moved.location > pasteAt && (tv.string as NSString).substring(with: moved) == "returns without calling")

        LibraryEventHub.shared.publish([.settled(source)])                           // a save settles marks
        try await waitUntil {
            let stored = try await store.marks(ids: [target.id]).first
            return stored?.status == .active && stored?.anchor.textStart == moved.location
        }
        let stored = try #require(try await store.marks(ids: [target.id]).first)
        #expect(stored.anchor.selectors.contains(.headingPath(["Recursion", "Cost"])), "its heading is the new one")
        await opened.surface.prepareForClose()
        opened.book.stop()
    }

    @Test func anOutsideEditMovesOneMarkAndOrphansTheOther() async throws {
        let store = BindMetadataStore(inMemory: true), source = UUID()
        try await store.insertTestSource(id: source, name: "Recursion")
        let kept = Self.mark("adds a frame to the stack", in: Self.note, source: source)
        let lost = Self.mark("moves the input closer", in: Self.note, source: source, intent: .explain)
        try await store.addMark(kept)
        try await store.addMark(lost)
        let opened = try await Self.open(Self.note, source: source, store: store)
        try await waitUntil { opened.surface.range(of: kept.id) != nil && opened.surface.range(of: lost.id) != nil }

        // Another editor rewrote the note: a paragraph in front, the middle sentence gone.
        let outside = "Preface paragraph written elsewhere.\n\n" + Self.note.replacingOccurrences(of: "Every call moves the input closer to the base case.\n\n", with: "")
        opened.session.edit(outside)                                                  // the session reloads; the engine rebuilds
        try await waitUntil { opened.textView.string == outside }
        try await waitUntil { try await store.marks(ids: [lost.id]).first?.status == .orphaned }
        let moved = try #require(opened.surface.range(of: kept.id))
        #expect((outside as NSString).substring(with: moved) == "adds a frame to the stack")
        try await waitUntil { try await store.marks(ids: [kept.id]).first?.anchor.textStart == moved.location }
        #expect(opened.surface.range(of: lost.id) == nil)
        await opened.surface.prepareForClose()
        opened.book.stop()
    }

    @Test func aSelectionInsideAMarkTouchesIt() async throws {
        let store = BindMetadataStore(inMemory: true), source = UUID()
        try await store.insertTestSource(id: source, name: "Recursion")
        let target = Self.mark("base case returns", in: Self.note, source: source, intent: .revisit)
        try await store.addMark(target)
        let opened = try await Self.open(Self.note, source: source, store: store)
        try await waitUntil { opened.surface.range(of: target.id) != nil }
        let range = try #require(opened.surface.range(of: target.id))
        opened.textView.setSelectedRange(NSRange(location: range.location + 3, length: 3))
        #expect(opened.surface.currentSnapshot()?.touchingMarkID == target.id)
        await opened.surface.prepareForClose()
        opened.book.stop()
    }

    /// One mark per span in a note: a selection over a mark carries it, and the menu offers that mark, not Mark ▸.
    /// ⌘' walks the marks in order and wraps; the pill goes under the caret's line.
    @Test func aSelectionOverAMarkCarriesItAndTheNextMarkKeyWalksTheMarks() async throws {
        let store = BindMetadataStore(inMemory: true), source = UUID()
        try await store.insertTestSource(id: source, name: "Recursion")
        let first = Self.mark("base case that stops", in: Self.note, source: source, intent: .revisit)
        let second = Self.mark("frame to the stack", in: Self.note, source: source, intent: .explain)
        try await store.addMark(first)
        try await store.addMark(second)
        let opened = try await Self.open(Self.note, source: source, store: store)
        let tv = opened.textView
        try await waitUntil { opened.surface.range(of: first.id) != nil && opened.surface.range(of: second.id) != nil }
        let r1 = try #require(opened.surface.range(of: first.id)), r2 = try #require(opened.surface.range(of: second.id))

        tv.setSelectedRange(NSRange(location: r1.location - 6, length: 12))            // starts before the mark, ends inside
        let snapshot = try #require(opened.surface.currentSnapshot())
        #expect(snapshot.touchingMarkID == first.id)
        #expect(snapshot.edgeLines.count == 2)
        tv.setSelectedRange(NSRange(location: 0, length: 9))                           // "# Recursi": no mark
        #expect(opened.surface.currentSnapshot()?.touchingMarkID == nil)

        tv.setSelectedRange(NSRange(location: 0, length: 0))
        #expect(opened.surface.revealMark(forward: true)?.id == first.id)
        #expect(tv.selectedRange() == NSRange(location: r1.location, length: 0))
        #expect(opened.surface.revealMark(forward: true)?.id == second.id)
        #expect(opened.surface.revealMark(forward: true)?.id == first.id, "wraps")
        #expect(opened.surface.revealMark(forward: false)?.id == second.id, "and back")
        #expect(tv.selectedRange().location == r2.location)
        await opened.surface.prepareForClose()
        opened.book.stop()
    }
}
