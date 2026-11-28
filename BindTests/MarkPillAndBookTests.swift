import AppKit
import Foundation
import Testing
@testable import Bind

/// 4.3: the pill's rules, `MarkBook`'s optimistic changes, and marks on a code file through `PlainTextSurface`.
@MainActor
struct MarkPillAndBookTests {
    // MARK: Pill

    private func snapshot(_ source: UUID, _ text: String = "base case") -> SelectionSnapshot {
        SelectionSnapshot(text: text, anchor: Anchor(sourceID: source, selectors: [.textQuote(exact: text, prefix: "", suffix: ""), .textPosition(start: 0, end: text.utf16.count)]),
                          rectInWindow: CGRect(x: 10, y: 10, width: 50, height: 14))
    }

    /// The left button, as the pill reads it.
    final class Button { var down = false }

    private func pill(_ button: Button = Button()) -> MarkPill {
        let pill = MarkPill()
        pill.schedulesItself = false
        pill.buttonIsDown = { button.down }
        return pill
    }

    /// A mouse selection finished with the button up, then the pill's timer.
    private func shown(_ pill: MarkPill, _ source: UUID, at t0: Date) {
        pill.mouseDown()
        pill.selectionChanged(snapshot(source), sourceID: source, mode: .reading, now: t0)
        pill.tick(now: t0)
    }

    /// The regression the user hit: a text view or PDF view tracks the drag in its own loop, so no mouse-up event
    /// ever reaches the pill. It must show from the button state alone.
    @Test func readingSurfaceShowsOnceTheButtonIsUpWithNoMouseUpEvent() {
        let button = Button(), pill = pill(button), source = UUID(), t0 = Date()
        pill.mouseDown()
        button.down = true
        pill.selectionChanged(snapshot(source), sourceID: source, mode: .reading, now: t0)
        pill.tick(now: t0)
        #expect(pill.presentation == nil, "still dragging")
        button.down = false
        pill.tick(now: t0.addingTimeInterval(MarkPill.releasePoll))
        #expect(pill.presentation?.target == .selection)
        #expect(pill.presentation?.editingNote == false)
    }

    @Test func aWritingSurfaceShowsAsSoonAsTheButtonIsUpAndTypingHidesIt() {
        let button = Button(), pill = pill(button), source = UUID(), t0 = Date()
        pill.mouseDown()
        button.down = true
        pill.selectionChanged(snapshot(source), sourceID: source, mode: .writing, now: t0)
        pill.tick(now: t0)
        #expect(pill.presentation == nil, "still dragging")
        button.down = false
        pill.tick(now: t0.addingTimeInterval(MarkPill.releasePoll))
        #expect(pill.presentation?.target == .selection, "no pause in notes either")
        pill.keyDown()
        #expect(pill.presentation == nil, "typing over the selection hides it")
    }

    /// The pill goes under the selection's edge nearest the pointer, at the pointer: where a drag ended, forwards or
    /// backwards.
    @Test func thePillSitsUnderTheEndThePointerLetGoAt() {
        let pill = pill(), source = UUID(), t0 = Date()
        let first = CGRect(x: 40, y: 500, width: 8, height: 16), last = CGRect(x: 300, y: 420, width: 8, height: 16)
        let snap = SelectionSnapshot(text: "x", anchor: snapshot(source).anchor, rectInWindow: last, edgeLines: [first, last])
        for (pointer, line) in [(CGPoint(x: 310, y: 425), last), (CGPoint(x: 45, y: 505), first)] {
            pill.pointerInWindow = { pointer }
            pill.mouseDown()
            pill.selectionChanged(snap, sourceID: source, mode: .reading, now: t0)
            pill.tick(now: t0)
            #expect(pill.presentation?.rectInWindow == line && pill.presentation?.pointerX == pointer.x)
        }
        pill.keyDown(selecting: true)
        pill.selectionChanged(snap, sourceID: source, mode: .reading, now: t0)
        pill.tick(now: t0)
        #expect(pill.presentation?.rectInWindow == last && pill.presentation?.pointerX == last.maxX, "by keyboard: the selection's end")
    }

    /// A ⇧-arrow selection is finished when ⇧ comes up, as a drag is when the button does. ⌘A or a find match never.
    @Test func aKeyboardSelectionShowsOnceShiftIsUp() {
        final class Shift { var down = true }
        let shift = Shift(), pill = pill(), source = UUID(), t0 = Date()
        pill.shiftIsDown = { shift.down }
        pill.keyDown(selecting: true)
        pill.selectionChanged(snapshot(source), sourceID: source, mode: .writing, now: t0)
        pill.tick(now: t0)
        #expect(pill.presentation == nil, "still selecting")
        shift.down = false
        pill.tick(now: t0.addingTimeInterval(MarkPill.releasePoll))
        #expect(pill.presentation?.target == .selection)

        pill.keyDown()                                   // ⌘A, or typing in the find bar
        pill.selectionChanged(snapshot(source), sourceID: source, mode: .writing, now: t0)
        pill.tick(now: t0.addingTimeInterval(1))
        #expect(pill.presentation == nil)
    }

    @Test func aClickDoesNotOfferTheOldSelection() {
        let pill = pill(), source = UUID(), t0 = Date()
        pill.selectionChanged(snapshot(source), sourceID: source, mode: .reading, now: t0)
        pill.mouseDown()                         // a click to place the caret
        pill.mouseUp(now: t0.addingTimeInterval(2))
        pill.tick(now: t0.addingTimeInterval(2))
        #expect(pill.presentation == nil)
    }

    @Test func scrollEscapeSelectionChangeAndTabChangeHide() {
        let source = UUID(), t0 = Date()
        let hiders: [(MarkPill) -> Void] = [
            { $0.scrolled() }, { $0.escape() }, { $0.tabChanged() }, { $0.keyDown() },
            { $0.selectionChanged(nil, sourceID: source, mode: .reading, now: t0) },
        ]
        for hide in hiders {
            let pill = pill()
            shown(pill, source, at: t0)
            #expect(pill.presentation != nil)
            hide(pill)
            #expect(pill.presentation == nil)
        }
    }

    /// While the pill shows, 1, 2 and 3 choose; any other key hides it and goes on. The note field keeps its keys.
    @Test func digitsChooseWhileThePillShowsAndOtherKeysPassThrough() async throws {
        let store = BindMetadataStore(inMemory: true), source = UUID(), t0 = Date()
        try await store.insertTestSource(id: source)
        let book = MarkBook(sourceID: source, store: store)
        let pill = pill()
        pill.book = { $0 == source ? book : nil }
        #expect(!pill.intentKey("2"), "no pill, so the digit is typed")
        shown(pill, source, at: t0)
        #expect(!pill.intentKey("x"))
        #expect(pill.intentKey("2"))
        #expect(book.marks.first?.intent == .explain && pill.presentation == nil)

        shown(pill, source, at: t0)
        pill.keyDown()
        #expect(pill.presentation == nil && book.marks.count == 1, "a letter types over the selection")

        pill.openMark(book.marks[0].id, rectInWindow: .zero, sourceID: source, byMouse: false)
        #expect(pill.intentKey("3"))
        #expect(book.marks[0].intent == .note && pill.presentation?.editingNote == true, "3 on a mark opens its note")
        #expect(!pill.intentKey("1"), "the note field types digits")
        pill.keyDown()
        #expect(pill.presentation != nil)
        book.stop()
    }

    @Test func surfacesWithoutMarksNeverGetAPill() {
        let pill = pill(), source = UUID(), t0 = Date()
        pill.mouseDown()
        pill.selectionChanged(snapshot(source), sourceID: source, mode: .none, now: t0)
        pill.tick(now: t0.addingTimeInterval(1))
        #expect(pill.presentation == nil)
    }

    /// The app's wiring, end to end without a window: a code file's selection travels through `SurfaceStore`'s one
    /// stream consumer to the pill, which shows once the button is up; and the book is attached.
    @Test func aCodeFileSelectionReachesThePillThroughTheSurfaceStore() async throws {
        let store = BindMetadataStore(inMemory: true), source = UUID()
        try await store.insertTestSource(id: source, name: "main.swift")
        let surfaces = SurfaceStore(registry: SurfaceRegistry(), metadataStore: store)
        let pill = pill()
        surfaces.markPill = pill
        let session = DocumentSession(sourceID: source, kind: .code)
        session.startEphemeral(text: "let answer = 42\nprint(answer)\n")
        let surface = surfaces.surface(for: UUID(), session: session)
        #expect(surface.marksMode == .writing)
        #expect(surfaces.markBook(sourceID: source) != nil)
        let tv = try #require((surface.viewController.view as? NSScrollView)?.documentView as? NSTextView)
        #expect(surfaces.documentSurface(containing: tv) === surface)

        pill.mouseDown()
        tv.setSelectedRange(NSRange(location: 4, length: 6))
        try await waitUntil { pill.showAt != nil }
        pill.tick(now: Date().addingTimeInterval(1))
        #expect(pill.presentation?.target == .selection)
        #expect(pill.presentation?.sourceID == source)
    }

    @Test func theRealMarkKeyEventsMatchTheirActions() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let keymap = KeymapStore(fileURL: dir.appendingPathComponent("keymap.json"))
        // ⇧⌘' arrives as `"` on a US layout: the unshifted key still names it.
        let previous = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [.command, .shift], timestamp: 0, windowNumber: 0,
                                                     context: nil, characters: "\"", charactersIgnoringModifiers: "\"", isARepeat: false, keyCode: 39))
        #expect(keymap.action(for: previous, activeScopes: [.global, .document]) == .previousMark)
        let next = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [.command], timestamp: 0, windowNumber: 0,
                                                 context: nil, characters: "'", charactersIgnoringModifiers: "'", isARepeat: false, keyCode: 39))
        #expect(keymap.action(for: next, activeScopes: [.global, .document]) == .nextMark)
        #expect(keymap.action(for: next, activeScopes: [.global]) == nil, "only with the keyboard in a document")
    }

    /// One mark per span: a selection over a mark opens that mark, by mouse and by keyboard, and never makes a second.
    @Test func aSelectionTouchingAMarkOpensThatMark() async throws {
        let store = BindMetadataStore(inMemory: true), source = UUID()
        try await store.insertTestSource(id: source)
        let book = MarkBook(sourceID: source, store: store)
        let pill = pill(), t0 = Date()
        pill.book = { $0 == source ? book : nil }
        let existing = book.add(intent: .explain, snapshot: snapshot(source))
        let over = SelectionSnapshot(text: "base case", anchor: snapshot(source).anchor, rectInWindow: .zero, touchingMarkID: existing.id)
        pill.mouseDown()
        pill.selectionChanged(over, sourceID: source, mode: .reading, now: t0)
        pill.tick(now: t0)
        #expect(pill.presentation?.target == .mark(existing.id))
        pill.choose(.note)
        #expect(book.marks.count == 1 && book.mark(existing.id)?.intent == .note, "the intent moves on; no second mark")
        #expect(pill.presentation?.editingNote == true, "switching to Note opens its box")
        pill.hide()
        pill.keyDown(selecting: true)
        pill.selectionChanged(over, sourceID: source, mode: .reading, now: t0)
        pill.tick(now: t0)
        #expect(pill.presentation?.target == .mark(existing.id))
        book.stop()
    }

    @Test func choosingAnIntentMakesTheMarkAndNoteKeepsThePillOpen() async throws {
        let store = BindMetadataStore(inMemory: true), source = UUID()
        try await store.insertTestSource(id: source)
        let book = MarkBook(sourceID: source, store: store)
        let pill = pill(), t0 = Date()
        pill.book = { $0 == source ? book : nil }
        var collapsed = false
        pill.collapseSelection = { _ in collapsed = true }
        shown(pill, source, at: t0)
        pill.choose(.note)
        #expect(book.marks.count == 1)
        #expect(collapsed)
        guard case .mark(let id)? = pill.presentation?.target else { Issue.record("pill closed"); return }
        #expect(pill.presentation?.editingNote == true)
        pill.saveNote("why this")
        #expect(book.mark(id)?.noteText == "why this")
        #expect(pill.presentation == nil)
        try await waitUntil { try await store.marks(sourceID: source).first?.noteText == "why this" }
        book.stop()
    }

    // MARK: Book

    @Test func optimisticAddShowsAtOnceAndTheEchoChangesNothing() async throws {
        let store = BindMetadataStore(inMemory: true), source = UUID()
        try await store.insertTestSource(id: source)
        let book = MarkBook(sourceID: source, store: store)
        try await waitUntil { book.isLoaded }
        var changes = 0
        let owner = NSObject()
        book.onChange(owner) { changes += 1 }
        let mark = book.add(intent: .revisit, snapshot: snapshot(source))
        #expect(book.marks.map(\.id) == [mark.id])
        #expect(changes == 1)
        try await waitUntil { try await store.marks(sourceID: source).count == 1 }
        try await Task.sleep(for: .milliseconds(100))
        #expect(changes == 1, "the store's echo matched what was drawn")
        book.stop()
    }

    @Test func aFailedWriteRollsBack() async throws {
        let store = BindMetadataStore(inMemory: true), source = UUID()   // no source row: the insert fails its foreign key
        let book = MarkBook(sourceID: source, store: store)
        book.add(intent: .explain, snapshot: snapshot(source))
        #expect(book.marks.count == 1)
        try await waitUntil { book.marks.isEmpty }
        book.stop()
    }

    @Test func removeThenRestore() async throws {
        let store = BindMetadataStore(inMemory: true), source = UUID()
        try await store.insertTestSource(id: source)
        let book = MarkBook(sourceID: source, store: store)
        let mark = book.add(intent: .revisit, snapshot: snapshot(source))
        try await waitUntil { try await store.marks(sourceID: source).count == 1 }
        book.remove(mark.id)
        #expect(book.marks.isEmpty)
        try await waitUntil { try await store.marks(sourceID: source).isEmpty }
        let archived = try #require(try await store.marks(sourceID: source, includeArchived: true).first)
        book.restore(archived)
        #expect(book.marks.map(\.id) == [mark.id])
        try await waitUntil { try await store.marks(sourceID: source).count == 1 }
        book.stop()
    }

    // MARK: Code file

    private let code = """
        func fib(_ n: Int) -> Int {
            if n < 2 { return n }
            return fib(n - 1) + fib(n - 2)
        }

        func fact(_ n: Int) -> Int {
            n <= 1 ? 1 : n * fact(n - 1)
        }
        """

    private func open(_ text: String, source: UUID, store: BindMetadataStore) async throws -> (PlainTextSurface, MarkBook, NSTextView) {
        let session = DocumentSession(sourceID: source, kind: .code)
        session.startEphemeral(text: text)
        let surface = PlainTextSurface(session: session)
        let scroll = try #require(surface.view as? NSScrollView)
        let tv = try #require(scroll.documentView as? NSTextView)
        let book = MarkBook(sourceID: source, store: store)
        surface.attach(book)
        try await waitUntil { book.isLoaded }
        return (surface, book, tv)
    }

    private func mark(_ quote: String, in text: String, source: UUID, intent: MarkIntent) -> MarkRecord {
        let range = (text as NSString).range(of: quote)
        let anchor = PlainTextSurface.makeAnchor(sourceID: source, text: text, range: range)!
        return MarkRecord(sourceID: source, anchor: anchor, quote: quote, intent: intent)
    }

    @Test func codeFileMarksFollowEditsAndSurviveReopening() async throws {
        let store = BindMetadataStore(inMemory: true), source = UUID()
        try await store.insertTestSource(id: source, name: "math.swift")
        let quotes = ["if n < 2 { return n }", "fib(n - 1) + fib(n - 2)", "n * fact(n - 1)"]
        for (quote, intent) in zip(quotes, MarkIntent.allCases) { try await store.addMark(mark(quote, in: code, source: source, intent: intent)) }

        let (surface, _, tv) = try await open(code, source: source, store: store)
        tv.insertText("// header\n", replacementRange: NSRange(location: 0, length: 0))                       // above
        let inside = (tv.string as NSString).range(of: "fib(n - 1)")
        tv.insertText("fib(n - 1 )", replacementRange: inside)                                                // inside
        let across = (tv.string as NSString).range(of: "n * fact")
        tv.insertText("n *  fact", replacementRange: NSRange(location: across.location, length: across.length)) // across, same words
        let edited = tv.string
        await surface.prepareForClose()
        try await waitUntil { try await store.marks(sourceID: source).allSatisfy { $0.status == .active && edited.contains($0.quote) } }

        let (_, reopened, _) = try await open(edited, source: source, store: store)
        #expect(reopened.marks.count == 3)
        #expect(reopened.marks.allSatisfy { $0.status == .active })
        reopened.stop()
    }

    @Test func deletedTextOrphansAtCloseAndRestoredTextKeepsTheMark() async throws {
        let store = BindMetadataStore(inMemory: true), source = UUID()
        try await store.insertTestSource(id: source, name: "math.swift")
        let target = mark("n * fact(n - 1)", in: code, source: source, intent: .revisit)
        try await store.addMark(target)

        // Delete and put it back before closing (as Undo does): still active.
        var (surface, book, tv) = try await open(code, source: source, store: store)
        let range = (tv.string as NSString).range(of: "n * fact(n - 1)")
        tv.insertText("", replacementRange: range)
        #expect(surface.revealMark(forward: true) == nil, "its text is gone, so there's no mark to go to")
        tv.insertText("n * fact(n - 1)", replacementRange: NSRange(location: range.location, length: 0))
        await surface.prepareForClose()
        try await Task.sleep(for: .milliseconds(100))
        #expect(try await store.marks(sourceID: source).first?.status == .active)
        book.stop()

        // Delete and close: orphaned, never deleted.
        (surface, book, tv) = try await open(code, source: source, store: store)
        tv.insertText("", replacementRange: (tv.string as NSString).range(of: "n * fact(n - 1)"))
        await surface.prepareForClose()
        try await waitUntil { try await store.marks(sourceID: source).first?.status == .orphaned }
        book.stop()

        // The text comes back from outside: active again on open.
        (surface, book, _) = try await open(code, source: source, store: store)
        try await waitUntil { try await store.marks(sourceID: source).first?.status == .active }
        book.stop()
    }

    @Test func theNextMarkKeyFindsAMarkInACodeFile() async throws {
        let store = BindMetadataStore(inMemory: true), source = UUID()
        try await store.insertTestSource(id: source)
        let target = mark("return n", in: code, source: source, intent: .note)
        try await store.addMark(target)
        let (surface, book, tv) = try await open(code, source: source, store: store)
        tv.setSelectedRange(NSRange(location: 0, length: 0))
        #expect(surface.revealMark(forward: true)?.id == target.id)
        #expect(tv.selectedRange().location == (code as NSString).range(of: "return n").location)
        book.stop()
    }

    /// The decision in 4.3d: TextKit 2 must draw underline rendering attributes, or text surfaces draw the tint only.
    /// A background tint is the control: it shows the off-screen draw sees rendering attributes at all.
    @Test(arguments: ["background", "underline attribute", "underline view"]) func renderingAttributesDraw(kind: String) throws {
        let scroll = NSTextView.scrollableTextView()
        scroll.frame = NSRect(x: 0, y: 0, width: 300, height: 60)
        let tv = try #require(scroll.documentView as? NSTextView)
        tv.frame = scroll.bounds
        tv.drawsBackground = true
        tv.backgroundColor = .white
        tv.textColor = .black
        tv.font = .systemFont(ofSize: 18)
        tv.string = "underlined words"
        let manager = try #require(tv.textLayoutManager)
        manager.ensureLayout(for: manager.documentRange)
        let red = NSColor(srgbRed: 1, green: 0, blue: 0, alpha: 1)
        switch kind {
        case "background":
            manager.addRenderingAttribute(.backgroundColor, value: red, for: manager.documentRange)
            #expect(redPixels(tv) > 20)
        case "underline attribute":
            // Recorded, not required: TextKit 2 ignores it, which is why `MarkUnderlineView` exists.
            manager.addRenderingAttribute(.underlineStyle, value: NSUnderlineStyle.thick.rawValue, for: manager.documentRange)
            manager.addRenderingAttribute(.underlineColor, value: red, for: manager.documentRange)
            #expect(redPixels(tv) == 0)
        default:
            let view = MarkUnderlineView(textView: tv)
            view.lines = [.init(range: NSRange(location: 0, length: 10), color: red, dashed: false)]
            #expect(redPixels(tv) > 20)
        }
    }

    private func redPixels(_ view: NSView) -> Int {
        guard let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return 0 }
        view.cacheDisplay(in: view.bounds, to: rep)
        var red = 0
        for x in 0..<rep.pixelsWide {
            for y in 0..<rep.pixelsHigh {
                guard let c = rep.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { continue }
                if c.redComponent > 0.8, c.greenComponent < 0.3, c.blueComponent < 0.3 { red += 1 }
            }
        }
        return red
    }
}

/// Polls a condition for up to two seconds.
@MainActor
func waitUntil(_ condition: @MainActor () async throws -> Bool) async throws {
    for _ in 0..<200 {
        if try await condition() { return }
        try await Task.sleep(for: .milliseconds(10))
    }
    Issue.record("timed out waiting")
}
