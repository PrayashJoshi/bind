import AppKit
import Foundation
import Testing
@testable import Bind

/// FS-8b: anchors, the surface contract, reading positions. Logic only; no UI automation.
@MainActor
struct BindSurfaceTests {
    private func session(_ text: String, kind: DocumentKind = .plainText, id: UUID = UUID()) -> DocumentSession {
        let s = DocumentSession(sourceID: id, kind: kind)
        s.startEphemeral(text: text)
        return s
    }

    @Test func anchorJSONRoundTripsEverySelector() throws {
        let id = UUID()
        let selectors: [AnchorSelector] = [
            .textQuote(exact: "a", prefix: "p", suffix: "s"),
            .textPosition(start: 1, end: 5),
            .pdfPage(index: 2, label: "iii", quads: [CGRect(x: 1, y: 2, width: 3, height: 4)]),
            .pdfPage(index: 0, label: nil, quads: []),
            .headingPath(["A", "B"]),
            .web(url: "https://example.com", snapshotID: UUID()),
            .web(url: "https://example.com", snapshotID: nil),
            .crop(rect: CGRect(x: 0, y: 0, width: 9, height: 9), assetID: UUID())
        ]
        for selector in selectors {
            let anchor = Anchor(sourceID: id, selectors: [selector])
            let data = try JSONEncoder().encode(anchor)
            #expect(try JSONDecoder().decode(Anchor.self, from: data) == anchor)
        }
        let json = String(decoding: try JSONEncoder().encode(Anchor(sourceID: id, selectors: [selectors[0]])), as: UTF8.self)
        #expect(json.contains("\"type\":\"textQuote\""))
    }

    @Test func selectionSnapshotBuildsQuoteWithComposedCharacterSafeContext() throws {
        // 31 ASCII + a 2-unit emoji straddling the 32-unit prefix limit, then the selection, then a combining mark run.
        let text = "😀" + String(repeating: "a", count: 31) + "SELECT" + "e\u{301}" + String(repeating: "b", count: 40)
        let ns = text as NSString
        let range = ns.range(of: "SELECT")
        let anchor = try #require(PlainTextSurface.makeAnchor(sourceID: UUID(), text: text, range: range))
        guard case let .textQuote(exact, prefix, suffix) = anchor.selectors[0] else { Issue.record("no quote"); return }
        #expect(exact == "SELECT")
        #expect((prefix as NSString).length <= 32)
        #expect((suffix as NSString).length <= 32)
        #expect(prefix == String(repeating: "a", count: 31))        // emoji dropped whole, never split
        #expect(suffix.hasPrefix("e\u{301}"))                        // combining mark kept with its base
        #expect(!prefix.unicodeScalars.contains { $0.properties.generalCategory == .surrogate })
        #expect(anchor.selectors[1] == .textPosition(start: range.location, end: NSMaxRange(range)))

        // A suffix cut that would land inside a cluster backs off to the cluster start.
        let t2 = "x" + String(repeating: "b", count: 31) + "e\u{301}z"
        let a2 = try #require(PlainTextSurface.makeAnchor(sourceID: UUID(), text: t2, range: NSRange(location: 0, length: 1)))
        guard case let .textQuote(_, _, s2) = a2.selectors[0] else { return }
        #expect(s2 == String(repeating: "b", count: 31))

        #expect(PlainTextSurface.makeAnchor(sourceID: UUID(), text: "abc", range: NSRange(location: 0, length: 0)) == nil)
    }

    @Test func decorationsDoNotModifyTextStorage() throws {
        let s = session("hello decorated world")
        let surface = PlainTextSurface(session: s)
        _ = surface.view
        let anchor = Anchor(sourceID: s.sourceID, selectors: [.textPosition(start: 6, end: 15)])
        surface.setDecorations([Decoration(anchor: anchor, style: .mark(intent: .note, author: .user)), Decoration(anchor: anchor, style: .searchHit)])
        surface.setDecorations([])
        surface.reveal(anchor, flash: false)
        #expect(s.text == "hello decorated world")
        #expect(!s.isDirty)
        #expect(surface.viewController === surface)
    }

    @Test func textViewLeavesFileDropsToTheWindow() throws {
        let surface = PlainTextSurface(session: session("hello"))
        let scroll = try #require(surface.view as? NSScrollView)
        let tv = try #require(scroll.documentView as? PlainTextView)
        let types = tv.acceptableDragTypes
        #expect(types.contains(NSPasteboard.PasteboardType("NSStringPboardType")))      // text drags still land
        #expect(!types.contains(where: PlainTextView.offersFiles))
        #expect(!tv.registeredDraggedTypes.contains(where: PlainTextView.offersFiles))
    }

    @Test func readingPositionPersistsAndRestores() async throws {
        let store = BindMetadataStore(inMemory: true)
        let doc = try await store.createDocument(BindDocumentRecord(name: "d"))
        let positions: [ReadingPosition] = [.text(utf16Offset: 1234), .pdf(pageIndex: 3, pointInPage: CGPoint(x: 10, y: 20), scale: 1.5), .web(url: "https://x.y", scrollY: 42)]
        #expect(try await store.readingPosition(sourceID: doc.id) == nil)
        for position in positions {
            try await store.saveReadingPosition(position, sourceID: doc.id)
            #expect(try await store.readingPosition(sourceID: doc.id) == position)
        }
        // Sources without a row (agent tabs) are skipped, not an error.
        let ghost = UUID()
        try await store.saveReadingPosition(.text(utf16Offset: 1), sourceID: ghost)
        #expect(try await store.readingPosition(sourceID: ghost) == nil)
    }

    @Test func registryFallsBackToPlaceholder() {
        let registry = SurfaceRegistry()
        #expect(registry.make(for: session("", kind: .excalidraw)) is PlaceholderSurface)
        #expect(registry.make(for: session("x", kind: .markdown)) is MarkdownSurface)
        #expect(registry.make(for: session("x", kind: .code)) is PlainTextSurface)
        #expect(registry.make(for: session("", kind: .pdf)) is PDFSurface)
        #expect(registry.make(for: session("", kind: .image)) is ImageSurface)
    }

    @Test func imageCitationNamesTheFileWithNoFragment() {
        let surface = ImageSurface(sourceID: UUID(), fileURL: nil)
        let source = NamedSource(id: surface.sourceID, name: "Diagram", ext: "png", kind: .image, folderKey: "f", rootKey: "r", lastOpenedAt: nil)
        let target = QuickNote.linkTarget(for: source) + QuickNote.fragment(at: surface.citationPosition(), in: nil, name: source.name)
        #expect(target == "Diagram.png")
    }

    @Test func surfaceLRUEvictsAndRestoresPosition() async throws {
        final class Fake: DocumentSurface {
            let sourceID: UUID
            var offset: Int
            var restored: [ReadingPosition] = []
            var closed = false
            let viewController = NSViewController()
            let selection = AsyncStream<SelectionSnapshot?> { $0.finish() }
            init(_ id: UUID, offset: Int) { sourceID = id; self.offset = offset }
            func reveal(_ anchor: Anchor, flash: Bool) {}
            func setDecorations(_ decorations: [Decoration]) {}
            func readingPosition() -> ReadingPosition { .text(utf16Offset: offset) }
            func restore(_ position: ReadingPosition) { restored.append(position) }
            func focus() {}
            func prepareForClose() async { closed = true }
        }
        let registry = SurfaceRegistry(registerDefaults: false)
        var made: [Fake] = []
        registry.register([.plainText]) { s in
            let f = Fake(s.sourceID, offset: 100 + made.count)
            made.append(f)
            return f
        }
        let store = SurfaceStore(registry: registry, metadataStore: nil, capacity: 2)
        let tabs = (0..<3).map { _ in (tab: UUID(), session: session("t")) }

        for t in tabs { _ = store.surface(for: t.tab, session: t.session) }
        // Capacity 2: the first tab was evicted, its position remembered.
        #expect(store.liveTabIDs == [tabs[1].tab, tabs[2].tab])
        try await Task.sleep(for: .milliseconds(20))
        #expect(made[0].closed)

        // Showing it again rebuilds the surface and restores the saved position.
        _ = store.surface(for: tabs[0].tab, session: tabs[0].session)
        #expect(made.count == 4)
        #expect(made[3].restored == [.text(utf16Offset: 100)])
        #expect(store.liveTabIDs.count == 2)
        #expect(store.liveTabIDs.contains(tabs[0].tab))

        store.close(tabID: tabs[0].tab)
        #expect(!store.liveTabIDs.contains(tabs[0].tab))
    }

    @Test func pendingRevealReachesTheNextSurfaceAndSkipsPositionRestore() throws {
        final class Fake: DocumentSurface {
            let sourceID: UUID
            var revealed: [Anchor] = []
            var restored: [ReadingPosition] = []
            let viewController = NSViewController()
            let selection = AsyncStream<SelectionSnapshot?> { $0.finish() }
            init(_ id: UUID) { sourceID = id }
            func reveal(_ anchor: Anchor, flash: Bool) { revealed.append(anchor) }
            func setDecorations(_ decorations: [Decoration]) {}
            func readingPosition() -> ReadingPosition { .text(utf16Offset: 7) }
            func restore(_ position: ReadingPosition) { restored.append(position) }
            func focus() {}
            func prepareForClose() async {}
        }
        let registry = SurfaceRegistry(registerDefaults: false)
        var made: [Fake] = []
        registry.register([.markdown]) { s in let f = Fake(s.sourceID); made.append(f); return f }
        let store = SurfaceStore(registry: registry, metadataStore: nil, capacity: 2)
        let id = UUID()
        let anchor = Anchor(sourceID: id, selectors: [.headingPath(["Setup"])])

        store.reveal(anchor, sourceID: id)                                   // no surface yet: held
        _ = store.surface(for: id, session: session("# Setup", kind: .markdown, id: id))
        #expect(made[0].revealed == [anchor])
        #expect(made[0].restored.isEmpty)                                    // the saved position must not scroll away from the target

        let later = Anchor(sourceID: id, selectors: [.headingPath(["Later"])])
        store.reveal(later, sourceID: id)                                    // live surface: reveals now
        #expect(made[0].revealed == [anchor, later])
    }

    @Test func textPositionsLastForTheSessionAndPDFPositionsPersist() throws {
        final class Fake: DocumentSurface {
            let sourceID: UUID
            let position: ReadingPosition
            var restored: [ReadingPosition] = []
            let viewController = NSViewController()
            let selection = AsyncStream<SelectionSnapshot?> { $0.finish() }
            init(_ id: UUID, position: ReadingPosition) { sourceID = id; self.position = position }
            func reveal(_ anchor: Anchor, flash: Bool) {}
            func setDecorations(_ decorations: [Decoration]) {}
            func readingPosition() -> ReadingPosition { position }
            func restore(_ position: ReadingPosition) { restored.append(position) }
            func focus() {}
            func prepareForClose() async {}
        }
        #expect(!ReadingPosition.text(utf16Offset: 5).persists)
        #expect(ReadingPosition.pdf(pageIndex: 2, pointInPage: .zero, scale: nil).persists)

        let pdf = ReadingPosition.pdf(pageIndex: 2, pointInPage: .zero, scale: nil)
        let registry = SurfaceRegistry(registerDefaults: false)
        var made: [Fake] = []
        registry.register([.plainText]) { s in let f = Fake(s.sourceID, position: .text(utf16Offset: 9)); made.append(f); return f }
        registry.register([.markdown]) { s in let f = Fake(s.sourceID, position: pdf); made.append(f); return f }
        let store = SurfaceStore(registry: registry, metadataStore: nil, capacity: 4)

        let text = session("t"), tab = UUID()
        _ = store.surface(for: tab, session: text)
        store.close(tabID: tab)
        _ = store.surface(for: tab, session: text)                           // Back: same place
        #expect(made[1].restored == [.text(utf16Offset: 9)])

        store.close(tabID: tab)
        store.forgetTextPosition(sourceID: text.sourceID)
        _ = store.surface(for: tab, session: text)                           // a fresh open: the top
        #expect(made[2].restored.isEmpty)

        let book = session("b", kind: .markdown), bookTab = UUID()
        _ = store.surface(for: bookTab, session: book)
        store.close(tabID: bookTab)
        store.forgetTextPosition(sourceID: book.sourceID)
        _ = store.surface(for: bookTab, session: book)
        #expect(made[4].restored == [pdf])                                   // a PDF position is never forgotten
    }

    @Test func peekSurfaceLeavesTheActiveTabAloneAndIsNeverEvicted() throws {
        final class Fake: DocumentSurface {
            let sourceID: UUID
            var focused = 0
            var revealed: [Anchor] = []
            let viewController = NSViewController()
            let selection = AsyncStream<SelectionSnapshot?> { $0.finish() }
            init(_ id: UUID) { sourceID = id }
            func reveal(_ anchor: Anchor, flash: Bool) { revealed.append(anchor) }
            func setDecorations(_ decorations: [Decoration]) {}
            func readingPosition() -> ReadingPosition { .text(utf16Offset: 0) }
            func restore(_ position: ReadingPosition) {}
            func focus() { focused += 1 }
            func prepareForClose() async {}
        }
        let registry = SurfaceRegistry(registerDefaults: false)
        var made: [Fake] = []
        registry.register([.plainText]) { s in let f = Fake(s.sourceID); made.append(f); return f }
        let store = SurfaceStore(registry: registry, metadataStore: nil, capacity: 2)
        let peek = SurfaceStore.peekTabID

        let shared = session("t")
        let mainTab = UUID()
        _ = store.surface(for: mainTab, session: shared)
        #expect(made[0].focused == 1)

        _ = store.surface(for: peek, session: shared)
        #expect(made[1].focused == 0)                                        // Peek never takes the keyboard by itself
        _ = store.surface(for: mainTab, session: shared)
        #expect(made[0].focused == 1)                                        // the main tab was still active

        let anchor = Anchor(sourceID: shared.sourceID, selectors: [.headingPath(["Setup"])])
        store.reveal(anchor, sourceID: shared.sourceID, tabID: peek)
        #expect(made[1].revealed == [anchor])                                // same source, right surface
        #expect(made[0].revealed.isEmpty)

        for _ in 0..<4 { _ = store.surface(for: UUID(), session: session("t")) }
        #expect(store.liveTabIDs.contains(peek))

        store.focusNextPeekSurface()
        store.close(tabID: peek)
        _ = store.surface(for: peek, session: shared)
        #expect(made.last?.focused == 1)                                     // Peek had the keyboard, so its next file keeps it
    }
}
