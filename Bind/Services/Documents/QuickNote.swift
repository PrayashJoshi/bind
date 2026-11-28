import Foundation

/// What a quick note starts as and what it is called. Pure, so the rules can be read and tested in one place.
nonisolated enum QuickNote {
    static let maxNameLength = 80

    /// `about::` links the document being read. The H1 is last, so the caret starts in the title.
    static func starter(about target: String?) -> String {
        target.map { "about:: [[\($0)]]\n\n# " } ?? "# "
    }

    /// A note made for a name opens with that name as its title. Links use this now, new notes in branch 1.5.
    static func starter(title: String) -> String { "# \(title)\n\n" }

    /// A source's bare link name. Where two sources share it, `SourceNameIndex.linkTarget` adds folders.
    static func linkTarget(for source: NamedSource) -> String {
        source.kind == .markdown ? source.name : source.fileName
    }

    /// Any line the starter didn't bring, other than a `key::` header. Only this makes a draft worth a file.
    static func hasWriting(_ text: String, starter: String) -> Bool {
        func trim(_ line: Substring) -> String { line.trimmingCharacters(in: .whitespaces) }
        let ignored = Set(starter.split(whereSeparator: \.isNewline).map(trim))
        return text.split(whereSeparator: \.isNewline).contains { line in
            let trimmed = trim(line)
            return !trimmed.isEmpty && !ignored.contains(trimmed) && !isHeaderLine(trimmed)
        }
    }

    /// `key:: value`, the header form Bind writes above a note's title.
    static func isHeaderLine(_ line: some StringProtocol) -> Bool {
        guard let colons = line.range(of: "::") else { return false }
        let key = line[..<colons.lowerBound]
        return !key.isEmpty && key.allSatisfy { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" }
    }

    /// The first H1 as a file name, or nil when it is empty.
    static func title(in text: String) -> String? {
        MarkdownHeadings.scan(text).first { $0.level == 1 }.flatMap { fileName(from: $0.title) }
    }

    /// Strips what a name can't hold and cuts it to length. Shared with the title rule for new notes in branch 1.5.
    static func fileName(from title: String) -> String? {
        var name = title
        for character in ["/", "\\", ":"] { name = name.replacingOccurrences(of: character, with: "") }
        while name.contains("..") { name = name.replacingOccurrences(of: "..", with: ".") }
        name = String(name.prefix(maxNameLength)).trimmingCharacters(in: .whitespacesAndNewlines)
        return name.isEmpty || name == "." ? nil : name
    }

    /// Whether clicking a missing link may make a note of this name. A long name is prose that slipped through
    /// the parser, and `/` would mean creating folders, which links never do.
    static func canCreate(named name: String) -> Bool {
        name.count <= maxNameLength && !name.contains("/") && !name.contains("\\") && !name.contains("..")
    }

    // MARK: about::

    nonisolated struct TextEdit: Equatable, Sendable {
        var range: NSRange
        var text: String

        func applied(to text: String) -> String { (text as NSString).replacingCharacters(in: range, with: self.text) }
    }

    /// Where the reader is, as what follows `#` in a link. Page numbers are 1-based, and a note's own title adds nothing.
    static func fragment(at position: ReadingPosition, in text: String?, name: String) -> String {
        switch position {
        case .pdf(let pageIndex, _, _):
            return "#page=\(pageIndex + 1)"
        case .text(let offset):
            guard let text, let heading = MarkdownHeadings.path(at: offset, in: text).last,
                  heading.caseInsensitiveCompare(name) != .orderedSame,
                  heading.rangeOfCharacter(from: CharacterSet(charactersIn: "#|[]")) == nil else { return "" }
            return "#\(heading)"
        case .web:
            return ""
        }
    }

    /// The edit that adds `[[target]]` to a note's `about::` line, or nil when it is already there. The line sits
    /// above the title and holds a comma list. A link with a page or heading replaces a bare link to the same
    /// file, and a different page of it is added.
    static func aboutEdit(adding target: String, to text: String) -> TextEdit? {
        let ns = text as NSString
        guard let link = LinkParser.links(in: "[[\(target)]]").first else { return nil }
        var location = frontmatterEnd(ns)
        while location < ns.length {
            let line = ns.lineRange(for: NSRange(location: location, length: 0))
            let content = ns.substring(with: line).trimmingCharacters(in: .newlines)
            if content.hasPrefix("about::") { return aboutEdit(adding: link, target: target, line: content, at: location) }
            guard content.trimmingCharacters(in: .whitespaces).isEmpty || isHeaderLine(content) else { break }
            location = NSMaxRange(line)
        }
        let opensLine = location == 0 || ns.character(at: location - 1) == 10
        return TextEdit(range: NSRange(location: location, length: 0), text: "\(opensLine ? "" : "\n")about:: [[\(target)]]\n\n")
    }

    private static func aboutEdit(adding link: ParsedLink, target: String, line: String, at start: Int) -> TextEdit? {
        let existing = LinkParser.links(in: line).filter { LinkKey.make($0.target) == LinkKey.make(link.target) }
        if existing.contains(where: { $0.heading == link.heading && $0.page == link.page }) { return nil }
        if link.heading != nil || link.page != nil, let bare = existing.first(where: { $0.heading == nil && $0.page == nil }) {
            return TextEdit(range: NSRange(location: start + bare.range.location, length: bare.range.length), text: "[[\(target)]]")
        }
        let kept = line.trimmingCharacters(in: .whitespaces)
        let length = (line as NSString).length, keptLength = (kept as NSString).length
        return TextEdit(range: NSRange(location: start + keptLength, length: length - keptLength),
                        text: kept == "about::" ? " [[\(target)]]" : ", [[\(target)]]")
    }

    /// Past a `---` block at the very top, which must stay first to stay frontmatter.
    private static func frontmatterEnd(_ ns: NSString) -> Int {
        guard ns.hasPrefix("---\n") else { return 0 }
        var location = 4
        while location < ns.length {
            let line = ns.lineRange(for: NSRange(location: location, length: 0))
            let content = ns.substring(with: line).trimmingCharacters(in: .newlines)
            if content == "---" || content == "..." { return NSMaxRange(line) }
            location = NSMaxRange(line)
        }
        return 0
    }

    static func untitledName(at date: Date, calendar: Calendar = .current) -> String {
        let c = calendar.dateComponents([.year, .month, .day, .hour, .minute], from: date)
        return String(format: "Untitled %04d-%02d-%02d %02d.%02d", c.year ?? 0, c.month ?? 0, c.day ?? 0, c.hour ?? 0, c.minute ?? 0)
    }
}

extension SourceNameIndex {
    /// Links find notes by name, so a name another source uses would make them ambiguous.
    func isNameFree(_ name: String, for id: UUID) -> Bool {
        switch resolve(name, from: nil) {
        case .missing: return true
        case .found(let source): return source.id == id
        case .ambiguous: return false
        }
    }
}
