import AppKit
import Testing
@testable import Bind

/// A tab's editor stays alive off screen while Peek edits the same session. It must not rebuild per keystroke.
@MainActor
struct BindHiddenEditorTests {
    private func textView(in view: NSView) -> NSTextView? {
        if let found = view as? NSTextView { return found }
        for child in view.subviews { if let found = textView(in: child) { return found } }
        return nil
    }

    private func spin(until done: () -> Bool = { false }, seconds: Double) async {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end, !done() { try? await Task.sleep(for: .milliseconds(10)) }
    }

    @Test func hiddenEditorIgnoresEditsUntilShownAgain() async throws {
        let session = DocumentSession(sourceID: UUID(), kind: .markdown)
        session.startEphemeral(text: "# One\n\nFirst body.\n")
        let surface = MarkdownSurface(session: session)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 500, height: 400), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        surface.view.frame = window.contentView!.bounds
        window.contentView!.addSubview(surface.view)
        await spin(until: { textView(in: surface.view)?.string.contains("First") == true }, seconds: 3)
        let editor = try #require(textView(in: surface.view))
        #expect(editor.string.contains("First"))

        surface.view.removeFromSuperview()
        for edit in 1...5 {
            session.edit("# One\n\nEdit \(edit).\n")
            await spin(seconds: 0.1)
        }
        #expect(!editor.string.contains("Edit"))

        window.contentView!.addSubview(surface.view)
        await spin(until: { editor.string.contains("Edit 5") }, seconds: 3)
        #expect(editor.string.contains("Edit 5"))
    }
}
