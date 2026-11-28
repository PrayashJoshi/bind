import CoreGraphics
import Foundation
import Testing
@testable import Bind

/// FS-9a: anchors find their place again. The corpus is generated in code (deterministic seed) instead of fixture
/// files so the suite needs no bundle resources.
struct BindAnchoringTests {
    // MARK: Corpus

    struct Rng { var s: UInt64; mutating func next(_ n: Int) -> Int { s = s &* 6364136223846793005 &+ 1442695040888963407; return Int((s >> 33) % UInt64(n)) } }
    static let words = "river stone amber quiet lantern orchard signal velvet marble harbor meadow copper falcon thistle window ember canyon willow summit".split(separator: " ").map(String.init)

    /// Sentences are unique (they carry their index) so each anchor has exactly one right answer.
    static func sentence(_ i: Int, _ rng: inout Rng) -> String {
        let body = (0..<12).map { _ in words[rng.next(words.count)] }.joined(separator: " ")
        return "Entry \(i) says \(body) before it ends."
    }

    struct Corpus {
        var paragraphs: [String]
        var text: String { paragraphs.joined(separator: "\n\n") }
    }

    static func corpus(paragraphs n: Int = 40) -> Corpus {
        var rng = Rng(s: 42)
        var ps: [String] = []
        for p in 0..<n {
            if p % 8 == 0 { ps.append("## Section \(p / 8)") }
            ps.append((0..<4).map { sentence(p * 4 + $0, &rng) }.joined(separator: " "))
        }
        return Corpus(paragraphs: ps)
    }

    static let id = UUID()

    static func anchor(_ text: String, containing needle: String) -> Anchor {
        let r = (text as NSString).range(of: needle)
        return PlainTextSurface.makeAnchor(sourceID: id, text: text, range: r)!
    }

    // MARK: Normalization

    @Test func normalizerMapsBackThroughEmojiCJKAndCombiningMarks() {
        let raw = "😀  a\u{00A0}\u{00A0}b\u{00AD}c 日本語 e\u{301}x"
        let n = TextNormalizer.normalize(raw, profile: .prose)
        #expect(n.text == "😀 a bc 日本語 \u{E9}x")
        let ns = n.utf16
        let raws = raw as NSString
        for needle in ["a", "bc", "日本語", "\u{E9}x"] {
            let r = ns.range(of: needle)
            let back = n.rawRange(r)
            let rawSub = raws.substring(with: back)
            #expect(TextNormalizer.normalize(rawSub, profile: .prose).text == needle)
        }
        #expect(n.toRaw.count == ns.length)
    }

    @Test func pdfProfileJoinsHyphenatedLineEnds() {
        let n = TextNormalizer.normalize("the exam-\nple of well-\nKnown", profile: .pdf)
        #expect(n.text == "the example of well- Known")
        #expect(TextNormalizer.normalize("exam-\nple", profile: .prose).text == "exam- ple")
    }

    // MARK: Resolver ladder

    private func resolve(_ anchor: Anchor, in text: String) -> AnchorResolution {
        TextAnchorResolver(text: text).resolve(anchor)
    }

    @Test func unchangedTextIsExact() {
        let c = Self.corpus().text
        let target = "Entry 17 says"
        let r = resolve(Self.anchor(c, containing: target), in: c)
        #expect(r == .exact((c as NSString).range(of: target)))
    }

    @Test func insertingAboveMovesAnchor() throws {
        let c = Self.corpus()
        let a = Self.anchor(c.text, containing: "Entry 60 says")
        var after = c; after.paragraphs.insert("A brand new paragraph that was not here before.", at: 3)
        let r = resolve(a, in: after.text)
        guard case let .moved(range) = r else { Issue.record("expected moved, got \(r)"); return }
        #expect((after.text as NSString).substring(with: range) == "Entry 60 says")
    }

    @Test func duplicatedSentenceIsDisambiguatedByContext() {
        let c = Self.corpus()
        let sentence = "Entry 33 says"
        let a = Self.anchor(c.text, containing: sentence)
        // Put a copy of the whole paragraph earlier, with different surroundings, plus keep the original.
        var after = c
        after.paragraphs.insert("Elsewhere: \(sentence) but surrounded by other words entirely.", at: 2)
        let r = resolve(a, in: after.text)
        let original = (after.text as NSString).range(of: sentence, options: .backwards)
        #expect(r.range == original)
    }

    @Test func whitespaceAndWrappingChangesResolveOnNormalizedText() {
        let c = Self.corpus().text
        let target = "Entry 21 says"
        let sentence = (c as NSString).substring(with: (c as NSString).range(of: "Entry 21 says", options: [], range: NSRange(location: 0, length: c.utf16.count)))
        _ = sentence
        let r0 = (c as NSString).range(of: "Entry 21 says")
        // Capture a multi-word quote, then re-wrap it.
        let quoteRange = NSRange(location: r0.location, length: 40)
        let a = PlainTextSurface.makeAnchor(sourceID: Self.id, text: c, range: quoteRange)!
        let quote = (c as NSString).substring(with: quoteRange)
        let rewrapped = c.replacingOccurrences(of: quote, with: quote.replacingOccurrences(of: " ", with: "\n  "))
        let r = resolve(a, in: rewrapped)
        guard case let .moved(range) = r else { Issue.record("expected moved, got \(r) for \(target)"); return }
        #expect(TextNormalizer.normalize((rewrapped as NSString).substring(with: range), profile: .prose).text == TextNormalizer.normalize(quote, profile: .prose).text)
    }

    @Test func oneChangedWordInALongQuoteIsFuzzyAndShortOrphans() {
        let c = Self.corpus().text
        let start = (c as NSString).range(of: "Entry 8 says").location
        let long = NSRange(location: start, length: 120)
        let a = PlainTextSurface.makeAnchor(sourceID: Self.id, text: c, range: long)!
        let quote = (c as NSString).substring(with: long)
        let words = quote.split(separator: " ")
        let edited = c.replacingOccurrences(of: quote, with: quote.replacingOccurrences(of: String(words[8]), with: "XYZZY\(words[8])"))
        if case let .fuzzy(range, score) = resolve(a, in: edited) {
            #expect(score > 0.7)
            #expect((edited as NSString).substring(with: range).hasPrefix("Entry 8 says"))
        } else { Issue.record("expected fuzzy") }

        let shortRange = NSRange(location: start, length: 30)
        let s = PlainTextSurface.makeAnchor(sourceID: Self.id, text: c, range: shortRange)!
        let shortQuote = (c as NSString).substring(with: shortRange)
        let editedShort = c.replacingOccurrences(of: shortQuote, with: shortQuote.replacingOccurrences(of: "says", with: "claims"))
        #expect(resolve(s, in: editedShort) == .orphaned)
    }

    @Test func deletedQuoteIsOrphaned() {
        var c = Self.corpus()
        let a = Self.anchor(c.text, containing: "Entry 45 says")
        c.paragraphs.removeAll { $0.contains("Entry 45 says") }
        #expect(resolve(a, in: c.text) == .orphaned)
    }

    @Test func unicodeBoundariesResolve() {
        let text = "intro 😀 e\u{301}cole — 日本語のテキスト and 🇳🇵 more text after"
        let a = Self.anchor(text, containing: "日本語のテキスト")
        let shifted = "NEW LINE\n" + text
        let r = resolve(a, in: shifted)
        #expect(r.range.map { (shifted as NSString).substring(with: $0) } == "日本語のテキスト")
    }

    @Test func nonRewriteEditsKeepOrphanRateUnderTwoPercent() {
        let base = Self.corpus()
        var anchors: [(Anchor, String)] = []
        for i in stride(from: 0, to: 160, by: 4) {
            let needle = "Entry \(i + 1) says"
            anchors.append((Self.anchor(base.text, containing: needle), needle))
        }
        var edits: [(String, Corpus)] = []
        var a = base; a.paragraphs.insert("Inserted paragraph one.", at: 5); a.paragraphs.insert("Inserted paragraph two.", at: 20); edits.append(("insert", a))
        var b = base; b.paragraphs.removeAll { $0.hasPrefix("## Section 2") }; edits.append(("delete heading", b))
        var c = base; let moved = c.paragraphs.remove(at: 4); c.paragraphs.append(moved); edits.append(("move", c))
        var d = base; d.paragraphs = d.paragraphs.map { $0.hasPrefix("## Section 1") ? "## Renamed section" : $0 }; edits.append(("rename heading", d))
        var e = base; e.paragraphs = e.paragraphs.map { $0.replacingOccurrences(of: " ", with: "  ") }; edits.append(("whitespace", e))
        var total = 0, orphaned = 0
        for (name, edit) in edits {
            let resolver = TextAnchorResolver(text: edit.text)
            for (anchor, needle) in anchors {
                total += 1
                let r = resolver.resolve(anchor)
                if r == .orphaned { orphaned += 1; Issue.record("orphaned \(needle) after \(name)") }
            }
        }
        let rate = Double(orphaned) / Double(total)
        print("ANCHOR orphan rate: \(rate * 100)% (\(orphaned)/\(total))")
        #expect(rate < 0.02)
    }

    // MARK: PDF

    struct Pages: PageTextSource {
        var pages: [String]
        var pageCount: Int { pages.count }
        func pageText(_ index: Int) -> String? { pages.indices.contains(index) ? pages[index] : nil }
    }

    @Test func pdfQuoteSpanningHyphenatedLineEndResolves() {
        let page = "Intro line one.\nThe quick brown fox jumps over the lazy dog and the exam-\nple continues here for a while.\nNext."
        let quote = "exam-\nple continues"
        let r = (page as NSString).range(of: quote)
        let anchor = Anchor(sourceID: Self.id, selectors: [
            .pdfPage(index: 1, label: nil, quads: []),
            .textQuote(exact: quote, prefix: "dog and the ", suffix: " here for a")
        ])
        // The text moved to the page after the stored one and is now wrapped differently.
        let rewrapped = "Intro.\nThe quick brown fox jumps over the lazy dog and the exam\nple continues here for a while.\nNext."
        let resolver = PDFAnchorResolver(source: Pages(pages: ["nothing here", "something else", rewrapped, page]))
        let result = resolver.resolve(anchor, fingerprintUnchanged: false)
        #expect(result.pageIndex == 2 || result.pageIndex == 3)
        _ = r
        #expect(result.resolution != .orphaned)
    }

    @Test func pdfStoredQuadsWinWhenFingerprintUnchanged() {
        let anchor = Anchor(sourceID: Self.id, selectors: [.pdfPage(index: 1, label: nil, quads: [CGRect(x: 0, y: 0, width: 10, height: 10)])])
        let resolver = PDFAnchorResolver(source: Pages(pages: ["a", "b"]))
        let result = resolver.resolve(anchor, fingerprintUnchanged: true)
        #expect(result.usedStoredQuads && result.pageIndex == 1)
        #expect(resolver.resolve(anchor, fingerprintUnchanged: false) == .orphaned)
    }

    @Test func pdfSearchesStoredPageThenNeighboursThenAll() {
        let text = "a unique passage about thistle harbors"
        let anchor = Anchor(sourceID: Self.id, selectors: [
            .pdfPage(index: 0, label: nil, quads: []),
            .textQuote(exact: "unique passage about thistle", prefix: "a ", suffix: " harbors")
        ])
        let pages = (0..<10).map { $0 == 7 ? text : "filler \($0)" }
        #expect(PDFAnchorResolver(source: Pages(pages: pages)).resolve(anchor, fingerprintUnchanged: false).pageIndex == 7)
    }

    // MARK: Tracker

    @Test func trackerFollowsEditsAtTheEdges() {
        let range = NSRange(location: 10, length: 10)
        // Insertion exactly at start: shifts, does not grow.
        #expect(TextEdit(location: 10, removedLength: 0, insertedLength: 3).map(range) == NSRange(location: 13, length: 10))
        // Insertion exactly at end: untouched.
        #expect(TextEdit(location: 20, removedLength: 0, insertedLength: 3).map(range) == range)
        // Insertion before and after.
        #expect(TextEdit(location: 2, removedLength: 0, insertedLength: 3).map(range) == NSRange(location: 13, length: 10))
        #expect(TextEdit(location: 30, removedLength: 0, insertedLength: 3).map(range) == range)
        // Insertion inside grows.
        #expect(TextEdit(location: 15, removedLength: 0, insertedLength: 4).map(range) == NSRange(location: 10, length: 14))
        // Deletion inside shrinks.
        #expect(TextEdit(location: 12, removedLength: 3, insertedLength: 0).map(range) == NSRange(location: 10, length: 7))
        // Deletion covering all orphans.
        #expect(TextEdit(location: 8, removedLength: 14, insertedLength: 0).map(range) == nil)
        // Overlapping deletion at the front trims.
        #expect(TextEdit(location: 5, removedLength: 8, insertedLength: 0).map(range) == NSRange(location: 5, length: 7))
        #expect(TextEdit(editedRange: NSRange(location: 4, length: 3), changeInLength: 3) == TextEdit(location: 4, removedLength: 0, insertedLength: 3))
    }

    @Test func trackerReportsOrphanedIDs() {
        var t = AnchorRangeTracker()
        let a = UUID(), b = UUID()
        t.set(NSRange(location: 5, length: 5), for: a)
        t.set(NSRange(location: 50, length: 5), for: b)
        let gone = t.apply(TextEdit(location: 0, removedLength: 20, insertedLength: 0))
        #expect(gone == [a])
        #expect(t.ranges[b] == NSRange(location: 30, length: 5))
    }

    // MARK: Headings (md-surface)

    static let headingDoc = "intro\n\n# Top\n\ntext\n\n### Deep\n\n```\n# not a heading\n```\n\n## Mid\n\n# Other\n\n## Mid\n"

    @Test func headingPathsNestSkipLevelsAndIgnoreFences() {
        let all = MarkdownHeadings.scan(Self.headingDoc)
        #expect(all.map(\.path) == [["Top"], ["Top", "Deep"], ["Top", "Mid"], ["Other"], ["Other", "Mid"]])
        let ns = Self.headingDoc as NSString
        #expect(MarkdownHeadings.path(at: 0, in: Self.headingDoc).isEmpty)
        #expect(MarkdownHeadings.path(at: ns.range(of: "text").location, in: Self.headingDoc) == ["Top"])
        #expect(MarkdownHeadings.path(at: ns.range(of: "# not").location, in: Self.headingDoc) == ["Top", "Deep"])
    }

    @Test func headingRangeRoundTripsAndPathBreaksTies() {
        let ns = Self.headingDoc as NSString
        for h in MarkdownHeadings.scan(Self.headingDoc) {
            let r = MarkdownHeadings.range(of: h.path, in: Self.headingDoc)
            #expect(r == h.line)
            #expect(ns.substring(with: h.line).hasSuffix(h.title))
        }
        #expect(MarkdownHeadings.range(of: ["top", "DEEP"], in: Self.headingDoc)?.location == ns.range(of: "### Deep").location)
        #expect(MarkdownHeadings.range(of: ["Other", "Mid"], in: Self.headingDoc)?.location == ns.range(of: "## Mid", options: .backwards).location)
        #expect(MarkdownHeadings.range(of: ["Missing"], in: Self.headingDoc) == nil)
    }

    @Test func headingPathResolvesAloneAndAsFallback() {
        let id = UUID()
        let only = Anchor(sourceID: id, selectors: [.headingPath(["Top", "Deep"])])
        let r = TextAnchorResolver(text: Self.headingDoc).resolve(only)
        #expect((Self.headingDoc as NSString).substring(with: r.range!) == "### Deep")

        let stale = Anchor(sourceID: id, selectors: [.textQuote(exact: "gone entirely", prefix: "", suffix: ""), .textPosition(start: 3, end: 16), .headingPath(["Other"])])
        #expect(TextAnchorResolver(text: Self.headingDoc).resolve(stale).range == MarkdownHeadings.range(of: ["Other"], in: Self.headingDoc))
    }
}
