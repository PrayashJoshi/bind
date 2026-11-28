import CoreGraphics
import Foundation
import PDFKit
import Vision

/// Vision OCR for pages whose text layer is missing or broken. One page at a time, rendered from a fresh
/// `PDFDocument`, never the displayed one.
nonisolated struct OCRService: Sendable {
    static let maxPixels: CGFloat = 4_000
    /// Vision blocks its thread and waits on work it hands elsewhere. On Swift's cooperative pool a few
    /// requests at once stall each other for good, so every request in the process runs here, one at a time.
    private static let queue = DispatchQueue(label: "com.bind.ocr", qos: .utility)

    /// The page's text, one recognized line per text line, with each line's rect in page space.
    func recognize(url: URL, pageIndex: Int, qos: DispatchQoS = .utility) async throws -> OCRPage {
        try await withCheckedThrowingContinuation { continuation in
            Self.queue.async(qos: qos) { continuation.resume(with: Result { try Self.perform(url: url, pageIndex: pageIndex) }) }
        }
    }

    /// The text Vision reads in an image, a line at a time, top to bottom. On the same queue as pages.
    func text(in image: CGImage) async throws -> String {
        try await withCheckedThrowingContinuation { continuation in
            Self.queue.async(qos: .utility) {
                continuation.resume(with: Result {
                    let request = VNRecognizeTextRequest()
                    request.recognitionLevel = .accurate
                    request.usesLanguageCorrection = true
                    try VNImageRequestHandler(cgImage: image).perform([request])
                    return (request.results ?? []).compactMap { $0.topCandidates(1).first?.string }.joined(separator: "\n")
                })
            }
        }
    }

    private static func perform(url: URL, pageIndex: Int) throws -> OCRPage {
        guard let (image, toPage) = render(url: url, pageIndex: pageIndex) else { return OCRPage(text: "", lines: []) }
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = true
        try VNImageRequestHandler(cgImage: image).perform([request])
        let size = CGSize(width: image.width, height: image.height)
        var text = "", lines: [OCRLine] = []
        for observation in request.results ?? [] {
            guard let string = observation.topCandidates(1).first?.string, !string.isEmpty else { continue }
            if !text.isEmpty { text += "\n" }
            // Vision's box is normalized to the image with the origin bottom-left, like the bitmap context.
            let box = observation.boundingBox
            let inImage = CGRect(x: box.minX * size.width, y: box.minY * size.height, width: box.width * size.width, height: box.height * size.height)
            lines.append(OCRLine(location: text.utf16.count, length: string.utf16.count, rect: inImage.applying(toPage)))
            text += string
        }
        return OCRPage(text: text, lines: lines)
    }

    /// 2× scale, capped at 4,000 px on the long side, with the transform from image pixels back to page space.
    static func render(url: URL, pageIndex: Int) -> (image: CGImage, toPage: CGAffineTransform)? {
        guard let page = PDFDocument(url: url)?.page(at: pageIndex), let ref = page.pageRef else { return nil }
        let box = ref.getBoxRect(.cropBox)
        guard box.width > 0, box.height > 0 else { return nil }
        let scale = min(2, maxPixels / max(box.width, box.height))
        let size = CGSize(width: ceil(box.width * scale), height: ceil(box.height * scale))
        guard let ctx = CGContext(data: nil, width: Int(size.width), height: Int(size.height), bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return nil }
        ctx.setFillColor(gray: 1, alpha: 1)
        ctx.fill(CGRect(origin: .zero, size: size))
        let toImage = ref.getDrawingTransform(.cropBox, rect: CGRect(origin: .zero, size: size), rotate: 0, preserveAspectRatio: true)
        ctx.concatenate(toImage)
        ctx.drawPDFPage(ref)
        return ctx.makeImage().map { ($0, toImage.inverted()) }
    }
}
