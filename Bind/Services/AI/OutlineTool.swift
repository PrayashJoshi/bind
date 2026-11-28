import Foundation

/// The book's own outline: chapters with their printed page ranges, so the agent can find a chapter and read it
/// (`read` with `chapter` or `pages`) instead of guessing pages. Read-only, from the index, no PDF work.
nonisolated public struct OutlineTool: AgentTool, Sendable {
    public let name = "outline"
    public let description = """
        List the outline (table of contents) of the PDF in view or of an open PDF tab: chapter titles with their \
        printed page ranges and 1-based positions. Two levels by default; `depth` up to 4. Use it to find a chapter, \
        then read it with `read` (`chapter` or `pages`).
        """

    static let maxDepth = 4
    private let targets: WorkspaceTargets
    private var bookInfo: @Sendable (UUID?) async -> BookInfo? = { await BookInfoCache.shared.info($0) }

    public var inputSchema: [String: Any] {
        [
            "type": "object",
            "properties": [
                "tab_id": ["type": "string", "description": "Optional tab index, ID, or title. Defaults to the document in view."],
                "depth": ["type": "integer", "description": "Levels to list, 1 to 4 (default 2)."]
            ]
        ]
    }

    public init(targets: WorkspaceTargets) {
        self.targets = targets
    }

    /// For tests: replaces the book info.
    init(targets: WorkspaceTargets, bookInfo: @escaping @Sendable (UUID?) async -> BookInfo?) {
        self.targets = targets
        self.bookInfo = bookInfo
    }

    public func execute(input: ToolInput, context: ToolExecutionContext) async throws -> ToolOutput {
        let reachable = await targets.current()
        let target: DocumentToolTarget?
        if let query = input["tab_id"]?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), !query.isEmpty {
            target = Int(query).flatMap { reachable.all.indices.contains($0) ? reachable.all[$0] : nil }
                ?? reachable.all.first { $0.itemId.lowercased() == query || $0.title.lowercased() == query }
                ?? reachable.all.first { $0.title.lowercased().contains(query) }
        } else {
            target = reachable.active
        }
        guard let target else { return .error("No document is in view. Pass tab_id to name an open PDF.") }
        guard target.kind == .pdf else { return .error("\"\(target.title)\" isn't a PDF. Only PDFs have an outline here.") }
        guard let book = await bookInfo(target.sourceID) else {
            return .error("\"\(target.title)\" is still being indexed, so its outline isn't available yet. Try search_document.")
        }
        guard !book.outline.isEmpty else {
            return .success("\"\(target.title)\" has no outline. Use search_document to find what you need, then read those pages.")
        }
        let depth = min(max(input.int(forKey: "depth") ?? 2, 1), Self.maxDepth)
        let here = target.readerPage.flatMap { BookOutline.current(book.outline, page: $0) }
        let reading = here.map { [$0] + BookOutline.ancestors(of: $0, in: book.outline) }.map { Set($0.map(\.ordinal)) } ?? []
        var lines = ["Outline of \"\(target.title)\" (\(book.pageCount) pages). Pages are printed labels, positions in brackets."]
        for entry in book.outline where entry.level < depth {
            let from = book.labels.display(entry.pageIndex), to = book.labels.display(entry.pageEnd)
            let pages = entry.pageIndex == entry.pageEnd
                ? "p. \(from) [\(entry.pageIndex + 1)]"
                : "pp. \(from)–\(to) [\(entry.pageIndex + 1)-\(entry.pageEnd + 1)]"
            let marker = reading.contains(entry.ordinal) ? "  ← reader is here" : ""
            lines.append(String(repeating: "  ", count: entry.level) + "\(entry.title) — \(pages)\(marker)")
        }
        return .success(ToolOutput.capped(lines.joined(separator: "\n")))
    }
}
