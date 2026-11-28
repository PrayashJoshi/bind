import AppKit
import Foundation
import Testing
@testable import Bind

/// Link gestures, in-place navigation and the per-tab back stack.
@MainActor
struct BindNavigationTests {
    private func item(_ name: String, id: UUID = UUID()) -> BindStorageItem {
        BindStorageItem(
            id: id.uuidString, name: name, kind: .markdown,
            locationType: .managed(documentID: id, folderID: nil),
            fileURL: URL(fileURLWithPath: "/tmp/bind-nav-\(id.uuidString).md"), sourceID: id
        )
    }

    private func resolver(_ items: [BindStorageItem]) -> LayoutState.SourceResolver {
        { id in items.first { $0.sourceID == id } }
    }

    @Test func modifiersPickTheTarget() {
        #expect(LinkTarget(modifiers: []) == .here)
        #expect(LinkTarget(modifiers: .shift) == .here)
        #expect(LinkTarget(modifiers: .option) == .here)
        #expect(LinkTarget(modifiers: .command) == .peek)
        #expect(LinkTarget(modifiers: [.command, .shift]) == .newTab)
    }

    @Test func clickReplacesTheTabInPlace() async {
        let layout = LayoutState()
        let a = item("A"), b = item("B"), c = item("C")
        layout.openTab(for: a)
        layout.openTab(for: c)
        layout.selectTab(id: a.sourceID!)
        let index = layout.tabs.firstIndex { $0.id == a.sourceID }

        await layout.navigate(from: a.sourceID!, to: b)

        #expect(layout.tabs.firstIndex { $0.id == b.sourceID } == index)
        #expect(!layout.tabs.contains { $0.id == a.sourceID })
        #expect(layout.selectedTabID == b.sourceID)
        #expect(layout.activeTab?.title == "B")
        #expect(layout.activeTab?.back == [a.sourceID!])
        #expect(layout.sessions.session(for: a.sourceID) == nil)
        #expect(layout.sessions.session(for: b.sourceID) != nil)
    }

    @Test func targetAlreadyOpenIsSelectedAndHistoryStays() async {
        let layout = LayoutState()
        let a = item("A"), b = item("B")
        layout.openTab(for: a)
        layout.openTab(for: b)
        layout.selectTab(id: a.sourceID!)
        let count = layout.tabs.count

        await layout.navigate(from: a.sourceID!, to: b)

        #expect(layout.tabs.count == count)
        #expect(layout.selectedTabID == b.sourceID)
        #expect(layout.tabs.first { $0.id == a.sourceID }?.back == [])
    }

    @Test func theCurrentPageStaysUntilTheNextHasLoaded() async {
        let layout = LayoutState()
        let a = item("A"), b = item("B")
        layout.openTab(for: a)

        let navigation = Task { await layout.navigate(from: a.sourceID!, to: b) }
        await Task.yield()
        #expect(layout.activeTab?.sourceID == a.sourceID)
        #expect(layout.isLoadingPage)

        await navigation.value
        #expect(layout.activeTab?.sourceID == b.sourceID)
        #expect(layout.pendingPageLoads == 0)
        #expect(layout.sessions.session(for: a.sourceID) == nil)
    }

    @Test func tabWithoutAFileIsNeverReplaced() async {
        let layout = LayoutState()
        let note = layout.openDocumentTab(title: "Agent note", kind: .markdown, initialText: "only copy")
        let target = item("Target")

        await layout.navigate(from: note.sourceID!, to: target)

        #expect(layout.tabs.contains { $0.id == note.id })
        #expect(layout.selectedTabID == target.sourceID)
    }

    @Test func backAndForwardWalkTheStack() async {
        let layout = LayoutState()
        let a = item("A"), b = item("B"), c = item("C")
        let resolve = resolver([a, b, c])
        layout.openTab(for: a)
        await layout.navigate(from: a.sourceID!, to: b)
        await layout.navigate(from: b.sourceID!, to: c)
        #expect(layout.activeTab?.back == [a.sourceID!, b.sourceID!])
        #expect(!layout.canGoForward)

        await layout.goBack(resolve: resolve)
        #expect(layout.activeTab?.title == "B")
        await layout.goBack(resolve: resolve)
        #expect(layout.activeTab?.title == "A")
        #expect(!layout.canGoBack)
        #expect(layout.activeTab?.forward == [c.sourceID!, b.sourceID!])

        await layout.goForward(resolve: resolve)
        #expect(layout.activeTab?.title == "B")
        #expect(layout.activeTab?.back == [a.sourceID!])
        #expect(layout.activeTab?.forward == [c.sourceID!])
    }

    @Test func newNavigationClearsForward() async {
        let layout = LayoutState()
        let a = item("A"), b = item("B"), c = item("C")
        layout.openTab(for: a)
        await layout.navigate(from: a.sourceID!, to: b)
        await layout.goBack(resolve: resolver([a, b]))
        #expect(layout.canGoForward)

        await layout.navigate(from: a.sourceID!, to: c)

        #expect(!layout.canGoForward)
        #expect(layout.activeTab?.back == [a.sourceID!])
    }

    @Test func goneSourcesAreSkipped() async {
        let layout = LayoutState()
        let a = item("A"), gone = item("Gone"), c = item("C")
        layout.openTab(for: a)
        await layout.navigate(from: a.sourceID!, to: gone)
        await layout.navigate(from: gone.sourceID!, to: c)

        await layout.goBack(resolve: resolver([a, c]))

        #expect(layout.activeTab?.title == "A")
        #expect(!layout.canGoBack)
    }

    @Test func backOntoAnOpenSourceSelectsItsTab() async {
        let layout = LayoutState()
        let a = item("A"), b = item("B")
        layout.openTab(for: a)
        await layout.navigate(from: a.sourceID!, to: b)
        layout.openTab(for: a)                     // A now has its own tab again
        let count = layout.tabs.count
        layout.selectTab(id: b.sourceID!)

        await layout.goBack(resolve: resolver([a, b]))

        #expect(layout.selectedTabID == a.sourceID)
        #expect(layout.tabs.count == count)
    }
}

/// The single Peek slot beside the tabs. Every `LayoutState` shares its fixed id, so these can't interleave.
@MainActor
@Suite(.serialized)
struct BindPeekTests {
    private func item(_ name: String, id: UUID = UUID()) -> BindStorageItem {
        BindStorageItem(
            id: id.uuidString, name: name, kind: .markdown,
            locationType: .managed(documentID: id, folderID: nil),
            fileURL: URL(fileURLWithPath: "/tmp/bind-peek-\(id.uuidString).md"), sourceID: id
        )
    }

    private func resolver(_ items: [BindStorageItem]) -> LayoutState.SourceResolver {
        { id in items.first { $0.sourceID == id } }
    }

    @Test func openingReplacesTheSlotAndReleasesTheOldSession() async {
        let layout = LayoutState()
        let a = item("A"), b = item("B"), c = item("C")
        layout.openTab(for: a)
        let count = layout.tabs.count

        await layout.openPeek(b)
        #expect(layout.rightPanelMode == .peek)
        #expect(layout.peekTab?.sourceID == b.sourceID)
        #expect(layout.sessions.session(for: b.sourceID) != nil)

        await layout.openPeek(c)
        #expect(layout.peekTab?.sourceID == c.sourceID)
        #expect(layout.sessions.session(for: b.sourceID) == nil)
        #expect(layout.tabs.count == count)
        #expect(!layout.tabs.contains { $0.id == SurfaceStore.peekTabID })
    }

    @Test func theActiveTabsOwnSourceIsNotPeeked() async {
        let layout = LayoutState()
        let a = item("A")
        layout.openTab(for: a)

        let shown = await layout.openPeek(a)
        #expect(shown == nil)
        #expect(layout.peekTab == nil)
        #expect(layout.rightPanelMode == nil)
    }

    @Test func selectingATabOfThePeekedSourceClosesPeek() async {
        let layout = LayoutState()
        let a = item("A"), b = item("B")
        layout.openTab(for: a)
        layout.openTab(for: b)
        layout.selectTab(id: a.sourceID!)
        await layout.openPeek(b)
        #expect(layout.tabs.contains { $0.id == b.sourceID })     // the hidden tab may share the session

        layout.selectTab(id: b.sourceID!)

        #expect(layout.peekTab == nil)
        #expect(layout.rightPanelMode == nil)
        #expect(layout.sessions.session(for: b.sourceID) != nil)  // the tab still holds it
    }

    @Test func openInTabMovesTheFileOutOfPeek() async {
        let layout = LayoutState()
        let a = item("A"), b = item("B")
        layout.openTab(for: a)
        await layout.openPeek(b)

        layout.openPeekInTab()

        #expect(layout.peekTab == nil)
        #expect(layout.selectedTabID == b.sourceID)
        #expect(layout.rightPanelMode == nil)
        #expect(layout.sessions.session(for: b.sourceID) != nil)
    }

    @Test func historyLivesInTheSlot() async {
        let layout = LayoutState()
        let a = item("A"), b = item("B"), c = item("C")
        layout.openTab(for: a)
        await layout.openPeek(b)
        await layout.openPeek(c)
        #expect(layout.peekTab?.back == [b.sourceID!])
        #expect(layout.activeTab?.back == [])

        let resolve = resolver([a, b, c])
        await layout.goBack(inPeek: true, resolve: resolve)
        #expect(layout.peekTab?.sourceID == b.sourceID)
        #expect(layout.peekTab?.forward == [c.sourceID!])

        await layout.goForward(inPeek: true, resolve: resolve)
        #expect(layout.peekTab?.sourceID == c.sourceID)
        #expect(layout.peekTab?.back == [b.sourceID!])

        await layout.openPeek(a)                                     // the active tab's source: nothing moves
        await layout.openPeek(item("D"))                             // a ⌘-click from anywhere keeps Back
        #expect(layout.peekTab?.back == [b.sourceID!, c.sourceID!])
    }

    @Test func backSkipsTheActiveTabsSource() async {
        let layout = LayoutState()
        let a = item("A"), b = item("B"), c = item("C"), d = item("D")
        layout.openTab(for: d)
        await layout.openPeek(a)
        await layout.openPeek(b)
        await layout.openPeek(c)
        let resolve = resolver([a, b, c, d])
        layout.closeTab(id: d.sourceID!)
        layout.openTab(for: b)                                    // back from C would land on the active source

        await layout.goBack(inPeek: true, resolve: resolve)

        #expect(layout.peekTab?.sourceID == a.sourceID)
    }

    @Test func modeOutlivesTheSlotPerTab() async {
        let layout = LayoutState()
        let a = item("A"), b = item("B"), c = item("C")
        layout.openTab(for: a)
        await layout.openPeek(c)
        layout.openTab(for: b)
        #expect(layout.rightPanelMode == .peek)                // new tabs inherit the panel
        layout.rightPanelMode = nil
        layout.selectTab(id: a.sourceID!)
        #expect(layout.rightPanelMode == .peek)
        #expect(layout.peekTab?.sourceID == c.sourceID)
    }

    @Test func panelToggleReopensWhatItShowed() async throws {
        let layout = LayoutState()
        layout.perform(.toggleRightPanel)
        #expect(layout.rightPanelMode == .chat)
        layout.perform(.toggleRightPanel)
        #expect(layout.rightPanelMode == nil)

        await layout.openPeek(item("Note"))
        layout.perform(.toggleRightPanel)
        #expect(layout.rightPanelMode == nil)
        layout.perform(.toggleRightPanel)
        #expect(layout.rightPanelMode == .peek)
        layout.closePeek()
    }
}
