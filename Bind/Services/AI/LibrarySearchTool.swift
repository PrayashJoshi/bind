import Foundation

/// Finds passages across the user's whole library through the passage index, without opening anything.
nonisolated public struct SearchLibraryTool: AgentTool, Sendable {
    public let name = "search_library"
    public let description = """
        Search the text of every indexed document in the user's library, including ones that aren't open. \
        Use it only when the user asks about their library or about a document that isn't open. \
        Returns passages numbered [N], grouped by document, for citation via [${BIND-SOURCE}](bind:N).
        """

    typealias Search = @Sendable (_ query: String, _ limit: Int, _ kinds: [DocumentKind]?) async throws -> [SearchHit]

    /// What a search covers. Code matches ordinary words like "pointer" and "variable", so
    /// a question about reading material leaves it out unless asked.
    enum Scope: String, CaseIterable {
        case documents, code, all

        var kinds: [DocumentKind]? {
            switch self {
            case .documents: return [.pdf, .markdown, .plainText, .html, .excalidraw, .web]
            case .code: return [.code]
            case .all: return nil
            }
        }
    }

    private static let defaultResults = 10
    private static let maximumResults = 20
    private static let perDocument = 3
    /// One long book can hold every top hit, so ask for more than will be shown.
    private static let overfetch = 5

    private let search: Search
    private let names: SourceNameIndex
    private let sources: CitationSourceRegistry

    public var inputSchema: [String: Any] {
        [
            "type": "object",
            "properties": [
                "query": ["type": "string", "description": "A few keywords. A passage must hold all of them to rank first."],
                "kind": ["type": "string", "enum": Scope.allCases.map(\.rawValue), "description": "\"documents\" (default: books, PDFs and notes), \"code\", or \"all\"."],
                "max_results": ["type": "integer", "description": "Passages to return (default \(Self.defaultResults), at most \(Self.maximumResults))."],
            ],
            "required": ["query"],
        ]
    }

    init(sources: CitationSourceRegistry, names: SourceNameIndex = .shared, search: Search? = nil) {
        self.sources = sources
        self.names = names
        self.search = search ?? { query, limit, kinds in
            try await IndexingService.shared.searchService().search(
                query, filters: SearchFilters(kinds: kinds), limit: limit, snippetTokens: SearchHit.agentSnippetTokens)
        }
    }

    public func category(for input: ToolInput) -> ToolCategory { .readOnly }

    public func execute(input: ToolInput, context: ToolExecutionContext) async throws -> ToolOutput {
        guard let query = input["query"]?.trimmingCharacters(in: .whitespacesAndNewlines), !query.isEmpty else {
            return .error("search_library requires a 'query'.")
        }
        let wanted = min(max(input.int(forKey: "max_results") ?? Self.defaultResults, 1), Self.maximumResults)
        let limit = wanted * Self.overfetch
        guard let scope = Scope(rawValue: input["kind"]?.lowercased() ?? Scope.documents.rawValue) else {
            return .error("Unknown kind. Use \(Scope.allCases.map { "\"\($0.rawValue)\"" }.joined(separator: ", ")).")
        }

        var hits = try await search(query, limit, scope.kinds)
        var matchedEveryWord = true
        if hits.isEmpty {
            matchedEveryWord = false
            hits = try await anyWord(of: query, limit: limit, kinds: scope.kinds)
        }
        let groups = group(hits, keeping: wanted)
        guard !groups.isEmpty else {
            return .success("No indexed passage matches \"\(query)\". This is a keyword search, so a different word may find something. It can't see scanned PDFs or files still being indexed.")
        }

        let count = groups.reduce(0) { $0 + $1.hits.count }
        var lines = ["Found \(count) passage(s) in \(groups.count) document(s) for \"\(query)\"."]
        if !matchedEveryWord { lines.append("No passage holds every word, so these match some of them.") }
        for group in groups {
            lines.append("")
            lines.append("\"\(group.source.name)\" (source_id \(group.source.id.uuidString)):")
            for hit in group.hits { lines.append("  " + format(hit, in: group.source)) }
        }
        lines.append("")
        lines.append("Only passages are shown. To read more, open a document with navigate_workspace and read it.")
        return .success(ToolOutput.capped(lines.joined(separator: "\n"), at: ToolOutput.characterCap))
    }

    /// Short words like "and" would otherwise rule out every passage that lacks them.
    private func anyWord(of query: String, limit: Int, kinds: [DocumentKind]?) async throws -> [SearchHit] {
        let words = query.split(whereSeparator: { !($0.isLetter || $0.isNumber) }).map(String.init).filter { $0.count > 3 }
        guard words.count > 1 else { return [] }
        var best: [Int64: SearchHit] = [:]
        for word in Set(words) {
            for hit in try await search(word, limit, kinds) where (best[hit.passageID]?.score ?? -.infinity) < hit.score {
                best[hit.passageID] = hit
            }
        }
        return best.values.sorted { $0.score > $1.score }
    }

    /// Best document first. Anything no longer in the library, such as a trashed file, is left out.
    private func group(_ hits: [SearchHit], keeping wanted: Int) -> [(source: NamedSource, hits: [SearchHit])] {
        var groups: [(source: NamedSource, hits: [SearchHit])] = []
        var kept = 0
        for hit in hits where kept < wanted {
            guard let source = names.source(id: hit.sourceID) else { continue }
            if let index = groups.firstIndex(where: { $0.source.id == source.id }) {
                guard groups[index].hits.count < Self.perDocument else { continue }
                groups[index].hits.append(hit)
            } else {
                groups.append((source, [hit]))
            }
            kept += 1
        }
        return groups
    }

    private func format(_ hit: SearchHit, in source: NamedSource) -> String {
        let text = hit.plainSnippet
        let id = sources.register(.init(itemId: source.id.uuidString, title: source.name, page: hit.pageIndex, heading: hit.heading, text: text))
        var place = hit.pageIndex.map { "Page \($0 + 1)" } ?? hit.heading ?? ""
        if !place.isEmpty { place += ": " }
        return "\(place)[\(id)] \(text)"
    }
}
