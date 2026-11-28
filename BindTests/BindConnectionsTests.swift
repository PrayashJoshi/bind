import AppKit
import Testing
@testable import Bind

/// What a file is connected to, and how the keyboard walks it.
struct BindNeighbourhoodTests {
    private typealias Library = BindBacklinkTests.Library

    @Test func directionAndGrouping() async throws {
        let lib = try Library()
        let target = try await lib.add("Target", ext: "pdf", kind: .pdf)
        let text = String(repeating: "[[Target]] ", count: 1_294)
        let note = try await lib.add("Huge", text: text)

        let into = try await lib.service.neighbourhood(of: target)
        #expect(into.linkedFrom.map(\.sourceID) == [note])
        #expect(into.linkedFrom[0].links == 1_294)
        #expect(into.linksTo.isEmpty)                                  // a PDF links to nothing

        let out = try await lib.service.neighbourhood(of: note)
        #expect(out.linksTo.map(\.sourceID) == [target])
        #expect(out.linksTo[0].links == 1_294)
        #expect(out.linkedFrom.isEmpty)
    }

    @Test func sameNamedFilesFollowResolve() async throws {
        let lib = try Library()
        let here = try await lib.add("Paper", ext: "pdf", kind: .pdf, folder: "a")
        let there = try await lib.add("Paper", ext: "pdf", kind: .pdf, folder: "b")
        let note = try await lib.add("Reading", folder: "a", text: "[[Paper]]\n")
        #expect(try await lib.service.neighbourhood(of: here).linkedFrom.map(\.sourceID) == [note])
        #expect(try await lib.service.neighbourhood(of: there).linkedFrom.isEmpty)
        #expect(try await lib.service.neighbourhood(of: note).linksTo.map(\.sourceID) == [here])
    }

    @Test func aRenameMovesAtOnceAndLeavesAGhost() async throws {
        let lib = try Library()
        let target = try await lib.add("Old")
        let note = try await lib.add("Note", text: "[[Old]]\n")
        #expect(try await lib.service.neighbourhood(of: note).linksTo.map(\.sourceID) == [target])
        lib.rename(target, to: "New")
        let after = try await lib.service.neighbourhood(of: note)
        #expect(after.linksTo.map(\.target) == [.missing(key: "old")])
        #expect(after.linksTo[0].name == "Old")
        #expect(try await lib.service.neighbourhood(of: target).linkedFrom.isEmpty)
    }

    @Test func aLinkBothWaysIsOneCardInLinkedFrom() async throws {
        let lib = try Library()
        let one = try await lib.add("One", text: "[[Two]]\n")
        let two = try await lib.add("Two", text: "[[One]] and [[One]]\n")
        await lib.env.index(one)
        let around = try await lib.service.neighbourhood(of: one)
        #expect(around.linkedFrom.map(\.sourceID) == [two])
        #expect(around.linkedFrom[0].isTwoWay)
        #expect(around.linkedFrom[0].links == 3)
        #expect(around.linksTo.isEmpty)
    }

    @Test func ghostsForMissingAndAmbiguous() async throws {
        let lib = try Library()
        _ = try await lib.add("Twin", folder: "a")
        _ = try await lib.add("Twin", folder: "b")
        let note = try await lib.add("Note", folder: "c", text: "[[Nowhere]] [[Twin]]\n")
        let around = try await lib.service.neighbourhood(of: note)
        #expect(Set(around.linksTo.map(\.target)) == [.missing(key: "nowhere"), .ambiguous(key: "twin")])
        #expect(around.linksTo.allSatisfy { $0.sourceID == nil })
    }

    @Test func aSelfLinkIsLeftOut() async throws {
        let lib = try Library()
        let note = try await lib.add("Self", text: "[[Self]]\n")
        await lib.env.index(note)
        #expect(try await lib.service.neighbourhood(of: note) == Neighbourhood())
    }

    @Test func pathFormCounts() async throws {
        let lib = try Library()
        let target = try await lib.add("Paper", ext: "pdf", kind: .pdf, path: "refs")
        let note = try await lib.add("Note", text: "[[refs/Paper]] [[Paper]]\n")
        let around = try await lib.service.neighbourhood(of: target)
        #expect(around.linkedFrom.map(\.sourceID) == [note])
        #expect(around.linkedFrom[0].links == 2)                       // two spellings of one file
        #expect(try await lib.service.neighbourhood(of: note).linksTo.map(\.links) == [2])
    }

    @Test func embedsAreMarked() async throws {
        let lib = try Library()
        let image = try await lib.add("Fig", ext: "png", kind: .image)
        let note = try await lib.add("Note", text: "![[Fig.png]]\n")
        #expect(try await lib.service.neighbourhood(of: image).linkedFrom.map(\.isEmbed) == [true])
        #expect(try await lib.service.neighbourhood(of: note).linksTo.map(\.isEmbed) == [true])
    }

    @Test func rankedByRecencyThenCountThenName() async throws {
        let lib = try Library()
        let target = try await lib.add("Target", ext: "pdf", kind: .pdf)
        _ = try await lib.add("B many", text: "[[Target]] [[Target]]\n")
        _ = try await lib.add("A few", text: "[[Target]]\n")
        _ = try await lib.add("C few", text: "[[Target]]\n")
        _ = try await lib.add("Z opened", text: "[[Target]]\n", opened: Date(timeIntervalSince1970: 100))
        let names = try await lib.service.neighbourhood(of: target).linkedFrom.map(\.name)
        #expect(names == ["Z opened", "B many", "A few", "C few"])
    }
}

/// Every row of the work doc's key table, as changed after the first look.
@MainActor
struct BindPageFocusTests {
    private func item(_ id: UUID = UUID(), _ name: String = "File") -> BindStorageItem {
        BindStorageItem(id: id.uuidString, name: name, kind: .markdown, locationType: .managed(documentID: id, folderID: nil))
    }

    private func neighbours(_ count: Int) -> [Neighbour] {
        (0..<count).map { Neighbour(target: .file(UUID()), name: "N\($0)") }
    }

    private func browser() -> LibraryBrowser {
        let made = LibraryBrowser()
        made.resolveItem = { [self] in item($0, "Resolved") }
        made.isPresent = { _ in true }
        return made
    }

    /// In the page with the graph still hidden, and the answer in.
    private func entered(_ area: Neighbourhood) -> (LibraryBrowser, [Neighbour.ID]) {
        let made = browser()
        made.look(at: item(), in: .rootLibrary)
        made.enterPage()
        made.answer(area)
        return (made, (area.linkedFrom + area.linksTo).map(\.id))
    }

    @Test func enteringShowsNoGraphAndAsksForTheKeyboard() {
        let made = browser()
        #expect(!made.enterPage())                          // nothing to enter
        made.look(at: item(), in: .rootLibrary)
        #expect(made.enterPage())
        #expect(made.focus == .centre)
        #expect(!made.isGraphShown)
        #expect(made.keyboardRequests == 1)
        made.enterPage()
        #expect(made.keyboardRequests == 2)                 // already there: it only asks again
    }

    @Test func trashHasNoConnections() {
        let made = browser()
        made.look(at: item(), in: .trash)
        #expect(!made.enterPage())
        #expect(made.focus == .tree)
    }

    @Test func rightDoesNothingOnTheCentreSoAHeldKeyCantRevealTheGraph() {
        let (made, _) = entered(Neighbourhood(linksTo: neighbours(2)))
        made.move(.right)
        #expect(made.focus == .centre)
        #expect(!made.isGraphShown)
    }

    @Test func downRevealsAndLandsOnTheWayForward() {
        let (made, cards) = entered(Neighbourhood(linkedFrom: neighbours(2), linksTo: neighbours(1)))
        made.move(.down)
        #expect(made.isGraphShown)
        #expect(made.focus == .card(cards[2]))              // the first "Links to"

        let (noForward, only) = entered(Neighbourhood(linkedFrom: neighbours(2)))
        noForward.move(.down)
        #expect(noForward.focus == .card(only[0]))
    }

    @Test func downOnAFileWithNoLinksRevealsNothing() {
        let (made, _) = entered(Neighbourhood())
        made.move(.down)
        #expect(!made.isGraphShown)
        #expect(made.focus == .centre)
    }

    @Test func upFromACardThenUpAgainHidesTheGraph() {
        let (made, _) = entered(Neighbourhood(linksTo: neighbours(2)))
        made.move(.down)
        made.move(.up)
        #expect(made.focus == .centre)
        #expect(made.isGraphShown)
        made.move(.down)
        #expect(made.isGraphShown)
        made.move(.up)
        made.move(.up)
        #expect(!made.isGraphShown)
        #expect(made.focus == .centre)
    }

    @Test func leftFromTheCleanPreviewLeavesThePage() {
        let (made, _) = entered(Neighbourhood(linksTo: neighbours(1)))
        made.move(.left)
        #expect(made.focus == .tree)
        #expect(made.neighbourhood == nil)
        #expect(made.looked != nil)
    }

    @Test func upAndDownRunAlongAColumnAndStopAtItsEnd() {
        let (made, cards) = entered(Neighbourhood(linksTo: neighbours(3)))
        made.move(.down)
        made.move(.down)
        #expect(made.focus == .card(cards[1]))
        made.move(.down)
        made.move(.down)
        #expect(made.focus == .card(cards[2]))
        made.move(.up)
        made.move(.up)
        made.move(.up)
        #expect(made.focus == .centre)                      // past the top is the file
    }

    @Test func leftAndRightGoOneColumnAtATimeThroughTheCentre() {
        let (made, cards) = entered(Neighbourhood(linkedFrom: neighbours(1), linksTo: neighbours(1)))
        made.move(.down)
        #expect(made.focus == .card(cards[1]))
        made.move(.right)
        #expect(made.focus == .card(cards[1]))              // nothing further that way
        made.move(.left)
        #expect(made.focus == .centre)
        made.move(.left)
        #expect(made.focus == .card(cards[0]))
        made.move(.left)
        #expect(made.focus == .card(cards[0]))
        made.move(.right)
        #expect(made.focus == .centre)
        #expect(made.isGraphShown)
    }

    @Test func anEmptySideIsNoPlaceToGo() {
        let (made, _) = entered(Neighbourhood(linksTo: neighbours(1)))
        made.move(.down)
        made.move(.left)
        made.move(.left)
        #expect(made.focus == .centre)
        #expect(made.isGraphShown)                          // the tree is Esc's job while the graph is open
    }

    @Test func comingBackToAColumnResumesWhereYouLeft() {
        let (made, cards) = entered(Neighbourhood(linksTo: neighbours(5)))
        made.move(.down)
        for _ in 0..<3 { made.move(.down) }
        made.move(.left)
        #expect(made.focus == .centre)
        made.move(.right)
        #expect(made.focus == .card(cards[3]))
        made.move(.left)
        made.move(.down)
        #expect(made.focus == .card(cards[3]))
    }

    @Test func whatTheKeyboardIsOn() {
        let ghost = Neighbour(target: .missing(key: "x"), name: "X")
        let file = neighbours(1)
        let (made, cards) = entered(Neighbourhood(linkedFrom: file, linksTo: [ghost]))
        #expect(made.focusedSourceID == made.centreID)
        made.move(.down)
        #expect(made.focus == .card(cards[1]))
        #expect(made.focusedSourceID == nil)                // a ghost has nothing to open
        made.move(.left)
        made.move(.left)
        #expect(made.focusedSourceID == file[0].sourceID)
    }

    @Test func focusSurvivesALiveUpdateAndAVanishedCardMovesToItsNeighbour() {
        let list = neighbours(3)
        let (made, cards) = entered(Neighbourhood(linkedFrom: list))
        made.move(.down)
        made.move(.down)
        #expect(made.focus == .card(cards[1]))

        made.answer(Neighbourhood(linkedFrom: list.reversed()))
        #expect(made.focus == .card(cards[1]))              // by id

        made.answer(Neighbourhood(linkedFrom: [list[0], list[2]]))
        #expect(made.focus == .card(list[2].id))

        made.answer(Neighbourhood())
        #expect(made.focus == .centre)                      // never nothing
    }

    @Test func aFileGoingAwayOrADifferentLookEndsThePage() {
        let (first, _) = entered(Neighbourhood(linkedFrom: neighbours(1)))
        first.clear()
        #expect(first.focus == .tree)
        #expect(first.neighbourhood == nil)

        let (second, _) = entered(Neighbourhood(linkedFrom: neighbours(1)))
        second.look(at: item(), in: .rootLibrary)
        #expect(second.focus == .tree)

        let same = item()
        let third = browser()
        third.look(at: same, in: .rootLibrary)
        third.enterPage()
        third.update(item(UUID(uuidString: same.id)!, "Renamed"))
        #expect(third.focus == .centre)                     // the same file with a new name
    }

    @Test func aLateAnswerIsIgnored() {
        let (made, _) = entered(Neighbourhood())
        let id = made.centreID!
        made.leavePage()
        made.show(Neighbourhood(linkedFrom: neighbours(1)), for: id)
        #expect(made.neighbourhood == nil)
    }

    @Test func clickingACardTakesTheKeyboard() {
        let (made, cards) = entered(Neighbourhood(linkedFrom: neighbours(2)))
        made.move(.down)
        let before = made.keyboardRequests
        made.focusCard(cards[1])
        #expect(made.focus == .card(cards[1]))
        #expect(made.keyboardRequests == before + 1)
    }

    @Test func theCountsLineTogglesTheGraph() {
        let (made, _) = entered(Neighbourhood(linksTo: neighbours(1)))
        made.toggleGraph()
        #expect(made.isGraphShown)
        made.toggleGraph()
        #expect(!made.isGraphShown)
        #expect(made.focus == .centre)
    }

    @Test func leavingThePageOpensAClosedSidebarToTakeTheKeyboard() {
        let layout = LayoutState()
        layout.selectedTabID = layout.tabs.first { $0.documentKind == .library }!.id
        layout.showSidebar = false
        layout.returnKeyboardToTree()
        #expect(layout.showSidebar)
        #expect(layout.sidebarFocusRequest == true)

        let document = layout.openTab(title: "Note", kind: .markdown, sourceID: UUID())
        #expect(layout.selectedTabID == document.id)
        layout.showSidebar = false
        layout.sidebarFocusRequest = nil
        layout.returnKeyboardToTree()                       // the page went away because a document opened
        #expect(!layout.showSidebar)
        #expect(layout.sidebarFocusRequest == nil)
    }

    @Test func openingFromThePageGivesTheDocumentTheWidth() {
        let layout = LayoutState()
        let library = layout.tabs.first { $0.documentKind == .library }!.id
        layout.selectedTabID = library
        layout.showSidebar = true
        layout.rightPanelMode = .chat
        let id = UUID()
        let opened = layout.openTab(for: item(id), panelsClosed: true)
        #expect(layout.selectedTabID == opened.id)
        #expect(!opened.showSidebar)
        #expect(opened.rightPanelMode == nil)
        #expect(opened.resolvedSidebarMode == .info)        // what ⇧⌘B will show

        layout.selectedTabID = library
        #expect(layout.showSidebar)                         // the Library tab keeps its own panels
        #expect(layout.rightPanelMode == .chat)
    }

    @Test func aBackgroundTabIsAddedWithoutLeaving() {
        let layout = LayoutState()
        let library = layout.tabs.first { $0.documentKind == .library }!.id
        layout.selectedTabID = library
        let count = layout.tabs.count
        let file = item()
        let added = layout.openTab(for: file, inBackground: true)
        #expect(layout.tabs.count == count + 1)
        #expect(layout.selectedTabID == library)

        let again = layout.openTab(for: file, inBackground: true)
        #expect(again.id == added.id)                       // already open: nothing moves
        #expect(layout.tabs.count == count + 1)
        #expect(layout.selectedTabID == library)
    }

    @Test func focusKeysOnTheLibraryPage() {
        let layout = LayoutState()
        layout.selectedTabID = layout.tabs.first { $0.documentKind == .library }!.id
        layout.focusMain()                                  // no file: the tree keeps the keyboard
        #expect(layout.sidebarFocusRequest == true)
        #expect(layout.browser.focus == .tree)

        layout.sidebarFocusRequest = nil
        layout.browser.look(at: item(), in: .rootLibrary)
        layout.focusMain()                                  // a panel closing doesn't enter the page
        #expect(layout.browser.focus == .tree)
        #expect(layout.sidebarFocusRequest == true)

        layout.sidebarFocusRequest = nil
        layout.focus(.main)                                 // the focus key goes to the page
        #expect(layout.browser.focus == .centre)
        #expect(layout.sidebarFocusRequest == nil)

        let asked = layout.browser.keyboardRequests
        layout.focusMain()                                  // already there: it takes the keyboard back
        #expect(layout.browser.focus == .centre)
        #expect(layout.browser.keyboardRequests == asked + 1)
    }

    // MARK: - The walk

    /// In the graph, having pressed Return on the first of `hops` cards each time.
    private func walked(hops: Int) async -> (LibraryBrowser, [Neighbourhood]) {
        let made = browser()
        made.look(at: item(), in: .rootLibrary)
        made.enterPage()
        var areas = [Neighbourhood(linksTo: neighbours(3))]
        made.answer(areas[0])
        made.move(.down)
        for _ in 0..<hops {
            guard let id = made.focusedSourceID else { break }
            await made.recentre(on: id)
            let next = Neighbourhood(linksTo: neighbours(3))
            areas.append(next)
            made.answer(next)
            made.move(.down)
        }
        return (made, areas)
    }

    @Test func returnBringsACardForwardAndTheOldColumnsStayUntilTheAnswer() async {
        let (made, _) = entered(Neighbourhood(linksTo: neighbours(2)))
        made.move(.down)
        let before = made.neighbourhood
        let id = made.focusedSourceID!
        await made.recentre(on: id)
        #expect(made.centre?.name == "Resolved")
        #expect(made.centreID == id)
        #expect(made.focus == .centre)
        #expect(made.isGraphShown)
        #expect(made.neighbourhood == before)
        #expect(made.looked?.name == "File")                // the tree's highlight doesn't move
        #expect(made.trail.count == 2)
    }

    @Test func upUndoesReturnAndLandsOnTheCardYouCameFrom() async {
        let first = Neighbourhood(linksTo: neighbours(3))
        let (made, cards) = entered(first)
        made.move(.down)
        made.move(.down)
        let came = made.focus
        #expect(came == .card(cards[1]))
        await made.recentre(on: made.focusedSourceID!)
        made.answer(Neighbourhood(linksTo: neighbours(1)))
        made.move(.up)
        #expect(made.centre?.name == "File")
        #expect(made.focus == came)
        #expect(made.neighbourhood == first)                // what was on screen, with no query
    }

    @Test func aHeldUpStopsAtTheCentre() async {
        let (made, _) = await walked(hops: 3)
        made.move(.up, isRepeat: true)
        #expect(made.focus == .centre)
        let index = made.trailIndex
        for _ in 0..<5 { made.move(.up, isRepeat: true) }
        #expect(made.trailIndex == index)
        #expect(made.isGraphShown)
    }

    @Test func upAtTheFirstFileHidesTheGraph() async {
        let (made, _) = await walked(hops: 1)
        made.move(.up)
        made.move(.up)                                      // back to the first file, on its card
        made.move(.up)                                      // to its centre
        #expect(made.trailIndex == 0)
        #expect(made.isGraphShown)
        made.move(.up)
        #expect(!made.isGraphShown)
    }

    @Test func backAndForwardReuseWhatWasOnScreen() async {
        let (made, areas) = await walked(hops: 2)
        made.goBack()
        #expect(made.trailIndex == 1)
        #expect(made.neighbourhood == areas[1])             // no query ran for this
        made.goBack()
        #expect(made.neighbourhood == areas[0])
        #expect(!made.goBack())
        made.goForward()
        made.goForward()
        #expect(made.neighbourhood == areas[2])
        #expect(!made.goForward())
    }

    @Test func aNewHopDropsWhatWasAhead() async {
        let (made, _) = await walked(hops: 3)
        made.goBack()
        made.goBack()
        await made.recentre(on: UUID())
        #expect(made.trail.count == 3)
        #expect(made.trailIndex == 2)
        #expect(!made.goForward())
    }

    @Test func revisitingAddsAStop() async {
        let (made, _) = await walked(hops: 1)
        let first = UUID(uuidString: made.trail[0].item.id)!
        await made.recentre(on: first)
        #expect(made.trail.count == 3)
        #expect(made.centreID == first)
    }

    @Test func theTrailIsCapped() async {
        let (made, _) = await walked(hops: LibraryBrowser.trailLimit + 10)
        #expect(made.trail.count == LibraryBrowser.trailLimit)
        #expect(made.trailIndex == LibraryBrowser.trailLimit - 1)
    }

    @Test func aFileGoneMidWalkIsSkipped() async {
        let (made, _) = await walked(hops: 2)
        let gone = made.trail[1].item.resolvedSourceID
        made.isPresent = { $0 != gone }
        made.goBack()
        #expect(made.trailIndex == 0)
        made.goForward()
        #expect(made.trailIndex == 2)
        made.jump(to: 1)
        #expect(made.trailIndex == 2)
    }

    @Test func rapidReCentresEndOnTheLast() async {
        let (made, _) = entered(Neighbourhood(linksTo: neighbours(2)))
        made.move(.down)
        let slow = UUID(), fast = UUID()
        made.resolveItem = { [self] id in
            if id == slow { try? await Task.sleep(for: .milliseconds(80)) }
            return item(id)
        }
        async let first: Void = made.recentre(on: slow)
        await Task.yield()
        await made.recentre(on: fast)
        await first
        #expect(made.centreID == fast)
        #expect(made.trail.count == 2)
    }

    @Test func leavingEndsTheWalkAndAnArrivingReCentreIsDropped() async {
        let (made, _) = await walked(hops: 2)
        made.leavePage()
        #expect(!made.hasTrail)
        #expect(made.centre?.name == "File")                // back to the highlighted row

        let (other, _) = entered(Neighbourhood(linksTo: neighbours(1)))
        other.resolveItem = { [self] id in
            try? await Task.sleep(for: .milliseconds(50))
            return item(id)
        }
        async let late: Void = other.recentre(on: UUID())
        await Task.yield()
        other.leavePage()
        await late
        #expect(!other.hasTrail)
    }

    @Test func anAnswerForAnOldCentreIsDropped() async {
        let (made, _) = entered(Neighbourhood(linksTo: neighbours(1)))
        let old = made.centreID!
        made.move(.down)
        await made.recentre(on: made.focusedSourceID!)
        made.show(Neighbourhood(linkedFrom: neighbours(4)), for: old)
        #expect(made.neighbourhood?.linkedFrom.isEmpty == true)
    }

    @Test func theToolbarKeysFollowTheTrailOnlyOnThePage() async {
        let layout = LayoutState()
        layout.selectedTabID = layout.tabs.first { $0.documentKind == .library }!.id
        let made = layout.browser
        made.resolveItem = { [self] in item($0) }
        made.isPresent = { _ in true }
        made.look(at: item(), in: .rootLibrary)
        made.enterPage()
        await made.recentre(on: UUID())
        layout.perform(.navigateBack)
        #expect(made.trailIndex == 0)
        layout.perform(.navigateForward)
        #expect(made.trailIndex == 1)
    }

    @Test func spaceIsLimitedToWhatQuickLookMayShow() async {
        let url = URL(fileURLWithPath: "/tmp/note.md")
        let id = UUID()
        let made = browser()
        made.look(at: BindStorageItem(id: id.uuidString, name: "Note", kind: .markdown, locationType: .managed(documentID: id, folderID: nil), fileURL: url), in: .rootLibrary)
        made.enterPage()
        await made.toggleQuickLook()
        #expect(made.quickLookURL == url)
        await made.toggleQuickLook()
        #expect(made.quickLookURL == nil)
        #expect(!made.closeQuickLook())

        let page = LibraryBrowser()
        page.look(at: BindStorageItem(id: id.uuidString, name: "Page", kind: .html, locationType: .managed(documentID: id, folderID: nil),
                                      fileURL: URL(fileURLWithPath: "/tmp/page.html")), in: .rootLibrary)
        page.enterPage()
        await page.toggleQuickLook()
        #expect(page.quickLookURL == nil)
    }
}

extension LibraryBrowser {
    fileprivate func answer(_ area: Neighbourhood) { show(area, for: centreID!) }
}
