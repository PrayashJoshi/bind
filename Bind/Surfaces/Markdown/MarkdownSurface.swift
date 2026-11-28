import AppKit
import SwiftUI

/// Styled Markdown editor on a `DocumentSession`. The engine owns the text view's delegate and per-keystroke work;
/// this class adds Bind's contract: selection anchors, marks and decorations (through `TextDecorationLayer`, which
/// reads edits from the storage itself), reveal, reading position, focus and close.
@MainActor
final class MarkdownSurface: NSViewController, DocumentSurface {
    let session: DocumentSession
    var sourceID: UUID { session.sourceID }
    var viewController: NSViewController { self }
    let selection: AsyncStream<SelectionSnapshot?>

    private let selectionContinuation: AsyncStream<SelectionSnapshot?>.Continuation
    private weak var textView: NSTextView?
    private var selectionObserver: NSObjectProtocol?
    private var selectionTask: Task<Void, Never>?
    private var pendingReveal: (anchor: Anchor, flash: Bool)?
    private var pendingPosition: ReadingPosition?
    private var wantsFocus = false
    private var didPlaceCaret = false
    private var layer: TextDecorationLayer?
    /// Asked for before the text view existed.
    private var pendingBook: MarkBook?
    private var pendingDecorations: [Decoration]?

    init(session: DocumentSession) {
        self.session = session
        (selection, selectionContinuation) = AsyncStream.makeStream(of: SelectionSnapshot?.self, bufferingPolicy: .bufferingNewest(1))
        super.init(nibName: nil, bundle: nil)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func loadView() {
        var host = MarkdownEditorHost(session: session) { [weak self] in self?.textViewReady($0) }
        host.onContextMenu = { [weak self] menu in self?.contextMenu(menu) ?? menu }
        host.onEdit = { [weak self] edit in
            self?.layer?.exactEdit(edit)
            self?.attachIfMarkQuote(edit)
        }
        view = NSHostingView(rootView: host)
    }

    override func viewDidLayout() {
        super.viewDidLayout()
        applyPending()
    }

    override func viewDidAppear() {
        super.viewDidAppear()
        if wantsFocus { focus() }
    }

    // MARK: Text view

    private func textViewReady(_ tv: NSTextView) {
        textView = tv
        // The engine fills the text after this: the layer takes that first fill as the text arriving.
        let source = sourceID
        let layer = TextDecorationLayer(textView: tv, sourceID: source, textIsLoaded: !tv.string.isEmpty) { Self.makeAnchor(sourceID: source, text: $0, range: $1) }
        self.layer = layer
        layer.onSettle = { [weak self] text in self?.settleAttachments(text) }
        if let pendingDecorations { layer.setDecorations(pendingDecorations) }
        if let pendingBook { layer.attach(pendingBook) }
        pendingBook = nil
        pendingDecorations = nil
        tv.usesFindBar = true
        tv.isIncrementalSearchingEnabled = true
        // The coordinator owns `delegate`; AppKit's own notification is the only hook we need.
        selectionObserver = NotificationCenter.default.addObserver(forName: NSTextView.didChangeSelectionNotification, object: tv, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.selectionChanged() }
        }
        // The engine fills the text after this callback; apply position/reveal/focus on the next turn.
        Task { @MainActor [weak self] in
            self?.applyPending()
            if self?.wantsFocus == true { self?.focus() }
        }
    }

    private var scrollView: NSScrollView? { textView?.enclosingScrollView }

    // MARK: Selection

    private func selectionChanged() {
        selectionTask?.cancel()
        selectionTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(50))
            guard !Task.isCancelled, let self else { return }
            self.selectionContinuation.yield(self.currentSnapshot())
        }
    }

    func currentSnapshot() -> SelectionSnapshot? { layer?.snapshot() }

    /// The quote with its context, the position, and the heading path the range sits under.
    nonisolated static func makeAnchor(sourceID: UUID, text: String, range: NSRange) -> Anchor? {
        guard let anchor = PlainTextSurface.makeAnchor(sourceID: sourceID, text: text, range: range) else { return nil }
        let path = MarkdownHeadings.path(at: range.location, in: text)
        return path.isEmpty ? anchor : Anchor(sourceID: sourceID, selectors: anchor.selectors + [.headingPath(path)])
    }

    // MARK: Marks

    var marksMode: MarksMode { .writing }

    func attach(_ book: MarkBook) {
        if let layer { layer.attach(book) } else { pendingBook = book }
    }

    func revealMark(forward: Bool) -> (id: UUID, rectInWindow: CGRect)? { layer?.revealMark(forward: forward) }
    func rectInWindow(ofMark id: UUID) -> CGRect? { layer?.rectInWindow(ofMark: id) }

    func collapseSelection() {
        guard let tv = textView else { return }
        let range = tv.selectedRange()
        tv.setSelectedRange(NSRange(location: NSMaxRange(range), length: 0))
    }

    /// The engine hands over its menu without the click's place, so it is read from the event.
    private func contextMenu(_ menu: NSMenu) -> NSMenu {
        guard let tv = textView, let layer else { return menu }
        let point = (NSApp.currentEvent?.window === tv.window ? NSApp.currentEvent : nil).map { tv.convert($0.locationInWindow, from: nil) }
        let index = point.map { tv.characterIndexForInsertion(at: $0) } ?? tv.selectedRange().location
        MarkMenu.insert(layer.menuItems(at: index), into: menu)
        return menu
    }

    // MARK: Attachments

    /// Where a pasted or dropped mark quote is looked for: the clipboard and the last drag. Tests use their own.
    var clipboards: [NSPasteboard] = [.general, NSPasteboard(name: .drag)]

    /// A mark's quote pasted or dropped in (`MarkClip`): its paragraph is attached to the mark. Read a turn later,
    /// once the engine has finished the edit; cheap for typing, which never puts in a quote block at once.
    private func attachIfMarkQuote(_ edit: TextEdit) {
        guard edit.insertedLength > 8 else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self, let tv = self.textView, let store = self.layer?.book?.store else { return }
            let text = tv.string, range = NSRange(location: edit.location, length: edit.insertedLength)
            guard NSMaxRange(range) <= (text as NSString).length,
                  let payload = MarkClip.payload(matching: (text as NSString).substring(with: range), on: self.clipboards),
                  let anchor = Self.makeAnchor(sourceID: self.sourceID, text: text, range: range) else { return }
            let attachment = MarkAttachmentRecord(markID: payload.markID, noteSourceID: self.sourceID, anchor: anchor)
            Task { _ = try? await store.addAttachment(attachment) }
        }
    }

    /// When the note settles: attachments found elsewhere move, lost ones are orphaned, found again ones come back.
    private func settleAttachments(_ text: String) {
        guard let store = layer?.book?.store else { return }
        let id = sourceID
        Task.detached(priority: .utility) {
            guard let attachments = try? await store.attachments(noteSourceID: id), !attachments.isEmpty else { return }
            let resolver = TextAnchorResolver(text: text)
            var moved: [(id: UUID, anchor: Anchor)] = [], orphaned: [UUID] = [], found: [UUID] = []
            for attachment in attachments {
                guard let range = resolver.resolve(attachment.anchor.withoutHeadingFallback).range else {
                    if attachment.status == .active { orphaned.append(attachment.id) }
                    continue
                }
                if attachment.status == .orphaned { found.append(attachment.id) }
                if range.location != attachment.anchor.textStart, let fresh = Self.makeAnchor(sourceID: id, text: text, range: range) {
                    moved.append((attachment.id, fresh))
                }
            }
            guard !(moved.isEmpty && orphaned.isEmpty && found.isEmpty) else { return }
            try? await store.resolveAttachments(moved: moved, orphaned: orphaned, found: found)
        }
    }

    /// The layer's live range for a mark, for tests.
    func range(of markID: UUID) -> NSRange? { layer?.range(of: markID) }

    // MARK: Reveal

    private func textRange(_ range: NSRange) -> NSTextRange? {
        guard let manager = textView?.textLayoutManager,
              let start = manager.textContentManager?.location(manager.documentRange.location, offsetBy: range.location),
              let end = manager.textContentManager?.location(start, offsetBy: range.length) else { return nil }
        return NSTextRange(location: start, end: end)
    }

    func reveal(_ anchor: Anchor, flash: Bool) {
        guard let tv = textView, !tv.string.isEmpty else { pendingReveal = (anchor, flash); return }
        guard let range = TextAnchorResolver(text: tv.string).resolve(anchor).range else { return }
        tv.scrollRangeToVisible(range)
        guard flash, let manager = tv.textLayoutManager, let r = textRange(range) else { return }
        manager.addRenderingAttribute(.backgroundColor, value: DecorationStyle.flash.color, for: r)
        Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(1200))
            guard let manager = self?.textView?.textLayoutManager, let r = self?.textRange(range) else { return }
            manager.removeRenderingAttribute(.backgroundColor, for: r)
            self?.layer?.repaint(range)          // marks the flash covered come back
        }
    }

    func setDecorations(_ decorations: [Decoration]) {
        if let layer { layer.setDecorations(decorations) } else { pendingDecorations = decorations }
    }

    // MARK: Position, focus, close

    func readingPosition() -> ReadingPosition {
        guard let tv = textView, let clip = scrollView?.contentView else { return pendingPosition ?? .text(utf16Offset: 0) }
        let point = tv.convert(NSPoint(x: 1, y: clip.bounds.minY + 1), from: clip)
        return .text(utf16Offset: tv.characterIndexForInsertion(at: point))
    }

    /// The caret while it is on screen, otherwise the top of what is showing.
    func citationPosition() -> ReadingPosition {
        guard let tv = textView, let clip = scrollView?.contentView else { return readingPosition() }
        let caret = tv.selectedRange().location
        let bottom = tv.convert(NSPoint(x: 1, y: clip.bounds.maxY - 1), from: clip)
        guard case .text(let top) = readingPosition(), caret >= top, caret <= tv.characterIndexForInsertion(at: bottom) else {
            return readingPosition()
        }
        return .text(utf16Offset: caret)
    }

    /// An edit made on the user's behalf: ⌘Z takes it back, and the caret stays on the same words.
    func apply(_ edit: QuickNote.TextEdit) -> Bool {
        guard let tv = textView, let storage = tv.textStorage,
              tv.shouldChangeText(in: edit.range, replacementString: edit.text) else { return false }
        let selection = tv.selectedRange()
        storage.replaceCharacters(in: edit.range, with: edit.text)
        tv.didChangeText()
        if selection.location >= NSMaxRange(edit.range) {
            let delta = (edit.text as NSString).length - edit.range.length
            tv.setSelectedRange(NSRange(location: selection.location + delta, length: selection.length))
        }
        return true
    }

    /// Several edits, ⌘Z taking them back as one. Ranges are in the current text, in any order.
    func apply(_ edits: [QuickNote.TextEdit], actionName: String) -> Bool {
        guard let tv = textView else { return false }
        let undo = tv.undoManager
        undo?.beginUndoGrouping()
        defer {
            undo?.setActionName(actionName)
            undo?.endUndoGrouping()
        }
        return edits.sorted { $0.range.location > $1.range.location }.allSatisfy(apply)
    }

    /// The text as the editor holds it, ahead of the session while typing is in flight.
    var liveText: String? { textView?.string }

    func restore(_ position: ReadingPosition) {
        guard case .text = position else { return }
        pendingPosition = position
        applyPending()
    }

    /// Runs once the text view exists, holds the text and has a width.
    private func applyPending() {
        guard let tv = textView, let scroll = scrollView, !tv.string.isEmpty, scroll.bounds.width > 0,
              let manager = tv.textLayoutManager else { return }
        // Loading the text leaves the caret at the end. A note opens at its top, or where the reader left it.
        if !didPlaceCaret {
            didPlaceCaret = true
            tv.setSelectedRange(NSRange(location: 0, length: 0))
            if pendingPosition == nil, pendingReveal == nil {
                scroll.contentView.scroll(to: NSPoint(x: 0, y: -scroll.contentInsets.top))
                scroll.reflectScrolledClipView(scroll.contentView)
            }
        }
        if case let .text(offset)? = pendingPosition {
            pendingPosition = nil
            let length = (tv.string as NSString).length
            tv.setSelectedRange(NSRange(location: min(max(0, offset), length), length: 0))
            if let location = manager.textContentManager?.location(manager.documentRange.location, offsetBy: min(max(0, offset), length)),
               let fragment = manager.textLayoutFragment(for: location) {
                let clip = scroll.contentView
                let y = tv.convert(NSPoint(x: 0, y: fragment.layoutFragmentFrame.minY), to: clip).y
                clip.scroll(to: NSPoint(x: 0, y: max(0, y)))
                scroll.reflectScrolledClipView(clip)
            }
        }
        if let pending = pendingReveal {
            pendingReveal = nil
            reveal(pending.anchor, flash: pending.flash)
        }
    }

    func focus() {
        wantsFocus = true
        guard let tv = textView, let window = tv.window else { return }
        wantsFocus = false
        window.makeFirstResponder(tv)
    }

    func prepareForClose() async {
        layer?.settle()
        layer?.stop()
        selectionTask?.cancel()
        selectionContinuation.finish()
        if let selectionObserver { NotificationCenter.default.removeObserver(selectionObserver) }
        selectionObserver = nil
        await session.flush()
    }
}
