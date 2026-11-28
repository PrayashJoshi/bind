import Foundation
import PDFKit

/// A PDF's own outline (its bookmarks), flattened in reading order. Read once at index time into `outline` in
/// `Index.sqlite`. It gives passages their chapter, the Outline tab its rows, and later the agent its chapters.
/// MVP: no contents-page parsing or heading inference for books without one.
nonisolated enum BookOutline {
    struct Entry: Sendable, Equatable, Identifiable {
        /// Position in reading order, from 0.
        var ordinal: Int
        /// 0 for a top-level entry. At most `maxLevel`.
        var level: Int
        var title: String
        var pageIndex: Int
        /// The page before the next entry at the same or a higher level; the last runs to the end of the book.
        var pageEnd: Int
        var id: Int { ordinal }

        func contains(_ page: Int) -> Bool { pageIndex <= page && page <= pageEnd }
    }

    /// A book's entries and each page's chapter path (empty when it has no outline).
    struct Read: Sendable { var entries: [Entry]; var chapters: [String?] }

    static let maxLevel = 3
    /// Stored with each PDF's index state. Raising it re-reads every PDF's outline and chapter headings, not its text.
    static let version = 1
    /// "II. Data Structures › 2. An Array of Sequences": the top two levels.
    static let separator = " › "

    /// Entries without a destination page are skipped (their children are kept). Deeper than four levels is dropped.
    static func read(_ document: PDFDocument) -> [Entry] {
        guard let root = document.outlineRoot else { return [] }
        var flat: [(level: Int, title: String, page: Int)] = []
        func walk(_ node: PDFOutline, level: Int) {
            guard level <= maxLevel else { return }
            for index in 0..<node.numberOfChildren {
                guard let child = node.child(at: index) else { continue }
                let title = (child.label ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                if let page = child.destination?.page ?? (child.action as? PDFActionGoTo)?.destination.page, !title.isEmpty {
                    let index = document.index(for: page)
                    if index != NSNotFound { flat.append((level, title, index)) }
                }
                walk(child, level: level + 1)
            }
        }
        walk(root, level: 0)
        return ranged(flat, pageCount: document.pageCount)
    }

    /// Gives each entry its page range.
    static func ranged(_ flat: [(level: Int, title: String, page: Int)], pageCount: Int) -> [Entry] {
        let last = max(0, pageCount - 1)
        return flat.indices.map { index in
            let entry = flat[index]
            let next = flat[(index + 1)...].first { $0.level <= entry.level }
            let end = next.map { max(entry.page, $0.page - 1) } ?? last
            return Entry(ordinal: index, level: entry.level, title: entry.title, pageIndex: entry.page, pageEnd: min(max(entry.page, end), last))
        }
    }

    /// Each page's chapter path, by position: the containing top-level entry and the containing entry under it.
    /// Nil before the first entry.
    static func chapterPaths(_ entries: [Entry], pageCount: Int) -> [String?] {
        var top = [String?](repeating: nil, count: pageCount), second = top
        var topOrdinal = [Int](repeating: -1, count: pageCount)
        for entry in entries where entry.level == 0 {
            for page in clamped(entry, pageCount) { top[page] = entry.title; topOrdinal[page] = entry.ordinal }
        }
        for entry in entries where entry.level == 1 {
            for page in clamped(entry, pageCount) where topOrdinal[page] < entry.ordinal { second[page] = entry.title }
        }
        return (0..<pageCount).map { page in
            guard let chapter = top[page] else { return nil }
            return second[page].map { chapter + separator + $0 } ?? chapter
        }
    }

    /// One page's chapter path, for a page recognized after indexing.
    static func chapterPath(_ entries: [Entry], page: Int) -> String? {
        guard let chapter = entries.last(where: { $0.level == 0 && $0.contains(page) }) else { return nil }
        let section = entries.last { $0.level == 1 && $0.ordinal > chapter.ordinal && $0.contains(page) }
        return section.map { chapter.title + separator + $0.title } ?? chapter.title
    }

    /// The deepest entry the page is in: the last one, in reading order, that starts at or before it.
    static func current(_ entries: [Entry], page: Int) -> Entry? {
        entries.last { $0.pageIndex <= page && page <= $0.pageEnd }
    }

    /// The chapter a page is in, for "near" searches and the context block: the section under the top level when
    /// it is a real chapter (`chapterMinPages` or more, as in a book whose top level is its parts), otherwise the
    /// top-level entry. Nil before the first entry.
    static func chapter(_ entries: [Entry], page: Int) -> Entry? {
        guard let top = entries.last(where: { $0.level == 0 && $0.contains(page) }) else { return nil }
        let section = entries.last { $0.level == 1 && $0.ordinal > top.ordinal && $0.contains(page) }
        if let section, section.pageEnd - section.pageIndex + 1 >= chapterMinPages { return section }
        return top
    }

    static let chapterMinPages = 8

    /// What the agent asked for as `chapter`: a number ("4" matches "4. Text…" or "Chapter 4"), or words from a
    /// title. The shallowest match wins, then the first.
    static func find(_ query: String, in entries: [Entry]) -> Entry? {
        let wanted = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !wanted.isEmpty else { return nil }
        let candidates: [Entry]
        if let number = Int(wanted) {
            let pattern = "^(chapter|part|section)?\\s*\(number)(?![0-9])"
            candidates = entries.filter { $0.title.range(of: pattern, options: [.regularExpression, .caseInsensitive]) != nil }
        } else {
            candidates = entries.filter { $0.title.localizedCaseInsensitiveContains(wanted) }
        }
        return candidates.min { ($0.level, $0.ordinal) < ($1.level, $1.ordinal) }
    }

    /// The entries above one, outermost first.
    static func ancestors(of entry: Entry, in entries: [Entry]) -> [Entry] {
        var chain: [Entry] = [], level = entry.level
        for candidate in entries[..<entry.ordinal].reversed() where candidate.level < level {
            chain.insert(candidate, at: 0)
            level = candidate.level
            if level == 0 { break }
        }
        return chain
    }

    private static func clamped(_ entry: Entry, _ pageCount: Int) -> Range<Int> {
        guard pageCount > 0 else { return 0..<0 }
        let from = min(max(entry.pageIndex, 0), pageCount - 1)
        return from..<(min(max(entry.pageEnd, from), pageCount - 1) + 1)
    }
}
