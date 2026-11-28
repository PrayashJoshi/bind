// Modified by Bind from swift-markdown-engine (Apache-2.0).
// See Packages/BindMarkdownEngine/FORK.md for the changes.

//
//  NativeTextView+PasteHandling.swift
//  MarkdownEngine
//
//  Created by Luca Chen on 16.03.26.
//
//

import AppKit

extension NativeTextView {
    private static let pastableTextExtensions: Set<String> = [
        "md", "markdown", "mdown", "mkd", "txt", "text"
    ]

    override func paste(_ sender: Any?) {
        guard isEditable else {
            super.paste(sender)
            return
        }

        let pasteboard = NSPasteboard.general

        if let imageEmbed = onPasteImage?(pasteboard), !imageEmbed.isEmpty {
            insertBlockEmbed(imageEmbed)
            return
        }

        if let linked = linkedSelection(from: pasteboard) {
            insertPasted(linked, replacementRange: selectedRange())
            return
        }
        if pasteURLAwaitingTitle(from: pasteboard) { return }

        // Our own copy: prefer the private raw-markdown flavor so an in-app
        // copy→paste round-trips byte-exact. The derived HTML flavor is lossy
        // (e.g. the HTML renderer drops the `|UUID` of a wiki link), so this
        // must win over the HTML branch below.
        if let ownMarkdown = pasteboard.string(forType: MarkdownPasteboardWriter.markdownType) {
            let sanitized = sanitizePastedText(ownMarkdown)
            if !sanitized.isEmpty {
                insertPreservingBlockquote(sanitized)
                return
            }
        }

        // Rich paste: convert an HTML flavor (Claude, browsers, Word, Notion)
        // into Markdown so lists, headings, tables, and inline formatting
        // survive — the Obsidian-style incoming direction. Only run the
        // converter when the HTML actually carries block-level structure;
        // inline-only HTML (VS Code's per-line <div>s, a casually copied bold
        // word or link) would otherwise lose code indentation or gain stray
        // markdown, so we let it fall through to the clean plain-text flavor.
        if let html = pasteboard.string(forType: .html),
           Self.htmlHasBlockStructure(html),
           let markdown = HTMLToMarkdownConverter.markdown(fromHTML: html) {
            let sanitized = sanitizePastedText(markdown)
            if !sanitized.isEmpty {
                insertPreservingBlockquote(sanitized)
                return
            }
        }

        if let pasted = pasteboard.string(forType: .string) {
            let sanitized = sanitizePastedText(pasted)
            if !sanitized.isEmpty {
                insertPreservingBlockquote(sanitized)
                return
            }
        }

        if let fileText = textFromPastedFileURL(pasteboard: pasteboard) {
            let sanitized = sanitizePastedText(fileText)
            if !sanitized.isEmpty {
                insertPreservingBlockquote(sanitized)
                return
            }
        }

        pasteAsPlainText(sender)
    }

    /// Bind fork: a URL pasted over selected prose links those words. Syntax is left alone: code stays literal
    /// and a link keeps its own target.
    private func linkedSelection(from pasteboard: NSPasteboard) -> String? {
        let selection = selectedRange()
        guard selection.length > 0, let pasted = pasteboard.string(forType: .string),
              let linked = Self.markdownLink(title: (string as NSString).substring(with: selection), url: pasted) else { return nil }
        let syntax: [MarkdownTokenKind] = [.codeBlock, .inlineCode, .inlineLatex, .blockLatex, .link, .wikiLink, .imageEmbed, .imageLink]
        let tokens = (delegate as? NativeTextViewCoordinator)?.parsedDocument(for: string).tokens ?? []
        return tokens.contains { syntax.contains($0.kind) && NSIntersectionRange($0.range, selection).length > 0 } ? nil : linked
    }

    /// Bind fork: a URL pasted at the caret becomes `[|](url)`, ready for a title. The wrap comes a turn later so
    /// it is its own undo step: ⌘Z leaves the plain URL. Nothing wraps inside syntax, or where a `(` or `[` says
    /// the user is writing the link by hand.
    private func pasteURLAwaitingTitle(from pasteboard: NSPasteboard) -> Bool {
        let caret = selectedRange()
        guard caret.length == 0, let pasted = pasteboard.string(forType: .string),
              let linked = Self.markdownLink(title: "", url: pasted) else { return false }
        let ns = string as NSString
        if caret.location > 0, "([<".utf16.contains(ns.character(at: caret.location - 1)) { return false }
        let syntax: [MarkdownTokenKind] = [.codeBlock, .inlineCode, .inlineLatex, .blockLatex, .link, .wikiLink, .imageEmbed, .imageLink]
        let tokens = (delegate as? NativeTextViewCoordinator)?.parsedDocument(for: string).tokens ?? []
        if tokens.contains(where: { syntax.contains($0.kind) && caret.location > $0.range.location && caret.location <= NSMaxRange($0.range) }) { return false }

        let url = pasted.trimmingCharacters(in: .whitespacesAndNewlines)
        insertPasted(url, replacementRange: caret)
        let inserted = NSRange(location: caret.location, length: (url as NSString).length)
        DispatchQueue.main.async { [weak self] in
            guard let self, selectedRange().location == NSMaxRange(inserted),
                  NSMaxRange(inserted) <= (string as NSString).length,
                  (string as NSString).substring(with: inserted) == url else { return }
            MarkdownLists.performEdit(self, replace: inserted, with: linked)
            setSelectedRange(NSRange(location: caret.location + 1, length: 0))
            undoManager?.setActionName("Link")
        }
        return true
    }

    /// `[title](url)`, or nil unless `url` is one web address and `title` is words on one line.
    static func markdownLink(title: String, url: String) -> String? {
        let address = url.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let scheme = URL(string: address)?.scheme?.lowercased(), scheme == "http" || scheme == "https",
              address.rangeOfCharacter(from: .whitespacesAndNewlines) == nil,
              title.rangeOfCharacter(from: CharacterSet(charactersIn: "[]\n\r")) == nil, !title.contains("://") else { return nil }
        // Parentheses would close the Markdown target early.
        let target = address.replacingOccurrences(of: "(", with: "%28").replacingOccurrences(of: ")", with: "%29")
        return "[\(title)](\(target))"
    }

    /// Insert pasted content as its own coalescing-fenced undo step: the paste
    /// enters via `insertText` (the typing path), so without fences before and
    /// after, the next edit coalesces into it and one Cmd+Z reverts both.
    private func insertPasted(_ text: String, replacementRange: NSRange) {
        breakUndoCoalescing()
        insertText(text, replacementRange: replacementRange)
        undoManager?.setActionName("Paste")
        breakUndoCoalescing()
    }

    /// Insert pasted text, extending the `>` prefix to every line when the
    /// caret sits on a blockquote line — so a multi-line paste stays quoted
    /// instead of only its first line landing after the existing marker.
    private func insertPreservingBlockquote(_ text: String) {
        let sel = selectedRange()
        var prepared = MarkdownLists.blockquoteContinuedPaste(text, at: sel.location, in: string)
        // A paste ENDING in a table row would park the caret inside the table,
        // keeping its raw pipe source on screen. Add a line break so the caret
        // lands on a fresh line below and the table renders immediately.
        if endsInTableRow(prepared) { prepared += "\n" }
        insertPasted(prepared, replacementRange: sel)
    }

    /// Last line looks like a `|…|` table row and no newline follows it yet.
    private func endsInTableRow(_ text: String) -> Bool {
        guard !text.hasSuffix("\n"),
              let lastLine = text.split(separator: "\n", omittingEmptySubsequences: false).last
        else { return false }
        let t = lastLine.trimmingCharacters(in: .whitespaces)
        return t.count >= 3 && t.hasPrefix("|") && t.hasSuffix("|")
    }

    private func insertBlockEmbed(_ embed: String) {
        let sel = selectedRange()
        let nsText = string as NSString
        var prefix = ""
        var suffix = ""
        if sel.location > 0, nsText.character(at: sel.location - 1) != 0x0A {
            prefix = "\n"
        }
        let afterLocation = sel.location + sel.length
        if afterLocation < nsText.length, nsText.character(at: afterLocation) != 0x0A {
            suffix = "\n"
        }
        insertPasted(prefix + embed + suffix, replacementRange: sel)
    }

    /// Reads the textual content of a pasted markdown/text file URL — the
    /// fallback that makes iOS Universal Clipboard pastes useful.
    private func textFromPastedFileURL(pasteboard: NSPasteboard) -> String? {
        let urls = pasteboard.readObjects(forClasses: [NSURL.self], options: nil) as? [URL] ?? []
        for url in urls where url.isFileURL {
            guard Self.pastableTextExtensions.contains(url.pathExtension.lowercased()) else { continue }
            if let s = try? String(contentsOf: url, encoding: .utf8) { return s }
            if let s = try? String(contentsOf: url) { return s }
        }
        return nil
    }

    private func sanitizePastedText(_ s: String) -> String {
        var out = s
        // Normalize pasted bullet glyphs (• ‣ ◦ ·) at line start to Markdown '- ' lists.
        if let bulletRegex = try? NSRegularExpression(pattern: #"^([ \t]*)[•‣◦·][ \t]+"#, options: [.anchorsMatchLines]) {
            let nsRange = NSRange(location: 0, length: (out as NSString).length)
            out = bulletRegex.stringByReplacingMatches(in: out, range: nsRange, withTemplate: "$1- ")
        }
        if let regex = try? NSRegularExpression(pattern: "\\n{3,}") {
            let nsRange = NSRange(location: 0, length: (out as NSString).length)
            out = regex.stringByReplacingMatches(in: out, range: nsRange, withTemplate: "\n\n")
        }
        return out.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    override func validateUserInterfaceItem(_ item: any NSValidatedUserInterfaceItem) -> Bool {
        if item.action == #selector(paste(_:)) {
            let pasteboard = NSPasteboard.general
            if PasteboardImageReader.canPasteImage(from: pasteboard) { return true }
            if textFromPastedFileURL(pasteboard: pasteboard) != nil { return true }
        }
        return super.validateUserInterfaceItem(item)
    }

    // MARK: - HTML structure guard

    /// True when `html` carries block-level structure worth converting to
    /// Markdown — a list, heading, table, blockquote, preformatted block, or
    /// horizontal rule. Inline-only markup (<div>/<span>/<b>/<i>/<a>/<p>) is not
    /// enough: converting it would mangle VS Code's per-line <div> code or turn
    /// a casually copied bold word / link into stray markdown, so those pastes
    /// should fall through to the clean plain-text flavor instead.
    static func htmlHasBlockStructure(_ html: String) -> Bool {
        // "li" included bare: Chromium serializes a within-list selection as
        // naked <li> elements without the ul/ol wrapper (Claude/ChatGPT copies).
        let blockTags = ["ul", "ol", "li", "h1", "h2", "h3", "h4", "h5", "h6",
                         "table", "blockquote", "pre", "hr"]
        for tag in blockTags where openingTagCount(html, tag, stopAfter: 1) > 0 {
            return true
        }
        // Formatted prose (chatbot / web / Word copy): several real paragraphs
        // plus inline formatting. A lone styled word/sentence (≤1 <p>) and
        // VS Code's div/span code (no <p> at all) stay on the plain-text path.
        let inlineTags = ["strong", "em", "b", "i", "code", "mark", "del", "s", "a", "u"]
        if openingTagCount(html, "p", stopAfter: 2) >= 2,
           inlineTags.contains(where: { openingTagCount(html, $0, stopAfter: 1) > 0 }) {
            return true
        }
        return false
    }

    /// Occurrences of an opening `<tag>` / `<tag …>` / `<tag/>` in `html`,
    /// case-insensitive. The boundary check keeps prefixes from matching
    /// (`<p` vs `<pre`, `<b` vs `<br>`, `<s` vs `<span`). Stops counting at
    /// `stopAfter` so callers pay only for the answer they need.
    private static func openingTagCount(_ html: String, _ tag: String, stopAfter: Int) -> Int {
        let needle = "<" + tag
        var count = 0
        var searchRange = html.startIndex..<html.endIndex
        while let r = html.range(of: needle, options: .caseInsensitive, range: searchRange) {
            if r.upperBound < html.endIndex {
                let c = html[r.upperBound]
                if c == ">" || c == "/" || c == " " || c == "\t" || c == "\n" || c == "\r" {
                    count += 1
                    if count >= stopAfter { return count }
                }
            }
            searchRange = r.upperBound..<html.endIndex
        }
        return count
    }
}
