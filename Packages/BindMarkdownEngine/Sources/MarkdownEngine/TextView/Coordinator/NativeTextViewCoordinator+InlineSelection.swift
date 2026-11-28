// Modified by Bind from swift-markdown-engine (Apache-2.0).
// See Packages/BindMarkdownEngine/FORK.md for the changes.

//
//  NativeTextViewCoordinator+InlineSelection.swift
//  MarkdownEngine
//
//  Created by Luca Chen on 16.03.26.
//
//  Inline selection geometry: figure out which inline token (wiki-link
//  `[[…]]` or image-embed `![[…]]`) the caret is currently in, compute its
//  on-screen rect for the host's preview popover, and keep image-embed
//  activation in sync with the active-token-index set.
//

import AppKit

extension NativeTextViewCoordinator {

    /// Recompute the preview anchor for the active inline token (used when scrolling).
    func refreshActiveLinkCaretRect() {
        guard isWikiLinkActive || isImageEmbedActive, let tv = textView else { return }
        guard let rect = inlinePreviewRect(in: tv) else { return }
        DispatchQueue.main.async { [weak self] in
            self?.onCaretRectChange?(rect)
        }
    }

    func inlinePreviewRect(in tv: NSTextView) -> CGRect? {
        let nsText = tv.string as NSString
        let parsed = parsedDocument(for: tv.string)
        let selectionLocation = tv.selectedRange().location
        guard let inlineContext = inlineTokenContext(
            at: selectionLocation,
            parsed: parsed,
            codeTokens: parsed.codeTokens,
            text: nsText
        ) else {
            return tv.viewRect(forCharacterRange: tv.selectedRange(), using: layoutBridge)
        }

        let openingMarkerLength = inlineContext.selectionKind == .imageEmbed ? 3 : 2
        let displayRange = selectionDisplayRange(for: inlineContext.token, openingMarkerLength: openingMarkerLength)
        return tv.viewRect(forCharacterRange: displayRange, using: layoutBridge)
            ?? tv.viewRect(forCharacterRange: tv.selectedRange(), using: layoutBridge)
    }

    func selectionDisplayRange(for token: MarkdownToken, openingMarkerLength: Int) -> NSRange {
        let leftRange = token.markerRanges.first
            ?? NSRange(location: token.range.location, length: min(openingMarkerLength, token.range.length))
        let rightRange = token.markerRanges.last
            ?? NSRange(
                location: max(token.range.location, NSMaxRange(token.range) - min(2, token.range.length)),
                length: min(2, token.range.length)
            )
        return NSRange(location: leftRange.location, length: rightRange.location + rightRange.length - leftRange.location)
    }

    func imageEmbedToken(
        at selectionLocation: Int,
        parsed: ParsedDocument,
        in text: NSString
    ) -> (token: MarkdownToken, index: Int)? {
        for token in parsed.imageEmbedTokens {
            guard token.containsSelectionOrStandaloneParagraph(selectionLocation, in: text) else {
                continue
            }
            let index = parsed.tokens.firstIndex(where: {
                $0.range.location == token.range.location && $0.kind == .imageEmbed
            }) ?? 0
            return (token, index)
        }
        return nil
    }

    func inlineTokenContext(
        at selectionLocation: Int,
        parsed: ParsedDocument,
        codeTokens: [MarkdownToken],
        text: NSString
    ) -> InlineTokenContext? {
        if let (token, _) = imageEmbedToken(at: selectionLocation, parsed: parsed, in: text),
           !MarkdownDetection.isInsideCodeBlock(range: token.range, codeTokens: codeTokens) {
            return .imageEmbed(token: token)
        }

        for token in parsed.wikiLinkTokens {
            // Only match when the caret sits between the inner edges of `[[…]]` —
            let start = token.range.location + 2
            let end = NSMaxRange(token.range) - 2
            guard selectionLocation >= start && selectionLocation <= end else { continue }
            guard !MarkdownDetection.isInsideCodeBlock(range: token.range, codeTokens: codeTokens) else { break }
            return .wikiLink(token: token)
        }

        return Self.wikiLinkBeingTyped(at: selectionLocation, codeTokens: codeTokens, text: text).map { .wikiLink(token: $0) }
    }

    /// Bind fork: `[[New ]]` isn't a link, but it is what a name looks like between two words, so the caret
    /// just after that space still counts as inside one and the picker stays open.
    static func wikiLinkBeingTyped(at caret: Int, codeTokens: [MarkdownToken], text: NSString) -> MarkdownToken? {
        guard caret >= 4, caret + 2 <= text.length, text.character(at: caret - 1) == 0x20,
              text.substring(with: NSRange(location: caret, length: 2)) == "]]" else { return nil }
        var open = caret - 2
        while open > 0 {
            let ch = text.character(at: open)
            let previous = text.character(at: open - 1)
            if ch == 0x0A || (ch == 0x5D && previous == 0x5D) { return nil }
            if ch == 0x5B, previous == 0x5B {
                open -= 1
                guard text.character(at: open + 2) != 0x20 else { return nil }
                let range = NSRange(location: open, length: caret + 2 - open)
                guard !MarkdownDetection.isInsideCodeBlock(range: range, codeTokens: codeTokens) else { return nil }
                return MarkdownToken(kind: .wikiLink, range: range,
                                     contentRange: NSRange(location: open + 2, length: caret - open - 2),
                                     markerRanges: [NSRange(location: open, length: 2), NSRange(location: caret, length: 2)])
            }
            open -= 1
        }
        return nil
    }

    // MARK: - Leaving with the keyboard (Bind fork)

    enum TabOut: Equatable {
        case caret(Int)
        case replace(NSRange, with: String)
    }

    /// Where ⇥ goes from `caret`: just past the link or code span around it. `[](url)` has no title to keep, so
    /// it falls back to the plain URL. Nil outside these, and ⇥ does what it always did.
    static func tabOut(at caret: Int, tokens: [MarkdownToken], text: NSString) -> TabOut? {
        if caret > 0, caret + 1 < text.length, text.character(at: caret - 1) == 0x5B,
           text.character(at: caret) == 0x5D, text.character(at: caret + 1) == 0x28 {
            let line = NSMaxRange(text.lineRange(for: NSRange(location: caret, length: 0)))
            let close = text.range(of: ")", range: NSRange(location: caret + 2, length: line - caret - 2)).location
            if close != NSNotFound {
                return .replace(NSRange(location: caret - 1, length: close + 2 - caret),
                                with: text.substring(with: NSRange(location: caret + 2, length: close - caret - 2)))
            }
        }
        let inline: [MarkdownTokenKind] = [.wikiLink, .link, .imageEmbed, .inlineCode]
        let token = tokens.first { inline.contains($0.kind) && caret > $0.range.location && caret < NSMaxRange($0.range) }
            ?? wikiLinkBeingTyped(at: caret, codeTokens: tokens.filter { $0.kind == .codeBlock || $0.kind == .inlineCode }, text: text)
        return token.map { .caret(NSMaxRange($0.range)) }
    }

    func tabOutOfInlineToken(_ textView: NSTextView) -> Bool {
        let selection = textView.selectedRange()
        guard selection.length == 0,
              let out = Self.tabOut(at: selection.location, tokens: parsedDocument(for: textView.string).tokens, text: textView.string as NSString) else { return false }
        switch out {
        case .caret(let location):
            textView.setSelectedRange(NSRange(location: location, length: 0))
        case .replace(let range, let text):
            MarkdownLists.performEdit(textView, replace: range, with: text)
            textView.setSelectedRange(NSRange(location: range.location + (text as NSString).length, length: 0))
        }
        return true
    }

    /// Where ⌘↩ leaves the code block, table, LaTeX block or quote around `caret`: a blank line below it, added
    /// when there isn't one. Nil outside a block.
    static func blockExit(at caret: Int, tokens: [MarkdownToken], text: NSString) -> (insertLineAt: Int?, caret: Int)? {
        func holds(_ token: MarkdownToken) -> Bool { caret >= token.range.location && caret <= NSMaxRange(token.range) }
        var end: Int?
        let blocks: [MarkdownTokenKind] = [.codeBlock, .table, .blockLatex]
        if let block = tokens.first(where: { blocks.contains($0.kind) && holds($0) }) {
            end = NSMaxRange(text.lineRange(for: NSRange(location: max(block.range.location, NSMaxRange(block.range) - 1), length: 0)))
        } else if tokens.contains(where: { $0.kind == .blockquote && holds($0) }) {
            var line = text.lineRange(for: NSRange(location: caret, length: 0))
            while NSMaxRange(line) < text.length {
                let next = text.lineRange(for: NSRange(location: NSMaxRange(line), length: 0))
                guard text.substring(with: next).trimmingCharacters(in: .whitespaces).hasPrefix(">") else { break }
                line = next
            }
            end = NSMaxRange(line)
        }
        guard let end else { return nil }
        if end == text.length {
            let endsLine = end > 0 && text.character(at: end - 1) == 0x0A
            return endsLine ? (nil, end) : (end, end + 1)
        }
        let next = text.substring(with: text.lineRange(for: NSRange(location: end, length: 0)))
        return next.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? (nil, end) : (end, end)
    }

    func leaveBlock(_ textView: NSTextView) -> Bool {
        guard textView.isEditable, !textView.hasMarkedText(),
              let exit = Self.blockExit(at: textView.selectedRange().location, tokens: parsedDocument(for: textView.string).tokens,
                                        text: textView.string as NSString) else { return false }
        if let at = exit.insertLineAt { MarkdownLists.performEdit(textView, replace: NSRange(location: at, length: 0), with: "\n") }
        textView.setSelectedRange(NSRange(location: exit.caret, length: 0))
        textView.scrollRangeToVisible(textView.selectedRange())
        return true
    }

    // MARK: - Image Embed Activation

    func filterImageEmbedActiveTokens(parsed: ParsedDocument, text: NSString, selectionLocation: Int) {
        let activeImageEmbedIndex = imageEmbedToken(
            at: selectionLocation,
            parsed: parsed,
            in: text
        )?.index

        for (idx, token) in parsed.tokens.enumerated() where token.kind == .imageEmbed {
            if idx != activeImageEmbedIndex {
                activeTokenIndices.remove(idx)
            } else {
                activeTokenIndices.insert(idx)
            }
        }
    }

    func resetImageEmbedState() {
        isImageEmbedActive = false
    }
}
