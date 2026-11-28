import AppKit
import Observation

/// When the pill shows and hides, and what its buttons do. One per window. Times come in as arguments so the
/// rules can be tested without a window or a clock.
///
/// - It shows when a selection is finished: made with the mouse, once the button is up (under the line where the drag
///   ended, at the pointer); made with ⇧ and the arrows, once ⇧ is up (under the selection's end). Never while either
///   is held, and never for ⌘A or a find match.
/// - One mark per span: a selection that touches a mark opens that mark's pill instead of offering a new one.
/// - While it shows, 1, 2 and 3 choose Revisit, Explain and Note (the window's monitor takes them before the text view);
///   any other key hides it and goes on, so typing over a selection still works (except a digit: Esc first).
/// - It hides on a selection change, a scroll or pinch, another key, a tab change or Esc. It takes the keyboard only
///   for its note field.
@MainActor @Observable
final class MarkPill {
    struct Presentation: Equatable {
        enum Target: Equatable { case selection, mark(UUID) }
        var target: Target
        let sourceID: UUID
        /// The line the pill sits under (above when there's no room), in window coordinates.
        let rectInWindow: CGRect
        /// Where along that line: the pointer's x when the mouse opened it, else the line's start.
        var pointerX: CGFloat? = nil
        /// The note field is open and has the keyboard.
        var editingNote: Bool = false
    }

    /// How often to look at the button while a drag is still going.
    static let releasePoll: TimeInterval = 0.03

    private(set) var presentation: Presentation?

    /// What the user last did with the window: a selection after a mouse-down was made with the mouse, one after a
    /// ⇧-arrow with the keyboard.
    private enum Input { case none, mouse, key, keySelection }

    @ObservationIgnored private var current: (snapshot: SelectionSnapshot, sourceID: UUID, mode: MarksMode)?
    @ObservationIgnored private var lastInput = Input.none
    @ObservationIgnored private(set) var showAt: Date?
    @ObservationIgnored private var timer: Task<Void, Never>?
    /// Off in tests, which call `tick(now:)` themselves.
    @ObservationIgnored var schedulesItself = true
    /// The left button, read directly. The mouse-up that ends a drag never reaches an event monitor: a text view or a
    /// PDF view tracks the drag in its own loop and takes the events itself (Apple: local monitors don't see events
    /// "consumed by nested event-tracking loops"). So the pill asks the button instead of waiting for that event.
    @ObservationIgnored var buttonIsDown: () -> Bool = { NSEvent.pressedMouseButtons & 1 != 0 }
    /// ⇧, read the same way: a keyboard selection is finished when it comes up.
    @ObservationIgnored var shiftIsDown: () -> Bool = { NSEvent.modifierFlags.contains(.shift) }
    /// The pointer in the main window, where a mouse-opened pill goes.
    @ObservationIgnored var pointerInWindow: () -> CGPoint? = { NSApp?.mainWindow?.mouseLocationOutsideOfEventStream }

    @ObservationIgnored var book: (UUID) -> MarkBook? = { _ in nil }
    @ObservationIgnored var collapseSelection: (UUID) -> Void = { _ in }
    @ObservationIgnored var returnFocus: (UUID) -> Void = { _ in }

    // MARK: Inputs

    func selectionChanged(_ snapshot: SelectionSnapshot?, sourceID: UUID, mode: MarksMode, now: Date = Date()) {
        guard mode != .none else { return }
        if presentation?.editingNote == false { hide() }
        guard let snapshot else { current = nil; cancelPending(); return }
        current = (snapshot, sourceID, mode)
        if lastInput == .mouse || lastInput == .keySelection { arm(at: now, now: now) } else { cancelPending() }
    }

    /// Seen before a drag starts, so it marks the next selection as the mouse's.
    func mouseDown() {
        lastInput = .mouse
        current = nil              // a click starts a new selection; the old one must not get a pill
        cancelPending()
        if presentation?.editingNote != true { hide() }
    }

    /// Only when no view tracked the drag itself; the timer reads the button otherwise.
    func mouseUp(now: Date = Date()) {
        if lastInput == .mouse, current != nil, showAt == nil, presentation == nil { arm(at: now, now: now) }
    }

    /// 1, 2 or 3 with the pill showing: true when it chose an intent and the key goes no further.
    func intentKey(_ characters: String) -> Bool {
        guard let presentation, !presentation.editingNote,
              let intent = MarkIntent.allCases.first(where: { $0.key == characters }) else { return false }
        choose(intent)
        return true
    }

    /// Any other key that reached the window while the note field didn't have it. `selecting`: ⇧ with an arrow,
    /// Home, End or a page key, which grows a selection.
    func keyDown(selecting: Bool = false) {
        guard presentation?.editingNote != true else { return }
        lastInput = selecting ? .keySelection : .key
        cancelPending()
        hide()
    }

    func scrolled() {
        guard presentation?.editingNote != true else { return }
        cancelPending()
        hide()
    }

    func tabChanged() {
        current = nil
        cancelPending()
        hide()
    }

    func escape() { hide() }

    /// A click on a mark in a read-only surface, ⌘' / ⇧⌘', or Edit Note… in the tab. Opened by the mouse, it goes
    /// where the pointer is along the line; by a key, at the line's start.
    func openMark(_ id: UUID, rectInWindow: CGRect, sourceID: UUID, byMouse: Bool = true, editingNote: Bool = false) {
        cancelPending()
        book(sourceID)?.selectedMarkID = id
        presentation = Presentation(target: .mark(id), sourceID: sourceID, rectInWindow: rectInWindow,
                                    pointerX: byMouse ? pointerInWindow()?.x : nil, editingNote: editingNote)
    }

    /// A finished ⌥-drag crop on a PDF: its pill at once, under the region.
    func offer(_ snapshot: SelectionSnapshot, sourceID: UUID) {
        cancelPending()
        current = (snapshot, sourceID, .reading)
        presentation = Presentation(target: .selection, sourceID: sourceID, rectInWindow: snapshot.rectInWindow, pointerX: pointerInWindow()?.x)
    }

    func tick(now: Date = Date()) {
        guard let showAt, now >= showAt, let current else { return }
        let byKey = lastInput == .keySelection
        if byKey ? shiftIsDown() : buttonIsDown() {
            arm(at: now.addingTimeInterval(Self.releasePoll), now: now)
            return
        }
        self.showAt = nil
        // By the mouse: under the selection's edge nearest the pointer, where the drag ended, forwards or backwards.
        // By the keyboard: under its end.
        let pointer = byKey ? nil : pointerInWindow()
        let edges = current.snapshot.edgeLines.isEmpty ? [current.snapshot.rectInWindow] : current.snapshot.edgeLines
        let line = pointer.map { p in edges.min { abs($0.midY - p.y) < abs($1.midY - p.y) }! } ?? edges.last!
        let x = pointer?.x ?? line.maxX
        if let touching = current.snapshot.touchingMarkID {
            cancelPending()
            book(current.sourceID)?.selectedMarkID = touching
            presentation = Presentation(target: .mark(touching), sourceID: current.sourceID, rectInWindow: line, pointerX: x)
            return
        }
        presentation = Presentation(target: .selection, sourceID: current.sourceID, rectInWindow: line, pointerX: x)
    }

    // MARK: Actions (the pill's buttons and keys)

    /// On a selection: makes the mark. Note keeps the pill open on the new mark with its note field. On a mark:
    /// switches its intent, and Note opens the note field.
    func choose(_ intent: MarkIntent) {
        guard let presentation, let book = book(presentation.sourceID) else { return }
        switch presentation.target {
        case .selection:
            guard let current, current.sourceID == presentation.sourceID, current.snapshot.touchingMarkID == nil else { return hide() }
            let mark = book.add(intent: intent, snapshot: current.snapshot)
            self.current = nil
            collapseSelection(presentation.sourceID)
            if intent == .note {
                self.presentation = Presentation(target: .mark(mark.id), sourceID: presentation.sourceID, rectInWindow: presentation.rectInWindow,
                                                 pointerX: presentation.pointerX, editingNote: true)
            } else {
                hide()
            }
        case .mark(let id):
            book.setIntent(id, intent)
            if intent == .note { editNote() }
        }
    }

    func editNote() {
        guard presentation != nil, case .mark = presentation?.target else { return }
        presentation?.editingNote = true
    }

    func saveNote(_ text: String) {
        guard let presentation, case .mark(let id) = presentation.target else { return }
        book(presentation.sourceID)?.setNote(id, text)
        hide()
    }

    func remove() {
        guard let presentation, case .mark(let id) = presentation.target else { return }
        book(presentation.sourceID)?.remove(id)
        hide()
    }

    func copyQuote() {
        guard let presentation, case .mark(let id) = presentation.target, let mark = book(presentation.sourceID)?.mark(id) else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(mark.quote, forType: .string)
        hide()
    }

    /// The mark the pill is showing, if any.
    var shownMark: MarkRecord? {
        guard let presentation, case .mark(let id) = presentation.target else { return nil }
        return book(presentation.sourceID)?.mark(id)
    }

    // MARK: Internals

    func hide() {
        guard let shown = presentation else { return }
        presentation = nil
        if shown.editingNote { returnFocus(shown.sourceID) }
    }

    private func arm(at time: Date, now: Date) {
        showAt = time
        guard schedulesItself else { return }
        timer?.cancel()
        let delay = max(0, time.timeIntervalSince(now))
        timer = Task { [weak self] in
            if delay > 0 { try? await Task.sleep(for: .seconds(delay)) }
            guard !Task.isCancelled else { return }
            self?.tick()
        }
    }

    private func cancelPending() {
        showAt = nil
        timer?.cancel()
        timer = nil
    }
}

/// Watches the window's mouse, key and scroll events for the pill. Events in the pill's own window are its own.
@MainActor
final class MarkPillEvents {
    private var monitor: Any?
    private weak var pill: MarkPill?
    /// The pill's panel.
    weak var pillWindow: NSWindow?

    init(pill: MarkPill, pillWindow: NSWindow?) {
        self.pill = pill
        self.pillWindow = pillWindow
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .leftMouseUp, .keyDown, .scrollWheel, .magnify]) { [weak self] event in
            let swallow = MainActor.assumeIsolated { self?.handle(event) ?? false }
            return swallow ? nil : event
        }
    }

    isolated deinit {
        if let monitor { NSEvent.removeMonitor(monitor) }
    }

    /// True to swallow the event: Esc with the pill showing closes it and goes no further.
    private func handle(_ event: NSEvent) -> Bool {
        guard let pill, let window = event.window else { return false }
        if event.type == .keyDown, event.keyCode == 53, pill.presentation != nil, window.isKeyWindow { pill.escape(); return true }
        // The pill's own window, or the window it belongs to, even while the pill has the keyboard.
        guard window !== pillWindow, window.isKeyWindow || window === pillWindow?.parent else { return false }
        switch event.type {
        case .leftMouseDown: pill.mouseDown()
        case .leftMouseUp: pill.mouseUp()
        case .keyDown:
            let modifiers = event.modifierFlags.intersection([.command, .option, .control, .shift])
            if modifiers.isEmpty, let typed = event.charactersIgnoringModifiers, pill.intentKey(typed) { return true }
            pill.keyDown(selecting: modifiers.contains(.shift) && Self.selectionKeys.contains(event.keyCode))
        case .scrollWheel, .magnify: pill.scrolled()      // a pinch zoom moves the words too
        default: break
        }
        return false
    }

    /// Keys that grow a selection with ⇧: the arrows, Home, End, Page Up and Page Down.
    private static let selectionKeys: Set<UInt16> = [123, 124, 125, 126, 115, 119, 116, 121]
}
