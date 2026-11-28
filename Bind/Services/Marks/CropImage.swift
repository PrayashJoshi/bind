import CoreGraphics
import Foundation
import ImageIO
import PDFKit
import UniformTypeIdentifiers

/// A crop mark's picture and words: the region rendered at 2× to `media/<assetID>.png`, and the text inside it, from
/// the page's text layer when that passes the quality check, else Vision OCR of the picture. Off main, from a fresh
/// `PDFDocument` (never the displayed one); the file is never written.
///
/// MVP: PDF pages only (crops over images in notes come later); page rotation is not applied to the picture.
nonisolated enum CropImage {
    static func url(_ assetID: UUID, in directory: URL) -> URL { directory.appendingPathComponent("\(assetID.uuidString).png") }

    /// Writes the PNG and returns the crop's text (empty when there is none to read).
    static func make(pdf: URL, pageIndex: Int, rect: CGRect, assetID: UUID, directory: URL) async -> String? {
        dispatchPrecondition(condition: .notOnQueue(.main))
        guard let page = PDFDocument(url: pdf)?.page(at: pageIndex), let image = render(page, rect: rect) else { return nil }
        let target = url(assetID, in: directory)
        if let data = png(image) {
            try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try? data.write(to: target, options: .atomic)
        }
        let layer = (page.selection(for: rect)?.string ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if !layer.isEmpty, !PageTextQuality.check(page.string ?? "").failing { return layer }
        return (try? await OCRService().text(in: image)) ?? layer
    }

    /// The rect of the page at 2× on white.
    static func render(_ page: PDFPage, rect: CGRect, scale: CGFloat = 2) -> CGImage? {
        guard let ref = page.pageRef, rect.width >= 1, rect.height >= 1 else { return nil }
        let width = Int(ceil(rect.width * scale)), height = Int(ceil(rect.height * scale))
        guard let ctx = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        ctx.setFillColor(CGColor(gray: 1, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        ctx.scaleBy(x: scale, y: scale)
        ctx.translateBy(x: -rect.minX, y: -rect.minY)
        ctx.drawPDFPage(ref)
        return ctx.makeImage()
    }

    private static func png(_ image: CGImage) -> Data? {
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, image, nil)
        return CGImageDestinationFinalize(destination) ? data as Data : nil
    }

    /// Deletes the pictures of crops whose source is gone for good.
    static func remove(_ assetIDs: [UUID], in directory: URL) {
        for id in assetIDs { try? FileManager.default.removeItem(at: url(id, in: directory)) }
    }
}
