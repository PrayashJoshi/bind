import AppKit
import Observation

/// Editable TextKit 2 reader for plain text, and the interim view for markdown / code / html source.
/// Edits flow into the `DocumentSession` (autosave, conflicts, checkpoints live there).
@MainActor
final class PlainTextSurface: NSViewController, DocumentSurface, NSTextViewDelegate {
    let session: DocumentSession
    var sourceID: UUID { session.sourceID }
    var viewController: NSViewController { self }
    let selection: AsyncStream<SelectionSnapshot?>

    private let selectionContinuation: AsyncStream<SelectionSnapshot?>.Continuation
    private let scrollView = PlainTextView.scrollableTextView()      // TextKit 2 by default; a `PlainTextView` document view
    private var textView: NSTextView { scrollView.documentView as! NSTextView }
    private var selectionTask: Task<Void, Never>?
    private var pendingPosition: ReadingPosition?
    private var wantsFocus = false
    /// Marks and decorations, followed through edits and drawn without touching the text.
    private var layer: TextDecorationLayer?
    /// Asked for before the view existed.
    private var pendingBook: MarkBook?
    private var pendingDecorations: [Decoration]?

    init(session: DocumentSession) {
        self.session = session
        (selection, selectionContinuation) = AsyncStream.makeStream(of: SelectionSnapshot?.self, bufferingPolicy: .bufferingNewest(1))
        super.init(nibName: nil, bundle: nil)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    // MARK: View

    override func loadView() {
        let tv = textView
        tv.delegate = self
        tv.isRichText = false
        tv.allowsUndo = true
        tv.usesFindBar = true
        tv.isIncrementalSearchingEnabled = true
        tv.isAutomaticQuoteSubstitutionEnabled = false
        tv.isAutomaticDashSubstitutionEnabled = false
        tv.isAutomaticTextReplacementEnabled = false
        tv.isAutomaticSpellingCorrectionEnabled = false
        tv.textContainerInset = NSSize(width: 16, height: 16)
        tv.font = session.kind == .code
            ? .monospacedSystemFont(ofSize: 13, weight: .regular)
            : .systemFont(ofSize: 13)
        tv.textColor = .labelColor
        tv.drawsBackground = false
        scrollView.drawsBackground = false
        tv.string = session.text
        tv.setSelectedRange(NSRange(location: 0, length: 0))
        let source = sourceID
        let layer = TextDecorationLayer(textView: tv, sourceID: source, textIsLoaded: true) { Self.makeAnchor(sourceID: source, text: $0, range: $1) }
        self.layer = layer
        view = scrollView
        observeSession()
        if let pendingDecorations { layer.setDecorations(pendingDecorations) }
        if let pendingBook { layer.attach(pendingBook) }
        pendingBook = nil
        pendingDecorations = nil
    }

    override func viewDidLayout() {
        super.viewDidLayout()
        applyPendingPosition()
    }

    override func viewDidAppear() {
        super.viewDidAppear()
        if wantsFocus { focus() }
    }

    // MARK: Session sync

    /// External changes (disk reload, checkpoint restore) arrive through `session.text`.
    private func observeSession() {
        withObservationTracking { _ = session.text } onChange: { [weak self] in
            Task { @MainActor in
                self?.syncFromSession()
                self?.observeSession()
            }
        }
    }

    /// The whole text is replaced, so the layer resolves and settles every mark again.
    private func syncFromSession() {
        let tv = textView
        guard tv.string != session.text else { return }
        let selected = tv.selectedRange()
        tv.string = session.text
        tv.setSelectedRange(NSRange(location: min(selected.location, (session.text as NSString).length), length: 0))
    }

    func textView(_ textView: NSTextView, shouldChangeTextIn range: NSRange, replacementString: String?) -> Bool {
        if let replacementString {
            layer?.exactEdit(TextEdit(location: range.location, removedLength: range.length, insertedLength: (replacementString as NSString).length))
        }
        return true
    }

    func textDidChange(_ notification: Notification) {
        session.edit(textView.string)
    }

    // MARK: Selection

    func textViewDidChangeSelection(_ notification: Notification) {
        selectionTask?.cancel()
        selectionTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(50))
            guard !Task.isCancelled, let self else { return }
            self.selectionContinuation.yield(self.currentSnapshot())
        }
    }

    func currentSnapshot() -> SelectionSnapshot? { layer?.snapshot() }

    /// Quote context is cut on composed-character boundaries and never exceeds 32 UTF-16 units.
    nonisolated static func makeAnchor(sourceID: UUID, text: String, range: NSRange) -> Anchor? {
        let ns = text as NSString
        guard range.length > 0, NSMaxRange(range) <= ns.length else { return nil }
        let context = 32, maxExact = 4096

        var exactEnd = NSMaxRange(range)
        if range.length > maxExact {
            exactEnd = range.location + maxExact
            if exactEnd < ns.length {
                let r = ns.rangeOfComposedCharacterSequence(at: exactEnd)
                if r.location < exactEnd { exactEnd = r.location }
            }
        }
        var prefixStart = max(0, range.location - context)
        if prefixStart > 0 {
            let r = ns.rangeOfComposedCharacterSequence(at: prefixStart)
            if r.location < prefixStart { prefixStart = NSMaxRange(r) }
        }
        var suffixEnd = min(ns.length, NSMaxRange(range) + context)
        if suffixEnd < ns.length {
            let r = ns.rangeOfComposedCharacterSequence(at: suffixEnd)
            if r.location < suffixEnd { suffixEnd = r.location }
        }
        let exact = ns.substring(with: NSRange(location: range.location, length: exactEnd - range.location))
        let prefix = ns.substring(with: NSRange(location: prefixStart, length: range.location - prefixStart))
        let suffix = ns.substring(with: NSRange(location: NSMaxRange(range), length: max(0, suffixEnd - NSMaxRange(range))))
        return Anchor(sourceID: sourceID, selectors: [
            .textQuote(exact: exact, prefix: prefix, suffix: suffix),
            .textPosition(start: range.location, end: NSMaxRange(range))
        ])
    }

    // MARK: Decorations, marks and reveal

    /// Rendering attributes never touch the text storage, so the document never turns dirty.
    func setDecorations(_ decorations: [Decoration]) {
        if let layer { layer.setDecorations(decorations) } else { pendingDecorations = decorations }
    }

    var marksMode: MarksMode { .writing }

    func attach(_ book: MarkBook) {
        if let layer { layer.attach(book) } else { pendingBook = book }
    }

    func revealMark(forward: Bool) -> (id: UUID, rectInWindow: CGRect)? { layer?.revealMark(forward: forward) }
    func rectInWindow(ofMark id: UUID) -> CGRect? { layer?.rectInWindow(ofMark: id) }

    func collapseSelection() {
        let range = textView.selectedRange()
        textView.setSelectedRange(NSRange(location: NSMaxRange(range), length: 0))
    }

    func textView(_ view: NSTextView, menu: NSMenu, for event: NSEvent, at charIndex: Int) -> NSMenu? {
        MarkMenu.insert(layer?.menuItems(at: charIndex) ?? [], into: menu)
        return menu
    }

    func reveal(_ anchor: Anchor, flash: Bool) {
        guard let range = TextAnchorResolver(text: textView.string).resolve(anchor).range else { return }
        textView.scrollRangeToVisible(range)
        guard flash, let manager = textView.textLayoutManager, let r = layer?.textRange(range) else { return }
        manager.addRenderingAttribute(.backgroundColor, value: DecorationStyle.flash.color, for: r)
        Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(1200))
            guard let self, let manager = self.textView.textLayoutManager, let r = self.layer?.textRange(range) else { return }
            manager.removeRenderingAttribute(.backgroundColor, for: r)
            self.layer?.repaint(range)          // marks and decorations the flash covered come back
        }
    }

    // MARK: Position, focus, close

    func readingPosition() -> ReadingPosition {
        let tv = textView
        let top = scrollView.contentView.bounds.minY + tv.textContainerInset.height
        let point = NSPoint(x: tv.textContainerInset.width, y: top)
        return .text(utf16Offset: tv.characterIndexForInsertion(at: point))
    }

    func restore(_ position: ReadingPosition) {
        guard case .text = position else { return }
        pendingPosition = position
        if isViewLoaded, view.bounds.width > 0 { applyPendingPosition() }
    }

    private func applyPendingPosition() {
        guard case let .text(offset)? = pendingPosition, view.bounds.width > 0,
              let manager = textView.textLayoutManager else { return }
        pendingPosition = nil
        let length = (textView.string as NSString).length
        guard let location = manager.textContentManager?.location(manager.documentRange.location, offsetBy: min(max(0, offset), length)),
              let fragment = manager.textLayoutFragment(for: location) else { return }
        let y = max(0, fragment.layoutFragmentFrame.minY - textView.textContainerInset.height)
        scrollView.contentView.scroll(to: NSPoint(x: 0, y: y))
        scrollView.reflectScrolledClipView(scrollView.contentView)
    }

    func focus() {
        wantsFocus = true
        guard let window = isViewLoaded ? view.window : nil else { return }
        wantsFocus = false
        window.makeFirstResponder(textView)
    }

    func prepareForClose() async {
        layer?.settle()
        layer?.stop()
        selectionTask?.cancel()
        selectionContinuation.finish()
        await session.flush()
    }
}


/// Text view that leaves file drags to the window: Finder files dropped on an open document are imported by
/// `LibraryImporter` (via `MainColumn`'s drop), not inserted into the text as paths. Text and image drags still work.
final class PlainTextView: NSTextView {
    /// Everything a Finder file drag can satisfy: file/URL types, the legacy filenames type (a `dyn.*` UTI) and file promises.
    nonisolated static func offersFiles(_ type: NSPasteboard.PasteboardType) -> Bool {
        let raw = type.rawValue
        return type == .fileURL || type == .URL || type == .fileContents || raw.hasPrefix("dyn.")
            || raw == "NSFilenamesPboardType" || raw == "Apple URL pasteboard type" || raw == "WebURLsWithTitlesPboardType"
            || raw.hasPrefix("com.apple.NSFilePromise") || raw == "com.apple.pasteboard.promised-file-content-type"
    }

    override var acceptableDragTypes: [NSPasteboard.PasteboardType] {
        super.acceptableDragTypes.filter { !Self.offersFiles($0) }
    }
}
