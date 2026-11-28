import AppKit
import os
import SwiftUI

/// `DocumentKind` → surface factory. Unregistered kinds get a `PlaceholderSurface`.
@MainActor
final class SurfaceRegistry {
    typealias Factory = (DocumentSession) -> DocumentSurface
    private var factories: [DocumentKind: Factory] = [:]

    init(registerDefaults: Bool = true) {
        guard registerDefaults else { return }
        register([.plainText, .code, .html]) { PlainTextSurface(session: $0) }
        register([.markdown]) { MarkdownSurface(session: $0) }
        register([.pdf]) { PDFSurface(sourceID: $0.sourceID, fileURL: $0.fileURL) }
        register([.image]) { ImageSurface(sourceID: $0.sourceID, fileURL: $0.fileURL) }
    }

    func register(_ kinds: [DocumentKind], factory: @escaping Factory) {
        for kind in kinds { factories[kind] = factory }
    }

    func make(for session: DocumentSession) -> DocumentSurface {
        if let factory = factories[session.kind] { return factory(session) }
        return PlaceholderSurface(sourceID: session.sourceID, kind: session.kind,
                                  name: session.fileURL?.lastPathComponent ?? session.kind.rawValue)
    }
}

/// Live surfaces by tab id: at most `capacity` stay alive (LRU). Evicted surfaces save their position and
/// are rebuilt and restored when the tab is shown again.
@MainActor
final class SurfaceStore {
    static let shared = SurfaceStore()
    static let defaultCapacity = 6
    /// Peek's fixed tab id. Its surface never takes `activeID` or focus, and it is never evicted.
    static let peekTabID = UUID(uuidString: "0B1D0000-0000-4000-8000-00000000C0DE")!

    private let registry: SurfaceRegistry
    private let metadataStore: BindMetadataStore?
    private let capacity: Int
    private var surfaces: [UUID: DocumentSurface] = [:]
    private var order: [UUID] = []                       // least recently used first
    private var positions: [UUID: ReadingPosition] = [:] // sourceID -> last known
    private var placedCarets: Set<UUID> = []             // a new note's caret, kept until its surface is built
    private var selectionTasks: [UUID: Task<Void, Never>] = [:]
    private var activeID: UUID?
    /// A link asked to open a source at an anchor before its surface existed: the new surface reveals it instead of restoring its position.
    private var pendingReveals: [UUID: Anchor] = [:]
    /// Peek had the keyboard when its file changed, so the next surface takes it.
    private var peekWantsFocus = false
    private var draftInterval: OSSignpostIntervalState?
    /// One book per open source, shared when the same source is live in a tab and in Peek.
    private var books: [UUID: (book: MarkBook, tabs: Set<UUID>)] = [:]
    /// The window's pill. Set by `LayoutState`; nil in tests that don't need it.
    var markPill: MarkPill?

    init(registry: SurfaceRegistry = SurfaceRegistry(), metadataStore: BindMetadataStore? = .shared, capacity: Int = SurfaceStore.defaultCapacity) {
        self.registry = registry
        self.metadataStore = metadataStore
        self.capacity = max(2, capacity)
    }

    var liveTabIDs: Set<UUID> { Set(surfaces.keys) }

    /// The surface for a tab, built on first use. Switching tabs saves the previous tab's position.
    func surface(for tabID: UUID, session: DocumentSession) -> DocumentSurface {
        if tabID == Self.peekTabID {
            let surface = existingOrNew(tabID: tabID, session: session)
            if let draftInterval {
                BindSignposts.storage.endInterval("peek.draft", draftInterval)
                self.draftInterval = nil
            }
            if peekWantsFocus {
                peekWantsFocus = false
                surface.focus()
            }
            return surface
        }
        if activeID != tabID {
            if let previous = activeID { savePosition(tabID: previous) }
            markPill?.tabChanged()
            activeID = tabID
            order.removeAll { $0 == tabID }
            order.append(tabID)
            let surface = existingOrNew(tabID: tabID, session: session)
            evictIfNeeded()
            surface.focus()
            return surface
        }
        return existingOrNew(tabID: tabID, session: session)
    }

    private func existingOrNew(tabID: UUID, session: DocumentSession) -> DocumentSurface {
        if let existing = surfaces[tabID] { return existing }
        let surface = registry.make(for: session)
        surfaces[tabID] = surface
        if surface.marksMode != .none, let book = retainBook(sourceID: surface.sourceID, tabID: tabID) {
            surface.attach(book)
            if tabID != Self.peekTabID {
                let sourceID = surface.sourceID
                surface.onMarkClick { [weak self] id, rect in self?.markPill?.openMark(id, rectInWindow: rect, sourceID: sourceID) }
                (surface as? PDFSurface)?.onCrop = { [weak self] snapshot in self?.markPill?.offer(snapshot, sourceID: sourceID) }
            }
        }
        forwardSelection(of: surface, tabID: tabID)
        if let anchor = pendingReveals.removeValue(forKey: surface.sourceID) {
            surface.reveal(anchor, flash: true)
        } else {
            restorePosition(for: surface)
        }
        return surface
    }

    /// Reveals an anchor now in a live surface, or when the source's surface is next built. `tabID` names the
    /// surface when the same source may be live in two places.
    func reveal(_ anchor: Anchor, sourceID: UUID, tabID: UUID? = nil) {
        let live = tabID.map { surfaces[$0] } ?? surfaces.values.first { $0.sourceID == sourceID }
        if let live, live.sourceID == sourceID { live.reveal(anchor, flash: true) }
        else { pendingReveals[sourceID] = anchor }
    }

    func peekContains(_ responder: NSResponder?) -> Bool {
        guard let view = responder as? NSView,
              let root = surfaces[Self.peekTabID]?.viewController.viewIfLoaded else { return false }
        return view.isDescendant(of: root)
    }

    func focusNextPeekSurface() { peekWantsFocus = true }

    /// False when Peek's text view isn't up, for the caller to edit the session instead.
    func applyToPeek(_ edit: QuickNote.TextEdit, sourceID: UUID) -> Bool {
        guard let surface = surfaces[Self.peekTabID] as? MarkdownSurface, surface.sourceID == sourceID else { return false }
        return surface.apply(edit)
    }

    /// The live editor showing a note, if any. Its text and undo stack come first for an edit on the user's behalf.
    func markdownSurface(sourceID: UUID) -> MarkdownSurface? {
        surfaces.values.first { $0.sourceID == sourceID } as? MarkdownSurface
    }

    func citationPosition(tabID: UUID) -> ReadingPosition? { surfaces[tabID]?.citationPosition() }

    /// Where a PDF tab's reader is now. Read when asked, so scrolling costs nothing. Nil without a live surface.
    func pdfPlace(tabID: UUID) -> (page: Int, pageCount: Int)? { (surfaces[tabID] as? PDFSurface)?.place }

    func pdfSurface(tabID: UUID) -> PDFSurface? { surfaces[tabID] as? PDFSurface }

    func noteDraftRequested() { draftInterval = BindSignposts.storage.beginInterval("peek.draft") }

    /// Sends the keyboard to Peek now, or when its surface next comes on screen.
    func focusPeek() {
        if let surface = surfaces[Self.peekTabID], surface.viewController.viewIfLoaded?.window != nil {
            surface.focus()
        } else {
            peekWantsFocus = true
        }
    }

    /// Gives the keyboard back to the visible document, or to nothing when no document is on screen.
    func focusActive() {
        if let surface = activeID.flatMap({ surfaces[$0] }), surface.viewController.viewIfLoaded?.window != nil {
            surface.focus()
        } else {
            NSApp?.keyWindow?.makeFirstResponder(nil)
        }
    }

    private func restorePosition(for surface: DocumentSurface) {
        let id = surface.sourceID
        placedCarets.remove(id)
        if let known = positions[id] { surface.restore(known); return }
        guard let metadataStore else { return }
        Task { [weak surface] in
            guard let saved = try? await metadataStore.readingPosition(sourceID: id), saved.persists else { return }
            surface?.restore(saved)
        }
    }

    /// A new surface for this source starts with its caret here.
    func placeCaret(at utf16Offset: Int, sourceID: UUID) {
        positions[sourceID] = .text(utf16Offset: utf16Offset)
        placedCarets.insert(sourceID)
    }

    /// A fresh open starts text at the top. Tab switches and Back restore without coming through here, and a
    /// PDF keeps its place, because it reads like a book.
    func forgetTextPosition(sourceID: UUID) {
        if positions[sourceID]?.persists == false, !placedCarets.contains(sourceID) { positions[sourceID] = nil }
    }

    /// The one consumer of each surface's selection stream, fanning out: the chat reads the selection from
    /// `DocumentTextProvider`, and the pill decides whether to offer itself.
    private func forwardSelection(of surface: DocumentSurface, tabID: UUID) {
        let id = surface.sourceID
        // MVP: the pill lives over the main column, so Peek's selections don't get one.
        let mode = tabID == Self.peekTabID ? .none : surface.marksMode
        selectionTasks[tabID] = Task { [weak self] in
            for await snapshot in surface.selection {
                let text = snapshot.map { $0.textIsUnreliable ? $0.text + "\n(Note: page text is unreliable here.)" : $0.text }
                DocumentTextProvider.shared.setSelection(text, for: id)
                self?.markPill?.selectionChanged(snapshot, sourceID: id, mode: mode)
            }
        }
    }

    // MARK: Marks

    func markBook(sourceID: UUID) -> MarkBook? { books[sourceID]?.book }

    private func retainBook(sourceID: UUID, tabID: UUID) -> MarkBook? {
        guard let metadataStore else { return nil }
        let book = books[sourceID]?.book ?? MarkBook(sourceID: sourceID, store: metadataStore)
        books[sourceID] = (book, (books[sourceID]?.tabs ?? []).union([tabID]))
        return book
    }

    private func releaseBook(sourceID: UUID, tabID: UUID) {
        guard var entry = books[sourceID] else { return }
        entry.tabs.remove(tabID)
        if entry.tabs.isEmpty {
            entry.book.stop()
            books[sourceID] = nil
        } else {
            books[sourceID] = entry
        }
    }

    /// The live surface showing a source, preferring the active tab.
    func surface(showing sourceID: UUID) -> DocumentSurface? {
        if let activeID, let active = surfaces[activeID], active.sourceID == sourceID { return active }
        return surfaces.values.first { $0.sourceID == sourceID }
    }

    /// The document surface holding the keyboard, if any (a tab's or Peek's).
    func documentSurface(containing responder: NSResponder?) -> DocumentSurface? {
        guard let view = responder as? NSView else { return nil }
        return surfaces.values.first { surface in
            guard let root = surface.viewController.viewIfLoaded else { return false }
            return view.isDescendant(of: root)
        }
    }

    private func evictIfNeeded() {
        while surfaces.count > capacity, let victim = order.first(where: { $0 != activeID && surfaces[$0] != nil }) {
            order.removeAll { $0 == victim }
            savePosition(tabID: victim)
            teardown(tabID: victim)
        }
    }

    private func teardown(tabID: UUID) {
        guard let surface = surfaces.removeValue(forKey: tabID) else { return }
        selectionTasks.removeValue(forKey: tabID)?.cancel()
        let sourceID = surface.sourceID
        Task {
            await surface.prepareForClose()       // resolves and saves marks first, so the book must outlive it
            self.releaseBook(sourceID: sourceID, tabID: tabID)
        }
    }

    private func savePosition(tabID: UUID) {
        guard let surface = surfaces[tabID] else { return }
        let position = surface.readingPosition()
        positions[surface.sourceID] = position
        guard position.persists, let metadataStore else { return }
        let id = surface.sourceID
        Task { try? await metadataStore.saveReadingPosition(position, sourceID: id) }
    }

    /// Tab closed: persist where the reader was, then release the surface.
    func close(tabID: UUID) {
        savePosition(tabID: tabID)
        order.removeAll { $0 == tabID }
        if activeID == tabID { activeID = nil }
        teardown(tabID: tabID)
    }

    /// Quit: write every live position.
    func saveAllPositions() { for id in surfaces.keys { savePosition(tabID: id) } }
}

/// Hosts a surface's view controller in SwiftUI. The surface owns its responder chain, so ⌘C/⌘A/⌘F work natively.
struct SurfaceHost: NSViewControllerRepresentable {
    let surface: DocumentSurface

    func makeNSViewController(context: Context) -> NSViewController { surface.viewController }
    func updateNSViewController(_ controller: NSViewController, context: Context) {}
}
