import AppKit
import Foundation
import Testing
@testable import MarkdownEngine

@Suite("Wiki link label and missing links (Bind fork)")
struct WikiLinkLabelTests {
    private var fontName: String { NSFont.systemFont(ofSize: 14).fontName }

    @Test("[[Note|see this]] has three markers and a label range")
    func labelMarkers() {
        let spans = InlineParser.parse("[[Note|see this]]")
        guard case .wikiLink(_, let name, let label, let markers)? = spans.first else {
            Issue.record("not a wiki link"); return
        }
        #expect(name == NSRange(location: 2, length: 4))
        #expect(label == NSRange(location: 7, length: 8))
        #expect(markers.count == 3)
    }

    @MainActor
    @Test(".link covers the label and carries the target name")
    func linkCoversLabel() {
        _ = NSApplication.shared
        let attrs = MarkdownASTStyler.styleAttributes(
            text: "[[Note|see this]]", fontName: fontName, fontSize: 14, caretLocation: -1)
        let linked = attrs.filter { $0.attributes[.link] != nil }
        #expect(linked.count == 1)
        #expect(linked.first?.range == NSRange(location: 7, length: 8))
        #expect(linked.first?.attributes[.link] as? String == "Note")
    }

    @MainActor
    @Test("A link the resolver can't find is still clickable, and muted")
    func missingLinkStaysClickable() {
        _ = NSApplication.shared
        // Default config has no resolver, so every link is "missing".
        let attrs = MarkdownASTStyler.styleAttributes(
            text: "[[Nowhere]]", fontName: fontName, fontSize: 14, caretLocation: -1)
        let hit = attrs.first { $0.attributes[.link] != nil }
        #expect(hit?.attributes[.link] as? String == "Nowhere")
        #expect(hit?.attributes[.foregroundColor] as? NSColor == MarkdownEditorTheme.default.disabledText)
        #expect(hit?.attributes[.underlineStyle] == nil)
    }

    private struct EveryLinkExists: WikiLinkResolver {
        func resolve(displayName: String, range: NSRange) -> WikiLinkResolution? { WikiLinkResolution(id: displayName, exists: true) }
    }

    @MainActor
    @Test("The styler gives a live link its colour and underline, since AppKit no longer does")
    func liveLinksKeepTheirLook() {
        _ = NSApplication.shared
        var config = MarkdownEditorConfiguration.default
        config.services.wikiLinks = EveryLinkExists()
        for text in ["[[Note]]", "[Title](https://example.com)", "see https://example.com now", "about:: [Title](https://example.com)"] {
            let attrs = MarkdownASTStyler.styleAttributes(text: text, fontName: fontName, fontSize: 14, caretLocation: -1, configuration: config)
            let hit = attrs.first { $0.attributes[.link] != nil }
            #expect(hit?.attributes[.foregroundColor] as? NSColor == MarkdownEditorTheme.default.link, "\(text)")
            #expect(hit?.attributes[.underlineStyle] as? Int == NSUnderlineStyle.single.rawValue, "\(text)")
        }
    }

    private func shrunk(_ text: String) -> [NSRange] {
        MarkdownASTStyler.styleAttributes(text: text, fontName: fontName, fontSize: 14, caretLocation: -1)
            .filter { $0.attributes[.kern] != nil }
            .map(\.range)
    }

    @MainActor
    @Test("A URL pasted over words links them, and anything else pastes as it is")
    func pastedURLOverWords() {
        func link(_ title: String, _ url: String) -> String? { NativeTextView.markdownLink(title: title, url: url) }
        #expect(link("these words", " https://example.com/a\n") == "[these words](https://example.com/a)")
        #expect(link("wiki", "https://example.com/Foo_(bar)") == "[wiki](https://example.com/Foo_%28bar%29)")
        #expect(link("words", "not a url") == nil)
        #expect(link("words", "file:///etc/hosts") == nil)
        #expect(link("words", "javascript:alert(1)") == nil)
        #expect(link("two\nlines", "https://example.com") == nil)
        #expect(link("[[Note]]", "https://example.com") == nil)
        #expect(link("https://old.example.com", "https://example.com") == nil)
    }

    private func token(_ kind: MarkdownTokenKind, _ location: Int, _ length: Int) -> MarkdownToken {
        let range = NSRange(location: location, length: length)
        return MarkdownToken(kind: kind, range: range, contentRange: range, markerRanges: [])
    }

    @Test("Tab leaves a link or code span, and an empty title falls back to the URL")
    func tabLeavesInlineTokens() {
        typealias C = NativeTextViewCoordinator
        let wiki = "a [[Note]] b" as NSString
        #expect(C.tabOut(at: 6, tokens: [token(.wikiLink, 2, 8)], text: wiki) == .caret(10))
        #expect(C.tabOut(at: 2, tokens: [token(.wikiLink, 2, 8)], text: wiki) == nil)    // outside it
        #expect(C.tabOut(at: 10, tokens: [token(.wikiLink, 2, 8)], text: wiki) == nil)
        #expect(C.tabOut(at: 3, tokens: [token(.inlineCode, 2, 8)], text: wiki) == .caret(10))
        #expect(C.tabOut(at: 3, tokens: [token(.heading, 0, 12)], text: wiki) == nil)
        let empty = "see [](https://a.io) now" as NSString
        #expect(C.tabOut(at: 5, tokens: [], text: empty) == .replace(NSRange(location: 4, length: 16), with: "https://a.io"))
        let typing = "[[New ]]" as NSString
        #expect(C.tabOut(at: 6, tokens: [], text: typing) == .caret(8))
    }

    @Test("Command-Return lands on a blank line below the block, adding one if needed")
    func commandReturnLeavesBlocks() {
        typealias C = NativeTextViewCoordinator
        func exit(_ text: String, _ caret: Int, _ tokens: [MarkdownToken]) -> [Int?]? {
            C.blockExit(at: caret, tokens: tokens, text: text as NSString).map { [$0.insertLineAt, $0.caret] }
        }
        let fence = "```\ncode\n```"                                    // 12 long, ending the file
        #expect(exit(fence, 5, [token(.codeBlock, 0, 12)]) == [12, 13])
        #expect(exit(fence + "\n", 5, [token(.codeBlock, 0, 13)]) == [nil, 13])
        #expect(exit(fence + "\n\nnext", 5, [token(.codeBlock, 0, 13)]) == [nil, 13])
        #expect(exit(fence + "\nnext", 5, [token(.codeBlock, 0, 13)]) == [13, 13])
        let quote = "> a\n> b\ntext"
        #expect(exit(quote, 1, [token(.blockquote, 0, 3), token(.blockquote, 4, 3)]) == [8, 8])
        #expect(exit("plain", 2, []) == nil)
    }

    @Test("A URL with no title waits for one")
    func urlAwaitingTitle() {
        #expect(NativeTextView.markdownLink(title: "", url: "https://example.com") == "[](https://example.com)")
    }

    @Test("A space just inside the brackets isn't a link, but the picker stays while a name is typed")
    func typingAcrossASpace() {
        func typed(_ text: String, caret: Int) -> MarkdownToken? {
            NativeTextViewCoordinator.wikiLinkBeingTyped(at: caret, codeTokens: [], text: text as NSString)
        }
        let token = typed("see [[New ]]", caret: 10)
        #expect(token?.range == NSRange(location: 4, length: 8))
        #expect(token?.contentRange == NSRange(location: 6, length: 4))
        #expect(typed("[[ New ]]", caret: 7) == nil)          // a space after `[[` is prose
        #expect(typed("[[a]] b ]]", caret: 8) == nil)         // that `[[` already closed
        #expect(typed("[[a\nb ]]", caret: 6) == nil)          // never across lines
        #expect(typed("word ]]", caret: 5) == nil)
    }

    @Test("Brackets stay visible away from the caret, so a plain link keeps its width")
    func bracketsStayVisible() {
        _ = NSApplication.shared
        #expect(shrunk("[[Note]]").isEmpty)
        #expect(shrunk("[[Note#Heading]]").isEmpty)
        #expect(shrunk("[[Paper.pdf#page=3]]").isEmpty)
    }

    @MainActor
    @Test("The label form hides only Name|")
    func labelHidesTargetOnly() {
        _ = NSApplication.shared
        #expect(shrunk("[[Note|see this]]") == [NSRange(location: 2, length: 5)])
    }

    @MainActor
    @Test("Standard links still hide their markers")
    func otherSyntaxUnchanged() {
        _ = NSApplication.shared
        #expect(!shrunk("[text](https://example.com)").isEmpty)
    }
}
