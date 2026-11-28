import AppKit
import CryptoKit
import PDFKit
import Testing
import os
@testable import Bind

/// Marks group, Part 4.4: marks on PDF pages through the shared book, drawn by `PDFMarkOverlay`, with the file
/// never changed.
@MainActor
struct MarkPDFTests {
    typealias Env = BindIndexTests.Env

    static let pages = ["An opening page of ordinary words.", BindPDFTextTests.clean, "A closing page about the lantern room."]

    static func open(_ env: Env, _ record: SourceRecord) async throws -> (PDFSurface, MarkBook, NSWindow) {
        let url = try #require(env.urls.withLock { $0[record.id] })
        let (surface, window) = await BindPDFReaderTests.open(url, env: env, sourceID: record.id)
        let book = MarkBook(sourceID: record.id, store: env.store)
        surface.attach(book)
        try await waitUntil { surface.marksAreReady }
        return (surface, book, window)
    }

    /// A selection's snapshot, built the way the surface builds it from a drag.
    static func snapshot(_ surface: PDFSurface, page index: Int, _ phrase: String) throws -> SelectionSnapshot {
        let page = try #require(surface.document?.page(at: index))
        let range = ((page.string ?? "") as NSString).range(of: phrase)
        let selection = try #require(page.selection(for: range))
        let quads = selection.selectionsByLine().map { $0.bounds(for: page) }
        let built = surface.anchor(for: selection, on: page, index: index, quads: quads, pdfKitText: selection.string ?? phrase)
        return SelectionSnapshot(text: built.text, anchor: built.anchor, rectInWindow: .zero)
    }

    static func sha(_ url: URL) throws -> String {
        SHA256.hash(data: try Data(contentsOf: url)).map { String(format: "%02x", $0) }.joined()
    }

    @Test func markingNeverChangesTheFileAndMarksComeBackOnTheSameWords() async throws {
        let env = try Env()
        let record = try await BindPDFTextTests.add(env, "book.pdf") { BindIndexTests.makePDF(pages: Self.pages, at: $0) }
        let url = try #require(env.urls.withLock { $0[record.id] })
        await env.index(record.id)
        let before = try Self.sha(url)

        let (surface, book, _) = try await Self.open(env, record)
        #expect(surface.marksMode == .reading)
        #expect(surface.overlay(onPage: 0) != nil, "PDFKit gave the page on screen an overlay")
        let amber = book.add(intent: .explain, snapshot: try Self.snapshot(surface, page: 1, "amber signal"))
        let harbor = book.add(intent: .revisit, snapshot: try Self.snapshot(surface, page: 1, "quiet harbor"))
        let lantern = book.add(intent: .note, snapshot: try Self.snapshot(surface, page: 2, "lantern room"))
        // Drawn at once, by the pages.
        #expect(Set(surface.placed.keys) == [amber.id, harbor.id, lantern.id])
        #expect(surface.shapes(onPage: 1).count == 2)
        book.setIntent(harbor.id, .note)
        book.remove(lantern.id)
        #expect(surface.shapes(onPage: 2).isEmpty)
        try await waitUntil { try await env.store.marks(sourceID: record.id).map(\.id).sorted { $0.uuidString < $1.uuidString } == [amber.id, harbor.id].sorted { $0.uuidString < $1.uuidString } }
        await surface.prepareForClose()

        #expect(try Self.sha(url) == before, "the file is byte-identical")
        let page = try #require(surface.document?.page(at: 1))
        #expect(page.annotations.isEmpty)
        let written = try #require(surface.document?.dataRepresentation().flatMap(PDFDocument.init(data:)))
        #expect((0..<written.pageCount).allSatisfy { written.page(at: $0)?.annotations.isEmpty == true }, "nothing of Bind's would be written with the document")
        #expect(page.string == PDFDocument(url: url)?.page(at: 1)?.string)
        book.stop()

        // Reopened: the same words, from the stored boxes.
        let (again, book2, _) = try await Self.open(env, record)
        try await waitUntil { again.placed.count == 2 }
        #expect(again.placed[amber.id]?.page == 1 && again.placed[amber.id]?.quads == surface.placed[amber.id]?.quads)
        #expect(book2.mark(harbor.id)?.intent == .note)
        book2.stop()
    }

    @Test func aChangedFileMovesOneMarkAndOrphansTheOther() async throws {
        let env = try Env()
        let record = try await BindPDFTextTests.add(env, "book.pdf") { BindIndexTests.makePDF(pages: Self.pages, at: $0) }
        let url = try #require(env.urls.withLock { $0[record.id] })
        await env.index(record.id)
        let (surface, book, _) = try await Self.open(env, record)
        let amber = book.add(intent: .explain, snapshot: try Self.snapshot(surface, page: 1, "amber signal"))
        let lantern = book.add(intent: .note, snapshot: try Self.snapshot(surface, page: 2, "lantern room"))
        try await waitUntil { try await env.store.marks(sourceID: record.id).count == 2 }
        await surface.prepareForClose()
        book.stop()

        // A page goes in before the amber signal's, and the lantern room is gone.
        try await Task.sleep(for: .milliseconds(20))
        BindIndexTests.makePDF(pages: [Self.pages[0], "A new page in between.", Self.pages[1], "A closing page with nothing left of it."], at: url)
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(60)], ofItemAtPath: url.path)
        var changed = record
        changed.mtime = Date(timeIntervalSince1970: 5_000)
        changed.size = Int64((try Data(contentsOf: url)).count)
        try await env.store.apply(SourceChangeSet(updates: [changed]))
        await env.index(record.id)

        let (again, book2, _) = try await Self.open(env, record)
        try await waitUntil { again.placed[amber.id] != nil && book2.mark(lantern.id)?.status == .orphaned }
        #expect(again.placed[amber.id]?.page == 2)
        #expect(again.placed[lantern.id] == nil)
        try await waitUntil { try await env.store.marks(ids: [lantern.id]).first?.status == .orphaned }
        book2.stop()
    }

    @Test func theTopMarkWinsWhereTwoOverlap() async throws {
        let env = try Env()
        let record = try await BindPDFTextTests.add(env, "book.pdf") { BindIndexTests.makePDF(pages: Self.pages, at: $0) }
        await env.index(record.id)
        let (surface, book, _) = try await Self.open(env, record)
        let wide = book.add(intent: .revisit, snapshot: try Self.snapshot(surface, page: 1, "counted every amber signal"))
        let inner = book.add(intent: .explain, snapshot: try Self.snapshot(surface, page: 1, "amber"))
        let innerBox = try #require(surface.placed[inner.id]?.quads.first)
        let wideBox = try #require(surface.placed[wide.id]?.quads.first)
        #expect(surface.mark(onPage: 1, at: CGPoint(x: innerBox.midX, y: innerBox.midY)) == book.marks.last { [wide.id, inner.id].contains($0.id) }?.id)
        #expect(surface.mark(onPage: 1, at: CGPoint(x: wideBox.minX + 2, y: wideBox.midY)) == wide.id)
        #expect(surface.mark(onPage: 0, at: CGPoint(x: innerBox.midX, y: innerBox.midY)) == nil)
        book.stop()
    }

    @Test func theMenuOffersChangeIntentOnAMarkAndMarkOnASelection() async throws {
        let store = BindMetadataStore(inMemory: true), source = UUID()
        try await store.insertTestSource(id: source)
        let book = MarkBook(sourceID: source, store: store)
        try await waitUntil { book.isLoaded }
        let anchor = Anchor(sourceID: source, selectors: [.textQuote(exact: "base case", prefix: "", suffix: "")])
        let mark = book.add(intent: .revisit, snapshot: SelectionSnapshot(text: "base case", anchor: anchor, rectInWindow: .zero))

        let onMark = MarkMenu.items(book: book, markID: mark.id, markSelection: nil)
        #expect(onMark.map(\.title) == ["Copy Quote", "Copy as Quote", "Change Intent", "Remove Mark"])
        let explain = try #require(onMark[2].submenu?.items.first { $0.title == MarkIntent.explain.title })
        #expect(onMark[2].submenu?.items.first { $0.state == .on }?.title == MarkIntent.revisit.title)
        _ = (explain.target as? NSObject)?.perform(explain.action, with: explain)
        #expect(book.mark(mark.id)?.intent == .explain)

        var made: MarkIntent?
        let onSelection = MarkMenu.items(book: book, markID: nil, markSelection: { made = $0 })
        #expect(onSelection.map(\.title) == ["Mark"])
        let note = try #require(onSelection[0].submenu?.items.first { $0.title == MarkIntent.note.title })
        _ = (note.target as? NSObject)?.perform(note.action, with: note)
        #expect(made == .note)
        #expect(MarkMenu.items(book: book, markID: nil, markSelection: nil).isEmpty)
        book.stop()
    }

    // MARK: Drawing

    /// A page whose crop box doesn't start at the origin, to prove marks are drawn in page space.
    static func croppedPage() throws -> PDFPage {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("bind-crop-\(UUID().uuidString).pdf")
        var media = CGRect(x: 0, y: 0, width: 612, height: 792)
        let ctx = try #require(CGContext(url as CFURL, mediaBox: &media, nil))
        var crop = CGRect(x: 100, y: 100, width: 400, height: 500)
        let box = Data(bytes: &crop, count: MemoryLayout<CGRect>.size) as CFData
        ctx.beginPDFPage([kCGPDFContextCropBox as String: box] as CFDictionary)
        ctx.endPDFPage()
        ctx.closePDF()
        let doc = try #require(PDFDocument(url: url))
        return try #require(doc.page(at: 0))
    }

    /// Draws the crop box at `scale` device pixels per page point, white behind, then the marks as the overlay does.
    static func render(_ page: PDFPage, scale: CGFloat, shapes: [PDFMarkOverlay.Shape] = []) -> (pixels: [UInt8], width: Int, height: Int) {
        let box = page.bounds(for: .cropBox)
        let width = Int(box.width * scale), height = Int(box.height * scale)
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        pixels.withUnsafeMutableBytes { raw in
            let ctx = CGContext(data: raw.baseAddress, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                                space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
            ctx.setFillColor(CGColor(gray: 1, alpha: 1))
            ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
            ctx.scaleBy(x: scale, y: scale)
            page.draw(with: .cropBox, to: ctx)
            page.transform(ctx, for: .cropBox)
            PDFMarkOverlay.draw(shapes, in: ctx, zoom: scale)
        }
        return (pixels, width, height)
    }

    /// The pixel at a page point (y up), in the rendered crop box.
    static func pixel(_ image: (pixels: [UInt8], width: Int, height: Int), _ page: PDFPage, _ point: CGPoint, scale: CGFloat) -> (r: Int, g: Int, b: Int) {
        let box = page.bounds(for: .cropBox)
        let x = Int((point.x - box.minX) * scale), y = image.height - 1 - Int((point.y - box.minY) * scale)
        let i = (y * image.width + x) * 4
        return (Int(image.pixels[i]), Int(image.pixels[i + 1]), Int(image.pixels[i + 2]))
    }

    @Test func aPageDrawsTintAndLineInPageSpaceAndTheAgentsWithoutTint() throws {
        let page = try Self.croppedPage()
        let user = CGRect(x: 150, y: 400, width: 120, height: 14)
        let agent = CGRect(x: 150, y: 300, width: 120, height: 14)
        let shapes = [PDFMarkOverlay.Shape(rects: [user], intent: .explain, author: .user),
                      PDFMarkOverlay.Shape(rects: [agent], intent: .note, author: .agent)]
        let image = Self.render(page, scale: 1, shapes: shapes)
        let tint = Self.pixel(image, page, CGPoint(x: user.midX, y: user.midY), scale: 1)
        #expect(tint.r < 250 && tint.b > tint.g, "a light purple tint inside the user's mark: \(tint)")
        let outside = Self.pixel(image, page, CGPoint(x: user.maxX + 20, y: user.midY), scale: 1)
        #expect(outside == (255, 255, 255))
        let agentInside = Self.pixel(image, page, CGPoint(x: agent.midX, y: agent.midY), scale: 1)
        #expect(agentInside == (255, 255, 255), "no tint on an agent mark")
        // The agent's dashed line: some of its row is green, some is white.
        let row = (0..<120).map { Self.pixel(image, page, CGPoint(x: agent.minX + CGFloat($0) + 0.5, y: agent.minY + 1.5), scale: 1) }
        #expect(row.contains { $0.g > $0.r + 40 } && row.contains { $0 == (255, 255, 255) })
        #expect(Self.pixel(Self.render(page, scale: 1), page, CGPoint(x: user.midX, y: user.midY), scale: 1) == (255, 255, 255))
    }

    @Test func theLineIsTheSameWidthOnScreenAtAnyZoom() throws {
        let page = try Self.croppedPage()
        let rect = CGRect(x: 150, y: 400, width: 120, height: 14)
        let shapes = [PDFMarkOverlay.Shape(rects: [rect], intent: .revisit, author: .user)]
        func thickness(_ scale: CGFloat) -> Int {
            let image = Self.render(page, scale: scale, shapes: shapes)
            // A column through the solid line, from below the box to its middle: the full orange, not the light tint.
            let x = Int((rect.midX - 100) * scale)
            return (Int((rect.minY - 4 - 100) * scale)..<Int((rect.midY - 100) * scale)).filter { y in
                let i = ((image.height - 1 - y) * image.width + x) * 4
                return Int(image.pixels[i]) > Int(image.pixels[i + 2]) + 150
            }.count
        }
        let small = thickness(0.5), large = thickness(4)
        #expect((1...3).contains(small) && (1...3).contains(large), "about 1.5 screen points at 50% and at 400%: \(small), \(large)")
    }

    @Test func aLinesBoxesBecomeOneAndLinesStayApart() {
        let line = [CGRect(x: 10, y: 100, width: 40, height: 12), CGRect(x: 54, y: 100.5, width: 30, height: 11),
                    CGRect(x: 88, y: 100, width: 20, height: 12)]
        let next = CGRect(x: 10, y: 84, width: 60, height: 12)
        let far = CGRect(x: 300, y: 100, width: 20, height: 12)          // a second column on the same line
        let merged = PDFMarkOverlay.Shape.lines(line + [next, far])
        #expect(merged.count == 3)
        #expect(merged.contains { $0.minX == 10 && $0.maxX == 108 }, "the gaps between runs are closed: \(merged)")
        #expect(merged.contains(next) && merged.contains(far))
    }

    @Test func aNewMarkReachesTheOverlayOnScreenAtOnce() async throws {
        let env = try Env()
        let record = try await BindPDFTextTests.add(env, "book.pdf") { BindIndexTests.makePDF(pages: Self.pages, at: $0) }
        await env.index(record.id)
        let (surface, book, _) = try await Self.open(env, record)
        let overlay = try #require(surface.overlay(onPage: 0))
        #expect(overlay.hitTest(NSPoint(x: 10, y: 10)) == nil, "clicks and selection stay PDFKit's")
        func inked() -> Int {
            guard let rep = overlay.bitmapImageRepForCachingDisplay(in: overlay.bounds) else { return 0 }
            overlay.cacheDisplay(in: overlay.bounds, to: rep)
            let bytes = rep.bitmapData!, count = rep.bytesPerRow * rep.pixelsHigh
            return stride(from: 3, to: count, by: 4).filter { bytes[$0] > 0 }.count
        }
        #expect(overlay.bounds.width > 100 && inked() == 0)
        let mark = book.add(intent: .explain, snapshot: try Self.snapshot(surface, page: 0, "ordinary words"))
        #expect(overlay.shapes.count == 1, "the overlay has the mark in this turn, no scroll needed")
        #expect(inked() > 100, "and draws it")
        book.remove(mark.id)
        #expect(overlay.shapes.isEmpty)
        await surface.prepareForClose()
    }

    /// One mark per span on a page, and ⌘' from the top of the view through the marks in reading order.
    @Test func aSelectionOverAMarkCarriesItAndTheNextMarkKeyWalksThePages() async throws {
        let env = try Env()
        let record = try await BindPDFTextTests.add(env, "book.pdf") { BindIndexTests.makePDF(pages: Self.pages, at: $0) }
        await env.index(record.id)
        let (surface, book, _) = try await Self.open(env, record)
        let lantern = book.add(intent: .note, snapshot: try Self.snapshot(surface, page: 2, "lantern room"))
        let amber = book.add(intent: .explain, snapshot: try Self.snapshot(surface, page: 1, "amber signal"))
        let over = try Self.snapshot(surface, page: 1, "amber")
        let page = try #require(surface.document?.page(at: 1))
        surface.pdfViewForTests.currentSelection = page.selection(for: ((page.string ?? "") as NSString).range(of: "amber"))
        try await waitUntil { surface.lastSnapshotForTests?.touchingMarkID == amber.id }
        #expect(over.text == "amber")
        #expect(surface.lastSnapshotForTests?.edgeLines.count == 2)
        surface.pdfViewForTests.clearSelection()

        #expect(surface.revealMark(forward: true)?.id == amber.id, "the first mark below the top of the view")
        book.selectedMarkID = amber.id
        #expect(surface.revealMark(forward: true)?.id == lantern.id)
        book.selectedMarkID = lantern.id
        #expect(surface.revealMark(forward: true)?.id == amber.id, "wraps")
        #expect(surface.revealMark(forward: false)?.id == amber.id, "the one before the lantern")
        await surface.prepareForClose()
    }
}
