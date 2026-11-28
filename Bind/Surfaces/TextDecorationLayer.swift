import AppKit

/// Marks and decorations on a TextKit 2 text view, shared by text and code (`PlainTextSurface`) and notes
/// (`MarkdownSurface`). It never touches the text storage: tints are background rendering attributes on the layout
/// manager, lines are drawn by `MarkUnderlineView`.
///
/// - **Typing:** the storage says that its text changed, but its `editedRange` also covers the attributes AppKit fixed
///   in the same pass (a whole paragraph tail for one typed space), so it would swallow marks. The exact edit comes from
///   the surface (`exactEdit`: the text view delegate's proposed change, or the engine's completed mutation) and is used
///   when it matches the storage's; otherwise the storage's wide range is, and a mark caught in it is looked for again
///   after a pause. Rendering attributes already move with the text (`MarkdownMarkTests`), so a keystroke repaints only
///   what touches the edit: an insert inside a mark leaves a gap, and text typed at its edge must not take its colour.
/// - **Resolving:** every anchor is resolved again when the whole text is replaced (the first text, an outside change,
///   a reload). Marks are then settled: the resolver's verdict is written through the book. Settling also runs when the
///   session settles (save, moving away) and at close. Never per keystroke.
///
/// MVP: one colour where marks overlap (the last drawn); no fragment drawing in the engine.
@MainActor
final class TextDecorationLayer {
    private weak var textView: NSTextView?
    private let sourceID: UUID
    /// The anchor of a range in the text: the note's adds its heading path.
    private let makeAnchor: (String, NSRange) -> Anchor?
    private let underlines: MarkUnderlineView
    private var tracker = AnchorRangeTracker()
    private var decorations: [Decoration] = []
    private(set) var book: MarkBook?
    /// Marks resolved at least once. One of these with no tracked range was deleted by an edit: it stops drawing, and a
    /// pause in typing looks for it again (an undo, a paste).
    private var placedMarkIDs: Set<UUID> = []
    /// False until the text view holds the document's text, so an empty view never orphans every mark.
    private var textIsLoaded: Bool
    private var settledOnOpen = false
    private var painted = false
    /// Edits since the last flush, as the storage reported them (wide) and as the surface knows them (exact).
    private var pendingWide: [TextEdit] = []
    private var pendingExact: [TextEdit] = []
    private var pendingFullReplace = false
    private var flushScheduled = false
    private var refindTask: Task<Void, Never>?
    private var settledTask: Task<Void, Never>?
    private var observers: [NSObjectProtocol] = []
    /// After each settle, with the text it settled against: notes resolve their attachments here.
    var onSettle: ((String) -> Void)?

    /// `textIsLoaded`: the view already holds the document's text (plain text sets it before the layer exists).
    init(textView: NSTextView, sourceID: UUID, textIsLoaded: Bool, makeAnchor: @escaping (String, NSRange) -> Anchor?) {
        self.textView = textView
        self.sourceID = sourceID
        self.textIsLoaded = textIsLoaded
        self.makeAnchor = makeAnchor
        underlines = MarkUnderlineView(textView: textView)
        if let storage = textView.textStorage {
            observers.append(NotificationCenter.default.addObserver(forName: NSTextStorage.didProcessEditingNotification, object: storage, queue: nil) { [weak self] note in
                guard let storage = note.object as? NSTextStorage else { return }
                let (mask, range, change, length) = (storage.editedMask, storage.editedRange, storage.changeInLength, storage.length)
                MainActor.assumeIsolated { self?.storageEdited(mask: mask, range: range, change: change, length: length) }
            })
        }
        // A typed edit ends here, in the same turn, so a mark's colour never blinks; a programmatic one waits a turn.
        observers.append(NotificationCenter.default.addObserver(forName: NSText.didChangeNotification, object: textView, queue: nil) { [weak self] _ in
            MainActor.assumeIsolated { self?.flush() }
        })
        let id = sourceID
        settledTask = Task { [weak self] in
            for await event in LibraryEventHub.shared.subscribe() {
                if case .settled(id) = event { self?.settle() }
            }
        }
    }

    isolated deinit { stop() }

    func stop() {
        book?.removeListener(self)
        observers.forEach(NotificationCenter.default.removeObserver)
        observers = []
        refindTask?.cancel()
        settledTask?.cancel()
    }

    private var text: String { textView?.string ?? "" }

    // MARK: Inputs

    func setDecorations(_ decorations: [Decoration]) {
        self.decorations.forEach { tracker.remove($0.id) }
        self.decorations = decorations
        let resolver = TextAnchorResolver(text: text)
        for d in decorations {
            if let range = resolver.resolve(d.anchor).range { tracker.set(range, for: d.id) }
        }
        paintAll()
    }

    func attach(_ book: MarkBook) {
        self.book = book
        book.onChange(self) { [weak self] in self?.marksChanged() }
        marksChanged()
    }

    /// The book changed (a new mark, an intent, a removal, the first list): place what's new, drop what's gone, redraw.
    private func marksChanged() {
        guard let book else { return }
        let ids = Set(book.marks.map(\.id))
        for gone in placedMarkIDs.subtracting(ids) { tracker.remove(gone) }
        placedMarkIDs.formIntersection(ids)
        if textIsLoaded { placeMarks(resolver: TextAnchorResolver(text: text)) }
        paintAll()
        if book.isLoaded, textIsLoaded, !settledOnOpen {
            settledOnOpen = true
            settle()
        }
    }

    /// Inside the storage's edit: only the ranges move here. Painting waits for the edit to end.
    private func storageEdited(mask: NSTextStorageEditActions, range: NSRange, change: Int, length: Int) {
        guard mask.contains(.editedCharacters) else { return }
        let edit = TextEdit(editedRange: range, changeInLength: change)
        if edit.location == 0, edit.insertedLength == length, edit.removedLength == length - change {
            pendingFullReplace = true            // the whole text replaced: everything is resolved again
        } else {
            pendingWide.append(edit)
        }
        guard !flushScheduled else { return }
        flushScheduled = true
        DispatchQueue.main.async { [weak self] in self?.flush() }
    }

    /// The exact form of an edit, from the text view's delegate (before the storage changes) or the engine (after).
    func exactEdit(_ edit: TextEdit) { pendingExact.append(edit) }

    private func flush() {
        flushScheduled = false
        let (wide, exact) = (pendingWide, pendingExact)
        pendingWide = []
        pendingExact = []
        if pendingFullReplace {
            pendingFullReplace = false
            textIsLoaded = true
            resolveAll()
            if book?.isLoaded == true { settledOnOpen = true; settle() }
            return
        }
        guard !wide.isEmpty else { return }
        let edits = Self.matches(exact: exact, wide: wide) ? exact : wide
        var window: NSRange?
        for edit in edits {
            tracker.apply(edit)
            let inserted = NSRange(location: edit.location, length: edit.insertedLength)
            window = window.flatMap { edit.map($0) }.map { NSUnionRange($0, inserted) } ?? inserted
        }
        if let window { repaint(window) }
        if hasLostMarks { scheduleRefind() }
    }

    /// The exact edits describe the storage's: one each, the same change in length, inside its range.
    nonisolated static func matches(exact: [TextEdit], wide: [TextEdit]) -> Bool {
        exact.count == wide.count && zip(exact, wide).allSatisfy { e, w in
            e.delta == w.delta && e.location >= w.location && e.location + e.insertedLength <= w.location + w.insertedLength
        }
    }

    // MARK: Resolving

    private func resolveAll() {
        tracker.removeAll()
        placedMarkIDs.removeAll()
        let resolver = TextAnchorResolver(text: text)
        for d in decorations {
            if let range = resolver.resolve(d.anchor).range { tracker.set(range, for: d.id) }
        }
        placeMarks(resolver: resolver)
        paintAll()
    }

    /// Resolves marks never placed. Without the heading fallback: a mark whose text is gone is orphaned, not moved
    /// to its heading.
    private func placeMarks(resolver: TextAnchorResolver) {
        guard let book else { return }
        for mark in book.marks where !placedMarkIDs.contains(mark.id) {
            placedMarkIDs.insert(mark.id)
            if let range = resolver.resolve(mark.anchor.withoutHeadingFallback).range { tracker.set(range, for: mark.id) }
        }
    }

    private var hasLostMarks: Bool {
        guard let book else { return false }
        return book.marks.contains { placedMarkIDs.contains($0.id) && tracker.ranges[$0.id] == nil }
    }

    /// A pause after an edit that left some mark without text: look for those again (undo, paste elsewhere).
    private func scheduleRefind() {
        refindTask?.cancel()
        refindTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(500))
            guard !Task.isCancelled, let self, let book = self.book else { return }
            let resolver = TextAnchorResolver(text: self.text)
            var found = false
            for mark in book.marks where self.placedMarkIDs.contains(mark.id) && self.tracker.ranges[mark.id] == nil {
                if let range = resolver.resolve(mark.anchor.withoutHeadingFallback).range { self.tracker.set(range, for: mark.id); found = true }
            }
            if found { self.paintAll() }
        }
    }

    /// The resolver's verdict, written through the book in one batch each: marks not found are orphaned, re-found
    /// ones become active, and those that moved get new anchors.
    func settle() {
        guard let book, book.isLoaded, textIsLoaded else { return }
        let text = text, ns = text as NSString
        let resolver = TextAnchorResolver(text: text)
        var orphan: [UUID] = [], activate: [UUID] = [], moved: [(id: UUID, anchor: Anchor, quote: String?)] = []
        for mark in book.marks {
            guard let range = tracker.ranges[mark.id] ?? resolver.resolve(mark.anchor.withoutHeadingFallback).range else {
                if mark.status == .active { orphan.append(mark.id) }
                continue
            }
            tracker.set(range, for: mark.id)
            placedMarkIDs.insert(mark.id)
            if mark.status == .orphaned { activate.append(mark.id) }
            // Cheap test first: a note's anchor reads its heading path from the top of the text, too dear per mark
            // (200 marks on a 200 KB note settled in 430 ms when every anchor was rebuilt).
            guard range.location != mark.anchor.textStart || ns.substring(with: range) != MarkBook.quote(of: mark.anchor),
                  let fresh = makeAnchor(text, range) else { continue }
            if fresh.textStart != mark.anchor.textStart || MarkBook.quote(of: fresh) != MarkBook.quote(of: mark.anchor) {
                moved.append((id: mark.id, anchor: fresh, quote: MarkBook.quote(of: fresh)))
            }
        }
        book.orphan(ids: orphan)
        book.activate(ids: activate)
        book.reanchor(moved)
        onSettle?(text)
    }

    // MARK: Painting

    /// Every mark and decoration with a range, in drawing order: decorations under marks.
    private var drawn: [(range: NSRange, style: DecorationStyle)] {
        let marks = (book?.marks ?? []).compactMap { mark -> (NSRange, DecorationStyle)? in
            guard mark.status != .orphaned, let range = tracker.ranges[mark.id] else { return nil }
            return (range, .mark(intent: mark.intent, author: mark.author))
        }
        return decorations.compactMap { d in tracker.ranges[d.id].map { ($0, d.style) } } + marks
    }

    private func paintAll() {
        guard let textView, let manager = textView.textLayoutManager else { return }
        let items = drawn
        guard painted || !items.isEmpty else { return }
        manager.removeRenderingAttribute(.backgroundColor, for: manager.documentRange)
        add(items, clippedTo: nil)
        painted = !items.isEmpty
        updateLines(items)
    }

    /// Repaints only `window` and what overlaps it: the text an edit put in, or a passing flash's range.
    func repaint(_ window: NSRange) {
        guard painted, let textView, let manager = textView.textLayoutManager else { return }
        let items = drawn
        let length = (textView.string as NSString).length
        func touches(_ range: NSRange, _ other: NSRange) -> Bool { range.location <= NSMaxRange(other) && other.location <= NSMaxRange(range) }
        let span = items.reduce(window) { touches($1.range, window) ? NSUnionRange($0, $1.range) : $0 }
        let clipped = NSIntersectionRange(span, NSRange(location: 0, length: length))
        if clipped.length > 0, let r = textRange(clipped) { manager.removeRenderingAttribute(.backgroundColor, for: r) }
        add(items.filter { touches($0.range, span) }, clippedTo: clipped)
        updateLines(items)
    }

    private func add(_ items: [(range: NSRange, style: DecorationStyle)], clippedTo clip: NSRange?) {
        guard let manager = textView?.textLayoutManager else { return }
        let length = (text as NSString).length
        for (range, style) in items where NSMaxRange(range) <= length && style.color != .clear {
            let part = clip.map { NSIntersectionRange(range, $0) } ?? range
            guard part.length > 0, let r = textRange(part) else { continue }
            manager.addRenderingAttribute(.backgroundColor, value: style.color, for: r)
        }
    }

    private func updateLines(_ items: [(range: NSRange, style: DecorationStyle)]) {
        underlines.lines = items.compactMap { item in
            item.style.underline.map { .init(range: item.range, color: $0.color, dashed: $0.style.contains(.patternDash)) }
        }
        underlines.needsDisplay = true          // an edit can move a line without changing its range
    }

    func textRange(_ range: NSRange) -> NSTextRange? {
        guard let manager = textView?.textLayoutManager,
              let start = manager.textContentManager?.location(manager.documentRange.location, offsetBy: range.location),
              let end = manager.textContentManager?.location(start, offsetBy: range.length) else { return nil }
        return NSTextRange(location: start, end: end)
    }

    // MARK: Queries

    /// The topmost (latest drawn) mark covering a character, if any.
    func mark(at location: Int) -> UUID? {
        (book?.marks ?? []).last { mark in
            guard mark.status != .orphaned, let range = tracker.ranges[mark.id] else { return false }
            return location >= range.location && location < NSMaxRange(range)
        }?.id
    }

    func range(of markID: UUID) -> NSRange? { tracker.ranges[markID] }

    /// The first live mark, in reading order, that shares a character with `range`.
    func markTouching(_ range: NSRange) -> UUID? {
        (book?.marks ?? []).compactMap { mark -> (UUID, Int)? in
            guard mark.status != .orphaned, let r = tracker.ranges[mark.id], NSIntersectionRange(r, range).length > 0 else { return nil }
            return (mark.id, r.location)
        }.min { $0.1 < $1.1 }?.0
    }

    /// The text view's selection for the pill and the menus: its first and last lines, and the mark it touches.
    func snapshot() -> SelectionSnapshot? {
        guard let textView else { return nil }
        let range = textView.selectedRange(), text = textView.string, ns = text as NSString
        guard range.length > 0, let anchor = makeAnchor(text, range) else { return nil }
        var last = NSMaxRange(range) - 1          // a selection ending with a line break ends on the line before
        while last > range.location, CharacterSet.newlines.contains(Unicode.Scalar(ns.character(at: last)) ?? " ") { last -= 1 }
        let lines = [rectInWindow(of: NSRange(location: range.location, length: 1)), rectInWindow(of: NSRange(location: last, length: 1))]
        return SelectionSnapshot(text: ns.substring(with: range), anchor: anchor, rectInWindow: lines[1], edgeLines: lines,
                                 touchingMarkID: markTouching(range))
    }

    /// The mark's last line, where its pill goes.
    func rectInWindow(ofMark id: UUID) -> CGRect? {
        guard let range = tracker.ranges[id] else { return nil }
        return rectInWindow(of: NSRange(location: max(range.location, NSMaxRange(range) - 1), length: 1))
    }

    /// ⌘' and ⇧⌘': the caret goes to the start of the next (or previous) mark, wrapping, and the view scrolls to it.
    func revealMark(forward: Bool) -> (id: UUID, rectInWindow: CGRect)? {
        guard let textView else { return nil }
        let starts = (book?.marks ?? []).compactMap { mark -> (UUID, Int)? in
            guard mark.status != .orphaned, let r = tracker.ranges[mark.id] else { return nil }
            return (mark.id, r.location)
        }.sorted { $0.1 < $1.1 }
        let caret = textView.selectedRange().location
        guard let next = forward ? (starts.first { $0.1 > caret } ?? starts.first) : (starts.last { $0.1 < caret } ?? starts.last),
              let range = tracker.ranges[next.0] else { return nil }
        textView.setSelectedRange(NSRange(location: range.location, length: 0))
        textView.scrollRangeToVisible(range)
        textView.layoutSubtreeIfNeeded()
        return (next.0, rectInWindow(of: NSRange(location: max(range.location, NSMaxRange(range) - 1), length: 1)))
    }

    /// The first line of `range` in the window, from the text input system's own `firstRect` (what places the input
    /// method's and corrections' panels).
    func rectInWindow(of range: NSRange) -> CGRect {
        guard let textView else { return .zero }
        let screen = textView.firstRect(forCharacterRange: range, actualRange: nil)
        return textView.window.map { $0.convertFromScreen(screen) } ?? .zero
    }

    /// The shared right-click items for a click at `charIndex`: the mark there, else the mark the selection touches
    /// (one mark per span), else Mark ▸ for the selection.
    func menuItems(at charIndex: Int) -> [NSMenuItem] {
        guard let book, let textView else { return [] }
        let selected = textView.selectedRange()
        let touching = selected.length > 0 ? markTouching(selected) : nil
        let make: ((MarkIntent) -> Void)? = selected.length > 0 && touching == nil ? { [weak self, weak textView] intent in
            guard let snapshot = self?.snapshot(), let textView else { return }
            book.add(intent: intent, snapshot: snapshot)
            let selected = textView.selectedRange()
            textView.setSelectedRange(NSRange(location: NSMaxRange(selected), length: 0))
        } : nil
        return MarkMenu.items(book: book, markID: mark(at: charIndex) ?? touching, markSelection: make)
    }
}


