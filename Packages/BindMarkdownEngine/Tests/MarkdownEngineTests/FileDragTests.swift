import AppKit
import Testing
@testable import MarkdownEngine

@MainActor
@Suite("File drags (Bind fork)")
struct FileDragTests {
    @Test("Text drags are accepted; file drags are left to the window")
    func acceptableDragTypes() {
        _ = NSApplication.shared
        let types = NativeTextView(frame: .zero).acceptableDragTypes
        #expect(types.contains(NSPasteboard.PasteboardType("NSStringPboardType")))
        #expect(!types.contains(.fileURL))
    }
}
