import XCTest
@testable import BindMarkdownUI

/// The streaming trailing block optimistically closes a half-arrived link so a citation
/// shows its label instead of flashing the bare `oak:14` destination.
final class StreamingMarkdownSanitizerTests: XCTestCase {

    private let link = "[${BIND-SOURCE}]"

    func testRepairsCitationsSmallModelsBend() {
        XCTAssertEqual(StreamingMarkdownSanitizer.repairCitations("a \(link)(bind:1]. b"), "a \(link)(bind:1). b")
        XCTAssertEqual(StreamingMarkdownSanitizer.repairCitations("\(link)(bind:10, 17]"), "\(link)(bind:10) \(link)(bind:17)")
        XCTAssertEqual(StreamingMarkdownSanitizer.repairCitations("\(link)(bind:10, 17)"), "\(link)(bind:10) \(link)(bind:17)")
        XCTAssertEqual(StreamingMarkdownSanitizer.repairCitations("\(link)(bind:19, \(link)(bind:24)."), "\(link)(bind:19) \(link)(bind:24).")
    }

    func testLinksBareCitationsThatAreRealPassages() {
        let known: (Int) -> Bool = { $0 < 50 }
        XCTAssertEqual(StreamingMarkdownSanitizer.linkBareCitations("A fact [14].", isKnown: known), "A fact \(link)(bind:14).")
        XCTAssertEqual(StreamingMarkdownSanitizer.linkBareCitations("Both [1, 2]", isKnown: known), "Both \(link)(bind:1) \(link)(bind:2)")
    }

    func testLeavesOtherBracketsAlone() {
        let known: (Int) -> Bool = { $0 < 50 }
        for text in ["No such passage [99].", "Code `a[1]` here", "Math $x[1]$ here", "[1](https://example.com)", "```\nb[2]\n```", "$$\nc[3]\n$$"] {
            XCTAssertEqual(StreamingMarkdownSanitizer.linkBareCitations(text, isKnown: known), text)
        }
        let cited = "\(link)(bind:3) then [4]"
        XCTAssertEqual(StreamingMarkdownSanitizer.linkBareCitations(cited, isKnown: known), "\(link)(bind:3) then \(link)(bind:4)")
    }

    func testLeavesGoodCitationsAlone() {
        let good = "one \(link)(bind:14). two \(link)(bind:3) and [web](https://example.com]"
        XCTAssertEqual(StreamingMarkdownSanitizer.repairCitations(good), good)
    }

    func testClosesDanglingCitationLink() {
        let mid = "As the paper notes [based solely on attention](oak:14"
        XCTAssertEqual(StreamingMarkdownSanitizer.completeTrailingLink(mid), mid + ")")
    }

    /// The window is one or two characters wide now — the destination is `oak:` plus a
    /// number — but it still exists, and an unclosed link renders its destination raw.
    func testClosesPartialDestination() {
        let mid = "see [p. 2](oak:"
        XCTAssertEqual(StreamingMarkdownSanitizer.completeTrailingLink(mid), mid + ")")
    }

    func testLeavesClosedLinkUntouched() {
        let done = "see [p. 2](oak:14) for details"
        XCTAssertEqual(StreamingMarkdownSanitizer.completeTrailingLink(done), done)
    }

    func testNoLinkIsUnchanged() {
        let prose = "Just some streaming prose with no link yet"
        XCTAssertEqual(StreamingMarkdownSanitizer.completeTrailingLink(prose), prose)
    }

    func testIgnoresFragmentWithSpace() {
        // A space after `](` can't be a bare destination — leave it alone.
        let titled = "[label](some url with spaces"
        XCTAssertEqual(StreamingMarkdownSanitizer.completeTrailingLink(titled), titled)
    }

    func testIgnoresFragmentSpanningNewline() {
        let multiline = "[label](oak:14\nnext line"
        XCTAssertEqual(StreamingMarkdownSanitizer.completeTrailingLink(multiline), multiline)
    }

    func testEmptyUrlFragmentIsUnchanged() {
        // `](` with nothing after it yet — wait for the destination before closing.
        let bare = "the label is [here]("
        XCTAssertEqual(StreamingMarkdownSanitizer.completeTrailingLink(bare), bare)
    }

    func testIsIdempotent() {
        let mid = "[p. 2](oak:14"
        let once = StreamingMarkdownSanitizer.completeTrailingLink(mid)
        XCTAssertEqual(StreamingMarkdownSanitizer.completeTrailingLink(once), once)
    }
}
