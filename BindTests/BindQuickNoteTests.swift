import AppKit
import Foundation
import SwiftUI
import Testing
@testable import Bind

struct QuickNoteRulesTests {
    @Test func starterNamesTheDocumentOrIsJustATitle() {
        #expect(QuickNote.starter(about: "Paper.pdf") == "about:: [[Paper.pdf]]\n\n# ")
        #expect(QuickNote.starter(about: nil) == "# ")
    }

    private func added(_ target: String, to text: String) -> String {
        QuickNote.aboutEdit(adding: target, to: text)?.applied(to: text) ?? text
    }

    @Test func addingToAboutFollowsTheHeaderRules() {
        // No line yet: above the title, or above whatever comes first.
        #expect(added("Paper.pdf#page=2", to: "# Title\n\nBody") == "about:: [[Paper.pdf#page=2]]\n\n# Title\n\nBody")
        #expect(added("A", to: "Just prose") == "about:: [[A]]\n\nJust prose")
        #expect(added("A", to: "") == "about:: [[A]]\n\n")
        #expect(added("A", to: "---\nk: v\n---\n# T") == "---\nk: v\n---\nabout:: [[A]]\n\n# T")
        #expect(added("A", to: "tags:: x") == "tags:: x\nabout:: [[A]]\n\n")
        // An existing line is a comma list.
        #expect(added("B", to: "about:: [[A]]\n\n# T") == "about:: [[A]], [[B]]\n\n# T")
        #expect(added("B", to: "about:: [[A]]  \n# T") == "about:: [[A]], [[B]]\n# T")
        #expect(added("A", to: "about::\n# T") == "about:: [[A]]\n# T")
        #expect(added("A", to: "about:: \n# T") == "about:: [[A]]\n# T")
        // Duplicates, bare links and other pages.
        #expect(QuickNote.aboutEdit(adding: "a", to: "about:: [[A]]") == nil)
        #expect(QuickNote.aboutEdit(adding: "P.pdf#page=5", to: "about:: [[P.pdf#page=5]]") == nil)
        #expect(added("P.pdf#page=5", to: "about:: [[Q]], [[P.pdf]], [[R]]") == "about:: [[Q]], [[P.pdf#page=5]], [[R]]")
        #expect(added("P.pdf#page=6", to: "about:: [[P.pdf#page=5]]") == "about:: [[P.pdf#page=5]], [[P.pdf#page=6]]")
        // Only a line above the body counts.
        #expect(added("A", to: "# T\n\nabout:: [[B]]") == "about:: [[A]]\n\n# T\n\nabout:: [[B]]")
    }

    @Test func theFragmentNamesThePlace() {
        let text = "# Note\n\nIntro\n\n## Setup\n\nBody\n\n## Odd|name\n\nx"
        func at(_ words: String) -> ReadingPosition { .text(utf16Offset: (text as NSString).range(of: words).location) }
        #expect(QuickNote.fragment(at: .pdf(pageIndex: 1, pointInPage: .zero, scale: nil), in: nil, name: "Paper") == "#page=2")
        #expect(QuickNote.fragment(at: at("Body"), in: text, name: "Note") == "#Setup")
        #expect(QuickNote.fragment(at: at("Intro"), in: text, name: "Note") == "")         // its own title adds nothing
        #expect(QuickNote.fragment(at: at("Intro"), in: text, name: "Other") == "#Note")
        #expect(QuickNote.fragment(at: .text(utf16Offset: 0), in: "no headings", name: "Note") == "")
        #expect(QuickNote.fragment(at: at("x"), in: text, name: "Note") == "")             // `|` can't sit in a link
        #expect(QuickNote.fragment(at: .text(utf16Offset: 3), in: nil, name: "code") == "")
    }

    @Test func headerLinesAreNotWriting() {
        #expect(!QuickNote.hasWriting("about:: [[Paper.pdf#page=2]]\n\n# ", starter: "# "))
        #expect(!QuickNote.hasWriting("about:: [[A]], [[B]]\n\n# ", starter: "about:: [[A]]\n\n# "))
        #expect(QuickNote.hasWriting("about:: [[A]]\n\n# Title", starter: "# "))
        #expect(QuickNote.hasWriting("See: this:: and that", starter: "# "))
    }

    @Test func linksAreWrittenTheWayAutocompleteWritesThem() {
        func source(_ name: String, _ ext: String?, _ kind: DocumentKind) -> NamedSource {
            NamedSource(id: UUID(), name: name, ext: ext, kind: kind, folderKey: "f", rootKey: "r", lastOpenedAt: nil)
        }
        #expect(QuickNote.linkTarget(for: source("Paper", "pdf", .pdf)) == "Paper.pdf")
        #expect(QuickNote.linkTarget(for: source("Note", "md", .markdown)) == "Note")
    }

    @Test func onlyRealWritingCounts() {
        let starter = QuickNote.starter(about: "Paper.pdf")
        #expect(!QuickNote.hasWriting(starter, starter: starter))
        #expect(!QuickNote.hasWriting("#", starter: starter))
        #expect(!QuickNote.hasWriting("# \n\n  \n", starter: starter))
        #expect(QuickNote.hasWriting(starter + "T", starter: starter))
        #expect(QuickNote.hasWriting(starter + "\n\nbody", starter: starter))
    }

    @Test func titleIsTheFirstH1Cleaned() {
        #expect(QuickNote.title(in: "about:: [[A]]\n\n# My: note/one\n\n# Second") == "My noteone")
        #expect(QuickNote.title(in: "# \n\nbody") == nil)
        #expect(QuickNote.title(in: "## Not a title") == nil)
        #expect(QuickNote.title(in: "# ///") == nil)
        #expect(QuickNote.title(in: "# " + String(repeating: "a", count: 200))?.count == QuickNote.maxNameLength)
        #expect(QuickNote.title(in: "# wait..") == "wait.")
    }

    @Test func untitledNameCarriesTheMinute() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        let date = calendar.date(from: DateComponents(year: 2026, month: 11, day: 6, hour: 14, minute: 32))!
        #expect(QuickNote.untitledName(at: date, calendar: calendar) == "Untitled 2026-11-06 14.32")
    }
}

extension BindPeekTests {
    private func fixture() async throws -> (layout: LayoutState, provider: BindStorageProvider, cleanup: () -> Void) {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("bind-quick-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let store = BindMetadataStore(inMemory: true)
        let provider = BindStorageProvider(metadataStore: store, contentStorage: BindContentStorage(baseDirectory: dir))
        let layout = LayoutState()
        layout.notes = provider
        return (layout, provider, { layout.closePeek(); try? FileManager.default.removeItem(at: dir) })
    }

    private func document(_ name: String, ext: String = "pdf", kind: DocumentKind = .pdf) -> (BindStorageItem, NamedSource) {
        let id = UUID()
        let url = URL(fileURLWithPath: "/tmp/bind-absent-\(id.uuidString).\(ext)")
        let item = BindStorageItem(id: id.uuidString, name: name, kind: kind, locationType: .managed(documentID: id, folderID: nil), fileURL: url, sourceID: id)
        return (item, NamedSource(id: id, name: name, ext: ext, kind: kind, folderKey: "f", rootKey: "managed", lastOpenedAt: nil))
    }

    private func draft(_ layout: LayoutState) throws -> DocumentSession {
        try #require(layout.sessions.session(for: layout.peekTab?.sourceID))
    }

    private func type(_ text: String, into session: DocumentSession) async throws {
        session.edit(text)
        try await session.saveNow()
    }

    @Test func showingAnEmptyPeekStartsADraftThatFollowsTheTabUntilEdited() async throws {
        let (layout, _, cleanup) = try await fixture()
        defer { cleanup() }
        let (a, sourceA) = document("Paper"), (b, sourceB) = document("Book")
        SourceNameIndex.shared.replace(with: [sourceA, sourceB])

        layout.perform(.showPeek)
        #expect(try draft(layout).text == "# ")                 // Home has no document
        let id = layout.peekTab?.sourceID

        layout.openTab(for: a)
        #expect(try draft(layout).text == "about:: [[Paper.pdf]]\n\n# ")
        layout.openTab(for: b)
        #expect(try draft(layout).text == "about:: [[Book.pdf]]\n\n# ")
        #expect(layout.peekTab?.sourceID == id)

        let session = try draft(layout)
        session.edit("about:: [[Book.pdf]]\n\n# T")
        layout.selectTab(id: a.sourceID!)
        #expect(session.text == "about:: [[Book.pdf]]\n\n# T")  // an edited note stays as written
    }

    @Test func anUntouchedDraftNeverBecomesAFile() async throws {
        let (layout, provider, cleanup) = try await fixture()
        defer { cleanup() }
        layout.perform(.showPeek)
        let session = try draft(layout), id = session.sourceID
        try await session.saveNow()
        await session.flush()
        layout.closePeek()
        await session.flush()
        #expect(await provider.item(forSourceID: id) == nil)
        #expect(layout.peekTab == nil)
        #expect(layout.rightPanelMode == nil)
    }

    @Test func addToAboutOpensADraftThatStaysInMemoryAndStaysPut() async throws {
        let (layout, provider, cleanup) = try await fixture()
        defer { cleanup() }
        let (a, sourceA) = document("Paper"), (b, sourceB) = document("Book")
        SourceNameIndex.shared.replace(with: [sourceA, sourceB])
        layout.openTab(for: a)
        layout.perform(.addToAbout)
        let session = try draft(layout), id = session.sourceID
        #expect(session.text == "about:: [[Paper.pdf]]\n\n# ")
        #expect(layout.rightPanelMode == .peek)

        session.edit("about:: [[Paper.pdf#page=2]]\n\n# ")     // now it says something the starter doesn't
        layout.openTab(for: b)
        layout.perform(.addToAbout)
        #expect(session.text == "about:: [[Paper.pdf#page=2]], [[Book.pdf]]\n\n# ")
        try await session.saveNow()
        await session.flush()
        #expect(await provider.item(forSourceID: id) == nil)

        session.edit(session.text + "A title")
        try await session.saveNow()
        #expect(await provider.item(forSourceID: id) != nil)
    }

    private func noteTab(_ layout: LayoutState) throws -> DocumentSession {
        try #require(layout.sessions.session(for: layout.activeTab?.sourceID))
    }

    @Test func aNewNoteIsADraftInATabThatLeavesNothingBehind() async throws {
        let (layout, provider, cleanup) = try await fixture()
        defer { cleanup() }
        let before = layout.tabs.count
        layout.perform(.newNote)
        let session = try noteTab(layout), id = session.sourceID
        #expect(session.text == "# ")
        layout.perform(.newNote)
        #expect(layout.tabs.count == before + 1)                 // a blank draft is already what was asked for
        layout.closeTab(id: id)
        await session.flush()
        #expect(await provider.item(forSourceID: id) == nil)
    }

    @Test func aNewNoteBecomesAnInboxFileNamedByItsHeading() async throws {
        let (layout, provider, cleanup) = try await fixture()
        defer { cleanup() }
        layout.perform(.newNote)
        let session = try noteTab(layout), id = session.sourceID
        let name = "New \(UUID().uuidString.prefix(8))"
        try await type("# \(name)", into: session)
        let item = try #require(await provider.item(forSourceID: id))
        #expect(item.name == name)
        #expect(item.isUnfiledNote)
        #expect(layout.activeTab?.title == name)
        #expect(layout.activeTab?.fileURL != nil)
    }

    @Test func aNewNoteInAFolderTakesItsFinishedTitleWhenLeft() async throws {
        let (layout, provider, cleanup) = try await fixture()
        defer { cleanup() }
        let folder = try await provider.createSubfolder(name: "F \(UUID().uuidString.prefix(6))", in: .rootLibrary)
        layout.newNote(in: folder)
        let session = try noteTab(layout), id = session.sourceID
        let name = "Finished \(UUID().uuidString.prefix(8))"
        try await type("# Fin", into: session)                   // an autosave caught the title half typed
        try await type("# \(name)", into: session)
        #expect(session.adoptsTitle)
        await layout.syncNoteName(sourceID: id, text: session.text, isNew: true)
        let item = try #require(await provider.item(forSourceID: id))
        #expect(item.name == name)
        if case .managed(_, let folderID) = item.locationType { #expect(folderID == folder.folderID) } else { Issue.record("not managed") }
        await layout.syncNoteName(sourceID: id, text: "# Later", isNew: false)
        #expect(await provider.item(forSourceID: id)?.name == name)   // outside Inbox an old note keeps its name
    }

    @Test func aNoteMadeInALinkedFolderKeepsItsDraftIdentity() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("BindDraftLinked-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = BindMetadataStore(inMemory: true)
        let provider = BindStorageProvider(metadataStore: store, contentStorage: BindContentStorage(baseDirectory: root.appendingPathComponent("content")))
        let bookmark = try BindSecurityScopedBookmark.createBookmark(for: root)
        let folder = try await store.createLinkedFolder(BindLinkedFolderRecord(name: "refs", url: root, bookmarkData: bookmark))
        let id = UUID()
        let item = try await provider.createNote(id: id, name: "Linked note", content: Data("# Linked note".utf8), in: .linkedFolder(folder: folder, subpath: nil))
        #expect(item.sourceID == id)
        #expect(await provider.item(forSourceID: id) != nil)
    }

    @Test func addToAboutNeedsADocumentOnTheMainSide() async throws {
        let (layout, _, cleanup) = try await fixture()
        defer { cleanup() }
        layout.perform(.addToAbout)
        #expect(layout.peekTab == nil)
    }

    @Test func aTitleMakesOneInboxNoteUnderTheSameID() async throws {
        let (layout, provider, cleanup) = try await fixture()
        defer { cleanup() }
        layout.perform(.showPeek)
        let session = try draft(layout), id = session.sourceID
        var saves = 0
        session.onSettled = { saves += 1 }
        let name = "Quick \(UUID().uuidString.prefix(8))"
        try await type("# \(name)", into: session)
        try await type("# \(name)\n\nbody", into: session)

        let item = try #require(await provider.item(forSourceID: id))
        #expect(saves > 0)                                       // the index hears about the new file at once
        #expect(item.name == name)
        #expect(item.isUnfiledNote)
        #expect(layout.peekTab?.sourceID == id)
        #expect(layout.peekTab?.title == name)
        #expect(layout.peekTab?.fileURL != nil)
        #expect(session.draftStarter == nil)
        #expect(session.writeCount == 1)                         // the file itself was the first write
        #expect(String(decoding: try await provider.readContent(of: item), as: UTF8.self) == "# \(name)\n\nbody")
    }

    @Test func aBodyUnderAnEmptyTitleIsUntitled() async throws {
        let (layout, provider, cleanup) = try await fixture()
        defer { cleanup() }
        layout.perform(.showPeek)
        let session = try draft(layout)
        try await type("# \n\nkept", into: session)
        #expect(await provider.item(forSourceID: session.sourceID)?.name.hasPrefix("Untitled ") == true)
    }

    @Test func aPendingEditIsSavedWhenTheDraftIsReplaced() async throws {
        let (layout, provider, cleanup) = try await fixture()
        defer { cleanup() }
        layout.perform(.showPeek)
        let session = try draft(layout)
        session.edit("# Replaced \(session.sourceID)")
        await layout.openPeek(BindNavigationItems.absent("Other"))
        await session.flush()
        #expect(await provider.item(forSourceID: session.sourceID) != nil)
        #expect(layout.peekTab?.back == [session.sourceID])
    }

    @Test func aLaterTitleChangeRenamesOnLeavingPeek() async throws {
        let (layout, provider, cleanup) = try await fixture()
        defer { cleanup() }
        layout.perform(.showPeek)
        let session = try draft(layout), id = session.sourceID
        let first = "First \(id)", second = "Second \(id)"
        try await type("# \(first)", into: session)
        try await type("# \(second)", into: session)
        #expect(await provider.item(forSourceID: id)?.name == first)
        layout.closePeek()
        for _ in 0..<100 where await provider.item(forSourceID: id)?.name != second { try await Task.sleep(for: .milliseconds(10)) }
        #expect(await provider.item(forSourceID: id)?.name == second)
    }

    @Test func aNameInUseIsLeftAlone() async throws {
        let (layout, provider, cleanup) = try await fixture()
        defer { cleanup() }
        let (_, taken) = document("Taken Name", ext: "md", kind: .markdown)
        SourceNameIndex.shared.replace(with: [taken])

        layout.perform(.showPeek)
        let session = try draft(layout), id = session.sourceID
        try await type("# Taken Name", into: session)
        let name = try #require(await provider.item(forSourceID: id)?.name)
        #expect(name.hasPrefix("Untitled "))

        let free = "Free \(id)"
        await layout.syncNoteName(sourceID: id, text: "# \(free)")
        #expect(await provider.item(forSourceID: id)?.name == free)
        await layout.syncNoteName(sourceID: id, text: "# Taken Name")
        #expect(await provider.item(forSourceID: id)?.name == free)
        await layout.syncNoteName(sourceID: id, text: "# \n\nno title")
        #expect(await provider.item(forSourceID: id)?.name == free)
    }

    @Test func viewingAnInboxNoteNeverRenamesIt() async throws {
        let (layout, provider, cleanup) = try await fixture()
        defer { cleanup() }
        let id = UUID()
        let item = try await provider.createManagedDocument(id: id, name: "Kept", kind: .markdown, initialContent: Data("# Other".utf8), folderID: BindFolderRecord.inboxID)
        await layout.openPeek(item)
        layout.closePeek()
        try await Task.sleep(for: .milliseconds(50))
        #expect(await provider.item(forSourceID: id)?.name == "Kept")
    }

    @Test func newQuickNoteKeepsTheOldFileOnBack() async throws {
        let (layout, _, cleanup) = try await fixture()
        defer { cleanup() }
        let peeked = BindNavigationItems.absent("Peeked")
        await layout.openPeek(peeked)

        layout.perform(.newQuickNote)
        let id = layout.peekTab?.sourceID
        #expect(id != peeked.sourceID)
        #expect(layout.peekTab?.back == [peeked.sourceID!])
        #expect(try draft(layout).isUntouchedDraft)

        layout.perform(.newQuickNote)                            // an untouched draft is already a new note
        #expect(layout.peekTab?.sourceID == id)
        #expect(layout.peekTab?.back == [peeked.sourceID!])
    }

    @Test func aLinkReplacesAnUntouchedDraftWithoutATraceButKeepsARealFileOnBack() async throws {
        let (layout, _, cleanup) = try await fixture()
        defer { cleanup() }
        layout.perform(.showPeek)
        let a = BindNavigationItems.absent("A"), b = BindNavigationItems.absent("B")
        await layout.openPeek(a)
        #expect(layout.peekTab?.back == [])

        await layout.openPeek(b)
        #expect(layout.peekTab?.back == [a.sourceID!])
    }

    @Test func aLinkIntoAClosedPanelStartsNoDraft() async throws {
        let (layout, _, cleanup) = try await fixture()
        defer { cleanup() }
        let a = BindNavigationItems.absent("A")
        await layout.openPeek(a)
        #expect(layout.peekTab?.sourceID == a.sourceID)
        #expect(layout.peekTab?.back == [])
    }

    @Test func showingPeekNeverReplacesAFileAndHidingKeepsTheDraft() async throws {
        let (layout, _, cleanup) = try await fixture()
        defer { cleanup() }
        let a = BindNavigationItems.absent("A")
        await layout.openPeek(a)
        layout.setRightPanelMode(.chat)
        layout.setRightPanelMode(.peek)
        #expect(layout.peekTab?.sourceID == a.sourceID)

        layout.closePeek()
        layout.perform(.showPeek)
        let session = try draft(layout)
        session.edit("# Held")
        layout.setRightPanelMode(.chat)
        layout.perform(.toggleRightPanel)
        layout.setRightPanelMode(.peek)
        #expect(layout.peekTab?.sourceID == session.sourceID)
        #expect(session.text == "# Held")
    }
}

extension BindPeekTests {
    private func inboxNote(_ provider: BindStorageProvider, layout: LayoutState, text: String) async throws -> (BindStorageItem, DocumentSession) {
        let id = UUID()
        let item = try await provider.createManagedDocument(id: id, name: "Old \(id)", kind: .markdown, initialContent: Data(text.utf8), folderID: BindFolderRecord.inboxID)
        await layout.openPeek(item)
        return (item, try #require(layout.sessions.session(for: id)))
    }

    private func fixtureForSaving() throws -> (LayoutState, BindMetadataStore, BindStorageProvider, () -> Void) {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("bind-save-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let store = BindMetadataStore(inMemory: true)
        let provider = BindStorageProvider(metadataStore: store, contentStorage: BindContentStorage(baseDirectory: dir))
        let layout = LayoutState()
        layout.notes = provider
        return (layout, store, provider, { layout.closePeek(); try? FileManager.default.removeItem(at: dir) })
    }

    @Test func savingAnInboxNoteNamesItAndFilesItWhereChosen() async throws {
        let (layout, store, provider, cleanup) = try fixtureForSaving()
        defer { cleanup() }
        let target = try await store.createFolder(BindFolderRecord(name: "Target"))
        let title = "Title \(UUID())"
        let (item, _) = try await inboxNote(provider, layout: layout, text: "# \(title)")
        var offered: [LibraryFolderChoice] = []
        layout.chooseFolder = { offered = $0; return $0.first { $0.title == "Target" } }

        await layout.saveNote(sourceID: item.sourceID)

        let moved = try #require(await provider.item(forSourceID: item.sourceID!))
        #expect(moved.name == title)
        #expect(!moved.isUnfiledNote)
        guard case .managed(_, let folderID) = moved.locationType else { Issue.record("not managed"); return }
        #expect(folderID == target.id)
        #expect(offered.map(\.title).contains("Library"))
        #expect(!offered.map(\.title).contains("Inbox"))
        #expect(layout.peekTab?.sourceID == item.sourceID)      // Peek keeps showing the note
        #expect(layout.peekTab?.title == title)
    }

    @Test func dismissingTheChoiceLeavesTheNoteInInbox() async throws {
        let (layout, _, provider, cleanup) = try fixtureForSaving()
        defer { cleanup() }
        let (item, _) = try await inboxNote(provider, layout: layout, text: "body")
        layout.chooseFolder = { _ in nil }
        await layout.saveNote(sourceID: item.sourceID)
        #expect(await provider.item(forSourceID: item.sourceID!)?.isUnfiledNote == true)
    }

    @Test func aFiledNoteFlushesAndAsksNothing() async throws {
        let (layout, store, provider, cleanup) = try fixtureForSaving()
        defer { cleanup() }
        let folder = try await store.createFolder(BindFolderRecord(name: "Filed"))
        let item = try await provider.createManagedDocument(id: UUID(), name: "Filed note", kind: .markdown, initialContent: Data("old".utf8), folderID: folder.id)
        await layout.openPeek(item)
        let session = try #require(layout.sessions.session(for: item.sourceID))
        await session.opened()
        var asked = false
        layout.chooseFolder = { _ in asked = true; return nil }
        session.edit("new")
        await layout.saveNote(sourceID: item.sourceID)
        #expect(!asked)
        #expect(!session.isDirty)
        #expect(String(decoding: try await provider.readContent(of: item), as: UTF8.self) == "new")
    }

    @Test func aPDFIsLeftAlone() async throws {
        let (layout, _, _, cleanup) = try fixtureForSaving()
        defer { cleanup() }
        var asked = false
        layout.chooseFolder = { _ in asked = true; return nil }
        let id = UUID()
        layout.sessions.retain(sourceID: id, tabID: id, kind: .pdf, fileURL: nil)
        defer { layout.sessions.release(tabID: id) }
        await layout.saveNote(sourceID: id)
        #expect(!asked)
    }
}

@MainActor
struct LibraryFolderChoiceTests {
    @Test func listsTheLibraryThenFoldersInTreeOrderWithoutInbox() {
        let inbox = BindFolderRecord(id: BindFolderRecord.inboxID, name: "Inbox")
        let a = BindFolderRecord(name: "A", rank: 1), b = BindFolderRecord(name: "B", rank: 2)
        let child = BindFolderRecord(name: "Child", parentFolderID: a.id)
        let list = LibraryFolderChoice.list(from: [b, child, inbox, a])
        #expect(list.map(\.title) == ["Library", "A", "Child", "B"])
        #expect(list.map(\.depth) == [0, 1, 2, 1])
    }

    @Test func onlyMarkdownInInboxIsUnfiled() {
        func item(_ kind: DocumentKind, _ location: BindStorageItem.LocationType) -> BindStorageItem {
            BindStorageItem(id: "x", name: "x", kind: kind, locationType: location)
        }
        #expect(item(.markdown, .managed(documentID: UUID(), folderID: BindFolderRecord.inboxID)).isUnfiledNote)
        #expect(!item(.markdown, .managed(documentID: UUID(), folderID: nil)).isUnfiledNote)
        #expect(!item(.markdown, .managed(documentID: UUID(), folderID: UUID())).isUnfiledNote)
        #expect(!item(.pdf, .managed(documentID: UUID(), folderID: BindFolderRecord.inboxID)).isUnfiledNote)
    }
}

enum BindNavigationItems {
    static func absent(_ name: String) -> BindStorageItem {
        let id = UUID()
        return BindStorageItem(id: id.uuidString, name: name, kind: .markdown, locationType: .managed(documentID: id, folderID: nil),
                               fileURL: URL(fileURLWithPath: "/tmp/bind-absent-\(id.uuidString).md"), sourceID: id)
    }
}
