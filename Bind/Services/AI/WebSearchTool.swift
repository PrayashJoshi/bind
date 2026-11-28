import Foundation

/// Live web search through the ChatGPT subscription. The sidecar runs the queries at once; this
/// numbers the sources so they cite like any passage and open in the browser.
nonisolated public struct WebSearchTool: AgentTool, Sendable {
    /// The provider whose sign-in pays for searches.
    public static let providerID = "openai-codex"
    static let maximumQueries = 5

    public let name = "web_search"
    public let description = """
        Search the live web. Pass up to \(WebSearchTool.maximumQueries) short, differently worded queries in one call; \
        they run at once. Returns an answer per query with sources numbered [N] for citation via [${BIND-SOURCE}](bind:N). \
        Searches use the user's limited ChatGPT plan, so don't repeat a query you already ran.
        """

    struct Progress: Decodable, Sendable {
        let done: Int
        let total: Int
        let sources: Int
        let elapsedMs: Int
    }

    struct Source: Decodable, Sendable {
        let title: String?
        let url: String
    }

    struct Outcome: Decodable, Sendable {
        let query: String
        let text: String
        let sources: [Source]
        let error: String?
    }

    struct Result: Decodable, Sendable {
        let outcomes: [Outcome]
        let elapsedMs: Int
    }

    private struct Params: Encodable, Sendable {
        let queries: [String]
        let contextSize: String
    }

    typealias Backend = @Sendable (_ queries: [String], _ size: String, _ progress: @escaping @Sendable (Progress) -> Void) async throws -> Result

    private let sources: CitationSourceRegistry
    private let backend: Backend

    public var inputSchema: [String: Any] {
        [
            "type": "object",
            "properties": [
                "queries": ["type": "array", "items": ["type": "string"], "description": "1 to \(Self.maximumQueries) search queries."],
                "search_context_size": ["type": "string", "enum": ["low", "medium", "high"], "description": "How much of each page to read. Default medium; high is slower."],
            ],
            "required": ["queries"],
        ]
    }

    public init(sources: CitationSourceRegistry) {
        self.init(sources: sources, backend: Self.sidecar)
    }

    init(sources: CitationSourceRegistry, backend: @escaping Backend) {
        self.sources = sources
        self.backend = backend
    }

    public func category(for input: ToolInput) -> ToolCategory { .external }

    public func execute(input: ToolInput, context: ToolExecutionContext) async throws -> ToolOutput {
        let listed = input.values["queries"]?.arrayValue?.compactMap(\.stringValue) ?? []
        let queries = (listed.isEmpty ? [input["queries"] ?? input["query"] ?? ""] : listed)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard !queries.isEmpty else { return .error("web_search needs at least one query in 'queries'.") }
        let chosen = Array(queries.prefix(Self.maximumQueries))
        let size = ["low", "medium", "high"].contains(input["search_context_size"] ?? "") ? input["search_context_size"]! : "medium"

        context.progress?(Self.status(running: true, queries: chosen.count, sources: nil, elapsedMs: nil))
        let result: Result
        do {
            result = try await backend(chosen, size) { progress in
                context.progress?(Self.status(running: progress.done < progress.total, queries: progress.total, done: progress.done, sources: progress.sources, elapsedMs: progress.elapsedMs))
            }
        } catch {
            return .error(error.localizedDescription)
        }
        let found = result.outcomes.reduce(0) { $0 + $1.sources.count }
        context.progress?(Self.status(running: false, queries: chosen.count, sources: found, elapsedMs: result.elapsedMs))
        defer { sources.save() }
        return .success(format(result))
    }

    /// "Searching the web · 1 of 3 done · 4 sources · 6s"
    static func status(running: Bool, queries: Int, done: Int? = nil, sources: Int?, elapsedMs: Int?) -> String {
        var parts = [running ? "Searching the web" : "Searched the web"]
        if running, let done { parts.append("\(done) of \(queries) done") } else { parts.append(queries == 1 ? "1 query" : "\(queries) queries") }
        if let sources { parts.append(sources == 1 ? "1 source" : "\(sources) sources") }
        if let elapsedMs { parts.append("\(max(1, Int((Double(elapsedMs) / 1000).rounded())))s") }
        return parts.joined(separator: " \u{00B7} ")
    }

    private func format(_ result: Result) -> String {
        var lines = ["Live web results. Cite sources by number."]
        for outcome in result.outcomes {
            lines.append("")
            lines.append("Query: \"\(outcome.query)\"")
            if let error = outcome.error {
                lines.append("This search failed: \(error)")
                continue
            }
            lines.append(outcome.text.isEmpty ? "(No answer text.)" : outcome.text)
            for source in outcome.sources {
                let url = Self.withoutTracking(source.url)
                let host = URL(string: url)?.host() ?? url
                let title = source.title.flatMap { $0.isEmpty ? nil : $0 } ?? host
                let id = sources.register(.init(itemId: url, title: title, text: "\(title) (\(host))"))
                lines.append("  [\(id)] \(title): \(url)")
            }
        }
        return lines.joined(separator: "\n")
    }

    /// Search results arrive tagged `utm_source=openai`. Without the tags a link is shorter, and the
    /// same page found twice gets one number.
    static func withoutTracking(_ raw: String) -> String {
        guard var parts = URLComponents(string: raw), let items = parts.queryItems else { return raw }
        let kept = items.filter { !$0.name.lowercased().hasPrefix("utm_") }
        guard kept.count != items.count else { return raw }
        parts.queryItems = kept.isEmpty ? nil : kept
        return parts.string ?? raw
    }

    private static let sidecar: Backend = { queries, size, progress in
        var result: Result?
        for try await event in await NodeBackend.shared.stream("web/search", params: Params(queries: queries, contextSize: size)) {
            guard case .notification(let method, let raw) = event else { continue }
            if method == "web/progress", let update = try? RPCCoding.decode(Progress.self, from: raw) {
                progress(update)
            } else if method == "web/result" {
                result = try RPCCoding.decode(Result.self, from: raw)
            }
        }
        guard let result else { throw NodeBackendError.commandFailed("The web search returned nothing.") }
        return result
    }
}
