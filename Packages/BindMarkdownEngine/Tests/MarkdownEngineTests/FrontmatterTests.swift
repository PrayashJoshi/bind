import AppKit
import Foundation
import Testing
@testable import MarkdownEngine

@Suite("Frontmatter (Bind fork)")
struct FrontmatterTests {
    private func kinds(_ text: String) -> [BlockKind] { BlockParser.parse(text).map(\.kind) }

    @Test("A leading --- block is frontmatter, followed by the body")
    func basic() {
        #expect(kinds("---\ntitle: x\n---\nBody") == [.frontmatter, .paragraph])
        #expect(BlockParser.parse("---\ntitle: x\n---\nBody")[0].range == NSRange(location: 0, length: 17))
    }

    @Test("... closes it too")
    func dotsClose() {
        #expect(kinds("---\na: 1\n...\nBody") == [.frontmatter, .paragraph])
    }

    @Test("--- elsewhere stays a thematic break")
    func notAtStart() {
        #expect(!kinds("intro\n\n---\ntitle: x\n---\n").contains(.frontmatter))
        #expect(!kinds("\n---\ntitle: x\n---").contains(.frontmatter))
    }

    @Test("An unclosed block is not frontmatter")
    func unclosed() {
        #expect(!kinds("---\ntitle: x\nBody").contains(.frontmatter))
    }

    @Test("The token has two fence markers and content between them")
    func token() {
        let text = "---\ntitle: x\n---\nBody"
        let t = MarkdownTokenizer.parseTokensViaAST(in: text).first { $0.kind == .frontmatter }
        #expect(t?.range == NSRange(location: 0, length: 17))
        #expect(t?.markerRanges == [NSRange(location: 0, length: 3), NSRange(location: 13, length: 3)])
        #expect(t?.contentRange == NSRange(location: 4, length: 9))
    }

    @Test("The memoized incremental parse always equals a full parse around frontmatter")
    func incrementalEquivalence() {
        let body = (0..<12).map { "paragraph \($0)\n" }.joined(separator: "\n")
        let edits: [(String, String)] = [
            ("---\ntitle: x\n\n" + body, "---\ntitle: x\n\n" + body + "---\n"),      // closer typed far away
            ("---\ntitle: x\n---\n" + body, "---\ntitle: x\n--\n" + body),          // closer broken
            ("---\ntitle: x\n---\n" + body, "---\ntitle: xy\n---\n" + body),         // edit inside
            ("# hi\n\n" + body, "---\n# hi\n\n" + body + "---\n"),                   // fence typed at start
            ("---\n\n" + body, "---\n\n" + body + "\n---\nmore"),                    // unclosed, later closer
            ("---\ntitle: x\n---\n" + body, "---\ntitle: x\n---\n" + body + "tail"), // edit after
        ]
        for (old, new) in edits {
            _ = BlockParser.parse(old)
            #expect(BlockParser.parse(new) == BlockParser.computeBlocks(new), "\(new.prefix(30))")
        }
    }

    @MainActor
    @Test("Inactive frontmatter collapses to an image; active shows source")
    func styling() {
        _ = NSApplication.shared
        let text = "---\ntitle: x\ntags: a\n---\nBody"
        let name = NSFont.systemFont(ofSize: 14).fontName
        func attrs(caret: Int) -> [StyledRange] {
            let tokens = MarkdownTokenizer.parseTokensViaAST(in: text)
            let active = MarkdownDetection.computeActiveTokenIndices(
                selectionRange: NSRange(location: caret, length: 0), tokens: tokens, in: text as NSString)
            return MarkdownStyler.styleAttributes(
                text: text, fontName: name, fontSize: 14, caretLocation: caret, activeTokenIndices: active)
        }
        let inactive = attrs(caret: text.utf16.count)
        #expect(inactive.contains { $0.attributes[.latexImage] != nil })
        let active = attrs(caret: 6)
        #expect(!active.contains { $0.attributes[.latexImage] != nil })
    }
}
