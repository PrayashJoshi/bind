import AppKit
import CoreImage

/// Dark PDF pages. PDFKit draws everything as light paper (pages, selection, find hits, marks) and the finished view
/// is recoloured on the GPU, so nothing in the reader needs a dark variant. The document is never changed.
///
/// The colours are Skim's, a luminance inversion that keeps hue (constants from its `NSGraphics_SKExtensions.m`):
/// white paper comes out #282828, black ink white, and an orange stays orange. A view's content filters work on
/// linear light, hence a gamma step on each side of the matrix. The same inversion without them (`CIColorInvert`
/// and a half-turn `CIHueAdjust`) washes colours out.
///
/// MVP: pictures are recoloured with the page, photos included. One filter over the view can't tell a photo from a
/// figure saved as a picture.
@MainActor
enum PDFDarkPages {
    /// The reader's setting. On unless turned off; it only acts in a dark appearance.
    nonisolated static let key = "bind.pdf.darkPages"

    static func isEnabled(in defaults: UserDefaults = .standard) -> Bool { defaults.object(forKey: key) as? Bool ?? true }

    /// The area around the pages, as drawn. It comes out #393939, a step lighter than the paper.
    static let gutter = NSColor(srgbRed: 0.965, green: 0.965, blue: 0.965, alpha: 1)
    /// What `gutter` looks like through the filters, for drawing beside the page view, where no filter reaches.
    static let shownGutter = NSColor(srgbRed: 57 / 255, green: 57 / 255, blue: 57 / 255, alpha: 1)

    static func filters() -> [CIFilter] {
        // In the gamma space between the two adjustments: white maps to `paper`, black to 1.
        let paper: CGFloat = 0.09, scale = 2 - paper
        let (r, g, b) = (0.2126 * scale, 0.7152 * scale, 0.0722 * scale)        // Rec. 709 luminance
        return [
            CIFilter(name: "CIGammaAdjust", parameters: ["inputPower": 0.625]),
            CIFilter(name: "CIColorMatrix", parameters: [
                "inputRVector": CIVector(x: 1 - r, y: -g, z: -b, w: 0),
                "inputGVector": CIVector(x: -r, y: 1 - g, z: -b, w: 0),
                "inputBVector": CIVector(x: -r, y: -g, z: 1 - b, w: 0),
                "inputBiasVector": CIVector(x: 1, y: 1, z: 1, w: 0)
            ]),
            CIFilter(name: "CIGammaAdjust", parameters: ["inputPower": 1.6])
        ].compactMap { $0 }
    }
}
