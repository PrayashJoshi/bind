import AppKit
import CoreText
import PDFKit
import Testing
import os
@testable import Bind

/// 4.7: a crop on a PDF page is a mark whose quote is the text inside it (the page's own text, or Vision's reading of
/// the picture), searchable, with its PNG in the media folder; the PDF is never written.
@MainActor
struct MarkCropTests {
    typealias Env = BindIndexTests.Env

    /// One page whose only content is a picture of `words`: no text layer, so only OCR can read it.
    static func makeFigurePDF(_ words: String, at url: URL) {
        let size = CGSize(width: 600, height: 120)
        let bitmap = CGContext(data: nil, width: Int(size.width), height: Int(size.height), bitsPerComponent: 8, bytesPerRow: 0,
                               space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        bitmap.setFillColor(CGColor(gray: 1, alpha: 1))
        bitmap.fill(CGRect(origin: .zero, size: size))
        let font = CTFontCreateWithName("Helvetica-Bold" as CFString, 56, nil)
        bitmap.textPosition = CGPoint(x: 20, y: 35)
        CTLineDraw(CTLineCreateWithAttributedString(NSAttributedString(string: words, attributes: [.font: font])), bitmap)
        let image = bitmap.makeImage()!
        var box = CGRect(x: 0, y: 0, width: 612, height: 792)
        let ctx = CGContext(url as CFURL, mediaBox: &box, nil)!
        ctx.beginPDFPage(nil)
        ctx.draw(image, in: CGRect(x: 6, y: 500, width: 600, height: 120))
        ctx.endPDFPage()
        ctx.closePDF()
    }

    /// Opens the book, crops `rect` on page 0 with `intent`, and waits for the picture and its words.
    static func crop(_ env: Env, _ record: SourceRecord, _ rect: CGRect, media: URL) async throws -> (MarkRecord, PDFSurface, MarkBook) {
        let (surface, book, _) = try await MarkPDFTests.open(env, record)
        surface.mediaDirectory = media
        var offered: SelectionSnapshot?
        surface.onCrop = { offered = $0 }
        surface.offerCrop(rect, onPage: 0)
        let snapshot = try #require(offered)
        let mark = book.add(intent: .note, snapshot: snapshot)
        let task = try #require(surface.cropTasks[mark.id])
        await task.value
        try await waitUntil { try await env.store.marks(ids: [mark.id]).first.map { !$0.quote.isEmpty } == true }
        let saved = try #require(try await env.store.marks(ids: [mark.id]).first)
        return (saved, surface, book)
    }

    @Test func aCropOverTextTakesTheWordsInsideItAndItsPicture() async throws {
        let env = try Env()
        let media = env.dir.appendingPathComponent("media")
        let record = try await BindPDFTextTests.add(env, "book.pdf") {
            BindIndexTests.makePDF(pages: ["The lantern room holds the amber signal.\nA second line well below it."], at: $0)
        }
        let url = try #require(env.urls.withLock { $0[record.id] })
        await env.index(record.id)
        let before = try MarkPDFTests.sha(url)
        let rect = CGRect(x: 30, y: 734, width: 400, height: 18)          // the first line only
        let (mark, surface, book) = try await Self.crop(env, record, rect, media: media)

        #expect(mark.quote.contains("lantern room") && !mark.quote.contains("second line"), "\(mark.quote)")
        let asset = try #require(mark.cropAssetID)
        let png = try #require(NSImage(contentsOf: CropImage.url(asset, in: media))?.representations.first)
        #expect(png.pixelsWide == 800 && png.pixelsHigh == 36, "2× the region")
        #expect(try await env.store.searchMarks("amber").map(\.id) == [mark.id])
        #expect(surface.shapes(onPage: 0).first?.crop == true)
        #expect(try MarkPDFTests.sha(url) == before, "the PDF is never written")

        CropImage.remove([asset], in: media)
        #expect(!FileManager.default.fileExists(atPath: CropImage.url(asset, in: media).path))
        book.stop()
        await surface.prepareForClose()
    }

    @Test func aCropOverAFigureIsReadByOCR() async throws {
        let env = try Env()
        let media = env.dir.appendingPathComponent("media")
        let record = try await BindPDFTextTests.add(env, "figure.pdf") { Self.makeFigurePDF("CALL TREE", at: $0) }
        await env.index(record.id)
        let (mark, surface, book) = try await Self.crop(env, record, CGRect(x: 0, y: 490, width: 612, height: 140), media: media)
        #expect(mark.quote.uppercased().contains("CALL TREE"), "\(mark.quote)")
        #expect(try await env.store.searchMarks("tree").map(\.id) == [mark.id])
        book.stop()
        await surface.prepareForClose()

        // Reopened, the crop stays on its page: it's a region, not words to find again.
        let (again, book2, _) = try await MarkPDFTests.open(env, record)
        #expect(again.shapes(onPage: 0).first?.crop == true)
        #expect(book2.mark(mark.id)?.status == .active)
        book2.stop()
        await again.prepareForClose()
    }
}
