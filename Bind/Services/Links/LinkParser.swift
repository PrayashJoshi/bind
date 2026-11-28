import Foundation

nonisolated struct ParsedLink: Sendable, Equatable {
    /// The whole token (`![[…]]` included), UTF-16.
    var range: NSRange
    /// "Note" or "Paper.pdf", before `#` and `|`.
    var target: String
    /// "Heading" from `#Heading`.
    var heading: String?
    /// 12 from `#page=12`.
    var page: Int?
    /// From `|label`. A number on an embed is a width, so it is dropped.
    var label: String?
    var isEmbed: Bool
}

/// Finds `[[…]]` and `![[…]]` in Markdown. A hand scanner over UTF-16 (no regex): it runs on every index job.
/// Skips fenced blocks and inline code. A token ends at the first `]]` on its own line, a nearer `[[` takes over,
/// and a space just inside the brackets means prose. The engine's `InlineParser` follows the same rule.
nonisolated enum LinkParser {
    static func links(in text: String) -> [ParsedLink] {
        guard text.contains("[[") else { return [] }
        let u = Array(text.utf16)
        var links: [ParsedLink] = []
        var fence: String?
        var lineStart = 0
        while lineStart < u.count {
            var lineEnd = lineStart
            while lineEnd < u.count, u[lineEnd] != 10, u[lineEnd] != 13 { lineEnd += 1 }
            if let marker = fenceMarker(u, lineStart, lineEnd) {
                if fence == nil { fence = marker } else if fence == marker { fence = nil }
            } else if fence == nil {
                scanLine(u, lineStart, lineEnd, into: &links)
            }
            lineStart = lineEnd + 1
        }
        return links
    }

    /// A `[[…]]` holding `://` is a web address, not a note. Only `http` and `https` open: a note can come from anywhere.
    static func isWeb(_ target: String) -> Bool { target.contains("://") }

    static func webURL(_ target: String) -> URL? {
        guard let url = URL(string: target.trimmingCharacters(in: .whitespaces)),
              let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" else { return nil }
        return url
    }

    private static let backtick: UInt16 = 96, tilde: UInt16 = 126, bracket: UInt16 = 91, close: UInt16 = 93, bang: UInt16 = 33

    /// "```" or "~~~" after up to any number of leading spaces (the rule `MarkdownHeadings` uses).
    private static func fenceMarker(_ u: [UInt16], _ start: Int, _ end: Int) -> String? {
        var i = start
        while i < end, u[i] == 32 { i += 1 }
        guard i + 3 <= end else { return nil }
        let c = u[i]
        guard c == backtick || c == tilde, u[i + 1] == c, u[i + 2] == c else { return nil }
        return c == backtick ? "```" : "~~~"
    }

    private static func scanLine(_ u: [UInt16], _ start: Int, _ end: Int, into links: inout [ParsedLink]) {
        var i = start
        while i < end {
            let c = u[i]
            if c == backtick {
                var run = 1
                while i + run < end, u[i + run] == backtick { run += 1 }
                i = closingRun(u, from: i + run, end: end, length: run) ?? (i + run)
            } else if c == bracket, i + 1 < end, u[i + 1] == bracket {
                guard let closeAt = closeIndex(u, from: i + 2, end: end) else { i += 1; continue }
                let isEmbed = i > start && u[i - 1] == bang
                let from = isEmbed ? i - 1 : i
                if let link = parse(u, content: i + 2..<closeAt, range: NSRange(location: from, length: closeAt + 2 - from), isEmbed: isEmbed) {
                    links.append(link)
                }
                i = closeAt + 2
            } else {
                i += 1
            }
        }
    }

    /// Index just past the next run of exactly `length` backticks, or nil (an unclosed span is literal text).
    private static func closingRun(_ u: [UInt16], from: Int, end: Int, length: Int) -> Int? {
        var i = from
        while i < end {
            if u[i] == backtick {
                var run = 1
                while i + run < end, u[i + run] == backtick { run += 1 }
                if run == length { return i + run }
                i += run
            } else { i += 1 }
        }
        return nil
    }

    private static func closeIndex(_ u: [UInt16], from: Int, end: Int) -> Int? {
        var i = from
        while i + 1 < end {
            if u[i] == bracket, u[i - 1] == bracket { return nil }
            if u[i] == close, u[i + 1] == close {
                let padded = i > from && (isBlank(u[from]) || isBlank(u[i - 1]))
                return padded ? nil : i
            }
            i += 1
        }
        return nil
    }

    private static func isBlank(_ c: UInt16) -> Bool { c == 32 || c == 9 }

    private static func parse(_ u: [UInt16], content: Range<Int>, range: NSRange, isEmbed: Bool) -> ParsedLink? {
        let raw = String(decoding: u[content], as: UTF16.self)
        let (head, label) = split(raw, at: "|")
        let (target, fragment) = split(head, at: "#")
        let name = target.trimmingCharacters(in: .whitespaces)
        guard !name.isEmpty else { return nil }
        var link = ParsedLink(range: range, target: name, heading: nil, page: nil, label: nil, isEmbed: isEmbed)
        if let fragment = fragment?.trimmingCharacters(in: .whitespaces), !fragment.isEmpty {
            if fragment.lowercased().hasPrefix("page="), let page = Int(fragment.dropFirst(5).trimmingCharacters(in: .whitespaces)) {
                link.page = page
            } else {
                link.heading = fragment
            }
        }
        if let label = label?.trimmingCharacters(in: .whitespaces), !label.isEmpty,
           !(isEmbed && label.allSatisfy { $0.isNumber || $0 == "x" }) {
            link.label = label
        }
        return link
    }

    private static func split(_ s: String, at separator: Character) -> (String, String?) {
        guard let i = s.firstIndex(of: separator) else { return (s, nil) }
        return (String(s[..<i]), String(s[s.index(after: i)...]))
    }
}
