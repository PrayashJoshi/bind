import Foundation

/// ATX headings of a Markdown text, ignoring fenced code. Pure and engine-free: the indexer, anchors and the
/// surface all read headings through this one scanner.
nonisolated enum MarkdownHeadings {
    struct Heading: Equatable, Sendable {
        var level: Int
        var title: String
        /// Titles from the top-level ancestor down to this heading.
        var path: [String]
        /// The heading's line, without its trailing newline.
        var line: NSRange
        /// Where the line starts including the newline (sections begin here).
        var lineStart: Int { line.location }
    }

    static func scan(_ text: String) -> [Heading] { scan(text as NSString) }

    static func scan(_ ns: NSString) -> [Heading] {
        var headings: [Heading] = []
        var stack: [(level: Int, title: String)] = []
        var fence: String?
        var location = 0
        while location < ns.length {
            let full = ns.lineRange(for: NSRange(location: location, length: 0))
            let content = ns.substring(with: full).trimmingCharacters(in: .newlines)
            let trimmed = content.drop(while: { $0 == " " })
            if let marker = ["```", "~~~"].first(where: { trimmed.hasPrefix($0) }) {
                if fence == nil { fence = marker } else if fence == marker { fence = nil }
            } else if fence == nil, let (level, title) = parse(content) {
                while let last = stack.last, last.level >= level { stack.removeLast() }
                stack.append((level, title))
                headings.append(Heading(level: level, title: title, path: stack.map(\.title),
                                        line: NSRange(location: full.location, length: (content as NSString).length)))
            }
            location = NSMaxRange(full)
        }
        return headings
    }

    /// The heading path in force at a UTF-16 offset (empty before the first heading).
    static func path(at offset: Int, in text: String) -> [String] {
        scan(text).last(where: { $0.lineStart <= offset })?.path ?? []
    }

    /// The heading line for a path. The last element matches first (case-insensitively); the full path breaks ties.
    static func range(of path: [String], in text: String) -> NSRange? {
        guard let last = path.last?.lowercased() else { return nil }
        let matches = scan(text).filter { $0.title.lowercased() == last }
        let wanted = path.map { $0.lowercased() }
        return (matches.first { $0.path.map { $0.lowercased() } == wanted } ?? matches.first)?.line
    }

    private static func parse(_ line: String) -> (Int, String)? {
        var level = 0
        for c in line { if c == "#" { level += 1 } else { break } }
        guard (1...6).contains(level), line.dropFirst(level).first == " " else { return nil }
        return (level, line.dropFirst(level).trimmingCharacters(in: .whitespaces))
    }
}
