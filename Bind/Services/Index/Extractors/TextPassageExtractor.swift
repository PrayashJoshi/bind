import Foundation

/// Markdown and plain text. Splits on ATX headings (ignoring fenced code) and tracks the heading path.
nonisolated struct TextPassageExtractor: PassageExtractor {
    let version = 3   // 3: notes also gain link rows

    func extract(_ source: SourceRecord, url: URL) async throws -> [ExtractedPassage] {
        let text = try Extractors.readText(url)
        return source.kind == .markdown ? Self.markdown(text) : Extractors.passages(of: text as NSString, in: NSRange(location: 0, length: (text as NSString).length), heading: nil)
    }

    static func markdown(_ text: String) -> [ExtractedPassage] {
        let ns = text as NSString
        var sections: [(path: [String], range: NSRange)] = []
        var path: [String] = []
        var sectionStart = 0
        for heading in MarkdownHeadings.scan(ns) {
            if heading.lineStart > sectionStart { sections.append((path, NSRange(location: sectionStart, length: heading.lineStart - sectionStart))) }
            path = heading.path
            sectionStart = heading.lineStart
        }
        if ns.length > sectionStart { sections.append((path, NSRange(location: sectionStart, length: ns.length - sectionStart))) }
        return sections.flatMap { section in
            Extractors.passages(of: ns, in: section.range, heading: section.path.isEmpty ? nil : section.path.joined(separator: " › "))
        }
    }
}
