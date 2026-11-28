//
//  LayoutState+QuickNote.swift
//  Bind
//
//  An empty Peek or a new note is a place to write. A draft is a session with no file, so opening one costs
//  nothing and leaves nothing behind. The first save with real writing makes the file, keeping the draft's id.
//  Its H1 is its name. Writing with no H1 is kept under a dated Untitled name rather than lost.
//

import AppKit
import os

extension LayoutState {
    private var peekSession: DocumentSession? { sessions.session(for: peekTab?.sourceID) }

    /// The active tab's document, if it has a name a link can use.
    private var aboutTarget: String? {
        activeTab?.sourceID.flatMap(SourceNameIndex.shared.source(id:)).map(SourceNameIndex.shared.linkTarget(for:))
    }

    func startDraftIfPeekIsEmpty() {
        guard rightPanelMode == .peek, peekTab == nil, pendingPeekLoads == 0 else { return }
        startDraft()
    }

    private func startDraft(back: [UUID] = []) {
        surfaces.noteDraftRequested()
        let id = UUID()
        let starter = QuickNote.starter(about: aboutTarget)
        surfaces.placeCaret(at: (starter as NSString).length, sourceID: id)
        let session = sessions.retain(sourceID: id, tabID: SurfaceStore.peekTabID, kind: .markdown, fileURL: nil, ephemeralText: starter)
        session.startDraft(starter: starter) { [weak self] text in await self?.createDraftFile(id: id, text: text) }
        var tab = TabModel(id: SurfaceStore.peekTabID, title: "New note", icon: DocumentKind.markdown.sidebarIcon,
                           documentKind: .markdown, sourceID: id)
        tab.back = back
        peekTab = tab
    }

    /// ⌘N and New Note: a draft in a tab, under the rules Peek's follow. `location` is where the file will go,
    /// and Inbox if nil. A blank draft on screen is already what was asked for.
    public func newNote(in location: ActiveStorageLocation? = nil) {
        if sessions.session(for: activeTab?.sourceID)?.isBlankDraft == true { surfaces.focusActive(); return }
        let id = UUID()
        let starter = QuickNote.starter(about: nil)
        surfaces.placeCaret(at: (starter as NSString).length, sourceID: id)
        openDocumentTab(id: id, title: "New note", kind: .markdown, sourceID: id, initialText: starter)
        sessions.session(for: id)?.startDraft(starter: starter, location: location) { [weak self] text in
            await self?.createDraftFile(id: id, text: text, in: location)
        }
    }

    /// ⌥⌘N: a new draft even over a file, which stays on Back. A blank draft is already what was asked for.
    public func newQuickNote() {
        if peekSession?.isBlankDraft != true {
            let back = peekBackStack
            clearPeekSlot(keepingFocus: false)
            startDraft(back: back)
            surfaces.focusNextPeekSurface()
        } else {
            surfaces.focusPeek()
        }
        peekTakesKeyboard = rightPanelMode != .peek
        setRightPanelMode(.peek)
    }

    /// ⌥⌘A: cites where the reader is on the main side in the note in Peek, or in a new draft if Peek is empty.
    /// The keyboard stays put, and the line appearing is the feedback.
    func addToAbout() {
        guard let target = citation else { NSSound.beep(); return }
        if peekTab == nil, pendingPeekLoads == 0 {
            startDraft()
            if let session = peekSession, let edit = QuickNote.aboutEdit(adding: target, to: session.text) {
                session.edit(edit.applied(to: session.text))
                surfaces.placeCaret(at: (session.text as NSString).length, sourceID: session.sourceID)
            }
        } else if let session = peekSession, session.kind == .markdown, session.state == .ready, !session.isLocked {
            if let edit = QuickNote.aboutEdit(adding: target, to: session.text), !surfaces.applyToPeek(edit, sourceID: session.sourceID) {
                session.edit(edit.applied(to: session.text))
            }
        } else {
            NSSound.beep()
            return
        }
        setRightPanelMode(.peek)
    }

    /// The main document and the place in it, as a link target. Nil with no source to name.
    private var citation: String? {
        guard let tab = activeTab, let id = tab.sourceID, let source = SourceNameIndex.shared.source(id: id) else { return nil }
        let position = surfaces.citationPosition(tabID: tab.id) ?? .text(utf16Offset: 0)
        let text = source.kind == .markdown ? sessions.session(for: id)?.text : nil
        return SourceNameIndex.shared.linkTarget(for: source) + QuickNote.fragment(at: position, in: text, name: source.name)
    }

    /// History for whatever replaces the slot. A blank draft leaves no trace.
    var peekBackStack: [UUID] {
        guard let tab = peekTab else { return [] }
        guard let id = tab.sourceID, peekSession?.isBlankDraft != true else { return tab.back }
        return tab.back + [id]
    }

    /// An untouched draft names the document on the main side, whichever that is now.
    func refreshDraftStarter() {
        guard let session = peekSession, session.isUntouchedDraft else { return }
        let starter = QuickNote.starter(about: aboutTarget)
        guard starter != session.draftStarter else { return }
        session.followStarter(starter)
    }

    /// A linked document's rename reaches the name index after the tab, so drafts follow the index.
    public func followNameChanges() async {
        for await _ in SourceNameIndex.shared.changes() { refreshDraftStarter() }
    }

    private func createDraftFile(id: UUID, text: String, in location: ActiveStorageLocation? = nil) async -> DocumentSession.DraftFile? {
        var name = QuickNote.title(in: text) ?? QuickNote.untitledName(at: Date())
        if !SourceNameIndex.shared.isNameFree(name, for: id) { name = QuickNote.untitledName(at: Date()) }
        do {
            let item = try await notes.createNote(id: id, name: name, content: Data(text.utf8), in: location)
            if peekTab?.sourceID == id {
                peekTab?.title = item.name
                peekTab?.fileURL = item.fileURL
            }
            if let index = tabs.firstIndex(where: { $0.id == id }) {
                tabs[index].title = item.name
                tabs[index].fileURL = item.fileURL
            }
            return (ProviderDocumentIO(item: item, sourceID: id, provider: notes), item.fileURL)
        } catch {
            Self.logger.error("Quick note was not saved: \(error.localizedDescription, privacy: .public)")
            return nil
        }
    }

    /// While a note is unfiled in Inbox or `isNew`, its first H1 is its name. An empty H1 or a name in use changes
    /// nothing. Elsewhere a rename would break links until rename repair (5.2).
    @discardableResult
    func syncNoteName(sourceID: UUID, text: String, isNew: Bool = false) async -> BindStorageItem? {
        // A locked document's name doesn't follow its heading.
        let locked = sessions.session(for: sourceID)?.isLocked == true
        let result = await Self.renameFromHeading(sourceID: sourceID, text: text, isNew: isNew, locked: locked, provider: notes)
        if result?.renamed == true { await refreshTabs(using: notes) }
        return result?.item
    }

    /// The rename behind `syncNoteName`, usable without a window (quit). `renamed` says whether the name changed.
    static func renameFromHeading(sourceID: UUID, text: String, isNew: Bool, locked: Bool,
                                  provider: BindStorageProvider) async -> (item: BindStorageItem, renamed: Bool)? {
        guard let item = await provider.item(forSourceID: sourceID) else { return nil }
        guard !locked, item.isUnfiledNote || isNew, let title = QuickNote.title(in: text), title != item.name,
              SourceNameIndex.shared.isNameFree(title, for: sourceID),
              let renamed = try? await provider.renameItem(item, to: title) else { return (item, false) }
        return (renamed, true)
    }

    /// Viewing a note never renames it, so only an edited one is checked.
    func noteLeftPeek(_ session: DocumentSession) {
        guard session.kind == .markdown, session.hasBeenEdited else { return }
        checkName(of: session)
    }

    /// Leaving a tab only matters to a note that was a draft a moment ago.
    func noteLeftTab(_ session: DocumentSession?) {
        if let session, session.adoptsTitle { checkName(of: session) }
    }

    private func checkName(of session: DocumentSession) {
        let isNew = session.adoptsTitle
        session.adoptsTitle = false
        Task {
            await session.flush()
            await syncNoteName(sourceID: session.sourceID, text: session.text, isNew: isNew)
        }
    }
}

// MARK: Lock

extension LayoutState {
    /// Locks or unlocks the Markdown document in the main tab. Unlocking an agent's document asks once, because
    /// it becomes the user's for good.
    func toggleDocumentLock() {
        guard let tab = activeTab, tab.documentKind == .markdown, let id = tab.sourceID,
              let session = sessions.session(for: id), session.state == .ready else { return }
        Task {
            let store = BindMetadataStore.shared
            let current = try? await store.fetchSource(id: id)
            guard let current else { NSSound.beep(); return }   // a draft has no row yet, so nothing to lock
            let lock = !session.isLocked
            if !lock, current.origin == .agent, !confirmAdopt() { return }
            if let updated = try? await store.setLocked(lock, sourceID: id) { session.setLocked(updated.locked) }
        }
    }

    private func confirmAdopt() -> Bool {
        let alert = NSAlert()
        alert.messageText = "Make this document yours?"
        alert.informativeText = "You'll be able to edit it."
        alert.addButton(withTitle: "Make It Mine")
        alert.addButton(withTitle: "Cancel")
        return alert.runModal() == .alertFirstButtonReturn
    }
}

// MARK: ⌘S

extension LayoutState {
    /// Saving is automatic, so ⌘S only flushes. In Inbox it also names the note and offers somewhere to file it.
    func saveNote(sourceID: UUID?) async {
        guard let sourceID, let session = sessions.session(for: sourceID), session.isTextKind else { return }
        await session.flush()
        guard let item = await syncNoteName(sourceID: sourceID, text: session.text, isNew: session.adoptsTitle), item.isUnfiledNote,
              let folders = try? await notes.libraryFolders(),
              let choice = chooseFolder(LibraryFolderChoice.list(from: folders)) else { return }
        do {
            _ = try await notes.moveItem(item, to: choice.location)
            await refreshTabs(using: notes)
        } catch {
            LibraryImporter.present(error: error)
        }
    }
}

/// A place ⌘S can file a note: the library root or a managed folder, never Inbox. Linked folders wait until
/// moving a managed note into one is confirmed to work.
struct LibraryFolderChoice: Equatable {
    var title: String
    var depth: Int
    var location: ActiveStorageLocation

    /// In tree order, children under their parent.
    static func list(from folders: [BindFolderRecord]) -> [LibraryFolderChoice] {
        let children = Dictionary(grouping: folders.filter { $0.id != BindFolderRecord.inboxID }, by: \.parentFolderID)
        var list = [LibraryFolderChoice(title: "Library", depth: 0, location: .rootLibrary)]
        func add(parent: UUID?, depth: Int) {
            for folder in (children[parent] ?? []).sorted(by: { ($0.rank, $0.name) < ($1.rank, $1.name) }) {
                list.append(LibraryFolderChoice(title: folder.name, depth: depth, location: .managedFolder(folder)))
                add(parent: folder.id, depth: depth + 1)
            }
        }
        add(parent: nil, depth: 1)
        return list
    }

    @MainActor
    static func chooseFromMenu(_ choices: [LibraryFolderChoice]) -> LibraryFolderChoice? {
        PointerMenu.choose(choices.map { .init(title: $0.title, indent: $0.depth) }, header: "File in").map { choices[$0] }
    }
}

extension BindStorageItem {
    var isUnfiledNote: Bool {
        guard kind == .markdown, case .managed(_, let folderID) = locationType else { return false }
        return folderID == BindFolderRecord.inboxID
    }
}
