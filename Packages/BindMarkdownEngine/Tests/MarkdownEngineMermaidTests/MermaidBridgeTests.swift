import AppKit
import Testing
import MarkdownEngine
@testable import MarkdownEngineMermaid

@MainActor
@Suite("Mermaid bridge")
struct MermaidBridgeTests {
    private func render(_ source: String, language: String = "mermaid") -> DiagramRenderResult? {
        _ = NSApplication.shared
        return MermaidBridge().render(source: source, language: language, maxWidth: 600, fontSize: 14, theme: .default)
    }

    @Test("A flowchart renders to a non-empty image")
    func flowchart() {
        let r = render("flowchart TB\nA-->B")
        #expect((r?.size.width ?? 0) > 0 && (r?.size.height ?? 0) > 0)
    }

    @Test("Broken source returns nil")
    func broken() { #expect(render("this is not a diagram") == nil) }

    @Test("An unsupported type returns nil")
    func unsupported() { #expect(render("gantt\ntitle x\nsection a\nt1 :a1, 2024-01-01, 3d") == nil) }

    @Test("Source over 16,000 characters returns nil")
    func tooLarge() {
        let big = "flowchart TB\n" + (0..<2500).map { "N\($0)-->N\($0 + 1)\n" }.joined()
        #expect(big.count > 16_000)
        #expect(render(big) == nil)
    }
}
