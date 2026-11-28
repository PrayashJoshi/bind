import Foundation
import PDFKit

// MARK: - HTML Text Extraction

/// Thread-safe HTML plain-text extractor using `XMLDocument`.
nonisolated public enum HTMLTextExtractor {
    private static let suppressedTags: Set<String> = [
        "script", "style", "noscript", "svg", "math"
    ]

    private static let blockTags: Set<String> = [
        "p", "div", "section", "article", "header", "footer", "nav", "main",
        "h1", "h2", "h3", "h4", "h5", "h6", "blockquote", "pre",
        "ul", "ol", "li", "table", "tr", "td", "th",
        "br", "hr", "figcaption", "figure", "details", "summary"
    ]

    /// Extracts readable plain text from HTML data.
    public static func extractText(from data: Data) -> String {
        guard let doc = try? XMLDocument(data: data, options: .documentTidyHTML) else {
            return String(data: data, encoding: .utf8) ?? ""
        }

        var parts: [String] = []
        if let root = doc.rootElement() {
            collectText(from: root, into: &parts)
        }

        return parts.joined()
            .components(separatedBy: "\n")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .joined(separator: "\n")
            .replacingOccurrences(of: "\n{3,}", with: "\n\n", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func collectText(from node: XMLNode, into parts: inout [String]) {
        switch node.kind {
        case .text:
            if let text = node.stringValue, !text.isEmpty {
                parts.append(text)
            }

        case .element:
            guard let element = node as? XMLElement else { return }
            let tag = element.name?.lowercased() ?? ""
            if suppressedTags.contains(tag) { return }

            let isBlock = blockTags.contains(tag)
            if isBlock { parts.append("\n") }

            for child in node.children ?? [] {
                collectText(from: child, into: &parts)
            }

            if isBlock { parts.append("\n") }

        default:
            for child in node.children ?? [] {
                collectText(from: child, into: &parts)
            }
        }
    }
}

// MARK: - Page Range Parser

/// Parses 1-based page range strings such as `"1-5"` or `"3,7,12"` into 0-based page indices.
nonisolated public enum PageRangeParser {
    public static func parse(_ input: String, maxPage: Int) -> [Int] {
        guard maxPage >= 1 else { return [] }
        var seen = Set<Int>()
        var indices: [Int] = []
        let parts = input.split(separator: ",").map {
            String($0).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        for part in parts where !part.isEmpty {
            if part.contains("-") {
                let bounds = part.split(separator: "-").compactMap {
                    Int(String($0).trimmingCharacters(in: .whitespacesAndNewlines))
                }
                guard bounds.count == 2, bounds[0] >= 1, bounds[1] >= bounds[0] else { continue }
                let start = max(bounds[0], 1)
                let end = min(bounds[1], maxPage)
                guard start <= end else { continue }
                for page in start...end {
                    let zeroBased = page - 1
                    if seen.insert(zeroBased).inserted {
                        indices.append(zeroBased)
                    }
                }
            } else if let page = Int(part), page >= 1, page <= maxPage {
                let zeroBased = page - 1
                if seen.insert(zeroBased).inserted {
                    indices.append(zeroBased)
                }
            }
        }
        return indices
    }
}

// MARK: - Snippet Extractor

/// What a search looks for: the query's words in order, whatever spacing or punctuation sits
/// between them, so "Q & A" finds "Q&A" and a name still matches across a PDF's line break.
/// Symbols before the first word or after the last stay literal, so "C++" doesn't match every "c".
nonisolated struct TextSearchPattern {
    private static let maxGap = 8
    let regex: NSRegularExpression

    init?(_ query: String) {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let words = trimmed.components(separatedBy: CharacterSet.alphanumerics.inverted).filter { !$0.isEmpty }
        var pattern = NSRegularExpression.escapedPattern(for: trimmed)
        if let first = words.first, let last = words.last,
           let start = trimmed.range(of: first), let end = trimmed.range(of: last, options: .backwards) {
            let gap = "[\\W_]{0,\(Self.maxGap)}"
            pattern = NSRegularExpression.escapedPattern(for: String(trimmed[..<start.lowerBound]))
                + words.map(NSRegularExpression.escapedPattern(for:)).joined(separator: gap)
                + NSRegularExpression.escapedPattern(for: String(trimmed[end.upperBound...]))
        }
        guard let regex = try? NSRegularExpression(pattern: pattern, options: .caseInsensitive) else { return nil }
        self.regex = regex
    }

    func matches(_ text: String) -> Bool {
        regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil
    }
}

/// Extracts contextual text windows around query occurrences.
nonisolated public enum SnippetExtractor {
    public static func extractSnippets(
        from text: String,
        query: String,
        maxSnippets: Int = 2,
        windowRadius: Int = 120
    ) -> [String] {
        guard let pattern = TextSearchPattern(query) else { return [] }
        return extractSnippets(from: text, pattern: pattern, maxSnippets: maxSnippets, windowRadius: windowRadius)
    }

    static func extractSnippets(
        from text: String,
        pattern: TextSearchPattern,
        maxSnippets: Int = 2,
        windowRadius: Int = 120
    ) -> [String] {
        guard !text.isEmpty, maxSnippets > 0 else { return [] }
        var snippets: [String] = []
        let found = pattern.regex.matches(in: text, range: NSRange(text.startIndex..., in: text))

        for match in found.prefix(maxSnippets) {
            guard let range = Range(match.range, in: text) else { continue }
            let snippetStart = text.index(
                range.lowerBound,
                offsetBy: -windowRadius,
                limitedBy: text.startIndex
            ) ?? text.startIndex
            let snippetEnd = text.index(
                range.upperBound,
                offsetBy: windowRadius,
                limitedBy: text.endIndex
            ) ?? text.endIndex

            let rawSnippet = String(text[snippetStart..<snippetEnd])
                .replacingOccurrences(of: "\n", with: " ")
                .trimmingCharacters(in: .whitespacesAndNewlines)

            let prefix = snippetStart == text.startIndex ? "" : "..."
            let suffix = snippetEnd == text.endIndex ? "" : "..."
            snippets.append("\(prefix)\(rawSnippet)\(suffix)")
        }

        return snippets
    }
}

// MARK: - Document Target Descriptor

/// Resolved document target for `ReadDocumentTool` and `SearchDocumentTool`.
nonisolated public struct DocumentToolTarget: Sendable, Equatable {
    public var itemId: String
    public var title: String
    public var kind: DocumentKind
    public var filePath: String?
    public var totalPages: Int
    public var textContent: String?
    public var pageTexts: [Int: String]?
    /// The library document behind this target, which lets a search use the index.
    public var sourceID: UUID?
    /// 0-based page the reader is on, for the document in view. A "near" search starts from it.
    public var readerPage: Int?

    public init(
        itemId: String,
        title: String,
        kind: DocumentKind = .pdf,
        filePath: String? = nil,
        sourceID: UUID? = nil,
        totalPages: Int = 1,
        textContent: String? = nil,
        pageTexts: [Int: String]? = nil
    ) {
        self.itemId = itemId
        self.title = title
        self.kind = kind
        self.filePath = filePath
        self.sourceID = sourceID
        self.totalPages = max(1, totalPages)
        self.textContent = textContent
        self.pageTexts = pageTexts
    }

    public init(from tab: WorkspaceContextSnapshot.TabSnapshot) {
        self.itemId = tab.id
        self.title = tab.title
        self.kind = tab.kind
        self.filePath = tab.filePath
        self.sourceID = tab.sourceID
        self.totalPages = max(1, tab.totalPages ?? (tab.pageTexts?.count ?? 1))
        self.textContent = tab.textContent
        self.pageTexts = tab.pageTexts
    }

    public init(from active: WorkspaceContextSnapshot.ActiveDocumentSnapshot, tab: WorkspaceContextSnapshot.TabSnapshot? = nil) {
        self.itemId = active.itemId
        self.title = active.title
        self.kind = active.kind
        self.filePath = active.filePath
        self.sourceID = tab?.sourceID
        self.readerPage = active.kind == .pdf ? max(0, active.currentPage - 1) : nil
        self.totalPages = max(1, active.totalPages)
        self.textContent = tab?.textContent ?? (active.kind != .pdf ? active.currentPageText : nil)
        self.pageTexts = tab?.pageTexts
    }
}

// MARK: - Read Document Tool

/// Reads pages or sections from the active document (or a specified open tab),
/// numbering every passage via `CitationSourceRegistry` so the model can cite `[${BIND-SOURCE}](bind:N)`.
nonisolated public struct ReadDocumentTool: AgentTool, Sendable {
    public let name = "read"
    public let description = """
        Read text from the active document or an open tab. For PDFs, pass 1-based page positions \
        (e.g. "1-5" or "3,7,12"; omit only for short documents), or `chapter` (a number or words from a title in \
        the book's outline) to read a whole chapter. Page headers show the printed page and its position, \
        e.g. "Page xii (12 of 770)". Every returned passage is numbered [N] for citation via \
        [${BIND-SOURCE}](bind:N); text on a page marked unreliable is not numbered and must not be quoted. \
        To load a skill, pass its file in `path`; only files in Bind's skills folder can be read by path.
        """

    private let targets: WorkspaceTargets
    private let sources: CitationSourceRegistry
    private var characterCap = ToolOutput.characterCap
    private var reader = ReadableText.shared
    private var books: BookInfoCache = .shared

    public var inputSchema: [String: Any] {
        [
            "type": "object",
            "properties": [
                "pages": [
                    "type": "string",
                    "description": "1-based page positions for PDF documents (e.g. \"1-5\", \"3,7\"). Omit to read all pages."
                ],
                "chapter": [
                    "type": "string",
                    "description": "PDFs with an outline: a chapter number (\"4\") or words from its title. Reads that chapter's pages."
                ],
                "tab_id": [
                    "type": "string",
                    "description": "Optional tab index (\"0\", \"1\"), tab ID, or title to read from a specific open tab. Defaults to the active document."
                ],
                "path": [
                    "type": "string",
                    "description": "A skill file, as listed in the skills section. Paths outside Bind's skills folder are refused."
                ]
            ]
        ]
    }

    /// Creates a `ReadDocumentTool` from a `WorkspaceContextSnapshot`.
    public init(snapshot: WorkspaceContextSnapshot, sources: CitationSourceRegistry) {
        self.targets = WorkspaceTargets(snapshot: snapshot)
        self.sources = sources
    }

    /// Follows the workspace, so a tab opened during the run can be reached.
    public init(targets: WorkspaceTargets, sources: CitationSourceRegistry, characterCap: Int = ToolOutput.characterCap) {
        self.targets = targets
        self.sources = sources
        self.characterCap = characterCap
    }

    /// For tests: reads from another index.
    init(targets: WorkspaceTargets, sources: CitationSourceRegistry, reader: ReadableText, books: BookInfoCache, characterCap: Int = ToolOutput.characterCap) {
        self.init(targets: targets, sources: sources, characterCap: characterCap)
        self.reader = reader
        self.books = books
    }

    /// Creates a `ReadDocumentTool` targeting a single document directly.
    public init(
        itemId: String,
        title: String = "Document",
        filePath: String? = nil,
        documentKind: DocumentKind = .pdf,
        pageCount: Int = 1,
        textContent: String? = nil,
        pageTexts: [Int: String]? = nil,
        sources: CitationSourceRegistry
    ) {
        let target = DocumentToolTarget(
            itemId: itemId,
            title: title,
            kind: documentKind,
            filePath: filePath,
            totalPages: pageCount,
            textContent: textContent,
            pageTexts: pageTexts
        )
        self.targets = WorkspaceTargets(fixed: .init(active: target, all: [target]))
        self.sources = sources
    }

    public func execute(input: ToolInput, context: ToolExecutionContext) async throws -> ToolOutput {
        if let path = input["path"]?.trimmingCharacters(in: .whitespacesAndNewlines), !path.isEmpty {
            return SkillFolder.read(path: path)
        }
        let reachable = await targets.current()
        let target: DocumentToolTarget
        switch resolveTarget(tabQuery: input["tab_id"], in: reachable) {
        case .success(let found): target = found
        case .failure(let refusal): return .error(refusal.message)
        }

        sources.registerDocumentTitle(target.title, for: target.itemId)
        let pagesParam = input["pages"]?.trimmingCharacters(in: .whitespacesAndNewlines)
        let chapterParam = input["chapter"]?.trimmingCharacters(in: .whitespacesAndNewlines)

        switch target.kind {
        case .pdf:
            return await readPDF(target: target, pagesParam: pagesParam, chapter: chapterParam.flatMap { $0.isEmpty ? nil : $0 })
        case .html:
            return readHTML(target: target)
        case .markdown, .plainText, .code, .artifact, .untitled, .excalidraw:
            return readText(target: target)
        case .other, .image:
            return .error("This file type can't be read as text.")
        case .home, .library, .settings, .web:
            let name = switch target.kind {
            case .home: "Home"
            case .library: "Library"
            case .web: "Web"
            default: "Settings"
            }
            return .error("The \(name) tab does not contain a single document body to read.")
        }
    }

    private struct Refusal: Error { let message: String }

    private func noDocumentInView(_ reachable: WorkspaceTargets.Targets) -> String {
        let open = reachable.all.map { "\"\($0.title)\"" }.joined(separator: ", ")
        return open.isEmpty
            ? "No document is open."
            : "No document is in view. Open tabs: \(open). Pass tab_id to read the one the user means."
    }

    /// Reading a long book whole only fills the context with pages nobody asked about.
    private static let wholeReadPageLimit = 30

    private func tooLongToReadWhole(_ target: DocumentToolTarget, pageCount: Int) -> ToolOutput {
        .error("\"\(target.title)\" has \(pageCount) pages, too many to read at once. Pass `pages`, or use search_document to find the right ones.")
    }

    /// Numbers pages in order, stopping once the cap is passed so unseen pages aren't numbered.
    private func numberedPages(_ indices: [Int], target: DocumentToolTarget, text: (Int) -> String?) -> [String] {
        numberedPages(indices, target: target, book: nil, used: 0) { text($0).map { (text: $0, unreliable: false) } }.parts
    }

    /// The note in place of numbers on a page whose text layer failed the check and hasn't been recognized.
    static let unreliableNote = "[Page text is unreliable here: not numbered, don't quote it. The user can run Recognize Text on this book.]"

    /// Pages in order, with printed labels in their headers when the book is indexed. Stops once the cap is
    /// passed so unseen pages aren't numbered, and says which pages it read.
    private func numberedPages(_ indices: [Int], target: DocumentToolTarget, book: BookInfo?, used: Int,
                               page: (Int) -> (text: String, unreliable: Bool)?) -> (parts: [String], read: [Int]) {
        var parts: [String] = [], read: [Int] = []
        var length = used
        for index in indices where length <= characterCap {
            read.append(index)
            guard let found = page(index), !found.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { continue }
            let heading = book?.pageHeading(index) ?? String(index + 1)
            let body = found.unreliable
                ? "\(Self.unreliableNote)\n\(found.text)"
                : sources.numbered(found.text, itemId: target.itemId, title: target.title, page: index, pageLabel: book?.printedLabel(index))
            let part = "--- Page \(heading) ---\n\(body)"
            length += part.count
            parts.append(part)
        }
        return (parts, read)
    }

    /// Never falls back to another document: reading the wrong one is worse than saying so.
    private func resolveTarget(tabQuery: String?, in reachable: WorkspaceTargets.Targets) -> Result<DocumentToolTarget, Refusal> {
        guard let query = tabQuery?.trimmingCharacters(in: .whitespacesAndNewlines), !query.isEmpty else {
            return reachable.active.map(Result.success) ?? .failure(Refusal(message: noDocumentInView(reachable)))
        }
        if let index = Int(query), reachable.all.indices.contains(index) {
            return .success(reachable.all[index])
        }
        let lower = query.lowercased()
        let match = reachable.all.first { $0.itemId.lowercased() == lower || $0.title.lowercased() == lower }
            ?? reachable.all.first { $0.title.lowercased().contains(lower) }
        if let match { return .success(match) }
        let open = reachable.all.map { "\"\($0.title)\"" }.joined(separator: ", ")
        return .failure(Refusal(message: "No open tab matches \"\(query)\". Open tabs: \(open.isEmpty ? "none" : open)."))
    }

    private func readPDF(target: DocumentToolTarget, pagesParam: String?, chapter: String? = nil) async -> ToolOutput {
        // 1. Check in-memory page map first
        if let pageTexts = target.pageTexts, !pageTexts.isEmpty {
            let maxPage = max(target.totalPages, (pageTexts.keys.max() ?? 0) + 1)
            let pageIndices: [Int]
            if let param = pagesParam, !param.isEmpty {
                pageIndices = PageRangeParser.parse(param, maxPage: maxPage)
                if pageIndices.isEmpty {
                    return .error("Invalid page range: \"\(param)\". Document has \(maxPage) pages.")
                }
            } else if maxPage > Self.wholeReadPageLimit {
                return tooLongToReadWhole(target, pageCount: maxPage)
            } else {
                pageIndices = Array(0..<maxPage)
            }

            let parts = numberedPages(pageIndices, target: target) { pageTexts[$0] }
            sources.save()
            if parts.isEmpty {
                return .success("No text content found on the requested pages.")
            }
            return .success(ToolOutput.capped(parts.joined(separator: "\n\n"), at: characterCap))
        }

        // 2. The file's readable text: the index's `page_text`, or the text layer before it is indexed.
        guard let path = target.filePath, !path.isEmpty else {
            if let text = target.textContent, !text.isEmpty {
                let numbered = sources.numbered(text, itemId: target.itemId, title: target.title, page: 0)
                sources.save()
                return .success("--- Page 1 ---\n\(numbered)")
            }
            return .error("Document \"\(target.title)\" has no file path or content.")
        }

        let url = URL(fileURLWithPath: path)
        let pageCount = await reader.pageCount(sourceID: target.sourceID, url: url)
        guard pageCount > 0 else { return .error("Failed to open PDF at \(path)") }
        let book = await books.info(target.sourceID)

        let pageIndices: [Int]
        var intro = ""
        if let chapter, pagesParam?.isEmpty != false {
            guard let outline = book?.outline, !outline.isEmpty else {
                return .error("\"\(target.title)\" has no outline to find a chapter in. Pass `pages`, or use search_document.")
            }
            guard let entry = BookOutline.find(chapter, in: outline) else {
                return .error("No entry in the outline of \"\(target.title)\" matches \"\(chapter)\". The outline tool lists its chapters.")
            }
            pageIndices = Array(entry.pageIndex...min(entry.pageEnd, pageCount - 1))
            intro = "\(entry.title): pages \(entry.pageIndex + 1)–\(min(entry.pageEnd, pageCount - 1) + 1).\n\n"
        } else if let param = pagesParam, !param.isEmpty {
            pageIndices = PageRangeParser.parse(param, maxPage: pageCount)
            if pageIndices.isEmpty {
                return .error("Invalid page range: \"\(param)\". Use formats like \"1-5\" or \"3,7,12\". Document has \(pageCount) pages.")
            }
        } else if pageCount > Self.wholeReadPageLimit {
            return tooLongToReadWhole(target, pageCount: pageCount)
        } else {
            pageIndices = Array(0..<pageCount)
        }

        // A few pages at a time, so a wide range stops reading once the cap is reached.
        var parts: [String] = [], read: [Int] = []
        var next = 0
        while next < pageIndices.count, parts.reduce(0, { $0 + $1.count }) <= characterCap {
            let chunk = Array(pageIndices[next..<min(next + 20, pageIndices.count)])
            let texts = await reader.pages(sourceID: target.sourceID, url: url, indices: chunk)
            let done = numberedPages(chunk, target: target, book: book, used: parts.reduce(0) { $0 + $1.count }) { index in
                texts[index].map { (text: $0.text, unreliable: $0.failing && $0.origin == .layer) }
            }
            parts += done.parts
            read += done.read
            next += chunk.count
        }
        sources.save()
        let result = parts.joined(separator: "\n\n")
        if result.isEmpty {
            return .success("No text content found on the requested pages.")
        }
        // Cut short: say exactly how to go on, as positions the `pages` parameter takes.
        let unread = pageIndices.filter { !Set(read).contains($0) }
        let more = unread.isEmpty ? "" : "\n\n[\(Self.continuation(unread))]"
        return .success(intro + ToolOutput.capped(result, at: characterCap) + more)
    }

    /// "Pages 230–248 not shown; pass pages: \"230-248\"", in 1-based positions.
    static func continuation(_ unread: [Int]) -> String {
        var ranges: [ClosedRange<Int>] = []
        for page in unread.sorted() {
            if let last = ranges.last, last.upperBound + 1 == page { ranges[ranges.count - 1] = last.lowerBound...page }
            else { ranges.append(page...page) }
        }
        let spec = ranges.map { $0.count == 1 ? "\($0.lowerBound + 1)" : "\($0.lowerBound + 1)-\($0.upperBound + 1)" }.joined(separator: ",")
        return "Pages \(spec.replacingOccurrences(of: "-", with: "–")) not shown; pass pages: \"\(spec)\""
    }

    private func readText(target: DocumentToolTarget) -> ToolOutput {
        let rawContent: String
        if let inMemory = target.textContent, !inMemory.isEmpty {
            rawContent = inMemory
        } else if let path = target.filePath,
                  let disk = try? String(contentsOfFile: path, encoding: .utf8) {
            rawContent = disk
        } else {
            return .error("Failed to read content for \"\(target.title)\".")
        }

        let numbered = sources.numbered(
            ToolOutput.capped(rawContent, at: characterCap),
            itemId: target.itemId,
            title: target.title
        )
        sources.save()
        return .success(numbered)
    }

    private func readHTML(target: DocumentToolTarget) -> ToolOutput {
        if let inMemory = target.textContent, !inMemory.isEmpty {
            let text = HTMLTextExtractor.extractText(from: Data(inMemory.utf8))
            let numbered = sources.numbered(
                ToolOutput.capped(text, at: characterCap),
                itemId: target.itemId,
                title: target.title
            )
            sources.save()
            return .success(numbered)
        }

        guard let path = target.filePath,
              let data = try? Data(contentsOf: URL(fileURLWithPath: path)) else {
            return .error("Failed to read HTML file for \"\(target.title)\".")
        }

        let text = HTMLTextExtractor.extractText(from: data)
        if text.isEmpty {
            return .error("No readable text found in HTML document \"\(target.title)\".")
        }
        let numbered = sources.numbered(
            ToolOutput.capped(text, at: characterCap),
            itemId: target.itemId,
            title: target.title
        )
        sources.save()
        return .success(numbered)
    }
}

// MARK: - Search Document Tool

/// Searches case-insensitively across the active document or all open tabs,
/// returning numbered passages (`[N]`) with page or line coordinates.
nonisolated public struct SearchDocumentTool: AgentTool, Sendable {
    public let name = "search_document"
    public let description = """
        Search for a text query (case-insensitive) in the active document or across all open tabs. \
        In the PDF being read it searches near the reader first (their chapter); with fewer than 3 matches there it \
        adds the rest of the book, labelled "Elsewhere in the book". Pass `scope: "document"` for the whole book \
        from the start. Returns matching passages numbered [N] with page or line coordinates for citation via \
        [${BIND-SOURCE}](bind:N).
        """

    /// Hits in one document, optionally within a page range, or nil when it isn't in the index yet.
    typealias IndexSearch = @Sendable (_ sourceID: UUID, _ query: String, _ limit: Int, _ pages: ClosedRange<Int>?) async throws -> [SearchHit]?
    /// Fewer near matches than this and the search widens to the whole book.
    static let nearMinimum = 3

    /// A book scanned page by page takes seconds. This is only for one the index hasn't reached.
    private static let scanBudget = Duration.seconds(3)

    private let targets: WorkspaceTargets
    private let sources: CitationSourceRegistry
    private var indexSearch: IndexSearch = { sourceID, query, limit, pages in
        let service = IndexingService.shared.searchService()
        guard try await service.isIndexed(sourceID) else { return nil }
        return try await service.search(query, filters: SearchFilters(sourceIDs: [sourceID], pages: pages), limit: limit, snippetTokens: SearchHit.agentSnippetTokens)
    }
    private var bookInfo: @Sendable (UUID?) async -> BookInfo? = { await BookInfoCache.shared.info($0) }

    public var inputSchema: [String: Any] {
        [
            "type": "object",
            "properties": [
                "query": [
                    "type": "string",
                    "description": "The text to search for (case-insensitive)."
                ],
                "max_results": [
                    "type": "integer",
                    "description": "Maximum number of matches to return (default: 10)."
                ],
                "scope": [
                    "type": "string",
                    "enum": ["near", "document", "all_tabs"],
                    "description": "\"near\" (default in the PDF being read): its current chapter first, widening if little is found. \"document\": the whole active document. \"all_tabs\": every open tab."
                ],
                "tab_id": [
                    "type": "string",
                    "description": "Optional specific tab ID, index, or title to search."
                ]
            ],
            "required": ["query"]
        ]
    }

    /// Creates a `SearchDocumentTool` from a `WorkspaceContextSnapshot`.
    public init(snapshot: WorkspaceContextSnapshot, sources: CitationSourceRegistry) {
        self.targets = WorkspaceTargets(snapshot: snapshot)
        self.sources = sources
    }

    /// Follows the workspace, so a tab opened during the run can be reached.
    public init(targets: WorkspaceTargets, sources: CitationSourceRegistry) {
        self.targets = targets
        self.sources = sources
    }

    /// For tests: replaces the index and the book info.
    init(targets: WorkspaceTargets, sources: CitationSourceRegistry, indexSearch: @escaping IndexSearch,
         bookInfo: (@Sendable (UUID?) async -> BookInfo?)? = nil) {
        self.targets = targets
        self.sources = sources
        self.indexSearch = indexSearch
        if let bookInfo { self.bookInfo = bookInfo }
    }

    /// Creates a `SearchDocumentTool` targeting a single document directly.
    public init(
        itemId: String,
        title: String = "Document",
        filePath: String? = nil,
        documentKind: DocumentKind = .pdf,
        pageCount: Int = 1,
        textContent: String? = nil,
        pageTexts: [Int: String]? = nil,
        sources: CitationSourceRegistry
    ) {
        let target = DocumentToolTarget(
            itemId: itemId,
            title: title,
            kind: documentKind,
            filePath: filePath,
            totalPages: pageCount,
            textContent: textContent,
            pageTexts: pageTexts
        )
        self.targets = WorkspaceTargets(fixed: .init(active: target, all: [target]))
        self.sources = sources
    }

    public func execute(input: ToolInput, context: ToolExecutionContext) async throws -> ToolOutput {
        guard let query = input["query"]?.trimmingCharacters(in: .whitespacesAndNewlines),
              !query.isEmpty else {
            return .error("Missing required parameter: query")
        }
        guard let pattern = TextSearchPattern(query) else { return .error("Can't search for \"\(query)\".") }

        let maxResults = max(1, input.int(forKey: "max_results") ?? 10)
        let scope = input["scope"]?.lowercased() ?? "near"
        let reachable = await targets.current()
        let allTargets = reachable.all
        let activeTarget = reachable.active

        let targetsToSearch: [DocumentToolTarget]
        if let tabQuery = input["tab_id"]?.trimmingCharacters(in: .whitespacesAndNewlines), !tabQuery.isEmpty {
            let lower = tabQuery.lowercased()
            if let idx = Int(tabQuery), allTargets.indices.contains(idx) {
                targetsToSearch = [allTargets[idx]]
            } else if let found = allTargets.first(where: {
                $0.itemId.lowercased() == lower || $0.title.lowercased().contains(lower)
            }) {
                targetsToSearch = [found]
            } else {
                return .error("No open tab found matching \"\(tabQuery)\".")
            }
        } else if scope == "all_tabs" {
            targetsToSearch = allTargets
        } else if let activeTarget {
            targetsToSearch = [activeTarget]
        } else {
            targetsToSearch = allTargets
        }

        guard !targetsToSearch.isEmpty else {
            return .error("No searchable document is currently open.")
        }

        var remainingBudget = maxResults
        var formattedSections: [String] = []
        let includeDocHeader = targetsToSearch.count > 1

        for target in targetsToSearch {
            guard remainingBudget > 0 else { break }
            sources.registerDocumentTitle(target.title, for: target.itemId)
            // Near-first only in the document being read, where "near" has a meaning.
            let near = scope == "near" && target.itemId == activeTarget?.itemId && target.readerPage != nil
            let matches = await searchTarget(target, query: query, pattern: pattern, maxResults: remainingBudget, near: near)
            if !matches.isEmpty {
                remainingBudget -= matches.count
                let body = matches.joined(separator: "\n\n")
                if includeDocHeader {
                    formattedSections.append("=== \(target.title) ===\n\(body)")
                } else {
                    formattedSections.append(body)
                }
            }
        }

        sources.save()

        if formattedSections.isEmpty {
            return .success("No matches found for \"\(query)\" in the document.")
        }

        let totalMatches = maxResults - remainingBudget
        let joined = formattedSections.joined(separator: "\n\n")
        return .success("Found \(totalMatches) match(es) for \"\(query)\":\n\n\(joined)")
    }

    private func searchTarget(_ target: DocumentToolTarget, query: String, pattern: TextSearchPattern, maxResults: Int, near: Bool = false) async -> [String] {
        switch target.kind {
        case .pdf:
            if target.pageTexts?.isEmpty != false, let sourceID = target.sourceID {
                let book = await bookInfo(sourceID)
                if near, let page = target.readerPage, let book,
                   let found = await nearFirst(sourceID, query: query, page: page, book: book, maxResults: maxResults, target: target) {
                    return found
                }
                if let hits = try? await indexSearch(sourceID, query, maxResults, nil) {
                    return formatted(hits, target: target, book: book)
                }
            }
            return searchPDF(target: target, pattern: pattern, maxResults: maxResults)
        case .html:
            return searchHTML(target: target, pattern: pattern, maxResults: maxResults)
        case .markdown, .plainText, .code, .artifact, .untitled, .excalidraw:
            return searchPlainTextTarget(target: target, pattern: pattern, maxResults: maxResults)
        case .home, .library, .settings, .web, .other, .image:
            return []
        }
    }

    /// The reader's chapter first (most relevant first, as "Lost in the Middle" advises), then, with fewer than
    /// `nearMinimum` matches there, the rest of the book in a second group. Nil when the book isn't indexed.
    private func nearFirst(_ sourceID: UUID, query: String, page: Int, book: BookInfo, maxResults: Int, target: DocumentToolTarget) async -> [String]? {
        let range = book.nearRange(page)
        guard let near = try? await indexSearch(sourceID, query, maxResults, range) else { return nil }
        let place = BookOutline.chapter(book.outline, page: page).map { "this chapter (\($0.title))" }
            ?? "the pages around the reader (\(book.labels.display(range.lowerBound))–\(book.labels.display(range.upperBound)))"
        var out: [String] = []
        if !near.isEmpty { out.append("In \(place):\n" + formatted(near, target: target, book: book).joined(separator: "\n\n")) }
        if near.count < Self.nearMinimum, near.count < maxResults,
           let wide = try? await indexSearch(sourceID, query, maxResults, nil) {
            let elsewhere = wide.filter { !range.contains($0.pageIndex ?? -1) }.prefix(maxResults - near.count)
            if !elsewhere.isEmpty {
                out.append((near.isEmpty ? "Nothing in \(place). " : "") + "Elsewhere in the book:\n"
                           + formatted(Array(elsewhere), target: target, book: book).joined(separator: "\n\n"))
            }
        }
        return out
    }

    /// Best matches, shown in page order.
    private func formatted(_ hits: [SearchHit], target: DocumentToolTarget, book: BookInfo? = nil) -> [String] {
        let pages = Dictionary(grouping: hits) { $0.pageIndex ?? 0 }
        return pages.keys.sorted().map { page in
            let numbered = numberedSnippets(pages[page]!.map(\.plainSnippet), target: target, page: page, pageLabel: book?.printedLabel(page))
            return "Page \(book?.pageHeading(page) ?? String(page + 1)):\n  \(numbered.joined(separator: "\n  ...\n  "))"
        }
    }

    private func searchPDF(target: DocumentToolTarget, pattern: TextSearchPattern, maxResults: Int) -> [String] {
        var results: [String] = []

        if let pageTexts = target.pageTexts, !pageTexts.isEmpty {
            let sortedPages = pageTexts.keys.sorted()
            for pageIndex in sortedPages {
                guard results.count < maxResults else { break }
                guard let pageText = pageTexts[pageIndex], !pageText.isEmpty else { continue }
                let snippets = SnippetExtractor.extractSnippets(from: pageText, pattern: pattern, maxSnippets: 2)
                if !snippets.isEmpty {
                    let numbered = numberedSnippets(snippets, target: target, page: pageIndex)
                        .joined(separator: "\n  ...\n  ")
                    results.append("Page \(pageIndex + 1):\n  \(numbered)")
                }
            }
            return results
        }

        guard let path = target.filePath,
              let pdf = PDFDocument(url: URL(fileURLWithPath: path)) else {
            if let text = target.textContent, !text.isEmpty {
                return searchPlainText(text, target: target, pattern: pattern, maxResults: maxResults)
            }
            return []
        }

        let clock = ContinuousClock()
        let deadline = clock.now + Self.scanBudget
        for pageIndex in 0..<pdf.pageCount {
            guard results.count < maxResults, !Task.isCancelled else { break }
            guard clock.now < deadline else {
                results.append("[Stopped at page \(pageIndex) of \(pdf.pageCount): this book is still being indexed. Tell the user the search was partial.]")
                break
            }
            guard let page = pdf.page(at: pageIndex),
                  let pageText = page.string,
                  !pageText.isEmpty else { continue }

            let snippets = SnippetExtractor.extractSnippets(from: pageText, pattern: pattern, maxSnippets: 2)
            if !snippets.isEmpty {
                let numbered = numberedSnippets(snippets, target: target, page: pageIndex)
                    .joined(separator: "\n  ...\n  ")
                results.append("Page \(pageIndex + 1):\n  \(numbered)")
            }
        }
        return results
    }

    private func searchHTML(target: DocumentToolTarget, pattern: TextSearchPattern, maxResults: Int) -> [String] {
        if let inMemory = target.textContent, !inMemory.isEmpty {
            let extracted = HTMLTextExtractor.extractText(from: Data(inMemory.utf8))
            return searchPlainText(extracted, target: target, pattern: pattern, maxResults: maxResults)
        }
        guard let path = target.filePath,
              let data = try? Data(contentsOf: URL(fileURLWithPath: path)) else {
            return []
        }
        let extracted = HTMLTextExtractor.extractText(from: data)
        return searchPlainText(extracted, target: target, pattern: pattern, maxResults: maxResults)
    }

    private func searchPlainTextTarget(target: DocumentToolTarget, pattern: TextSearchPattern, maxResults: Int) -> [String] {
        let text: String
        if let inMemory = target.textContent, !inMemory.isEmpty {
            text = inMemory
        } else if let path = target.filePath,
                  let disk = try? String(contentsOfFile: path, encoding: .utf8) {
            text = disk
        } else {
            return []
        }
        return searchPlainText(text, target: target, pattern: pattern, maxResults: maxResults)
    }

    private func searchPlainText(
        _ text: String,
        target: DocumentToolTarget,
        pattern: TextSearchPattern,
        maxResults: Int
    ) -> [String] {
        let lines = text.components(separatedBy: .newlines)
        var results: [String] = []
        var currentHeading: String?

        for (lineNum, line) in lines.enumerated() {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if let heading = CitationSourceRegistry.markdownHeading(trimmed) {
                currentHeading = heading
            }
            guard results.count < maxResults else { break }
            if pattern.matches(line) {
                let start = max(0, lineNum - 1)
                let end = min(lines.count - 1, lineNum + 1)
                let ctx = lines[start...end].joined(separator: "\n")
                let numbered = numberedSnippets([ctx], target: target, page: nil, heading: currentHeading)[0]
                results.append("Line \(lineNum + 1):\n  \(numbered)")
            }
        }
        return results
    }

    private func numberedSnippets(
        _ snippets: [String],
        target: DocumentToolTarget,
        page: Int?,
        heading: String? = nil,
        pageLabel: String? = nil
    ) -> [String] {
        snippets.map { snippet in
            let cleanText = snippet
                .trimmingCharacters(in: CharacterSet(charactersIn: ". "))
            let id = sources.register(CitationSourceRegistry.Source(
                itemId: target.itemId,
                title: target.title,
                page: page,
                time: nil,
                heading: heading,
                text: CitationSourceRegistry.normalized(cleanText.isEmpty ? snippet : cleanText),
                pageLabel: pageLabel
            ))
            return "[\(id)] \(snippet)"
        }
    }
}
