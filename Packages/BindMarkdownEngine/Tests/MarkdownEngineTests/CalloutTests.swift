import AppKit
import Foundation
import Testing
@testable import MarkdownEngine

@MainActor
@Suite("Callouts (Bind fork)")
struct CalloutTests {
    private func kinds(_ text: String) -> [(NSRange, String)] {
        _ = NSApplication.shared
        let attrs = MarkdownASTStyler.styleAttributes(
            text: text, fontName: NSFont.systemFont(ofSize: 14).fontName, fontSize: 14, caretLocation: -1)
        return attrs.compactMap { r, a in (a[.calloutKind] as? String).map { (r, $0) } }
    }

    @Test("> [!NOTE] marks both lines")
    func note() {
        let k = kinds("> [!NOTE]\n> text")
        #expect(k.count == 2)
        #expect(k.allSatisfy { $0.1 == "note" })
    }

    @Test("Unknown kinds and plain quotes set nothing")
    func plain() {
        #expect(kinds("> [!unknown]\n> text").isEmpty)
        #expect(kinds("> plain").isEmpty)
    }

    /// The last foreground colour written at `location` wins; the inline pass must not recolour the title.
    private func finalColor(_ text: String, at location: Int) -> NSColor? {
        _ = NSApplication.shared
        let attrs = MarkdownASTStyler.styleAttributes(
            text: text, fontName: NSFont.systemFont(ofSize: 14).fontName, fontSize: 14, caretLocation: -1)
        return attrs.last { NSLocationInRange(location, $0.0) && $0.1[.foregroundColor] != nil }?.1[.foregroundColor] as? NSColor
    }

    @Test("The title keeps the kind's colour after the inline pass")
    func titleColour() {
        let text = "> [!IMPORTANT]\n> **x** body"
        let at = (text as NSString).range(of: "IMPORTANT").location
        #expect(finalColor(text, at: at) == NSColor.systemPurple)
    }

    @Test("H1 and H2 carry a rule; H3 doesn't")
    func headingRule() {
        _ = NSApplication.shared
        func ruled(_ text: String) -> Bool {
            MarkdownASTStyler.styleAttributes(text: text, fontName: NSFont.systemFont(ofSize: 14).fontName, fontSize: 14, caretLocation: -1)
                .contains { $0.1[.headingRule] as? Bool == true }
        }
        #expect(ruled("# One\n"))
        #expect(ruled("## Two\n"))
        #expect(!ruled("### Three\n"))
    }
}
