import AppKit
import CoreImage
import PDFKit
import Testing
@testable import Bind

@MainActor
struct PDFDarkPagesTests {
    /// What a colour becomes through the filters, in Core Image's default (linear) working space, which is what a
    /// view's content filters use.
    private func recoloured(_ hex: Int) throws -> [Int] {
        let srgb = try #require(CGColorSpace(name: CGColorSpace.sRGB))
        let color = try #require(CIColor(red: CGFloat(hex >> 16 & 255) / 255, green: CGFloat(hex >> 8 & 255) / 255,
                                         blue: CGFloat(hex & 255) / 255, colorSpace: srgb))
        var image = CIImage(color: color).cropped(to: CGRect(x: 0, y: 0, width: 2, height: 2))
        for filter in PDFDarkPages.filters() {
            filter.setValue(image, forKey: kCIInputImageKey)
            image = try #require(filter.outputImage)
        }
        var pixel = [UInt8](repeating: 0, count: 4)
        CIContext().render(image, toBitmap: &pixel, rowBytes: 4, bounds: CGRect(x: 0, y: 0, width: 1, height: 1), format: .RGBA8, colorSpace: srgb)
        return pixel.prefix(3).map(Int.init)
    }

    /// The pairs read from Skim's own dark and light screenshots of one page.
    @Test(arguments: [(0xFFFFFF, 0x282828), (0x000000, 0xFFFFFF), (0xE45300, 0xFFAD7A), (0xFEE7DA, 0x67442B)])
    func coloursMatchSkim(light: Int, dark: Int) throws {
        let got = try recoloured(light)
        let want = [dark >> 16 & 255, dark >> 8 & 255, dark & 255]
        #expect(zip(got, want).allSatisfy { abs($0 - $1) <= 2 }, "\(got) is not \(want)")
    }

    @Test func theGutterIsALittleLighterThanThePaper() throws {
        let gutter = try #require(PDFDarkPages.gutter.usingColorSpace(.sRGB))
        let level = Int((gutter.redComponent * 255).rounded())
        let shown = try recoloured(level << 16 | level << 8 | level)
        #expect((0x32...0x40).contains(shown[0]), "gutter shows as \(shown)")
        let beside = try #require(PDFDarkPages.shownGutter.usingColorSpace(.sRGB))
        #expect(abs(Int((beside.redComponent * 255).rounded()) - shown[0]) <= 1, "gutter shows as \(shown)")
    }

    @Test func pagesFollowTheAppearanceAndTheSetting() async throws {
        let suiteName = "PDFDarkPagesTests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let env = try BindIndexTests.Env()
        let (surface, window) = await BindPDFReaderTests.open(BindPDFReaderTests.book(env, pages: 2), env: env)
        surface.pageColorDefaults = defaults
        let pdfView = surface.pdfViewForTests

        window.appearance = NSAppearance(named: .aqua)
        #expect(!surface.darkPages)
        #expect(pdfView.contentFilters.isEmpty)

        window.appearance = NSAppearance(named: .darkAqua)
        #expect(surface.darkPages)
        #expect(pdfView.contentFilters.count == 3)
        #expect(pdfView.appearance?.name == .aqua)
        #expect(!pdfView.pageShadowsEnabled)

        defaults.set(false, forKey: PDFDarkPages.key)
        try await waitUntil { !surface.darkPages }
        #expect(pdfView.contentFilters.isEmpty)
        #expect(pdfView.appearance == nil)
        #expect(pdfView.pageShadowsEnabled)

        defaults.set(true, forKey: PDFDarkPages.key)
        try await waitUntil { surface.darkPages }
        window.appearance = NSAppearance(named: .aqua)
        #expect(!surface.darkPages)
        #expect(pdfView.contentFilters.isEmpty)
    }
}
