// Modified by Bind from swift-markdown-engine (Apache-2.0).
// See Packages/BindMarkdownEngine/FORK.md for the changes.

//
//  MarkdownStyler+Frontmatter.swift
//  MarkdownEngine
//
//  Bind fork. Leading `---` YAML block: a muted "Properties (n)" row while the
//  caret is away, the muted monospaced source while it's inside. Same shape as
//  block LaTeX (opaque multi-line block collapsed to an image). YAML isn't parsed.
//

import AppKit
import Foundation

extension MarkdownStyler {

    static func styleFrontmatter(_ ctx: StylingContext) -> [StyledRange] {
        // Frontmatter can only start at offset 0, so it is one of the first tokens.
        guard let (idx, token) = ctx.tokens.prefix(4).enumerated().first(where: { $0.element.kind == .frontmatter }),
              !ctx.outsideScope(token.range) else { return [] }
        let theme = ctx.configuration.theme
        var attrs: [StyledRange] = [(token.range, [NSAttributedString.Key.spellingState: 0])]

        let content = ctx.nsText.substring(with: token.contentRange)
        let isEmpty = content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        if ctx.activeTokenIndices.contains(idx) || isEmpty {
            let mono = NSFont.monospacedSystemFont(ofSize: ctx.baseFont.pointSize * 0.9, weight: .regular)
            attrs.append((token.range, [.font: mono, .foregroundColor: theme.mutedText]))
            return attrs
        }

        let count = content.split(whereSeparator: \.isNewline).filter { $0.contains(":") }.count
        let font = NSFont.systemFont(ofSize: max(11, ctx.baseFont.pointSize * 0.8), weight: .medium)
        let label = "Properties (\(count))" as NSString
        let color = theme.mutedText
        let textAttrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: color]
        let textSize = label.size(withAttributes: textAttrs)
        let size = NSSize(width: ceil(textSize.width), height: ceil(textSize.height))
        let image = NSImage(size: size, flipped: false) { rect in
            label.draw(at: .zero, withAttributes: textAttrs)
            return true
        }
        _ = appendRenderedStandaloneBlock(
            for: token,
            rawContent: content,
            image: image,
            imageBounds: CGRect(x: 0, y: font.descender, width: size.width, height: size.height),
            paragraphSpacingBefore: 0,
            paragraphSpacing: ctx.baseFont.pointSize * 0.5,
            alignment: .left,
            mode: .collapsedSource(markerTexts: []),
            ctx: ctx,
            attrs: &attrs
        )
        return attrs
    }
}
