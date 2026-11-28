import CoreGraphics
import Foundation
import MarkdownEngine
import MarkdownEngineCodeBlocks
import MarkdownEngineLatex
import MarkdownEngineMermaid

/// The engine configuration for Bind's Markdown surface. Highlighter, LaTeX and Mermaid bridges hold caches,
/// so they are created once for the app.
@MainActor
enum MarkdownConfiguration {
    static let readingWidth: CGFloat = 720
    static let narrowLimit: CGFloat = 800
    private static let narrowInset: CGFloat = 24

    private static let base: MarkdownEditorConfiguration = {
        var config = MarkdownEditorConfiguration.default
        config.services.syntaxHighlighter = HighlightJSBridge()
        config.services.latex = SwiftMathBridge()
        config.services.diagram = MermaidBridge()
        config.diagramLanguages = ["mermaid"]
        config.extensions = [HighlightExtension(), StrikethroughExtension()]
        config.heightBehavior = .scrolls
        config.textInsets.vertical = 32
        // H1/H2 stand out (with a rule); H3 is a step up; H4–H6 are body size, bold.
        config.headings = HeadingStyle(fontMultipliers: [1.9, 1.5, 1.2, 1.05, 1.0, 1.0],
                                       topSpacingEm: [0.45, 0.4, 0.3, 0.2, 0.15, 0.1])
        return config
    }()

    /// A centred reading column, or the full width with side padding that scales with the window (never zero).
    /// A pane too narrow for the column fills its width, so the text wraps. `width` is 0 until measured.
    static func make(fullWidth: Bool, width: CGFloat, sourceID: UUID, linkGeneration: Int) -> MarkdownEditorConfiguration {
        var config = base
        config.services.wikiLinks = BindWikiLinkResolver(from: sourceID, generation: linkGeneration)
        config.services.images = BindImageProvider(from: sourceID, generation: linkGeneration)
        let isNarrow = width > 0 && width < narrowLimit
        config.readingWidth = fullWidth || isNarrow ? nil : readingWidth
        if isNarrow {
            config.textInsets.horizontal = narrowInset
        } else if fullWidth {
            // Quantized to 8 pt so a window drag doesn't re-inset the text on every pixel.
            config.textInsets.horizontal = (min(max(width * 0.06, 40), 112) / 8).rounded() * 8
        }
        return config
    }
}
