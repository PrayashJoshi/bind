import Foundation
import Testing
@testable import MarkdownEngine

@Suite("Ranged selection reveal (Bind fork)")
struct RangedSelectionRevealTests {
    private let text = "**bold** and $x^2$ end\n\n| a | b |\n|---|---|\n| 1 | 2 |\n"

    private func active(_ sel: NSRange) -> [MarkdownToken] {
        let ns = text as NSString
        let tokens = MarkdownTokenizer.parseTokensViaAST(in: text)
        let idx = MarkdownDetection.computeActiveTokenIndices(selectionRange: sel, tokens: tokens, in: ns)
        return idx.sorted().map { tokens[$0] }
    }

    @Test("Select-all reveals nothing")
    func selectAll() {
        #expect(active(NSRange(location: 0, length: (text as NSString).length)).isEmpty)
    }

    @Test("A selection inside a formula reveals the formula")
    func insideFormula() {
        let f = (text as NSString).range(of: "$x^2$")
        let kinds = active(NSRange(location: f.location + 1, length: 2)).map(\.kind)
        #expect(kinds == [.inlineLatex])
    }

    @Test("A caret behaves as before")
    func caret() {
        let kinds = active(NSRange(location: 3, length: 0)).map(\.kind)
        #expect(!kinds.isEmpty)
    }

    @Test("A selection inside a code block leaves its fences hidden")
    func insideCodeBlock() {
        let code = "```swift\nlet a = 1\nlet b = 2\n```\n"
        let tokens = MarkdownTokenizer.parseTokensViaAST(in: code)
        let sel = (code as NSString).range(of: "a = 1")
        let idx = MarkdownDetection.computeActiveTokenIndices(selectionRange: sel, tokens: tokens, in: code as NSString)
        #expect(idx.isEmpty)
    }
}
