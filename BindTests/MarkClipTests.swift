import AppKit
import Testing
@testable import Bind

/// 4.8: a mark as a quote block with a link back, and the note paragraph it lands in attached to the mark.
@MainActor
struct MarkClipTests {
    let source = UUID()

    private func anchor(_ selectors: [AnchorSelector]) -> Anchor { Anchor(sourceID: source, selectors: selectors) }

    @Test func theTextNamesThePageOrTheHeading() throws {
        let pdf = MarkClip.text(quote: "A recursive method must have a base case", anchor: anchor([.pdfPage(index: 40, label: "29", quads: [])]), name: "Algorithms.pdf")
        #expect(pdf == "> A recursive method must have a base case\n> — [[Algorithms.pdf#page=41]]", "the 1-based position, not the printed label")
        let link = try #require(LinkParser.links(in: pdf).first)
        #expect(link.target == "Algorithms.pdf" && link.page == 41)

        let note = MarkClip.text(quote: "stops it", anchor: anchor([.textQuote(exact: "stops it", prefix: "", suffix: ""), .headingPath(["Recursion", "Base cases"])]), name: "Recursion notes")
        #expect(note.hasSuffix("> — [[Recursion notes#Base cases]]"))
        #expect(try #require(LinkParser.links(in: note).first).heading == "Base cases")

        #expect(MarkClip.text(quote: "x", anchor: anchor([.textQuote(exact: "x", prefix: "", suffix: "")]), name: "Inbox note").hasSuffix("> — [[Inbox note]]"))
        #expect(MarkClip.text(quote: "let x = 1", anchor: anchor([.textPosition(start: 0, end: 9)]), name: "main.swift").hasSuffix("> — [[main.swift]]"))
    }

    @Test func everyQuotedLineIsPrefixedAndTheLinkStaysWhole() throws {
        let text = MarkClip.text(quote: "first [[line]] and a | pipe\nsecond line\n", anchor: anchor([.headingPath(["A | b]] c"])]), name: "Note")
        #expect(text.components(separatedBy: "\n").allSatisfy { $0.hasPrefix("> ") })
        #expect(text.contains("> second line"))
        let links = LinkParser.links(in: text)
        #expect(links.count == 1, "a quoted [[ starts no link: \(links)")
        #expect(links.first?.target == "Note" && links.first?.heading == "A - b c")
    }

    /// The real paste path (the engine's ⌘V, which trims and keeps block quotes): the block lands exactly, its
    /// paragraph is attached to the mark, follows an edit above it when the note settles, and is orphaned once deleted.
    @Test func aPastedQuoteAttachesItsParagraphToTheMark() async throws {
        let store = BindMetadataStore(inMemory: true), noteID = UUID(), bookID = UUID()
        try await store.insertTestSource(id: noteID, name: "Recursion")
        try await store.insertTestSource(id: bookID, name: "Algorithms.pdf")
        let mark = try await store.addMark(MarkRecord(sourceID: bookID, anchor: Anchor(sourceID: bookID, selectors: [.pdfPage(index: 3, label: nil, quads: [])]),
                                                      quote: "the base case stops it", intent: .revisit))
        let opened = try await MarkdownMarkTests.open(MarkdownMarkTests.note, source: noteID, store: store)
        let tv = opened.textView
        let saved = NSPasteboard.general.string(forType: .string)
        defer { NSPasteboard.general.clearContents(); if let saved { NSPasteboard.general.setString(saved, forType: .string) } }

        let block = MarkClip.text(quote: mark.quote, anchor: mark.anchor, name: "Algorithms.pdf")
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(block, forType: .string)
        pasteboard.setData(try JSONEncoder().encode(MarkClip.Payload(markID: mark.id, text: block)), forType: MarkClip.type)
        tv.setSelectedRange(NSRange(location: (tv.string as NSString).length, length: 0))
        tv.insertText("\n\n", replacementRange: tv.selectedRange())
        tv.paste(nil)
        #expect(tv.string.hasSuffix(block), "the block, exactly")
        try await waitUntil { try await store.attachments(noteSourceID: noteID).count == 1 }
        let attached = try #require(try await store.attachments(noteSourceID: noteID).first)
        #expect(attached.markID == mark.id && attached.status == .active)
        let first = try #require(attached.anchor.textStart)

        tv.insertText("A new first line.\n\n", replacementRange: NSRange(location: 0, length: 0))
        LibraryEventHub.shared.publish([.settled(noteID)])
        try await waitUntil { try await store.attachments(noteSourceID: noteID).first?.anchor.textStart == first + 19 }

        let range = (tv.string as NSString).range(of: block)
        tv.insertText("", replacementRange: range)
        LibraryEventHub.shared.publish([.settled(noteID)])
        try await waitUntil { try await store.attachments(noteSourceID: noteID).first?.status == .orphaned }
        await opened.surface.prepareForClose()
        opened.book.stop()
    }
}
