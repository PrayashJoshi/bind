import AppKit
import SwiftUI
import Testing
@testable import Bind

@MainActor private func settle(_ host: NSView, _ done: () -> Bool = { false }, seconds: Double = 2) async {
    let end = Date().addingTimeInterval(seconds)
    while Date() < end, !done() {
        try? await Task.sleep(for: .milliseconds(10))
        host.layoutSubtreeIfNeeded()
    }
}

private func views<T: NSView>(of type: T.Type, in view: NSView) -> [T] {
    (view as? T).map { [$0] } ?? view.subviews.flatMap { views(of: type, in: $0) }
}

/// Views hosted off screen. The Peek slot is one shared id, so its test runs in the serialized `BindPeekTests`.
@MainActor
struct BindRightPanelTests {
    @Test func aNoteOpensAtItsTop() async throws {
        let text = "# Title\n\n" + (0..<300).map { "Line \($0) of a long note.\n\n" }.joined()
        let session = DocumentSession(sourceID: UUID(), kind: .markdown)
        session.startEphemeral(text: text)
        let surface = MarkdownSurface(session: session)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 500), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        surface.view.frame = window.contentView!.bounds
        window.contentView!.addSubview(surface.view)
        surface.focus()
        await settle(surface.view, { views(of: NSTextView.self, in: surface.view).first?.string.contains("Line 299") == true })
        await settle(surface.view, seconds: 0.3)

        let textView = try #require(views(of: NSTextView.self, in: surface.view).first)
        #expect(textView.selectedRange() == NSRange(location: 0, length: 0))
        #expect((textView.enclosingScrollView?.contentView.bounds.minY ?? 1) <= 0)
    }
}

extension BindRightPanelTests {
    @Test func aRepairInAnOpenNoteUndoesInOneStep() async throws {
        let text = "[[Old]] first\n\nsecond [[Old]]\n"
        let session = DocumentSession(sourceID: UUID(), kind: .markdown)
        session.startEphemeral(text: text)
        let surface = MarkdownSurface(session: session)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 500), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        surface.view.frame = window.contentView!.bounds
        window.contentView!.addSubview(surface.view)
        surface.focus()
        await settle(surface.view, { views(of: NSTextView.self, in: surface.view).first?.string == text })
        await settle(surface.view, seconds: 0.3)

        let textView = try #require(views(of: NSTextView.self, in: surface.view).first)
        textView.setSelectedRange(NSRange(location: 15, length: 0))
        let rename = PendingRenameRecord(sourceID: UUID(), oldName: "Old", oldExt: nil, newName: "Renamed", newExt: nil)
        let edits = LinkRewriter.edits(in: text, applying: [rename]) { _, _, natural in natural }
        #expect(surface.apply(edits, actionName: "Update Links"))
        #expect(textView.string == "[[Renamed]] first\n\nsecond [[Renamed]]\n")
        #expect(textView.selectedRange().location == 19)         // the caret stays on the same words
        await settle(surface.view, { session.text == textView.string })

        textView.undoManager?.undo()
        #expect(textView.string == text)
    }
}

extension BindPeekTests {
    private func editor(right pane: NSRect, in host: NSView) -> NSTextView? {
        views(of: NSTextView.self, in: host).first { $0.convert($0.bounds, to: nil).maxX > pane.minX && $0.string.contains("Peeked") }
    }

    @Test func peekStaysInsideItsPaneWrapsAndLeavesTheDividerGrabbable() async throws {
        let text = "# Peeked\n\n" + String(repeating: "A line that is long enough to wrap in a narrow pane. ", count: 20) + "\n"
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("bind-panel-\(UUID().uuidString).md")
        try text.write(to: url, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: url) }
        let id = UUID()
        let item = BindStorageItem(id: id.uuidString, name: "Peeked", kind: .markdown,
                                   locationType: .managed(documentID: id, folderID: nil), fileURL: url, sourceID: id)

        let layout = LayoutState()
        layout.openDocumentTab(title: "Main", kind: .markdown, initialText: "Main note")
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1400, height: 800), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close(); layout.closePeek() }
        let host = NSHostingView(rootView: WorkspaceView(layout: layout))
        host.frame = window.contentView!.bounds
        window.contentView!.addSubview(host)

        await layout.openPeek(item)
        let pane = NSRect(x: host.bounds.width - layout.rightWidth, y: 0, width: layout.rightWidth, height: host.bounds.height)
        await settle(host, { editor(right: pane, in: host) != nil })
        await settle(host, seconds: 0.2)

        let textView = try #require(editor(right: pane, in: host))
        let frame = textView.convert(textView.bounds, to: nil)
        // A saved panel width can be fractional, and views round to whole points.
        #expect(frame.minX >= pane.minX - 1)
        #expect(frame.maxX <= pane.maxX + 1)                 // wraps instead of running off the pane

        // The divider's hit area sits just left of the pane. Nothing from the pane may cover it.
        let hit = try #require(host.hitTest(NSPoint(x: pane.minX - 3, y: 300)))
        #expect(hit === host)
    }

    @Test func aDraftTakesTheKeyboardWithTheCaretInItsTitleAndFollowsTheTab() async throws {
        let main = BindNavigationItems.absent("Followed")
        let other = BindNavigationItems.absent("Next")
        SourceNameIndex.shared.replace(with: [main, other].map {
            NamedSource(id: $0.sourceID!, name: $0.name, ext: "md", kind: .markdown, folderKey: "f", rootKey: "managed", lastOpenedAt: nil)
        })
        let layout = LayoutState()
        layout.openTab(for: main)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1400, height: 800), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close(); layout.closePeek() }
        let host = NSHostingView(rootView: WorkspaceView(layout: layout))
        host.frame = window.contentView!.bounds
        window.contentView!.addSubview(host)
        await settle(host, seconds: 0.3)

        layout.setRightPanelMode(.peek)
        let starter = "about:: [[Followed]]\n\n# "
        func draftView() -> NSTextView? { views(of: NSTextView.self, in: host).first { $0.string.hasPrefix("about::") } }
        await settle(host, { draftView().map { $0.window?.firstResponder === $0 } == true })

        let textView = try #require(draftView())
        #expect(textView.string == starter)
        #expect(window.firstResponder === textView)
        #expect(textView.selectedRange() == NSRange(location: (starter as NSString).length, length: 0))

        layout.openTab(for: other)
        let next = "about:: [[Next]]\n\n# "
        await settle(host, { draftView()?.string == next })
        #expect(draftView() === textView)                        // the same surface, not a rebuild
        #expect(textView.selectedRange() == NSRange(location: (next as NSString).length, length: 0))
    }
}
