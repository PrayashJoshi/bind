import GRDB
import AppKit
import Foundation
import Testing
import os
@testable import Bind
@testable import MarkdownEngine

/// Branch 1.3: the `[[link]]` parser, the name index the editor asks on main, and the link rows the indexer writes.
struct BindLinkTests {
    // MARK: Parser

    private func parse(_ text: String) -> [ParsedLink] { LinkParser.links(in: text) }

    @Test func parsesEveryLinkForm() {
        #expect(parse("[[Note]]").map(\.target) == ["Note"])
        let label = parse("[[Note|see this]]")[0]
        #expect((label.target, label.label) == ("Note", "see this"))
        let heading = parse("[[Note#Setup]]")[0]
        #expect((heading.target, heading.heading, heading.page) == ("Note", "Setup", nil))
        let both = parse("[[Note#Setup|go]]")[0]
        #expect((both.heading, both.label) == ("Setup", "go"))
        let page = parse("[[Paper.pdf#page=12]]")[0]
        #expect((page.target, page.page, page.heading) == ("Paper.pdf", 12, nil))
        let embed = parse("![[a.png]]")[0]
        #expect((embed.target, embed.isEmbed) == ("a.png", true))
        let width = parse("![[a.png|300]]")[0]
        #expect((width.target, width.label) == ("a.png", nil))         // a number on an embed is a width
        #expect(parse("![[a.png|alt text]]")[0].label == "alt text")
        #expect(parse("[[spaced name]]")[0].target == "spaced name")
    }

    @Test func skipsCodeAndMalformedTokens() {
        #expect(parse("```\n[[in fence]]\n```\n[[out]]").map(\.target) == ["out"])
        #expect(parse("~~~\n[[in fence]]\n~~~").isEmpty)
        #expect(parse("see `[[in code]]` and [[real]]").map(\.target) == ["real"])
        #expect(parse("``[[double]]`` [[real]]").map(\.target) == ["real"])
        #expect(parse("unclosed `[[x]] and [[y]]").map(\.target) == ["x", "y"])    // a lone backtick is literal text
        #expect(parse("[[unclosed").isEmpty)
        #expect(parse("[[unclosed\nnext]]").isEmpty)                              // never spans lines
        #expect(parse("[[]] [[ ]] [[#Heading]]").isEmpty)                         // no target
        #expect(parse("#tag and [text](url)").isEmpty)
    }

    /// One table, both parsers: what is a link can't drift between the index and the editor.
    private static let linkCases: [(String, [String])] = [
        ("[[Note]]", ["Note"]),
        ("[[a]] and [[b]]", ["a", "b"]),
        ("[[University]] was founded and [[ then the sentence ran on until a bracket]]", ["University"]),
        ("I went to [[the place where we met after [[University]] closed", ["University"]),
        ("[[a [[b]] c]]", ["b"]),
        ("[[[Name]]", ["Name"]),
        ("[[Name]]]", ["Name"]),
        ("[[ Name]]", [String]()),
        ("[[Name ]]", []),
        ("[[ Name ]]", []),
        ("[[\tName]]", []),
        ("[[Name|label ]]", []),
        ("[[two words]]", ["two words"]),
        ("[[Paper [2024].pdf]]", ["Paper [2024].pdf"]),
        ("[[a]b]]", ["a]b"]),
        ("[[Folder/Name]]", ["Folder/Name"]),
        ("[[Note#Heading]] [[Paper.pdf#page=2|two]]", ["Note", "Paper.pdf"]),
        ("[[broken\nacross]]", []),
        ("no close [[here", []),
        ("![[a [[b]]", ["b"]),
    ]

    @Test(arguments: linkCases) func bothParsersAgreeOnWhatIsALink(text: String, expected: [String]) {
        #expect(parse(text).map(\.target) == expected)
        var engine: [String] = []
        for line in text.components(separatedBy: "\n") {
            for case .wikiLink(_, let name, _, _) in InlineParser.parse(line) {
                engine.append(String((line as NSString).substring(with: name).split(separator: "#")[0]))
            }
        }
        #expect(engine == expected)
    }

    @Test func aWebTargetIsNeverANote() {
        #expect(LinkParser.webURL("https://example.com/a#b")?.absoluteString == "https://example.com/a#b")
        #expect(LinkParser.webURL("HTTP://example.com") != nil)
        #expect(LinkParser.webURL("file:///etc/hosts") == nil)
        #expect(LinkParser.webURL("Note") == nil)
        #expect(SourceNameIndex().exists("https://example.com", from: nil))
    }

    @Test func missingLinksOnlyCreateSensibleNames() {
        #expect(QuickNote.canCreate(named: "A note"))
        #expect(QuickNote.canCreate(named: String(repeating: "a", count: QuickNote.maxNameLength)))
        #expect(!QuickNote.canCreate(named: String(repeating: "a", count: QuickNote.maxNameLength + 1)))
        #expect(!QuickNote.canCreate(named: "Nowhere/Name"))
        #expect(!QuickNote.canCreate(named: "../up"))
    }

    @Test func rangesAreUTF16() {
        let text = "😀 [[A]] and ![[b.png]]"
        let links = parse(text)
        let ns = text as NSString
        #expect(links.map { ns.substring(with: $0.range) } == ["[[A]]", "![[b.png]]"])
        #expect(parse("a\r\n[[B]]").map(\.target) == ["B"])
    }

    // MARK: Name index

    private func source(_ name: String, ext: String? = "md", kind: DocumentKind = .markdown, folder: String = "f1", root: String = "r1",
                        opened: TimeInterval? = nil, path: String = "") -> NamedSource {
        NamedSource(id: UUID(), name: name, ext: ext, kind: kind, folderKey: folder, rootKey: root,
                    lastOpenedAt: opened.map { Date(timeIntervalSince1970: $0) }, path: path)
    }

    private func found(_ r: LinkResolution) -> NamedSource? { if case .found(let s) = r { s } else { nil } }

    @Test func resolvesIgnoringCaseAndDiacritics() {
        let index = SourceNameIndex()
        let cafe = source("Café Notes")
        index.replace(with: [cafe, source("Paper", ext: "pdf", kind: .pdf)])
        #expect(found(index.resolve("cafe notes", from: nil))?.id == cafe.id)
        #expect(found(index.resolve("CAFÉ NOTES", from: nil))?.id == cafe.id)
        #expect(found(index.resolve("Paper", from: nil)) != nil)
        #expect(found(index.resolve("Paper.pdf", from: nil)) != nil)
        #expect(found(index.resolve("paper.PDF", from: nil)) != nil)
        guard case .missing = index.resolve("Nothing", from: nil) else { Issue.record("expected missing"); return }
    }

    @Test func tiesGoToTheSameFolderThenRootThenRecency() {
        let index = SourceNameIndex()
        let here = source("Idea", folder: "a", root: "r1")
        let sameRoot = source("Idea", folder: "b", root: "r1")
        let other = source("Idea", folder: "c", root: "r2")
        let from = source("Linking", folder: "a", root: "r1")
        index.replace(with: [here, sameRoot, other, from])
        #expect(found(index.resolve("idea", from: from.id))?.id == here.id)

        let b = source("Linking", folder: "b", root: "r1")
        index.replace(with: [here, sameRoot, other, b])
        #expect(found(index.resolve("idea", from: b.id))?.id == sameRoot.id)

        let stranger = source("Linking", folder: "z", root: "r9")
        let old = source("Idea", folder: "x", root: "r1", opened: 10), recent = source("Idea", folder: "y", root: "r1", opened: 20)
        index.replace(with: [old, recent, stranger])
        #expect(found(index.resolve("idea", from: stranger.id))?.id == recent.id)       // no folder/root winner: most recent

        let tied = [source("Idea", folder: "x", root: "r1"), source("Idea", folder: "y", root: "r1"), stranger]
        index.replace(with: tied)
        guard case .ambiguous(let candidates) = index.resolve("idea", from: stranger.id) else { Issue.record("expected ambiguous"); return }
        #expect(candidates.count == 2)
    }

    @Test func completionPutsPrefixMatchesFirstAndIsCapped() {
        let index = SourceNameIndex()
        index.replace(with: ["Zebra plan", "Plan B", "Project plan", "Planning", "Alpha"].map { source($0) })
        #expect(index.complete("plan", limit: 8).map(\.name) == ["Plan B", "Planning", "Project plan", "Zebra plan"])
        #expect(index.complete("plan", limit: 2).count == 2)
        #expect(index.complete("zzz", limit: 8).isEmpty)
        #expect(index.complete("", limit: 8).isEmpty)                                    // nothing opened yet
        index.replace(with: [source("Old", opened: 1), source("New", opened: 9), source("Never")])
        #expect(index.complete("", limit: 8).map(\.name) == ["New", "Old"])
    }

    @Test func replaceKeepsGenerationWhenNothingChanged() async {
        let index = SourceNameIndex()
        let a = source("A"), b = source("B")
        index.replace(with: [a, b])
        let g = index.generation
        index.replace(with: [b, a])
        #expect(index.generation == g)
        index.replace(with: [a, source("C")])
        #expect(index.generation == g + 1)

        var updates = index.changes().makeAsyncIterator()
        index.replace(with: [a])
        #expect(await updates.next() == g + 2)
    }

    @Test func aFolderInATargetPicksOutTheFile() {
        let index = SourceNameIndex()
        let a = source("Idea", path: "New Folder"), b = source("Idea", path: "Old/Deep"), other = source("Other", path: "Old")
        index.replace(with: [a, b, other])
        #expect(found(index.resolve("New Folder/Idea", from: nil))?.id == a.id)
        #expect(found(index.resolve("new folder/IDEA.md", from: nil))?.id == a.id)
        #expect(found(index.resolve("Deep/Idea", from: nil))?.id == b.id)          // from the end
        #expect(found(index.resolve("Old/Deep/Idea", from: nil))?.id == b.id)
        guard case .missing = index.resolve("Old/Idea", from: nil) else { Issue.record("Old is not the parent"); return }
        guard case .missing = index.resolve("Nowhere/Idea", from: nil) else { Issue.record("no such folder"); return }
        guard case .ambiguous = index.resolve("Idea", from: nil) else { Issue.record("a bare tie stays a tie"); return }
    }

    @Test func aLinkIsWrittenBareUnlessNamesClash() {
        let index = SourceNameIndex()
        let lone = source("Lone", path: "Far/Away"), pdf = source("Paper", ext: "pdf", kind: .pdf, path: "Refs")
        let a = source("Idea", path: "Work/2024"), b = source("Idea", path: "Home/2024"), c = source("Idea")
        index.replace(with: [lone, pdf, a, b, c])
        #expect(index.linkTarget(for: lone) == "Lone")
        #expect(index.linkTarget(for: pdf) == "Paper.pdf")
        #expect(index.linkTarget(for: a) == "Work/2024/Idea")                      // shortest that separates
        #expect(index.linkTarget(for: c) == "Idea")                                // no folder to add
        let other = SourceNameIndex()
        let x = source("Plan", path: "A/X"), y = source("Plan", path: "A/Y")
        other.replace(with: [x, y])
        #expect(other.linkTarget(for: y) == "Y/Plan")
    }

    @Test func anEmptyPickerShowsRecentsThenTheNotesFolder() {
        let index = SourceNameIndex()
        let note = source("Note", folder: "here", opened: 9), mate = source("Mate", folder: "here"), mate2 = source("Zed", folder: "here", opened: 1)
        let far = source("Far", folder: "there"), recent = source("Recent", folder: "there", opened: 5)
        index.replace(with: [note, mate, mate2, far, recent])
        #expect(index.complete("", limit: 8, from: note.id).map(\.name) == ["Recent", "Zed", "Mate"])
        #expect(index.complete("", limit: 2, from: note.id).map(\.name) == ["Recent", "Zed"])
    }

    @Test func typingMatchesNamesThenPaths() {
        let index = SourceNameIndex()
        index.replace(with: [source("Something", path: "New Folder"), source("Sonnet", path: "New Folder"), source("Folder notes")])
        #expect(index.complete("New Folder/So", limit: 8).map(\.name) == ["Something", "Sonnet"])
        #expect(index.complete("fold", limit: 8).map(\.name) == ["Folder notes", "Something", "Sonnet"])
    }

    @Test func aManagedSourceCarriesItsFolderNames() async throws {
        let store = BindMetadataStore(inMemory: true)
        let top = try await store.createFolder(BindFolderRecord(name: "Top"))
        let sub = try await store.createFolder(BindFolderRecord(name: "Sub", parentFolderID: top.id))
        try await store.createDocument(BindDocumentRecord(name: "Deep", folderID: sub.id))
        try await store.createDocument(BindDocumentRecord(name: "Rooted"))
        let sources = try await store.fetchNamedSources()
        #expect(sources.first { $0.name == "Deep" }?.path == "Top/Sub")
        #expect(sources.first { $0.name == "Rooted" }?.path == "")
    }

    @Test func aNewNoteOpensWithItsTitle() {
        #expect(QuickNote.starter(title: "Idea") == "# Idea\n\n")
        #expect(QuickNote.title(in: QuickNote.starter(title: "Idea")) == "Idea")
    }

    @Test func aNoteRestylesOnlyWhenOneOfItsLinksChangesAnswer() {
        let index = SourceNameIndex()
        let note = source("Note")
        index.replace(with: [note])
        let text = "[[Later]] and [[Note]] and ![[Later]]"
        let before = index.liveLinks(in: text, from: note.id)
        #expect(before == ["note"])
        index.replace(with: [note, source("Unrelated")])
        #expect(index.liveLinks(in: text, from: note.id) == before)
        index.replace(with: [note, source("Unrelated"), source("Later")])
        #expect(index.liveLinks(in: text, from: note.id) == ["note", "later"])
    }

    @Test func completeCanBeLimitedToImages() {
        let index = SourceNameIndex()
        index.replace(with: [source("Pasted note"), source("Pasted image 1", ext: "png", kind: .image), source("Other", ext: "png", kind: .image)])
        #expect(index.complete("pasted", limit: 8).count == 2)
        #expect(index.complete("pasted", limit: 8, kind: .image).map(\.name) == ["Pasted image 1"])
        #expect(Set(index.complete("", limit: 8, kind: .image).map(\.name)).isSubset(of: ["Pasted image 1", "Other"]))
    }

    @Test func imageLinkPathsResolveAsNames() {
        #expect(BindImageProvider.target(of: "../attachments/My%20pic.png") == "attachments/My pic.png")
        #expect(BindImageProvider.target(of: "./a.png") == "a.png")
        #expect(BindImageProvider.target(of: "https://x.com/a.png") == nil)
    }

    @Test func liveLinksChangeWhenAnEmbedTargetAppears() {
        let index = SourceNameIndex()
        let note = source("Note")
        index.replace(with: [note])
        let text = "![[Pasted image 1.png]]"
        #expect(index.liveLinks(in: text, from: note.id).isEmpty)
        index.replace(with: [note, source("Pasted image 1", ext: "png", kind: .image)])
        #expect(index.liveLinks(in: text, from: note.id) == ["pasted image 1.png"])
    }

    @MainActor @Test func imageThumbnailsAreCappedAndKeepSmallImagesSmall() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("BindImg-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        func png(_ w: Int, _ h: Int, _ name: String) throws -> URL {
            let rep = try #require(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: w, pixelsHigh: h, bitsPerSample: 8,
                samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
            let url = dir.appendingPathComponent(name)
            try #require(rep.representation(using: .png, properties: [:])).write(to: url)
            return url
        }
        let big = try #require(BindImageProvider.thumbnail(of: try png(4000, 1000, "big.png"), key: "big"))
        let small = try #require(BindImageProvider.thumbnail(of: try png(40, 20, "small.png"), key: "small"))
        let scale = NSScreen.main?.backingScaleFactor ?? 2
        #expect(big.size.width * scale <= CGFloat(BindImageProvider.maxPixelSize) + 1)
        #expect(abs(small.size.width * scale - 40) < 1)
        #expect(BindImageProvider.thumbnail(of: dir.appendingPathComponent("nope.png"), key: "nope") == nil)
    }

    /// The note must open at its final height, so the blank has the decoded picture's size, and the real picture arrives by notification.
    @Test func anUndecodedPictureAnswersWithABlankOfItsSize() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let rep = try #require(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 400, pixelsHigh: 200, bitsPerSample: 8, samplesPerPixel: 4,
                                                hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        let url = dir.appendingPathComponent("a.png")
        try #require(rep.representation(using: .png, properties: [:])).write(to: url)
        let key = UUID().uuidString, note = UUID()
        let before = BindImageProvider(from: note, generation: 0).fingerprint()

        let blank = try #require(BindImageProvider.picture(of: url, key: key, for: note))
        #expect(blank.representations.first is NSCustomImageRep)
        for _ in 0..<500 where BindImageProvider.isDecoding { try await Task.sleep(for: .milliseconds(5)) }
        #expect(!BindImageProvider.isDecoding)

        let real = try #require(BindImageProvider.picture(of: url, key: key, for: note))
        #expect(!(real.representations.first is NSCustomImageRep))
        #expect(abs(real.size.width - blank.size.width) <= 1 && abs(real.size.height - blank.size.height) <= 1)
        #expect(BindImageProvider(from: note, generation: 0).fingerprint() != before)
    }

    @Test func aFileThatIsNotAnImageHasNoPicture() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).png")
        try Data("not a picture".utf8).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        #expect(BindImageProvider.picture(of: url, key: UUID().uuidString, for: UUID()) == nil)
    }

    @Test func openingAFileUpdatesRecentsWithoutANewGeneration() async {
        let index = SourceNameIndex()
        let id = UUID()
        func named(opened: TimeInterval?) -> NamedSource {
            NamedSource(id: id, name: "A", ext: "md", kind: .markdown, folderKey: "f", rootKey: "r",
                        lastOpenedAt: opened.map { Date(timeIntervalSince1970: $0) })
        }
        index.replace(with: [named(opened: nil)])
        let g = index.generation
        var updates = index.changes().makeAsyncIterator()
        index.replace(with: [named(opened: 5)])
        #expect(index.generation == g)
        #expect(index.complete("", limit: 8).map(\.id) == [id])
        index.replace(with: [named(opened: 5), source("B")])
        #expect(await updates.next() == g + 1)                  // the recency change sent nothing
    }

    @Test func openingMovesRecencyWithoutARebuild() {
        let index = SourceNameIndex()
        let a = source("Same", folder: "a", root: "a", opened: 1), b = source("Same", folder: "b", root: "b", opened: 2), c = source("Other")
        index.replace(with: [a, b, c])
        let generation = index.generation
        #expect(found(index.resolve("Same", from: nil))?.id == b.id)

        let now = Date(timeIntervalSince1970: 3)
        index.noteRecency([(a.id, now), (b.id, Date(timeIntervalSince1970: 2))])
        #expect(index.generation == generation)
        #expect(found(index.resolve("Same", from: nil))?.id == a.id)            // a tie follows the open
        #expect(index.complete("", limit: 8).map(\.id) == [a.id, b.id])
    }

    @Test func onlyWhatTheIndexReadsWakesIt() async throws {
        let store = BindMetadataStore(inMemory: true)
        let doc = try await store.createDocument(BindDocumentRecord(name: "Note"))
        var changes = store.linkIndexChanges().makeAsyncIterator()
        let woke = OSAllocatedUnfairLock(initialState: false)
        try await store.touchDocument(id: doc.id, size: 10, mtime: Date())         // what an autosave writes
        try await Task.sleep(for: .milliseconds(200))
        let watcher = Task { _ = await changes.next(); woke.withLock { $0 = true } }
        try await Task.sleep(for: .milliseconds(200))
        #expect(!woke.withLock { $0 })
        try await store.markOpened(sourceID: doc.id)               // recency has its own stream
        try await Task.sleep(for: .milliseconds(300))
        #expect(!woke.withLock { $0 })
        try await store.setLocked(true, sourceID: doc.id)
        await watcher.value
        #expect(woke.withLock { $0 })
    }

    @Test func largeIndexMeetsTheBudgets() {
        let index = SourceNameIndex()
        let sources = (0..<20_000).map { source("Note \($0) about topic \($0 % 97)") }
        let rebuild = ContinuousClock().measure { index.replace(with: sources) }
        let clock = ContinuousClock()
        let complete = clock.measure { _ = index.complete("topic 5", limit: 8) }
        let resolve = clock.measure { for _ in 0..<1000 { _ = index.resolve("note 12345 about topic 29", from: nil) } } / 1000
        let ms = { (d: Duration) in Double(d.components.seconds) * 1000 + Double(d.components.attoseconds) / 1e15 }
        // Debug build, so these limits are loose. Release budgets are measured separately.
        #expect(ms(rebuild) < 400, "rebuild \(ms(rebuild)) ms")
        #expect(ms(complete) < 25, "complete \(ms(complete)) ms")
        #expect(ms(resolve) < 0.2, "resolve \(ms(resolve)) ms")
        try? "rebuild=\(ms(rebuild))ms complete=\(ms(complete))ms resolve=\(ms(resolve))ms".write(
            toFile: NSTemporaryDirectory() + "bind-links-bench.txt", atomically: true, encoding: .utf8)
    }

    @Test func storeFeedsTheIndexWithPresentFilesOnly() async throws {
        let store = BindMetadataStore(inMemory: true)
        let note = SourceRecord(storage: .managed, kind: .markdown, name: "Idea", ext: "md")
        let root = FileManager.default.temporaryDirectory
        let folder = try await store.createLinkedFolder(BindLinkedFolderRecord(name: "refs", url: root, bookmarkData: Data()))
        let pdf = SourceRecord(storage: .linked, kind: .pdf, name: "Paper", ext: "pdf", linkedFolderID: folder.id, relPath: "refs/Paper.pdf", parentRelPath: "refs")
        let dir = SourceRecord(storage: .linked, kind: .plainText, isDirectory: true, name: "refs", linkedFolderID: pdf.linkedFolderID, relPath: "refs", parentRelPath: "")
        let gone = SourceRecord(storage: .managed, kind: .markdown, name: "Gone", ext: "md", state: .trashed)
        try await store.apply(SourceChangeSet(inserts: [note, pdf, dir, gone]))
        let named = try await store.fetchNamedSources()
        #expect(Set(named.map(\.name)) == ["Idea", "Paper"])
        let paper = try #require(named.first { $0.name == "Paper" })
        #expect(paper.folderKey == "\(pdf.linkedFolderID!.uuidString)/refs")
        #expect(paper.rootKey == pdf.linkedFolderID!.uuidString)
    }

    // MARK: Indexer

    @Test func indexingWritesLinksAndRemovesThemWithTheNote() async throws {
        let env = try BindIndexTests.Env()
        let text = "# Title\nSee [[Other]] and [[Paper.pdf#page=3]].\n\n![[pic.png]] ![[pic.png|200]]\n"
        let note = try await env.add(.markdown, "n.md", Data(text.utf8))
        let second = try await env.add(.markdown, "m.md", Data("![[Pic.png]]".utf8))
        await env.index(note.id); await env.index(second.id)

        struct LinkRow: Sendable { var target: String; var heading: String?; var page: Int?; var isEmbed: Bool; var start: Int; var end: Int }
        let rows = try await env.database.writer.read { db in
            try Row.fetchAll(db, sql: "SELECT target, heading, page, is_embed, start, \"end\" FROM link WHERE source_id = ? ORDER BY start", arguments: [note.id.uuidString])
                .map { LinkRow(target: $0["target"], heading: $0["heading"], page: $0["page"], isEmbed: $0["is_embed"], start: $0["start"], end: $0["end"]) }
        }
        #expect(rows.map(\.target) == ["Other", "Paper.pdf", "pic.png", "pic.png"])
        #expect(rows[1].page == 3)
        #expect(rows[2].isEmbed)
        let ns = text as NSString
        #expect(ns.substring(with: NSRange(location: rows[0].start, length: rows[0].end - rows[0].start)) == "[[Other]]")

        let counts = try await env.search.embedCounts()
        #expect(counts["pic.png"] == 2)                                                  // two distinct notes embed it

        // Editing the note replaces its rows; removing it clears them.
        try Data("[[Only]]".utf8).write(to: try #require(env.urls.withLock { $0[note.id] }))
        try await env.store.apply(SourceChangeSet(updates: [{ var r = note; r.size = 8; r.mtime = Date(timeIntervalSince1970: 2_000); return r }()]))
        await env.index(note.id)
        let after = try await env.database.writer.read { try String.fetchAll($0, sql: "SELECT target FROM link WHERE source_id = ?", arguments: [note.id.uuidString]) }
        #expect(after == ["Only"])
        try await env.store.apply(SourceChangeSet(updates: [{ var r = note; r.state = .trashed; return r }()]))
        await env.index(note.id)
        let none = try await env.database.writer.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM link WHERE source_id = ?", arguments: [note.id.uuidString]) }
        #expect(none == 0)
    }
}
