import Foundation
import PDFKit

/// Printed page labels (`PDFPage.label`, such as "xii" or "45") against page positions. A label is used only
/// when it is present and names one page; otherwise the position stands in.
nonisolated struct PageLabels: Sendable, Equatable {
    /// One entry per page, by position.
    let labels: [String?]
    private let unique: [String: Int]

    init(_ labels: [String?]) {
        self.labels = labels
        var seen: [String: Int] = [:], repeated = Set<String>()
        for (index, label) in labels.enumerated() {
            guard let key = label.map(Self.key), !key.isEmpty else { continue }
            if seen.updateValue(index, forKey: key) != nil { repeated.insert(key) }
        }
        unique = seen.filter { !repeated.contains($0.key) }
    }

    private static func key(_ label: String) -> String { label.trimmingCharacters(in: .whitespaces).lowercased() }

    var pageCount: Int { labels.count }

    /// What the reader typed into "go to page": a printed label first, then a 1-based position.
    func pageIndex(for input: String) -> Int? {
        let typed = Self.key(input)
        if let index = unique[typed] { return index }
        guard let number = Int(typed), number >= 1, number <= pageCount else { return nil }
        return number - 1
    }

    /// The label to show for a page: its printed label, or its 1-based position when that is missing or repeated.
    func display(_ index: Int) -> String {
        guard labels.indices.contains(index), let label = labels[index], unique[Self.key(label)] == index else { return String(index + 1) }
        return label
    }

    /// "of 770 (Cover to 742)", or "of 770" when the labels are just the positions.
    var rangeDescription: String {
        guard let last = labels.indices.last else { return "" }
        let (from, to) = (display(0), display(last))
        return from == "1" && to == String(pageCount) ? "of \(pageCount)" : "of \(pageCount) (\(from) to \(to))"
    }
}

/// One match of a find query: a range in a page's readable text.
nonisolated struct PDFFindHit: Sendable, Equatable {
    var page: Int
    var range: NSRange
}

nonisolated enum PDFFinder {
    /// Matches in page order. From the index when the book is indexed, which is its readable text, so it works on
    /// recognized pages; otherwise from the text layer of a background document.
    /// MVP: no result list with snippets. Matching is by word and word prefix, as the index matches.
    static func hits(_ query: String, sourceID: UUID, url: URL?, search: SearchService) async -> [PDFFindHit] {
        if (try? await search.isIndexed(sourceID)) == true {
            return (try? await search.find(query, in: sourceID)) ?? []
        }
        guard let url else { return [] }
        return await Task.detached(priority: .userInitiated) {
            guard let document = PDFDocument(url: url) else { return [] }
            return document.findString(query, withOptions: [.caseInsensitive, .diacriticInsensitive]).compactMap { selection in
                guard let page = selection.pages.first, selection.numberOfTextRanges(on: page) > 0 else { return nil }
                return PDFFindHit(page: document.index(for: page), range: selection.range(at: 0, on: page))
            }
        }.value
    }
}
