import Foundation

/// Where a citation points inside a document. Produced by resolving a `bind:N` (or `oak:N`) link
/// against the conversation's `CitationSourceRegistry`.
nonisolated public struct CitationAnchor: Sendable, Equatable, Hashable {
    public var page: Int?      // 0-based page index
    public var heading: String?
    public var time: Double?   // seconds
    public var text: String?   // verbatim passage to find & highlight
    /// The page's printed label ("xii"), only where it differs from the position.
    public var pageLabel: String?

    public init(
        page: Int? = nil,
        heading: String? = nil,
        time: Double? = nil,
        text: String? = nil,
        pageLabel: String? = nil
    ) {
        self.page = page
        self.heading = heading
        self.time = time
        self.text = text
        self.pageLabel = pageLabel
    }

    /// "xii" or "216": what a reader sees printed on the page.
    public var printedPage: String? { page.map { pageLabel ?? String($0 + 1) } }

    /// Every passage number in a citation link. One for `bind:14`; several for a grouped run, `bind:14+15+16`.
    public static func sourceIDs(in url: URL) -> [Int] {
        guard url.scheme == "bind" || url.scheme == "oak" else { return [] }
        let body = url.absoluteString.drop { $0 != ":" }.dropFirst().trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let ids = body.split(separator: "+").compactMap { Int($0) }
        if ids.count > 1 { return ids }
        return sourceID(in: url).map { [$0] } ?? []
    }

    /// The passage number in a `bind:N` or `oak:N` citation link, or nil for any other URL.
    public static func sourceID(in url: URL) -> Int? {
        guard url.scheme == "bind" || url.scheme == "oak" else { return nil }
        // A grouped run (`bind:14+15`) goes to its first passage.
        if let plus = url.absoluteString.firstIndex(of: "+"), let colon = url.absoluteString.firstIndex(of: ":"), colon < plus,
           let first = Int(url.absoluteString[url.absoluteString.index(after: colon)..<plus].trimmingCharacters(in: CharacterSet(charactersIn: "/"))) {
            return first
        }
        if let id = Int(url.path) { return id }
        if let host = url.host, let id = Int(host) { return id }
        let trimmedPath = url.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        if let id = Int(trimmedPath) { return id }
        if let lastComponent = trimmedPath.split(separator: "/").last,
           let id = Int(lastComponent) {
            return id
        }
        let full = url.absoluteString
        if let lastColon = full.lastIndex(of: ":") {
            let after = String(full[full.index(after: lastColon)...])
            if let id = Int(after) { return id }
        }
        return nil
    }
}

/// The table behind `bind:N` (and `oak:N`) citation links.
///
/// Every passage the model is shown enters its context already numbered —
///     [14] The Transformer follows this overall architecture using stacked self-attention…
///
/// — and the model cites one by linking that number: `[p. 2](bind:14)`.
nonisolated public final class CitationSourceRegistry: @unchecked Sendable {

    /// One citable passage.
    public struct Source: Codable, Sendable, Equatable {
        public var itemId: String
        public var title: String?
        public var page: Int?
        public var time: Double?
        public var heading: String?
        public var text: String?
        /// The page's printed label, where it differs from the position. Optional in the saved table.
        public var pageLabel: String?

        public init(
            itemId: String,
            title: String? = nil,
            page: Int? = nil,
            time: Double? = nil,
            heading: String? = nil,
            text: String? = nil,
            pageLabel: String? = nil
        ) {
            self.itemId = itemId
            self.title = title
            self.page = page
            self.time = time
            self.heading = heading
            self.text = text
            self.pageLabel = pageLabel
        }
    }

    private let lock = NSLock()
    private var sources: [Int: Source] = [:]
    private var idsByFingerprint: [String: Int] = [:]
    private var titlesByItemId: [String: String] = [:]
    private var nextID = 1
    private var sessionId: UUID
    private let directory: URL

    public init(sessionId: UUID, directory: URL = BindStoragePaths.chatsDirectory) {
        self.sessionId = sessionId
        self.directory = directory
        load()
    }

    // MARK: - Session lifecycle

    public func activate(sessionId: UUID) {
        lock.lock()
        let switching = self.sessionId != sessionId
        lock.unlock()
        if switching { save() }
        lock.lock()
        guard self.sessionId != sessionId else { lock.unlock(); return }
        self.sessionId = sessionId
        sources = [:]
        idsByFingerprint = [:]
        titlesByItemId = [:]
        nextID = 1
        lock.unlock()
        load()
    }

    // MARK: - Minting & resolution

    @discardableResult
    public func register(_ source: Source) -> Int {
        let key = fingerprint(source)
        lock.lock()
        defer { lock.unlock() }
        if let title = source.title, !title.isEmpty {
            titlesByItemId[source.itemId] = title
        }
        if let existing = idsByFingerprint[key] {
            if let title = source.title, sources[existing]?.title == nil {
                sources[existing]?.title = title
            }
            return existing
        }
        var stored = source
        if stored.title == nil {
            stored.title = titlesByItemId[source.itemId]
        }
        let id = nextID
        nextID += 1
        sources[id] = stored
        idsByFingerprint[key] = id
        return id
    }

    public func source(for id: Int) -> Source? {
        lock.lock()
        defer { lock.unlock() }
        return sources[id]
    }

    /// Registers a human-readable document title for an item identifier.
    public func registerDocumentTitle(_ title: String, for itemId: String) {
        guard !title.isEmpty, !itemId.isEmpty else { return }
        lock.lock()
        titlesByItemId[itemId] = title
        lock.unlock()
    }

    /// Returns the human-readable document title for an item identifier, if known.
    public func documentTitle(for itemId: String) -> String? {
        lock.lock()
        defer { lock.unlock() }
        if let explicit = titlesByItemId[itemId] { return explicit }
        return sources.values.first(where: { $0.itemId == itemId && $0.title != nil })?.title
    }

    /// Every document with a numbered passage in this chat, first seen first, with its 0-based pages.
    public func documents() -> [(itemId: String, title: String?, pages: [Int])] {
        lock.lock()
        defer { lock.unlock() }
        var order: [String] = []
        var pages: [String: Set<Int>] = [:]
        for id in sources.keys.sorted() {
            guard let source = sources[id] else { continue }
            if pages[source.itemId] == nil {
                order.append(source.itemId)
                pages[source.itemId] = []
            }
            if let page = source.page { pages[source.itemId]?.insert(page) }
        }
        return order.map { ($0, titlesByItemId[$0], pages[$0]?.sorted() ?? []) }
    }

    /// Number of distinct passages registered in the current session.
    public var count: Int {
        lock.lock()
        defer { lock.unlock() }
        return sources.count
    }

    private func fingerprint(_ s: Source) -> String {
        "\(s.itemId)|\(s.page.map(String.init) ?? "")|\(s.time.map { String(format: "%.3f", $0) } ?? "")|\(s.text ?? "")"
    }

    // MARK: - Numbering a block of source text

    private static let minPassageChars = 80
    private static let maxPassageChars = 800

    public func numbered(
        _ text: String,
        itemId: String,
        title: String? = nil,
        page: Int? = nil,
        pageLabel: String? = nil,
        time: Double? = nil
    ) -> String {
        if let title, !title.isEmpty {
            registerDocumentTitle(title, for: itemId)
        }
        let passages = Self.splitIntoPassages(text)
        guard !passages.isEmpty else { return text }
        var heading: String?
        var out: [String] = []
        out.reserveCapacity(passages.count)
        for passage in passages {
            if let h = Self.markdownHeading(passage) {
                heading = h
                out.append(passage)
                continue
            }
            let id = register(Source(
                itemId: itemId,
                title: title,
                page: page,
                time: time,
                heading: heading,
                text: Self.normalized(passage),
                pageLabel: pageLabel
            ))
            out.append("[\(id)] \(passage)")
        }
        return out.joined(separator: "\n\n")
    }

    public static func splitIntoPassages(_ text: String) -> [String] {
        let paragraphs = text
            .components(separatedBy: "\n")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .split(whereSeparator: \.isEmpty)
            .map { $0.joined(separator: "\n") }

        var merged: [String] = []
        for paragraph in paragraphs where !paragraph.isEmpty {
            if paragraph.count < minPassageChars, markdownHeading(paragraph) == nil,
               let last = merged.last, markdownHeading(last) == nil {
                merged[merged.count - 1] = last + "\n" + paragraph
            } else {
                merged.append(paragraph)
            }
        }
        return merged.flatMap { $0.count > maxPassageChars ? splitLongPassage($0) : [$0] }
    }

    private static func splitLongPassage(_ paragraph: String) -> [String] {
        var chunks: [String] = []
        var current = ""
        paragraph.enumerateSubstrings(in: paragraph.startIndex..., options: [.bySentences, .substringNotRequired]) { _, range, _, _ in
            let sentence = String(paragraph[range])
            if current.count + sentence.count > maxPassageChars, !current.isEmpty {
                chunks.append(current.trimmingCharacters(in: .whitespacesAndNewlines))
                current = ""
            }
            current += sentence
        }
        if !current.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            chunks.append(current.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        return chunks.isEmpty ? [paragraph] : chunks
    }

    public static func markdownHeading(_ passage: String) -> String? {
        guard passage.hasPrefix("#"), !passage.contains("\n") else { return nil }
        let stripped = passage.drop(while: { $0 == "#" }).trimmingCharacters(in: .whitespaces)
        return stripped.isEmpty ? nil : stripped
    }

    public static func normalized(_ passage: String) -> String {
        passage
            .replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // MARK: - Persistence

    private var fileURL: URL {
        directory.appendingPathComponent("\(sessionId.uuidString).sources.json")
    }

    public func save() {
        lock.lock()
        let snapshot = sources
        let url = fileURL
        lock.unlock()
        guard !snapshot.isEmpty else { return }
        let keyed = Dictionary(uniqueKeysWithValues: snapshot.map { (String($0.key), $0.value) })
        guard let data = try? JSONEncoder().encode(keyed) else { return }
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                                                 withIntermediateDirectories: true)
        try? data.write(to: url, options: .atomic)
    }

    private func load() {
        let url = fileURL
        guard let data = try? Data(contentsOf: url),
              let decoded = try? JSONDecoder().decode([String: Source].self, from: data)
        else { return }
        lock.lock()
        defer { lock.unlock() }
        for (key, source) in decoded {
            guard let id = Int(key) else { continue }
            sources[id] = source
            idsByFingerprint[fingerprint(source)] = id
            if let title = source.title, !title.isEmpty {
                titlesByItemId[source.itemId] = title
            }
            nextID = max(nextID, id + 1)
        }
    }

    public static func deleteTable(sessionId: UUID, directory: URL = BindStoragePaths.chatsDirectory) {
        try? FileManager.default.removeItem(
            at: directory.appendingPathComponent("\(sessionId.uuidString).sources.json"))
    }
}
