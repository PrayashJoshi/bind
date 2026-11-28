import Foundation

/// Small repair applied ONLY to the streaming trailing block, so half-arrived markdown
/// doesn't flash an ugly intermediate state before the next token lands.
///
/// The motivating case is citations. A link streams in character by character, so for a
/// moment the block ends mid-link — `[p. 2](oak:1` — and cmark, unable to see the closing
/// `)`, renders the destination as plain text. Optimistically closing the dangling link
/// makes only the label show, immediately and stably (the same idea as Streamdown/remend's
/// complete-incomplete-markdown pass).
///
/// This stays small because the wire format is small: a citation destination is `oak:` plus
/// a number, so it contains no spaces to encode, no quote to escape, and is over in one or
/// two deltas. The previous format put a verbatim quote in the URL, which needed both a
/// re-encoding pass (a raw space makes cmark refuse to parse the link at all — permanently,
/// not just while streaming) and a much wider flicker window.
public enum StreamingMarkdownSanitizer {

    /// Destinations that are internal references rather than web links.
    public static let internalScheme = "bind:"
    public static let legacyInternalScheme = "oak:"

    public static func isInternalScheme(_ destination: String) -> Bool {
        destination.hasPrefix(internalScheme) || destination.hasPrefix(legacyInternalScheme)
    }

    /// What the model writes where a citation's label goes.
    public static let citationPlaceholder = "${BIND-SOURCE}"
    public static let legacyCitationPlaceholder = "${OAK-SOURCE}"

    public static func isCitationPlaceholder(_ text: String) -> Bool {
        text == citationPlaceholder || text == legacyCitationPlaceholder
    }

    private static let citationPattern = #"\[\$\{BIND-SOURCE\}\]\(bind:(\d+(?:\s*,\s*\d+)*)(\s*\]|\s*\)|\s*,\s*(?=\[))"#

    /// Small models bend the citation format: `(bind:1]`, `(bind:10, 17]`, or a next citation
    /// starting inside the last one. Each of those becomes well-formed links; cmark would
    /// otherwise show the placeholder raw.
    public static func repairCitations(_ text: String) -> String {
        guard text.contains("](bind:"),
              let regex = try? NSRegularExpression(pattern: citationPattern) else { return text }
        let source = text as NSString
        let repaired = NSMutableString(string: text)
        for match in regex.matches(in: text, range: NSRange(location: 0, length: source.length)).reversed() {
            let numbers = source.substring(with: match.range(at: 1)).split(separator: ",")
                .map { $0.trimmingCharacters(in: .whitespaces) }
            let closer = source.substring(with: match.range(at: 2))
            if numbers.count == 1, closer == ")" { continue }
            let links = numbers.map { "[\(citationPlaceholder)](\(internalScheme)\($0))" }.joined(separator: " ")
            repaired.replaceCharacters(in: match.range, with: closer.contains(",") ? links + " " : links)
        }
        return repaired as String
    }

    /// Models sometimes cite a passage as plain `[14]` or `[1, 2]`. Each of those whose numbers
    /// are all real passages becomes a citation link. Code and math are left alone.
    public static func linkBareCitations(_ text: String, isKnown: (Int) -> Bool) -> String {
        guard text.contains("["),
              let regex = try? NSRegularExpression(pattern: #"(?<![\]\w\\\(])\[(\d+(?:\s*,\s*\d+)*)\](?![\(\[:])"#) else { return text }
        var inFence = false
        var inMath = false
        let lines = text.components(separatedBy: "\n").map { line -> String in
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("```") || trimmed.hasPrefix("~~~") { inFence.toggle(); return line }
            if trimmed == "$$" { inMath.toggle(); return line }
            guard !inFence, !inMath, line.contains("[") else { return line }
            let source = line as NSString
            let linked = NSMutableString(string: line)
            for match in regex.matches(in: line, range: NSRange(location: 0, length: source.length)).reversed() {
                let before = source.substring(to: match.range.location).replacingOccurrences(of: citationPlaceholder, with: "")
                guard before.filter({ $0 == "`" }).count.isMultiple(of: 2),
                      before.filter({ $0 == "$" }).count.isMultiple(of: 2) else { continue }
                let numbers = source.substring(with: match.range(at: 1)).split(separator: ",").compactMap {
                    Int($0.trimmingCharacters(in: .whitespaces))
                }
                guard numbers.allSatisfy(isKnown) else { continue }
                let links = numbers.map { "[\(citationPlaceholder)](\(internalScheme)\($0))" }.joined(separator: " ")
                linked.replaceCharacters(in: match.range, with: links)
            }
            return linked as String
        }
        return lines.joined(separator: "\n")
    }

    /// If `text` ends with an unclosed inline link/image (`…](destination-with-no-closing-paren`),
    /// append the `)` so it renders as a link (label only) instead of flashing the raw
    /// destination. Returns `text` unchanged when there's nothing to close. Append-only safe:
    /// once the real `)` streams in, the last `](` is already closed and this is a no-op.
    public static func completeTrailingLink(_ text: String) -> String {
        // The link being formed is always the LAST `](` in an append-only stream.
        guard let open = text.range(of: "](", options: .backwards) else { return text }
        // Must have an opening `[` for the label before the `]`.
        guard text[..<open.lowerBound].contains("[") else { return text }
        let urlFragment = text[open.upperBound...]
        // Bail if already closed, or if the fragment can't be a bare URL (a space or
        // newline means it's prose / a titled link, not a clean destination).
        guard !urlFragment.isEmpty,
              !urlFragment.contains(")"),
              !urlFragment.contains("("),
              !urlFragment.contains(" "),
              !urlFragment.contains("\n") else { return text }
        return text + ")"
    }
}
