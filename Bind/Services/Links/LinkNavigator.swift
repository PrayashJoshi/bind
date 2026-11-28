import AppKit

/// Where a link click lands. The destination depends only on the gesture, not on the pane it came from.
enum LinkTarget: Equatable {
    case here, peek, newTab

    init(modifiers: NSEvent.ModifierFlags) {
        if modifiers.contains(.command) {
            self = modifiers.contains(.shift) ? .newTab : .peek
        } else {
            self = .here
        }
    }
}

/// Opens what a `[[link]]` points at: any source, optionally at a heading or PDF page. A missing bare name is
/// created beside the linking note, titled with its name. Names are the only link form; nothing is written into the user's files.
@MainActor
final class LinkNavigator {
    static let shared = LinkNavigator()

    weak var layout: LayoutState?
    private let provider = BindStorageProvider.shared
    private let store = BindMetadataStore.shared

    /// `raw` is what the engine reports for a click: `Name`, `Name#Heading` or `Paper.pdf#page=12`.
    func open(_ name: String, from sourceID: UUID, target: LinkTarget = .here) async {
        let raw = name.trimmingCharacters(in: .whitespaces)                 // `[[Note |label]]` reports "Note "
        if LinkParser.isWeb(raw) {
            if let url = LinkParser.webURL(raw) { NSWorkspace.shared.open(url) } else { NSSound.beep() }
            return
        }
        guard let link = LinkParser.links(in: "[[\(raw)]]").first else { return }
        switch SourceNameIndex.shared.resolve(link.target, from: sourceID) {
        case .found(let source): await open(source, link: link, from: sourceID, target: target)
        case .ambiguous(let candidates):
            if let source = choose(among: candidates) { await open(source, link: link, from: sourceID, target: target) }
        case .missing: await create(link.target, besides: sourceID, target: target)
        }
    }

    private func open(_ source: NamedSource, link: ParsedLink, from sourceID: UUID, target: LinkTarget) async {
        guard let item = await provider.item(forSourceID: source.id) else { return }
        let peekID = await show(item, from: sourceID, target: target)
        if let heading = link.heading {
            SurfaceStore.shared.reveal(Anchor(sourceID: source.id, selectors: [.headingPath([heading])]), sourceID: source.id, tabID: peekID)
        } else if let page = link.page, page > 0 {
            SurfaceStore.shared.reveal(Anchor(sourceID: source.id, selectors: [.pdfPage(index: page - 1, label: nil, quads: [])]), sourceID: source.id, tabID: peekID)
        }
    }

    /// Returns Peek's tab id when the link landed there. A source in Peek is never the active tab's,
    /// so a link from it was clicked inside Peek, where click and ⌘-click both navigate the panel.
    @discardableResult
    private func show(_ item: BindStorageItem, from sourceID: UUID, target: LinkTarget) async -> UUID? {
        guard let layout else { return nil }
        let inPeek = layout.peekTab?.sourceID == sourceID
        switch target {
        case .newTab:
            layout.openTab(for: item, inBackground: true)
            return nil
        case .here where !inPeek:
            await layout.navigate(from: sourceID, to: item)
            return nil
        case .here, .peek:
            return await layout.openPeek(item)?.id
        }
    }

    /// Opens a note at a place in it, for a list that points into notes. `origin` is the document showing the list.
    func open(_ noteID: UUID, at anchor: Anchor, from origin: UUID, target: LinkTarget = .here) async {
        guard let item = await provider.item(forSourceID: noteID) else { return }
        let peekID = await show(item, from: origin, target: target)
        SurfaceStore.shared.reveal(anchor, sourceID: noteID, tabID: peekID)
    }

    // MARK: Ambiguous

    /// Name and folder of each candidate.
    private func choose(among candidates: [NamedSource]) -> NamedSource? {
        let choices = candidates.map { source in
            PointerMenu.Choice(title: source.path.isEmpty ? source.fileName : "\(source.fileName) — \(source.path)")
        }
        return PointerMenu.choose(choices).map { candidates[$0] }
    }

    // MARK: Missing

    private func create(_ name: String, besides sourceID: UUID, target: LinkTarget) async {
        guard QuickNote.canCreate(named: name) else { NSSound.beep(); return }
        do {
            let body = QuickNote.starter(title: name)
            let item = try await provider.createDocument(name: name, kind: .markdown, initialContent: Data(body.utf8), in: await location(besides: sourceID))
            if let id = LayoutState.sourceID(of: item) { SurfaceStore.shared.placeCaret(at: (body as NSString).length, sourceID: id) }
            await show(item, from: sourceID, target: target)
        } catch {
            LibraryImporter.present(error: error)
        }
    }

    /// The folder of the linking note: its linked folder and sub-path, its managed folder, or the library root.
    private func location(besides sourceID: UUID) async -> ActiveStorageLocation {
        guard let source = try? await store.fetchSource(id: sourceID) else { return .rootLibrary }
        switch source.storage {
        case .linked:
            guard let id = source.linkedFolderID, let folder = try? await store.fetchLinkedFolder(id: id) else { return .rootLibrary }
            return .linkedFolder(folder: folder, subpath: source.parentRelPath?.isEmpty == false ? source.parentRelPath : nil)
        case .managed:
            guard let id = source.folderID, let folder = try? await store.fetchFolder(id: id) else { return .rootLibrary }
            return .managedFolder(folder)
        case .web:
            return .rootLibrary
        }
    }
}
