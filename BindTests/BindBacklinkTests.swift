import Foundation
import GRDB
import Testing
import os
@testable import Bind

@Suite struct BindBacklinkTests {
    /// Sources by name in a private index, so a test sets up ties and renames directly.
    final class Library: @unchecked Sendable {
        let env: BindIndexTests.Env
        let names = SourceNameIndex()
        var sources: [NamedSource] = []
        var service: BacklinkService { env.service.backlinkService(names: names) }

        init() throws { env = try BindIndexTests.Env() }

        @discardableResult
        func add(_ name: String, ext: String = "md", kind: DocumentKind = .markdown, folder: String = "", path: String = "",
                 text: String = "", opened: Date? = nil) async throws -> UUID {
            let id = UUID()
            sources.append(NamedSource(id: id, name: name, ext: ext, kind: kind, folderKey: folder, rootKey: "managed", lastOpenedAt: opened, path: path))
            names.replace(with: sources)
            if kind == .markdown {
                try await env.add(.markdown, "\(id.uuidString).md", Data(text.utf8), id: id)
                await env.index(id)
            }
            return id
        }

        func rename(_ id: UUID, to name: String) {
            let i = sources.firstIndex { $0.id == id }!
            let s = sources[i]
            sources[i] = NamedSource(id: id, name: name, ext: s.ext, kind: s.kind, folderKey: s.folderKey, rootKey: s.rootKey, lastOpenedAt: s.lastOpenedAt, path: s.path)
            names.replace(with: sources)
        }
    }

    @Test func aLinkIsConfirmedThroughResolve() async throws {
        let lib = try Library()
        let here = try await lib.add("Paper", ext: "pdf", kind: .pdf, folder: "a")
        let there = try await lib.add("Paper", ext: "pdf", kind: .pdf, folder: "b")
        let note = try await lib.add("Reading", folder: "a", text: "See [[Paper]] and [[Paper.pdf#page=3]].\n")
        #expect(try await lib.service.links(to: here).map(\.id) == [note])     // the same-folder tie goes to `here`
        #expect(try await lib.service.links(to: there).isEmpty)
        let links = try #require(try await lib.service.links(to: here).first).links
        #expect(links.map(\.page) == [nil, 3])
        #expect(links[0].snippet == "See Paper and Paper.pdf.")
        #expect(links[1].snippet == "See Paper and Paper.pdf, p. 3.")
    }

    @Test func anAmbiguousLinkCountsForNoOne() async throws {
        let lib = try Library()
        let one = try await lib.add("Paper", ext: "pdf", kind: .pdf, folder: "a")
        let two = try await lib.add("Paper", ext: "pdf", kind: .pdf, folder: "b")
        try await lib.add("Reading", folder: "c", text: "[[Paper]]")
        #expect(try await lib.service.links(to: one).isEmpty)
        #expect(try await lib.service.links(to: two).isEmpty)
    }

    @Test func aRenameMovesLinksAtOnceAndPathFormCounts() async throws {
        let lib = try Library()
        let target = try await lib.add("Old", folder: "refs", path: "Papers/refs")
        try await lib.add("A", text: "[[Old]]")
        try await lib.add("B", text: "[[refs/Old]] and [[Wrong/Old]]")
        let before = try await lib.service.links(to: target)
        #expect(before.map(\.name) == ["A", "B"])
        #expect(before[1].links.count == 1)
        lib.rename(target, to: "New")
        #expect(try await lib.service.links(to: target).isEmpty)
    }

    @Test func embedsCountAndSelfLinksDoNot() async throws {
        let lib = try Library()
        let image = try await lib.add("Chart", ext: "png", kind: .image)
        let note = try await lib.add("Self", text: "![[Chart.png]]\n[[Self]]\n[[https://example.com/Self]]\n")
        let found = try await lib.service.links(to: image)
        #expect(found.first?.links.first?.isEmbed == true)
        #expect(try await lib.service.links(to: note).isEmpty)
    }

    @Test func aRepeatedLinkInOneNoteIsGrouped() async throws {
        let lib = try Library()
        let target = try await lib.add("Topic")
        try await lib.add("Hub", text: "[[Topic]] one\n\n[[Topic]] two\n")
        let notes = try await lib.service.links(to: target)
        #expect(notes.count == 1)
        #expect(notes[0].links.map(\.snippet) == ["Topic one", "Topic two"])
    }

    @Test func theAnchorFindsTheLinkInTheNote() async throws {
        let lib = try Library()
        let target = try await lib.add("Topic")
        let text = "# Title\n\nFirst 🙂 paragraph.\n\nThen [[Topic]] here.\n"
        try await lib.add("Note", text: text)
        let link = try #require(try await lib.service.links(to: target).first?.links.first)
        let found = try #require(TextAnchorResolver(text: text).resolve(link.anchor).range)
        #expect((text as NSString).substring(with: found) == "[[Topic]]")
    }

    @Test func aLongLineIsCutAroundTheLink() {
        let line = String(repeating: "a", count: 300) + " [[Topic]] " + String(repeating: "b", count: 300)
        let ns = line as NSString
        let snippet = BacklinkService.snippet(of: ns.range(of: "[[Topic]]"), in: ns)
        #expect(snippet.text.hasPrefix("…") && snippet.text.hasSuffix("…"))
        #expect((snippet.text as NSString).substring(with: try! #require(snippet.match)) == "Topic")
        #expect(snippet.text.count < 200)
    }

    @Test func aSnippetReadsAsTextAndMarksItsLink() {
        let line = "- [[Other]], [[Topic#Part|the part]] and `[[code]]`\n" as NSString
        let snippet = BacklinkService.snippet(of: line.range(of: "[[Topic#Part|the part]]"), in: line)
        #expect(snippet.text == "Other, the part and `[[code]]`")
        #expect((snippet.text as NSString).substring(with: try! #require(snippet.match)) == "the part")
    }

    @Test func aSnippetNeverCutsALinkInTwo() {
        let tail = "[[" + String(repeating: "n", count: 40) + "]]"
        let line = "[[Topic]] " + String(repeating: "b", count: 70) + " " + tail + " end" as NSString
        let snippet = BacklinkService.snippet(of: line.range(of: "[[Topic]]"), in: line)
        #expect(!snippet.text.contains("[["))
        #expect(snippet.text.contains(String(repeating: "n", count: 40)))
    }

    @Test func aMentionIsMarkedBesideLinks() {
        let line = "See [[Other]] about Topic here.\n" as NSString
        let snippet = BacklinkService.snippet(of: line.range(of: "Topic"), in: line)
        #expect(snippet.text == "See Other about Topic here.")
        #expect((snippet.text as NSString).substring(with: try! #require(snippet.match)) == "Topic")
    }

    // MARK: The Info tab

    private func linkingNote(_ name: String, snippet: String = "text", links: Int = 1) -> LinkingNote {
        let id = UUID()
        return LinkingNote(id: id, name: name, links: (0..<links).map {
            InboundLink(range: NSRange(location: $0, length: 1), snippet: snippet, anchor: Anchor(sourceID: id, selectors: []))
        })
    }

    private func source(_ origin: SourceRecord.Origin, storage: SourceRecord.Storage = .managed, kind: DocumentKind = .markdown) -> SourceRecord {
        SourceRecord(storage: storage, kind: kind, name: "Doc", mtime: Date(timeIntervalSince1970: 50),
                     createdAt: Date(timeIntervalSince1970: 10), updatedAt: Date(timeIntervalSince1970: 90), origin: origin)
    }

    @Test func aNoteWithManyLinksStaysShortUntilAsked() {
        let note = linkingNote("Huge", links: 1292)
        let capped = LinkRow.rows(for: [note], expanded: [])
        #expect(capped.count == 4)      // the note, two more passages, "Show all"
        #expect(capped.last?.kind == .more(hidden: 1292))
        #expect(LinkRow.rows(for: [note], expanded: [note.id]).count == 1292)
        #expect(Set(LinkRow.rows(for: [note], expanded: [note.id]).map(\.id)).count == 1292)
    }

    @Test func infoNamesOnlyWhoItKnows() {
        #expect(DocumentFacts(source(.user), userName: "Prayash").createdBy == "Prayash")
        #expect(DocumentFacts(source(.agent), userName: "Prayash").createdBy == "Agent")
        #expect(DocumentFacts(source(.agent), userName: "Prayash").modifiedBy == "Agent")
        #expect(DocumentFacts(source(.adopted), userName: "Prayash").createdBy == "Agent")
        #expect(DocumentFacts(source(.adopted), userName: "Prayash").modifiedBy == nil)
        #expect(DocumentFacts(source(.user, kind: .pdf), userName: "Prayash").createdBy == nil)
        #expect(DocumentFacts(source(.user, storage: .linked), userName: "Prayash").createdBy == nil)
    }

    @Test func infoPrefersTheFilesOwnModifiedDate() {
        #expect(DocumentFacts(source(.user), userName: "P").modified == Date(timeIntervalSince1970: 50))
        var noFile = source(.user)
        noFile.mtime = nil
        #expect(DocumentFacts(noFile, userName: "P").modified == Date(timeIntervalSince1970: 90))
    }

    @MainActor @Test func viewTabsAreKeptApartFromTheLibrarysOwn() {
        #expect(SidebarMode.navigation == [.library, .recents, .trash])
        #expect(SidebarMode.viewNative == [.info, .marks, .outline])
        #expect(Set(SidebarMode.navigation + SidebarMode.viewNative) == Set(SidebarMode.allCases))
    }

    @MainActor @Test func aTabOpensOnTheFirstTabOfItsGroup() {
        #expect(TabModel(title: "Note", documentKind: .markdown, sourceID: UUID()).resolvedSidebarMode == .info)
        #expect(TabModel(title: "Paper", documentKind: .pdf, sourceID: UUID()).resolvedSidebarMode == .info)
        #expect(TabModel(title: "Library", documentKind: .library).resolvedSidebarMode == .library)
        #expect(TabModel(title: "Home", documentKind: .home).resolvedSidebarMode == .library)
        #expect(TabModel(title: "Page", documentKind: .web, sourceID: UUID()).resolvedSidebarMode == .library)
    }

    @MainActor @Test func aTabKeepsItsChoiceUnlessItNoLongerApplies() {
        var note = TabModel(title: "Note", documentKind: .markdown, sourceID: UUID())
        note.sidebarMode = .recents
        #expect(note.resolvedSidebarMode == .recents)
        var library = TabModel(title: "Library", documentKind: .library)
        library.sidebarMode = .info
        #expect(library.resolvedSidebarMode == .library)
    }

    @MainActor @Test func theFilterMatchesNamesAndPassages() {
        let notes = [linkingNote("Alpha"), linkingNote("Beta", snippet: "see the alpine route"), linkingNote("Gamma")]
        #expect(DocumentInfoModel.matching(notes, " alp ").map(\.name) == ["Alpha", "Beta"])
        #expect(DocumentInfoModel.matching(notes, "").count == 3)
    }

    @MainActor @Test func arrowsWalkShownRowsAndStopAtTheEnds() {
        let linked = [linkingNote("A"), linkingNote("B")], mention = linkingNote("C")
        let model = DocumentInfoModel(notes: linked, mentions: UnlinkedMentions(notes: [mention]))
        let ids = model.rows(matching: "").map(\.id)
        model.moveSelection(by: 1, filter: "")
        #expect(model.selectedID == ids[0])
        model.moveSelection(by: 1, filter: "")
        model.moveSelection(by: 1, filter: "")
        #expect(model.selectedID == ids[1])     // mentions are collapsed
        model.showsMentions = true
        model.moveSelection(by: 1, filter: "")
        #expect(model.selectedID == LinkRow.rows(for: [mention], expanded: []).first?.id)
        model.moveSelection(by: -5, filter: "")
        #expect(model.selectedID == ids[0])
    }

    @MainActor @Test func showAllRevealsTheRestOfThatNote() {
        let note = linkingNote("Huge", links: 10)
        let model = DocumentInfoModel(sourceID: UUID(), notes: [note])
        let more = try! #require(model.rows(matching: "").last)
        model.activate(more)
        #expect(model.rows(matching: "").count == 10)
    }

    // MARK: Unlinked mentions

    @Test func mentionsAreWholeWordsOutsideLinks() {
        #expect(BacklinkService.mention(of: "Topic", in: "the topic here") != nil)
        #expect(BacklinkService.mention(of: "Topic", in: "the topics here") == nil)
        #expect(BacklinkService.mention(of: "Topic", in: "see [[Topic]] only") == nil)
        #expect(BacklinkService.mention(of: "Topic", in: "[[Topic]] and topic") == NSRange(location: 14, length: 5))
        #expect(BacklinkService.mention(of: "Cafe", in: "un café noir") != nil)
    }

    @Test func mentionsSkipLinkersShortNamesAndTheFileItself() async throws {
        let lib = try Library()
        let target = try await lib.add("Lantern", text: "Lantern is my own name.\n")
        let plain = try await lib.add("Plain", text: "A lantern in the dark.\n")
        let linking = try await lib.add("Linking", text: "[[Lantern]] and a lantern.\n")
        try await lib.add("Inside", text: "Only [[Lantern]] here.\n")

        let linkers = Set(try await lib.service.links(to: target).map(\.id))
        #expect(linkers.contains(linking))
        let found = await lib.service.mentions(of: target, excluding: linkers)
        #expect(found.notes.map(\.id) == [plain])
        #expect(!found.isPartial)

        let short = try await lib.add("Sun", text: "the sun\n")
        try await lib.add("Sky", text: "a sun rises\n")
        #expect(await lib.service.mentions(of: short, excluding: []).notes.isEmpty)
    }

    @Test func mentionsStopAtTheCapAndTheTimeLimit() async throws {
        let lib = try Library()
        let target = try await lib.add("Lantern")
        for i in 0..<3 { try await lib.add("N\(i)", text: "a lantern \(i)\n") }
        let capped = await lib.service.mentions(of: target, excluding: [], limit: 2)
        #expect(capped.notes.count == 2)
        #expect(capped.isPartial)
        let timedOut = await lib.service.mentions(of: target, excluding: [], budget: .zero)
        #expect(timedOut.isPartial)
    }

    // MARK: Staying live

    @Test func aChangedLinkRefreshesOnce() async throws {
        let lib = try Library()
        let target = try await lib.add("Topic")
        let note = try await lib.add("Note", text: "no links\n")
        var updates = lib.service.follow(target).makeAsyncIterator()
        #expect(await updates.next() == [])

        let url = try #require(lib.env.urls.withLock { $0[note] })
        try Data("now [[Topic]]\n".utf8).write(to: url)
        var record = try #require(try await lib.env.store.fetchSource(id: note))
        record.size = 14; record.mtime = Date(timeIntervalSince1970: 2_000)
        try await lib.env.store.apply(SourceChangeSet(updates: [record]))
        await lib.env.index(note)

        #expect(await updates.next()?.map(\.id) == [note])
    }

    @Test func linksStayReadableWhileANoteIsReExtracted() async throws {
        let lib = try Library()
        let target = try await lib.add("Topic")
        let note = try await lib.add("Note", text: "[[Topic]]\n")
        try await lib.env.database.writer.write { db in
            try IndexWriter.replace(db, sourceID: note, isCode: false, keepLinks: true, with: [])
        }
        #expect(try await lib.service.links(to: target).map(\.id) == [note])
        // A file that stopped being a note gets no `replaceLinks`, so its links go with its passages.
        try await lib.env.database.writer.write { db in
            try IndexWriter.replace(db, sourceID: note, isCode: false, with: [])
        }
        #expect(try await lib.service.links(to: target).isEmpty)
    }
}
