import Foundation
import os

/// What the agent's path needs to know about an indexed book besides its text: printed page labels and the
/// outline. Read once per source from the index (off main) and kept, so citations, `read`, `search_document`
/// and the context block do no PDF work. Dropped when the book's text changes, and read again on next use.
nonisolated struct BookInfo: Sendable, Equatable {
    var labels: PageLabels
    var outline: [BookOutline.Entry]

    var pageCount: Int { labels.pageCount }

    /// "xii (12 of 770)" where the printed label differs from the position, otherwise "12 of 770".
    func pageHeading(_ index: Int) -> String {
        let label = labels.display(index), position = String(index + 1)
        return label == position ? "\(position) of \(pageCount)" : "\(label) (\(position) of \(pageCount))"
    }

    /// The printed label, only where it differs from the position.
    func printedLabel(_ index: Int) -> String? {
        let label = labels.display(index)
        return label == String(index + 1) ? nil : label
    }

    /// The pages "near" a page: its chapter, or ±5% of the book without one.
    func nearRange(_ page: Int) -> ClosedRange<Int> {
        if let chapter = BookOutline.chapter(outline, page: page) { return chapter.pageIndex...chapter.pageEnd }
        let reach = max(1, pageCount / 20)
        return max(0, page - reach)...min(max(0, pageCount - 1), page + reach)
    }
}

nonisolated final class BookInfoCache: Sendable {
    static let shared = BookInfoCache(database: IndexingService.shared.database)

    private let database: IndexDatabase
    /// Books by source, and how many times the book's text has changed, so a read that a change overtook isn't kept.
    private struct State { var books: [UUID: BookInfo] = [:]; var changes: [UUID: Int] = [:] }
    private let cache = OSAllocatedUnfairLock(initialState: State())

    init(database: IndexDatabase) {
        self.database = database
        let changes = database.pageTextChanges()
        Task.detached(priority: .utility) { [cache] in
            for await id in changes {
                cache.withLock { $0.books[id] = nil; $0.changes[id, default: 0] += 1 }
            }
        }
    }

    /// Nil when the source isn't indexed yet: callers then use page positions and no outline.
    func info(_ sourceID: UUID?) async -> BookInfo? {
        guard let sourceID else { return nil }
        let (cached, seen) = cache.withLock { ($0.books[sourceID], $0.changes[sourceID] ?? 0) }
        if let cached { return cached }
        async let labels = try? database.pageLabels(sourceID: sourceID)
        async let outline = try? database.outline(sourceID: sourceID)
        let (found, entries) = await (labels ?? [], outline ?? [])
        guard !found.isEmpty else { return nil }
        let info = BookInfo(labels: PageLabels(found), outline: entries)
        cache.withLock { if ($0.changes[sourceID] ?? 0) == seen { $0.books[sourceID] = info } }
        return info
    }
}
