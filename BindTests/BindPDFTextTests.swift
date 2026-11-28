import CoreGraphics
import CoreText
import Foundation
import GRDB
import PDFKit
import Testing
import os
@testable import Bind

/// PDF group, Part A: one readable text per page, the quality check, OCR that survives a rebuild, selection
/// quotes with context, and marks. Fixtures are generated here; nothing reads the real library.
struct BindPDFTextTests {
    typealias Env = BindIndexTests.Env

    static let clean = "The lantern keeper counted every amber signal along the quiet harbor before the falcon returned to the orchard wall."
    static let visible = ["The lantern keeper counted every", "amber signal along the harbor"]
    /// What a broken text layer looks like: the right letters, one to a word.
    static let garbled = "T h e l a n t e r n k e e p e r c o u n t e d e v e r y a m b e r s i g n a l"

    /// Pages drawn as pictures of text, as a scan is. `layer` adds a text layer nobody can see (white on white),
    /// so the page reads one way to PDFKit and another to the eye and to OCR.
    static func makeImagePDF(pages: [(visible: [String], layer: String?)], at url: URL) {
        var box = CGRect(x: 0, y: 0, width: 612, height: 792)
        let ctx = CGContext(url as CFURL, mediaBox: &box, nil)!
        for page in pages {
            ctx.beginPDFPage(nil)
            let bitmap = CGContext(data: nil, width: 1224, height: 1584, bitsPerComponent: 8, bytesPerRow: 0,
                                   space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue)!
            bitmap.setFillColor(gray: 1, alpha: 1)
            bitmap.fill(CGRect(x: 0, y: 0, width: 1224, height: 1584))
            bitmap.scaleBy(x: 2, y: 2)
            var y: CGFloat = 700
            for line in page.visible {
                bitmap.textPosition = CGPoint(x: 60, y: y)
                CTLineDraw(CTLineCreateWithAttributedString(NSAttributedString(string: line, attributes: [.font: CTFontCreateWithName("Helvetica" as CFString, 20, nil)])), bitmap)
                y -= 34
            }
            ctx.draw(bitmap.makeImage()!, in: box)
            if let layer = page.layer {
                let white = CGColor(gray: 1, alpha: 1)
                ctx.textPosition = CGPoint(x: 40, y: 60)
                CTLineDraw(CTLineCreateWithAttributedString(NSAttributedString(string: layer, attributes: [
                    .font: CTFontCreateWithName("Helvetica" as CFString, 6, nil), kCTForegroundColorAttributeName as NSAttributedString.Key: white
                ])), ctx)
            }
            ctx.endPDFPage()
        }
        ctx.closePDF()
    }

    static func add(_ env: Env, _ name: String, mtime: Date = Date(timeIntervalSince1970: 1_000), build: (URL) -> Void) async throws -> SourceRecord {
        let url = env.dir.appendingPathComponent(name)
        build(url)
        let record = SourceRecord(id: UUID(), storage: .managed, kind: .pdf, name: name, ext: "pdf",
                                  size: Int64((try Data(contentsOf: url)).count), mtime: mtime)
        env.urls.withLock { $0[record.id] = url }
        try await env.store.apply(SourceChangeSet(inserts: [record]))
        return record
    }

    static func service(_ env: Env, brokenText: Bool) -> IndexingService {
        let urls = env.urls
        return IndexingService(database: env.database, store: env.store, locate: { s in urls.withLock { $0[s.id] } }, recognizesBrokenText: { brokenText })
    }

    static func state(_ env: Env, _ id: UUID) async throws -> (status: String, pending: String?) {
        try await env.database.writer.read { db in
            let row = try Row.fetchOne(db, sql: "SELECT status, ocr_pending FROM index_state WHERE source_id = ?", arguments: [id.uuidString])
            return (row?["status"] ?? "", row?["ocr_pending"])
        }
    }

    // MARK: Quality

    @Test func qualityCheckSeparatesBrokenEmptyAndCleanText() {
        #expect(PageTextQuality.check(Self.garbled).isBroken)
        #expect(!PageTextQuality.check(Self.clean).failing)
        #expect(PageTextQuality.check("  12 \n").isEmpty)
        // A list page of short entries and single letters that are words: not broken.
        let list = (1...30).map { "\($0). I saw a falcon at the harbor" }.joined(separator: "\n")
        #expect(!PageTextQuality.check(list).failing)
        // Too few words to judge is not a failure.
        #expect(PageTextQuality.check("x y z w v u t s r q p o n m l k j i h").score == nil)
        #expect(PageTextQuality.check(String(repeating: "word \u{FFFD}\u{FFFD} ", count: 20)).isBroken)
        #expect(PendingPage.decode("3,7b,12") == [PendingPage(page: 3, broken: false), PendingPage(page: 7, broken: true), PendingPage(page: 12, broken: false)])
        #expect(PendingPage.encode(PendingPage.decode("3,7b,12")) == "3,7b,12")
    }

    @Test func extractorJudgesEachPage() async throws {
        let env = try Env()
        let url = env.dir.appendingPathComponent("mixed.pdf")
        Self.makeImagePDF(pages: [(Self.visible, Self.garbled), (Self.visible, nil)], at: url)
        let pages = OSAllocatedUnfairLockBox<[ExtractedPage]>()
        try await PDFPassageExtractor().extractPages(url: url) { batch in pages.append(batch) }
        let all = pages.value
        #expect(all.count == 2)
        #expect(all[0].verdict.isBroken && !all[0].verdict.isEmpty)
        #expect(all[1].verdict.isEmpty)
    }

    // MARK: OCR

    @Test func brokenPagesWaitForTheSettingAndScansDoNot() async throws {
        let env = try Env()
        let record = try await Self.add(env, "book.pdf") { Self.makeImagePDF(pages: [(Self.visible, Self.garbled), (Self.visible, nil)], at: $0) }
        let off = Self.service(env, brokenText: false)
        await off.enqueue(record.id, .open)
        await off.waitUntilIdle()
        // The scan was recognized on its own; the broken page is recorded, not queued.
        var state = try await Self.state(env, record.id)
        #expect(state.status == "partial")
        #expect(state.pending == "0b")
        var status = try #require(await off.textStatus(record.id))
        #expect(status.pages == 2 && status.failing == 1 && status.recognized == 1 && !status.isRecognized)
        #expect(try await env.search.search("lantern").map(\.pageIndex) == [1])

        // "Recognize Text" takes it whatever the setting, and a second book is left alone.
        let other = try await Self.add(env, "other.pdf") { Self.makeImagePDF(pages: [(Self.visible, Self.garbled)], at: $0) }
        await off.enqueue(other.id, .open)
        await off.waitUntilIdle()
        await off.recognizeText(record.id, around: 0)
        await off.waitUntilIdle()
        state = try await Self.state(env, record.id)
        #expect(state.status == "done" && state.pending == nil)
        status = try #require(await off.textStatus(record.id))
        #expect(status.isRecognized && status.run == nil)
        #expect(try await Self.state(env, other.id).pending == "0b")

        // The layer's passages left with the page's old text, in the write that brought the recognized ones.
        let texts = try await env.database.pageTexts(sourceID: record.id, pages: [0, 1])
        #expect(texts[0]?.origin == .ocr && texts[0]?.failing == false)
        #expect(texts[0]?.text.contains("lantern keeper") == true)
        let origins = try await env.database.writer.read { try String.fetchAll($0, sql: "SELECT DISTINCT origin FROM passage WHERE source_id = ?", arguments: [record.id.uuidString]) }
        #expect(origins == ["ocr"])
        #expect(Set(try await env.search.search("lantern", filters: SearchFilters(sourceIDs: [record.id])).compactMap(\.pageIndex)) == [0, 1])
    }

    @Test func settingOnRecognizesBrokenPagesUnasked() async throws {
        let env = try Env()
        let record = try await Self.add(env, "book.pdf") { Self.makeImagePDF(pages: [(Self.visible, Self.garbled)], at: $0) }
        let on = Self.service(env, brokenText: true)
        await on.enqueue(record.id, .open)
        await on.waitUntilIdle()
        #expect(try await Self.state(env, record.id).status == "done")
        #expect(try await env.database.pageTexts(sourceID: record.id, pages: [0])[0]?.origin == .ocr)
    }

    @Test func recognizeTextWorksOutwardFromThePageBeingRead() {
        let pending = [0, 2, 5, 6, 7, 20].map { PendingPage(page: $0, broken: true) }
        #expect(IndexingService.outward(pending, from: 6).map(\.page) == [6, 5, 7, 2, 0, 20])
    }

    @Test func recognizedTextSurvivesARebuildAndGoesWhenTheFileChanges() async throws {
        let env = try Env()
        let record = try await Self.add(env, "scan.pdf") { Self.makeImagePDF(pages: [(Self.visible, nil)], at: $0) }
        let service = Self.service(env, brokenText: false)
        await service.enqueue(record.id, .open)
        await service.waitUntilIdle()
        func saved() async throws -> [String] { try await env.database.ocr.read { try String.fetchAll($0, sql: "SELECT text FROM ocr_page") } }
        #expect(try await saved().count == 1)

        // Mark the saved row, so a rebuild that recognized the page again would lose the mark.
        try await env.database.ocr.write { try $0.execute(sql: "UPDATE ocr_page SET text = 'SAVEDMARKER on the page'") }
        await service.rebuild()
        await service.waitUntilIdle()
        #expect(try await saved() == ["SAVEDMARKER on the page"])
        #expect(try await env.search.search("SAVEDMARKER").count == 1)
        #expect(try await Self.state(env, record.id).status == "done")
        #expect(try #require(await service.textStatus(record.id)).isRecognized)

        // A changed file: the saved text is for another version, so it is dropped and the page recognized again.
        var changed = record; changed.mtime = Date(timeIntervalSince1970: 9_000)
        try await env.store.apply(SourceChangeSet(updates: [changed]))
        await service.catchUp()
        await service.waitUntilIdle()
        #expect(try await env.search.search("SAVEDMARKER").isEmpty)
        #expect(try await saved().first?.contains("lantern") == true)
    }

    @Test func readableTextFallsBackToTheLayerBeforeIndexing() async throws {
        let env = try Env()
        let url = env.dir.appendingPathComponent("plain.pdf")
        BindIndexTests.makePDF(pages: [Self.clean, "Second page text."], at: url)
        let reader = ReadableText(database: env.database)
        let page = try #require(await reader.page(sourceID: UUID(), url: url, index: 0))
        #expect(!page.checked && page.origin == .layer && page.text.contains("lantern keeper"))
        #expect(await reader.pageCount(sourceID: UUID(), url: url) == 2)
    }

    // MARK: Selection anchors

    @Test func selectionOnACleanPageCarriesThirtyTwoUnitsOfContext() throws {
        let text = ("Before the quote there is a good deal of ordinary text. " + Self.clean + " And after it there is a good deal more, well past the limit.") as NSString
        let range = text.range(of: "amber signal")
        let anchor = try #require(PDFSelectionAnchor.make(sourceID: UUID(), pageIndex: 4, label: "v", quads: [.zero], text: text, range: range))
        guard case let .pdfPage(index, label, _) = anchor.selectors[0], case let .textQuote(exact, prefix, suffix) = anchor.selectors[1],
              case let .textPosition(start, end) = anchor.selectors[2] else { Issue.record("selectors"); return }
        #expect(index == 4 && label == "v")
        #expect(exact == "amber signal")
        #expect((prefix as NSString).length == 32 && (suffix as NSString).length == 32)
        #expect(text.substring(with: NSRange(location: range.location - 32, length: 32)) == prefix)
        #expect(text.substring(with: NSRange(location: NSMaxRange(range), length: 32)) == suffix)
        #expect(start == range.location && end == NSMaxRange(range))
        // Whitespace at the edges of a selection is not part of the quote.
        let padded = try #require(PDFSelectionAnchor.make(sourceID: UUID(), pageIndex: 0, label: nil, quads: [], text: " amber \n" as NSString, range: NSRange(location: 0, length: 8)))
        #expect(padded.selectors[1] == .textQuote(exact: "amber", prefix: " ", suffix: " \n"))
    }

    @Test func selectionOnARecognizedPageTakesTheOCRWords() {
        let text = "The lantern keeper counted every\namber signal along the harbor"
        let page = OCRPage(text: text, lines: [
            OCRLine(location: 0, length: 32, rect: CGRect(x: 60, y: 700, width: 320, height: 20)),
            OCRLine(location: 33, length: 29, rect: CGRect(x: 60, y: 666, width: 290, height: 20))
        ])
        // A rect over "lantern keeper" on the first line, a little short at both ends.
        let range = PDFSelectionAnchor.span(of: [CGRect(x: 102, y: 701, width: 136, height: 18)], in: page)
        #expect(range.map { (text as NSString).substring(with: $0) } == "lantern keeper")
        // Two line rects: from "counted" to "signal".
        let both = PDFSelectionAnchor.span(of: [CGRect(x: 250, y: 700, width: 130, height: 20), CGRect(x: 60, y: 666, width: 120, height: 20)], in: page)
        #expect(both.map { (text as NSString).substring(with: $0) } == "counted every\namber signal")
        #expect(PDFSelectionAnchor.span(of: [CGRect(x: 60, y: 100, width: 100, height: 20)], in: page) == nil)
        // And back: the rects of a range lie on its lines.
        let rects = PDFSelectionAnchor.rects(of: (text as NSString).range(of: "every\namber"), in: page)
        #expect(rects.count == 2 && rects[0].maxX == 380 && rects[1].minX == 60)
    }

    @MainActor @Test func surfaceQuotesTheLayerOnACleanPageAndOCROnARecognizedOne() async throws {
        let env = try Env()
        let record = try await Self.add(env, "book.pdf") { url in
            Self.makeImagePDF(pages: [(Self.visible, Self.garbled)], at: url)
        }
        let clean = try await Self.add(env, "clean.pdf") { BindIndexTests.makePDF(pages: [Self.clean], at: $0) }
        let service = Self.service(env, brokenText: true)
        await service.enqueue(record.id, .open)
        await service.enqueue(clean.id, .open)
        await service.waitUntilIdle()

        // Clean page: PDFKit's range into the text layer, with context.
        let cleanURL = try #require(env.urls.withLock { $0[clean.id] })
        let cleanSurface = PDFSurface(sourceID: clean.id, fileURL: cleanURL, store: env.store, indexing: service)
        await cleanSurface.cachePageInfo([0])
        let cleanPage = try #require(PDFDocument(url: cleanURL)?.page(at: 0))
        let layer = (cleanPage.string ?? "") as NSString
        let wanted = layer.range(of: "amber signal")
        let selection = try #require(cleanPage.selection(for: wanted))
        let built = cleanSurface.anchor(for: selection, on: cleanPage, index: 0, quads: [selection.bounds(for: cleanPage)], pdfKitText: selection.string ?? "")
        #expect(!built.unreliable)
        guard case let .textQuote(exact, prefix, suffix) = built.anchor.selectors[1] else { Issue.record("no quote"); return }
        #expect(exact == "amber signal")
        #expect(prefix == layer.substring(with: NSRange(location: wanted.location - 32, length: 32)))
        #expect(suffix == layer.substring(with: NSRange(location: NSMaxRange(wanted), length: 32)))

        // Recognized page: the words come from the OCR text under the rect, not from the garbled layer.
        let url = try #require(env.urls.withLock { $0[record.id] })
        let surface = PDFSurface(sourceID: record.id, fileURL: url, store: env.store, indexing: service)
        await surface.cachePageInfo([0])
        let ocr = try #require(try await env.database.ocrPages(sourceID: record.id, pages: [0], fingerprint: nil)[0])
        let line = try #require(ocr.lines.first)
        let page = try #require(PDFDocument(url: url)?.page(at: 0))
        let any = try #require(page.selection(for: page.bounds(for: .cropBox)))
        let fromOCR = surface.anchor(for: any, on: page, index: 0, quads: [line.rect], pdfKitText: "T h e")
        #expect(fromOCR.text == (ocr.text as NSString).substring(with: NSRange(location: line.location, length: line.length)))
        #expect(fromOCR.text.contains("lantern keeper"))
        #expect(!fromOCR.unreliable)
    }

    // MARK: Marks

    @Test func markResolvesThroughStoredRectsThenTheQuoteThenOrphans() async throws {
        let env = try Env()
        let record = try await Self.add(env, "book.pdf") { BindIndexTests.makePDF(pages: ["An opening page of ordinary words.", Self.clean], at: $0) }
        let url = try #require(env.urls.withLock { $0[record.id] })
        await env.index(record.id)
        let layer = (PDFDocument(url: url)?.page(at: 1)?.string ?? "") as NSString
        let quads = [CGRect(x: 40, y: 736, width: 120, height: 14)]
        let anchor = try #require(PDFSelectionAnchor.make(sourceID: record.id, pageIndex: 1, label: nil, quads: quads, text: layer, range: layer.range(of: "amber signal")))
        try await env.store.addMark(MarkRecord(sourceID: record.id, anchor: anchor, quote: "amber signal", intent: .revisit))

        // Reopened, file untouched: the stored rects.
        var marks = try await env.store.marks(sourceID: record.id)
        let mark = try #require(marks.first)
        var placed = await PDFMarkResolver.place(marks, database: env.database, sourceID: record.id, url: url)
        #expect(placed[mark.id] == .quads(page: 1, quads))

        // The file's bytes change and its text moves to another page: found again through the quote.
        try await Task.sleep(for: .milliseconds(20))
        BindIndexTests.makePDF(pages: ["An opening page of ordinary words.", "A new page in between.", Self.clean], at: url)
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(60)], ofItemAtPath: url.path)
        var changed = record; changed.mtime = Date(timeIntervalSince1970: 5_000); changed.size = Int64((try Data(contentsOf: url)).count)
        try await env.store.apply(SourceChangeSet(updates: [changed]))
        await env.index(record.id)
        placed = await PDFMarkResolver.place(marks, database: env.database, sourceID: record.id, url: url)
        guard case .range(let page, let range)? = placed[mark.id] else { Issue.record("expected the quote to be found, got \(String(describing: placed[mark.id]))"); return }
        #expect(page == 2)
        #expect(((PDFDocument(url: url)?.page(at: 2)?.string ?? "") as NSString).substring(with: range) == "amber signal")

        // The text is gone: orphaned, and the store can say so.
        BindIndexTests.makePDF(pages: ["Nothing of the old text is left here at all."], at: url)
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(120)], ofItemAtPath: url.path)
        changed.mtime = Date(timeIntervalSince1970: 6_000); changed.size = Int64((try Data(contentsOf: url)).count)
        try await env.store.apply(SourceChangeSet(updates: [changed]))
        await env.index(record.id)
        placed = await PDFMarkResolver.place(marks, database: env.database, sourceID: record.id, url: url)
        #expect(placed[mark.id] == .orphaned)
        try await env.store.orphanMark(id: mark.id)
        marks = try await env.store.marks(sourceID: record.id)
        #expect(marks.first?.status == .orphaned)
    }

    @Test func markOnABrokenPageGetsItsWordsWhenThePageIsRecognized() async throws {
        let env = try Env()
        let record = try await Self.add(env, "book.pdf") { Self.makeImagePDF(pages: [(Self.visible, Self.garbled)], at: $0) }
        let service = Self.service(env, brokenText: false)
        await service.enqueue(record.id, .open)
        await service.waitUntilIdle()
        #expect(try await Self.state(env, record.id).pending == "0b")
        // Marking one page recognizes that page, setting or no setting, and the index takes it in.
        let ocr = try #require(await service.recognizePage(record.id, page: 0))
        #expect(ocr.text.contains("lantern keeper"))
        #expect(try await Self.state(env, record.id).status == "done")
        let line = try #require(ocr.lines.first)
        let range = try #require(PDFSelectionAnchor.span(of: [line.rect], in: ocr))
        let anchor = try #require(PDFSelectionAnchor.make(sourceID: record.id, pageIndex: 0, label: nil, quads: [line.rect], text: ocr.text as NSString, range: range))
        let mark = try await env.store.addMark(MarkRecord(sourceID: record.id, anchor: Anchor(sourceID: record.id, selectors: [.pdfPage(index: 0, label: nil, quads: [line.rect])]), quote: "T h e", intent: .note))
        try await env.store.updateMark(id: mark.id, anchor: anchor, quote: "The lantern keeper counted every")
        let stored = try #require(try await env.store.marks(sourceID: record.id).first)
        #expect(stored.quote == "The lantern keeper counted every" && stored.anchor == anchor)
        // Asked again, the saved text answers without recognizing.
        #expect(await service.recognizePage(record.id, page: 0) == ocr)
    }
}

/// A lock-protected array for collecting batches from a `@Sendable` closure.
final class OSAllocatedUnfairLockBox<T: RangeReplaceableCollection & Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored = T()
    var value: T { lock.withLock { stored } }
    func append(_ more: T) { lock.withLock { stored.append(contentsOf: more) } }
}

/// PDF group, Part B: Bind's own fit scale, and a position that survives it.
struct BindPDFOpenTests {
    static let portrait = CGSize(width: 612, height: 792)
    static let none = CGSize.zero

    @Test func fitWidthUsesTheWidestOfTheFirstPages() {
        #expect(PDFFit.scale(.width, view: CGSize(width: 918, height: 600), pages: [Self.portrait], current: nil, margins: Self.none) == 1.5)
        // A landscape page among the first few sets the scale, so the scale doesn't jump on page 2.
        let wide = CGSize(width: 792, height: 612)
        #expect(PDFFit.scale(.width, view: CGSize(width: 792, height: 600), pages: [Self.portrait, wide], current: Self.portrait, margins: Self.none) == 1)
        // A page rotated a quarter turn is as wide as it is tall on paper.
        #expect(PDFFit.displaySize(CGRect(x: 0, y: 0, width: 612, height: 792), rotation: 90) == wide)
        #expect(PDFFit.displaySize(CGRect(x: 0, y: 0, width: 612, height: 792), rotation: 180) == Self.portrait)
        #expect(PDFFit.displaySize(CGRect(x: 0, y: 0, width: 612, height: 792), rotation: 270) == wide)
        // Margins never let the page spill: the scale is the smaller of the scaled and unscaled readings.
        let withMargins = PDFFit.scale(.width, view: CGSize(width: 620, height: 600), pages: [Self.portrait], current: nil, margins: CGSize(width: 8, height: 0))!
        #expect(withMargins * 612 + 8 * max(withMargins, 1) <= 620.0001)
        let small = PDFFit.scale(.width, view: CGSize(width: 300, height: 600), pages: [Self.portrait], current: nil, margins: CGSize(width: 8, height: 0))!
        #expect(small * 612 + 8 <= 300.0001)
    }

    @Test func fitPageShowsTheWholePageAndCustomIsLeftAlone() {
        let scale = PDFFit.scale(.page, view: CGSize(width: 1224, height: 792), pages: [Self.portrait], current: Self.portrait, margins: Self.none)
        #expect(scale == 1)                         // the height decides
        #expect(PDFFit.scale(.custom, view: CGSize(width: 900, height: 700), pages: [Self.portrait], current: nil, margins: Self.none) == nil)
        #expect(PDFFit.scale(.width, view: CGSize(width: 900, height: 700), pages: [], current: nil, margins: Self.none) == nil)
    }

    @MainActor @Test func savedScaleRestoresAndFitWidthFollowsTheWindow() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("bind-pdf-open-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("book.pdf")
        BindIndexTests.makePDF(pages: (0..<12).map { "Page \($0) of a short book with enough words to fill a line." }, at: url)
        let env = try BindIndexTests.Env()

        func surface(width: CGFloat) async -> (PDFSurface, NSWindow) {
            let surface = PDFSurface(sourceID: UUID(), fileURL: url, store: env.store, indexing: env.service)
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: width, height: 800), styleMask: [.borderless], backing: .buffered, defer: true)
            window.contentViewController = surface
            window.setContentSize(NSSize(width: width, height: 800))
            await surface.opened()
            surface.view.layoutSubtreeIfNeeded()
            return (surface, window)
        }

        // An explicit scale is the reader's and comes back as it was.
        let (zoomed, zoomedWindow) = await surface(width: 700)
        zoomed.restore(.pdf(pageIndex: 5, pointInPage: CGPoint(x: 0, y: 792), scale: 1.75))
        guard case let .pdf(page, _, scale) = zoomed.readingPosition() else { Issue.record("not a PDF position"); return }
        #expect(page == 5 && scale == 1.75 && zoomed.fit == .custom)
        _ = zoomedWindow

        // Fit width: no scale is saved, the page fills the width, and a wider window keeps the same page on top.
        let (fitted, window) = await surface(width: 700)
        fitted.restore(.pdf(pageIndex: 7, pointInPage: CGPoint(x: 0, y: 792), scale: nil))
        let narrow = fitted.scaleFactor
        #expect(abs(narrow - 700.0 / 612) < 0.05)
        window.setContentSize(NSSize(width: 1000, height: 800))
        fitted.view.layoutSubtreeIfNeeded()
        for _ in 0..<20 where fitted.scaleFactor == narrow { try await Task.sleep(for: .milliseconds(10)) }    // the refit is coalesced
        #expect(abs(fitted.scaleFactor - 1000.0 / 612) < 0.05)
        guard case let .pdf(after, _, saved) = fitted.readingPosition() else { Issue.record("not a PDF position"); return }
        #expect(after == 7 && saved == nil && fitted.fit == .width)

        // ⌘0 after a zoom goes back to the width; ⌥⌘W shows the whole page.
        fitted.zoomIn()
        #expect(fitted.fit == .custom)
        fitted.zoomToFit()
        #expect(fitted.fit == .width && abs(fitted.scaleFactor - 1000.0 / 612) < 0.05)
        fitted.togglePageFit()
        #expect(fitted.fit == .page && fitted.scaleFactor < 800.0 / 792 + 0.01)
    }

    /// A side panel animates the width for about 0.3 s. Rescaling on each frame re-tiles every page each frame.
    @MainActor @Test func aMovingWidthIsRefittedOnceAndThePlaceIsKept() async throws {
        let env = try BindIndexTests.Env()
        let (surface, window) = await BindPDFReaderTests.open(BindPDFReaderTests.book(env), env: env)
        surface.refitSettle = .milliseconds(500)        // longer than any gap between the steps, on a loaded machine too
        surface.restore(.pdf(pageIndex: 7, pointInPage: CGPoint(x: 0, y: 500), scale: nil))
        try await Task.sleep(for: .milliseconds(100))
        let view = surface.pdfViewForTests
        let wide = view.scaleFactor
        guard case let .pdf(page, point, _) = surface.readingPosition() else { Issue.record("not a PDF position"); return }

        var scales = [wide], widths = [view.frame.width]
        func note() {
            if view.scaleFactor != scales.last { scales.append(view.scaleFactor) }
            if view.frame.width != widths.last { widths.append(view.frame.width) }
        }
        for step in 1...38 {
            window.setContentSize(NSSize(width: 700 - 260 * CGFloat(step) / 38, height: 800))
            surface.view.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(4))
            note()
        }
        #expect(scales.count == 1, "rescaled while the width was moving: \(scales)")
        // PDFKit re-tiles and loses the place whenever its own frame changes, so nothing may touch it meanwhile.
        #expect(widths == [700] && view.frame.origin == .zero, "the page view was resized while the width was moving: \(widths)")
        try await waitUntil { view.scaleFactor != wide }
        note()
        try await Task.sleep(for: .milliseconds(100))
        note()
        #expect(scales.count == 2 && widths == [700, 440], "\(scales) \(widths)")
        #expect(abs(view.scaleFactor - 440.0 / 612) < 0.05)
        guard case let .pdf(after, moved, _) = surface.readingPosition() else { Issue.record("not a PDF position"); return }
        #expect(after == page && abs(moved.y - point.y) < 3, "was page \(page) at y \(point.y), now page \(after) at y \(moved.y)")

        // The find bar takes height from the page. That must not move the reader either.
        window.setContentSize(NSSize(width: 440, height: 770))
        surface.view.layoutSubtreeIfNeeded()
        guard case let .pdf(shorter, held, _) = surface.readingPosition() else { Issue.record("not a PDF position"); return }
        #expect(shorter == page && abs(held.y - point.y) < 3, "after a height change: page \(shorter) at y \(held.y)")
    }

    /// A tab left, a panel toggled, the tab shown again: it must not show at the old width first.
    @MainActor @Test func aViewComingBackAtANewWidthIsFittedAtOnce() async throws {
        let env = try BindIndexTests.Env()
        let (surface, window) = await BindPDFReaderTests.open(BindPDFReaderTests.book(env), env: env)
        surface.refitSettle = .seconds(30)              // a delayed refit would not happen within this test
        try await Task.sleep(for: .milliseconds(50))
        let view = surface.pdfViewForTests
        #expect(abs(view.scaleFactor - 700.0 / 612) < 0.05)
        window.contentViewController = nil
        let other = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 500, height: 800), styleMask: [.borderless], backing: .buffered, defer: true)
        other.contentViewController = surface
        other.setContentSize(NSSize(width: 500, height: 800))
        surface.view.layoutSubtreeIfNeeded()
        #expect(abs(view.scaleFactor - 500.0 / 612) < 0.05, "scale \(view.scaleFactor)")
    }
}

/// PDF group, Part C: you drive, Back and Forward inside a book, go to page, find.
struct BindPDFReaderTests {
    @MainActor static func open(_ url: URL, env: BindIndexTests.Env, sourceID: UUID = UUID(), layOut: Bool = true) async -> (PDFSurface, NSWindow) {
        let surface = PDFSurface(sourceID: sourceID, fileURL: url, store: env.store, indexing: env.service)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 700, height: 800), styleMask: [.borderless], backing: .buffered, defer: true)
        await surface.opened()
        if layOut {
            window.contentViewController = surface
            window.setContentSize(NSSize(width: 700, height: 800))
            surface.view.layoutSubtreeIfNeeded()
        }
        return (surface, window)
    }

    static func book(_ env: BindIndexTests.Env, pages: Int = 12) -> URL {
        let url = env.dir.appendingPathComponent("book-\(UUID().uuidString).pdf")
        BindIndexTests.makePDF(pages: (0..<pages).map { "Page \($0) of a short book with enough words to fill a line." }, at: url)
        return url
    }

    static func page(_ index: Int, of id: UUID = UUID()) -> Anchor {
        Anchor(sourceID: id, selectors: [.pdfPage(index: index, label: nil, quads: [])])
    }

    @MainActor static func pageIndex(_ surface: PDFSurface) -> Int? {
        if case let .pdf(index, _, _) = surface.readingPosition() { return index }
        return nil
    }

    @MainActor @Test func aJumpAskedForBeforeTheReaderMovedIsDropped() async throws {
        let env = try BindIndexTests.Env()
        let url = Self.book(env)
        // Asked for before layout, and the reader touches the view first: it never moves.
        let (early, earlyWindow) = await Self.open(url, env: env, layOut: false)
        early.reveal(Self.page(8), flash: false)
        early.readerTouched()
        earlyWindow.contentViewController = early
        earlyWindow.setContentSize(NSSize(width: 700, height: 800))
        early.view.layoutSubtreeIfNeeded()
        #expect(Self.pageIndex(early) == 0)

        // Asked for after the reader last touched it: applied once the page can show it.
        let (late, lateWindow) = await Self.open(url, env: env, layOut: false)
        late.readerTouched()
        late.reveal(Self.page(8), flash: false)
        lateWindow.contentViewController = late
        lateWindow.setContentSize(NSSize(width: 700, height: 800))
        late.view.layoutSubtreeIfNeeded()
        #expect(Self.pageIndex(late) == 8)

        // The same for a saved position that arrives after the reader started scrolling.
        let (restored, window) = await Self.open(url, env: env, layOut: false)
        restored.restore(.pdf(pageIndex: 5, pointInPage: CGPoint(x: 0, y: 792), scale: nil))
        restored.readerTouched()
        window.contentViewController = restored
        window.setContentSize(NSSize(width: 700, height: 800))
        restored.view.layoutSubtreeIfNeeded()
        #expect(Self.pageIndex(restored) == 0)
    }

    @MainActor @Test func backReturnsThroughEachJumpThenGivesWayToTheTab() async throws {
        let env = try BindIndexTests.Env()
        let (surface, window) = await Self.open(Self.book(env), env: env)
        for target in [3, 7, 10] { surface.reveal(Self.page(target), flash: false) }
        #expect(Self.pageIndex(surface) == 10)
        var seen: [Int?] = []
        while surface.goBack() { seen.append(Self.pageIndex(surface)) }
        #expect(seen == [7, 3, 0])                  // then false: the tab's history takes ⌘[
        #expect(surface.goForward() && Self.pageIndex(surface) == 3)
        // A new jump clears what was ahead.
        surface.reveal(Self.page(9), flash: false)
        #expect(surface.goBack() && Self.pageIndex(surface) == 3)
        #expect(surface.goForward() && Self.pageIndex(surface) == 9)
        #expect(!surface.goForward())
        _ = window
    }

    @MainActor @Test func agentJumpMovesOnlyIfTheReaderHasNotTouchedThePDFSinceSending() async throws {
        let env = try BindIndexTests.Env()
        let url = Self.book(env)
        let layout = LayoutState()
        let source = UUID()
        let tab = layout.openTab(title: "Book", kind: .pdf, fileURL: url, sourceID: source)
        let session = try #require(layout.sessions.session(for: source))
        let surface = try #require(layout.surfaces.surface(for: tab.id, session: session) as? PDFSurface)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 700, height: 800), styleMask: [.borderless], backing: .buffered, defer: true)
        await surface.opened()
        window.contentViewController = surface
        window.setContentSize(NSSize(width: 700, height: 800))
        surface.view.layoutSubtreeIfNeeded()
        defer { layout.closeTab(id: tab.id) }

        // Sent, and the PDF left alone: the view moves.
        let sent = Date()
        #expect(layout.agentJump(toPage: 6, tabID: tab.id, pageCount: 12, sentAt: sent) == .moved(page: 6, pageCount: 12))
        #expect(Self.pageIndex(surface) == 5)
        // The reader scrolls while the agent is answering: nothing moves, and the tool is told where they are.
        surface.readerTouched()
        #expect(layout.agentJump(toPage: 9, tabID: tab.id, pageCount: 12, sentAt: sent) == .offered(readerPage: 6))
        #expect(Self.pageIndex(surface) == 5)
        // A new message after that touch: the next jump moves again.
        #expect(layout.agentJump(toPage: 9, tabID: tab.id, pageCount: 12, sentAt: Date().addingTimeInterval(1)) == .moved(page: 9, pageCount: 12))

        // The step row offers the button only for a jump that did not move.
        let input = ToolInput(jsonObject: ["action": "jump_to_page", "page": 9])
        var record = ToolUseRecord(streamingId: "t", name: "navigate_workspace", input: input)
        record.result = "The reader is looking at page 6; \(NavigateWorkspaceTool.offerMarker) page 9. The view was not moved."
        #expect(ToolActivity.pageOffer(record)?.page == 9)
        record.result = "Jumped \"Book\" to page 9 of 12."
        #expect(ToolActivity.pageOffer(record) == nil)
    }

    @Test func goToPageTakesAPrintedLabelFirstThenAPosition() {
        // Front matter in roman numerals, then the body from 1: printed page 1 is the fifth page.
        let labels = PageLabels(["Cover", "i", "ii", "xii", "1", "2", "3", nil, "5", "5"])
        #expect(labels.pageIndex(for: "xii") == 3)
        #expect(labels.pageIndex(for: " XII ") == 3)
        #expect(labels.pageIndex(for: "1") == 4)                // the label, not the first page
        #expect(labels.pageIndex(for: "cover") == 0)
        #expect(labels.pageIndex(for: "8") == 7)                // no such label: the eighth page
        #expect(labels.pageIndex(for: "5") == 4)                // "5" is printed on two pages, so it is a position
        #expect(labels.pageIndex(for: "45") == nil && labels.pageIndex(for: "0") == nil && labels.pageIndex(for: "") == nil)
        #expect(labels.display(3) == "xii" && labels.display(7) == "8" && labels.display(8) == "9")
        #expect(labels.rangeDescription == "of 10 (Cover to 10)")
        #expect(PageLabels(["1", "2", "3"]).rangeDescription == "of 3")
        #expect(PageLabels([]).pageIndex(for: "45") == nil)
        // A book with no labels at all goes by position.
        #expect(PageLabels(Array(repeating: nil, count: 60)).pageIndex(for: "45") == 44)
    }

    @MainActor @Test func goToPageRecordsBack() async throws {
        let env = try BindIndexTests.Env()
        let (surface, window) = await Self.open(Self.book(env), env: env)
        #expect(surface.labels.pageCount == 12)
        #expect(surface.goToPage("9") && Self.pageIndex(surface) == 8)
        #expect(!surface.goToPage("400"))
        #expect(surface.goBack() && Self.pageIndex(surface) == 0)
        _ = window
    }

    @MainActor @Test func findReadsRecognizedTextAndStepsThroughMatchesInPageOrder() async throws {
        let env = try BindIndexTests.Env()
        // The layer garbles "lantern" one letter to a word; only the recognized text has it.
        let record = try await BindPDFTextTests.add(env, "book.pdf") { url in
            BindPDFTextTests.makeImagePDF(pages: [(["A plain opening page"], nil), (BindPDFTextTests.visible, BindPDFTextTests.garbled), (BindPDFTextTests.visible, nil)], at: url)
        }
        let service = BindPDFTextTests.service(env, brokenText: true)
        await service.enqueue(record.id, .open)
        await service.waitUntilIdle()
        let hits = try await env.search.find("lantern", in: record.id)
        #expect(hits.map(\.page) == [1, 2])
        let text = try #require(try await env.database.pageTexts(sourceID: record.id, pages: [1])[1]?.text)
        #expect((text as NSString).substring(with: hits[0].range).lowercased() == "lantern")
        // Stems and prefixes match as search matches; a word that is not there finds nothing.
        #expect(try await env.search.find("lanterns", in: record.id).count == 2)
        #expect(try await env.search.find("count", in: record.id).count == 2)
        #expect(try await env.search.find("zeppelin", in: record.id).isEmpty)

        let url = try #require(env.urls.withLock { $0[record.id] })
        let surface = PDFSurface(sourceID: record.id, fileURL: url, store: env.store, indexing: service)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 700, height: 800), styleMask: [.borderless], backing: .buffered, defer: true)
        await surface.opened()
        window.contentViewController = surface
        window.setContentSize(NSSize(width: 700, height: 800))
        surface.view.layoutSubtreeIfNeeded()
        surface.showFind()
        surface.runFind("lantern", pause: .zero)
        await surface.findFinished()
        #expect(surface.findHits.count == 2 && surface.findIndex == 0)
        #expect(Self.pageIndex(surface) == 1)
        surface.findStep(forward: true)
        #expect(surface.findIndex == 1)
        surface.findStep(forward: true)
        #expect(surface.findIndex == 0)                 // wraps
        surface.findStep(forward: false)
        #expect(surface.findIndex == 1)
        surface.closeFind()
        #expect(!surface.isFinding && surface.findHits.isEmpty)
        #expect(surface.goBack() && Self.pageIndex(surface) == 0)      // one Back for the whole find
    }

    @Test func findFallsBackToTheTextLayerBeforeIndexing() async throws {
        let env = try BindIndexTests.Env()
        let url = Self.book(env, pages: 4)
        let hits = await PDFFinder.hits("short book", sourceID: UUID(), url: url, search: env.search)
        #expect(hits.map(\.page) == [0, 1, 2, 3])
    }

    @MainActor @Test func pdfKeysAreScopedAndFreeOfClashes() {
        let scoped: [BindAction] = [.zoomIn, .zoomOut, .zoomToFit, .goToPage, .findInDocument, .findNext, .findPrevious]
        #expect(scoped.allSatisfy { $0.scope == .pdf && $0.category == "Document" })
        let defaults = BindAction.defaultBindings
        for action in scoped {
            let clash = defaults.first { $0.key != action && $0.value == defaults[action] && $0.key.scopeOverlaps(action) }
            #expect(clash == nil, "\(action.rawValue) shares a key with \(clash?.key.rawValue ?? "")")
        }
    }
}
