import Foundation
import GRDB
import os

/// A place in a note that reaches a file: a `[[link]]`, or a plain mention of its name.
nonisolated struct InboundLink: Sendable, Hashable, Identifiable {
    /// The link's token (or the mention), UTF-16, in the note.
    let range: NSRange
    var heading: String?
    var page: Int?
    var isEmbed = false
    /// The line around it, as it reads: links by name, from the index, so no file is read.
    let snippet: String
    let anchor: Anchor
    /// Where this link sits in `snippet`.
    var match: NSRange? = nil

    var id: Int { range.location }
}

/// A line cut down for reading, and where the link in question landed in it.
nonisolated struct LinkSnippet: Sendable, Hashable {
    let text: String
    let match: NSRange?
}

nonisolated struct LinkingNote: Sendable, Hashable, Identifiable {
    let id: UUID
    let name: String
    var links: [InboundLink]
}

nonisolated struct UnlinkedMentions: Sendable, Hashable {
    var notes: [LinkingNote] = []
    /// It stopped early, at the cap or the time limit.
    var isPartial = false
}

/// What reaches a file. Links are stored by the name as typed, so every candidate is confirmed through
/// `SourceNameIndex.resolve`: ties, same-named files and renames answer as they do in the editor, with no stored id.
nonisolated struct BacklinkService: Sendable {
    let database: IndexDatabase
    let names: SourceNameIndex

    static let minimumMentionLength = 4
    private static let refreshGap: Duration = .milliseconds(200)

    /// The notes linking to `id`, by name, with their links in text order.
    func links(to id: UUID) async throws -> [LinkingNote] {
        guard let target = names.source(id: id) else { return [] }
        let keys = [LinkKey.make(target.name), LinkKey.make(target.fileName)]
        return try await database.writer.read { [names] db in
            dispatchPrecondition(condition: .notOnQueue(.main))
            var notes: [UUID: LinkingNote] = [:]
            let passage = try db.cachedStatement(sql: """
                SELECT start, text FROM passage WHERE source_id = ? AND start <= ? AND "end" > ? ORDER BY start DESC LIMIT 1
                """)
            for row in try Self.candidates(db, keys: keys) where (row["source_id"] as String) != id.uuidString {
                let key: String = row["source_id"], start: Int = row["start"], end: Int = row["end"], typed: String = row["target"]
                guard let noteID = UUID(uuidString: key), let note = names.source(id: noteID),
                      case .found(let resolved) = names.resolve(typed, from: noteID), resolved.id == id else { continue }
                let range = NSRange(location: start, length: end - start)
                let found = try Row.fetchOne(passage, arguments: [key, start, start])
                let place = found.map { Self.place(of: range, in: $0["text"], startingAt: $0["start"], noteID: noteID) }
                let link = InboundLink(range: range, heading: row["heading"], page: row["page"], isEmbed: row["is_embed"],
                                       snippet: place?.snippet.text ?? typed,
                                       anchor: place?.anchor ?? Anchor(sourceID: noteID, selectors: [.textPosition(start: start, end: end)]),
                                       match: place.map(\.snippet.match) ?? NSRange(location: 0, length: (typed as NSString).length))
                notes[noteID, default: LinkingNote(id: noteID, name: note.name, links: [])].links.append(link)
            }
            return Self.sorted(Array(notes.values))
        }
    }

    /// `links(to:)` now, and again after each change that could alter it, at most once per 200 ms and only when
    /// the answer moved. Ends when the consumer stops iterating. Never runs per keystroke: links change on save.
    func linkChanges() -> AsyncStream<Void> { database.linkChanges() }

    func follow(_ id: UUID) -> AsyncStream<[LinkingNote]> {
        following { (try? await links(to: id)) ?? [] }     // never leave another document's rows up
    }

    func followNeighbourhood(of id: UUID) -> AsyncStream<Neighbourhood> {
        following { (try? await neighbourhood(of: id)) ?? Neighbourhood() }
    }

    private func following<Answer: Equatable & Sendable>(_ read: @escaping @Sendable () async -> Answer) -> AsyncStream<Answer> {
        let wakes = names.changes().merged(with: database.linkChanges())
        return AsyncStream(bufferingPolicy: .bufferingNewest(1)) { output in
            let task = Task {
                var last = await read()
                output.yield(last)
                for await _ in wakes {
                    let now = await read()
                    if now != last { output.yield(now); last = now }
                    try? await Task.sleep(for: Self.refreshGap)
                }
            }
            output.onTermination = { _ in task.cancel() }
        }
    }

    /// The files one link away from `id`, in one read. Rows are grouped in SQL, because one note can hold thousands of
    /// links to the same file, and each group is confirmed through `resolve`. No passages are read.
    func neighbourhood(of id: UUID) async throws -> Neighbourhood {
        guard let centre = names.source(id: id) else { return Neighbourhood() }
        let keys = [LinkKey.make(centre.name), LinkKey.make(centre.fileName)]
        return try await database.writer.read { [names] db in
            dispatchPrecondition(condition: .notOnQueue(.main))
            var linkedFrom: [UUID: Neighbour] = [:]
            let inbound = Self.matching(keys)
            for row in try Row.fetchAll(db, sql: """
                SELECT source_id, target, COUNT(*) AS n, MAX(is_embed) AS embed FROM link
                WHERE \(inbound.clause) GROUP BY source_id, target_key
                """, arguments: inbound.arguments) {
                guard let noteID = UUID(uuidString: row["source_id"]), noteID != id, let note = names.source(id: noteID),
                      case .found(let resolved) = names.resolve(row["target"], from: noteID), resolved.id == id else { continue }
                linkedFrom[noteID, default: Neighbour(note)].add(row)
            }

            var linksTo: [Neighbour.Target: Neighbour] = [:]
            for row in try Row.fetchAll(db, sql: """
                SELECT target, target_key, COUNT(*) AS n, MAX(is_embed) AS embed FROM link
                WHERE source_id = ? GROUP BY target_key
                """, arguments: [id.uuidString]) {
                let typed: String = row["target"], key: String = row["target_key"]
                let found: Neighbour
                switch names.resolve(typed, from: id) {
                case .found(let source) where source.id == id: continue
                case .found(let source): found = Neighbour(source)
                case .ambiguous: found = Neighbour(target: .ambiguous(key: key), name: typed)
                case .missing: found = Neighbour(target: .missing(key: key), name: typed)
                }
                linksTo[found.id, default: found].add(row)
            }

            for (noteID, neighbour) in linkedFrom {
                guard let back = linksTo.removeValue(forKey: .file(noteID)) else { continue }
                linkedFrom[noteID] = neighbour.mergingTwoWay(back)
            }
            return Neighbourhood(linkedFrom: linkedFrom.values.sorted(by: Neighbour.ranked),
                                 linksTo: linksTo.values.sorted(by: Neighbour.ranked))
        }
    }

    /// What repairing `renames` would touch, from the link table and `resolve` alone: no file is read.
    func repairPlan(_ renames: [PendingRenameRecord]) async throws -> RepairPlan {
        let keys = renames.flatMap(\.oldKeys)
        return try await database.writer.read { [names] db in
            dispatchPrecondition(condition: .notOnQueue(.main))
            var notes: [UUID: RepairNote] = [:]
            var kept = 0
            for row in try Self.candidates(db, keys: keys) {
                let typed: String = row["target"]
                guard let noteID = UUID(uuidString: row["source_id"]), let note = names.source(id: noteID),
                      let match = LinkRewriter.match(typed, in: renames) else { continue }
                if names.repairTarget(typed: typed, natural: match.natural, sourceID: match.rename.sourceID, from: noteID) != nil {
                    notes[noteID, default: RepairNote(id: noteID, name: note.name, links: 0, isLocked: note.isLocked)].links += 1
                } else if case .found = names.resolve(typed, from: noteID) {
                    kept += 1
                }
            }
            return RepairPlan(renames: renames, notes: Self.sortedByName(Array(notes.values)), keptLinks: kept)
        }
    }

    /// Link rows whose target is one of `keys`. `Folder/Name` is stored whole, so its last part is matched too:
    /// `resolve` decides whether its folders fit.
    private static func candidates(_ db: Database, keys: [String]) throws -> [Row] {
        guard !keys.isEmpty else { return [] }
        let match = matching(keys)
        return try Row.fetchAll(db, sql: """
            SELECT source_id, start, "end", target, heading, page, is_embed FROM link
            WHERE \(match.clause)
            ORDER BY start
            """, arguments: match.arguments)
    }

    private static func matching(_ keys: [String]) -> (clause: String, arguments: StatementArguments) {
        let unique = Array(Set(keys))
        let pathForm = unique.map { _ in "substr(target_key, -length(?)) = ?" }.joined(separator: " OR ")
        let clause = "target_key IN (\(unique.map { _ in "?" }.joined(separator: ","))) OR \(pathForm)"
        return (clause, StatementArguments(unique + unique.flatMap { ["/\($0)", "/\($0)"] }))
    }

    /// Notes that name the file in plain text and don't link to it: the first mention in each. An FTS phrase finds
    /// candidates, then the passage text decides. Stops at `limit` notes or after `budget`, keeping what it has,
    /// so a name that is a common word can't stall. Cancelling stops the query too.
    func mentions(of id: UUID, excluding linking: Set<UUID>, limit: Int = 50, budget: Duration = .milliseconds(100)) async -> UnlinkedMentions {
        guard let target = names.source(id: id), target.name.count >= Self.minimumMentionLength,
              let phrase = FTSQuery.phrase(target.name) else { return UnlinkedMentions() }
        let name = target.name
        let found = OSAllocatedUnfairLock(initialState: [LinkingNote]())
        let read = Task { [database, names] in
            try await database.writer.read { db -> Bool in
                dispatchPrecondition(condition: .notOnQueue(.main))
                var seen = Set<UUID>()
                // PDF pages have a page index: skipping them here keeps a book from eating the budget.
                let rows = try Row.fetchCursor(db, sql: """
                    SELECT p.source_id, p.start, p.text FROM passage_fts JOIN passage p ON p.id = passage_fts.rowid
                    WHERE passage_fts MATCH ? AND p.page_index IS NULL
                    """, arguments: [phrase])
                while let row = try rows.next() {
                    guard let noteID = UUID(uuidString: row["source_id"]), noteID != id, !linking.contains(noteID), !seen.contains(noteID),
                          let note = names.source(id: noteID), note.kind == .markdown else { continue }
                    let text: String = row["text"], start: Int = row["start"]
                    guard let hit = Self.mention(of: name, in: text) else { continue }
                    seen.insert(noteID)
                    let range = NSRange(location: start + hit.location, length: hit.length)
                    let place = Self.place(of: range, in: text, startingAt: start, noteID: noteID)
                    let link = InboundLink(range: range, snippet: place.snippet.text, anchor: place.anchor, match: place.snippet.match)
                    found.withLock { $0.append(LinkingNote(id: noteID, name: note.name, links: [link])) }
                    if seen.count == limit { return false }
                }
                return true
            }
        }
        let timer = Task { try await Task.sleep(for: budget); read.cancel() }
        let result = await withTaskCancellationHandler { await read.result } onCancel: { read.cancel() }
        timer.cancel()
        return UnlinkedMentions(notes: Self.sorted(found.withLock { $0 }), isPartial: (try? result.get()) != true)
    }

    /// The first whole-word use of `name` outside any `[[…]]`, ignoring case and diacritics.
    static func mention(of name: String, in text: String) -> NSRange? {
        let ns = text as NSString
        let links = LinkParser.links(in: text).map(\.range)
        func isWordCharacter(_ index: Int) -> Bool {
            guard index >= 0, index < ns.length, let scalar = UnicodeScalar(ns.character(at: index)) else { return false }
            return CharacterSet.alphanumerics.contains(scalar)
        }
        var from = 0
        while from < ns.length {
            let hit = ns.range(of: name, options: [.caseInsensitive, .diacriticInsensitive], range: NSRange(location: from, length: ns.length - from))
            guard hit.location != NSNotFound else { return nil }
            if !isWordCharacter(hit.location - 1), !isWordCharacter(NSMaxRange(hit)),
               !links.contains(where: { NSIntersectionRange($0, hit).length > 0 }) { return hit }
            from = NSMaxRange(hit)
        }
        return nil
    }

    private static let lineMarker = #"\s*(?:(?:[-*+>]|#{1,6}|\d+[.)])\s+)*(?:\[[ xX]\]\s+)?"#

    /// The line around `range`, about 90 units each side, as it reads: no list marker, and `[[…]]` shown by name.
    /// A link is never cut in two, and `range` is always in what's shown.
    static func snippet(of range: NSRange, in text: NSString) -> LinkSnippet {
        let radius = 90
        let line = text.lineRange(for: NSRange(location: range.location, length: 0))
        let tokens = LinkParser.links(in: text.substring(with: line)).map { parsed in
            var token = parsed
            token.range.location += line.location
            return token
        }
        var lower = max(line.location, range.location - radius), upper = min(NSMaxRange(line), NSMaxRange(range) + radius)
        for token in tokens.map(\.range) {
            if token.location < lower, NSMaxRange(token) > lower { lower = token.location }
            if token.location < upper, NSMaxRange(token) > upper { upper = NSMaxRange(token) }
        }
        let window = text.rangeOfComposedCharacterSequences(for: NSRange(location: lower, length: upper - lower))
        let marker = text.range(of: lineMarker, options: [.regularExpression, .anchored], range: window)
        var cursor = min(window.location + (marker.location == NSNotFound ? 0 : marker.length), range.location)
        var shown = window.location > line.location ? "…" : ""
        var match: NSRange?
        func copy(upTo end: Int) {
            guard end > cursor else { return }
            let piece = NSRange(location: cursor, length: end - cursor)
            if NSLocationInRange(range.location, piece) {
                match = NSRange(location: (shown as NSString).length + range.location - cursor, length: range.length)
            }
            shown += text.substring(with: piece)
            cursor = end
        }
        for token in tokens where token.range.location >= cursor && NSMaxRange(token.range) <= NSMaxRange(window) {
            copy(upTo: token.range.location)
            let isMatch = token.range.location == range.location
            let name = displayName(of: token, isMatch: isMatch)
            if isMatch { match = NSRange(location: (shown as NSString).length, length: (name as NSString).length) }
            shown += name
            cursor = NSMaxRange(token.range)
        }
        copy(upTo: NSMaxRange(window))
        while shown.last?.isWhitespace == true { shown.removeLast() }
        return LinkSnippet(text: shown + (NSMaxRange(window) < NSMaxRange(line) ? "…" : ""), match: match)
    }

    /// A label wins. The link in question also says where in the file it points.
    private static func displayName(of token: ParsedLink, isMatch: Bool) -> String {
        if let label = token.label { return label }
        guard isMatch else { return token.target }
        if let heading = token.heading { return "\(token.target) › \(heading)" }
        if let page = token.page { return "\(token.target), p. \(page)" }
        return token.target
    }

    /// `text` starts at `start` in the note, so passage and link offsets share one coordinate system.
    private static func place(of range: NSRange, in text: String, startingAt start: Int, noteID: UUID) -> (snippet: LinkSnippet, anchor: Anchor) {
        let ns = text as NSString
        let local = NSIntersectionRange(NSRange(location: range.location - start, length: range.length), NSRange(location: 0, length: ns.length))
        // A token cut by the passage's end has no whole quote: the position alone finds it.
        let anchor = local.length == range.length
            ? PassageAnchorFactory.anchor(sourceID: noteID, pageIndex: nil, start: range.location, end: NSMaxRange(range), text: ns.substring(with: local))
            : Anchor(sourceID: noteID, selectors: [.textPosition(start: range.location, end: NSMaxRange(range))])
        return (snippet(of: local, in: ns), anchor)
    }

    private static func sorted(_ notes: [LinkingNote]) -> [LinkingNote] {
        notes.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    private static func sortedByName(_ notes: [RepairNote]) -> [RepairNote] {
        notes.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }
}

nonisolated extension Neighbour {
    fileprivate init(_ source: NamedSource) {
        self.init(target: .file(source.id), name: source.name, kind: source.kind, lastOpenedAt: source.lastOpenedAt)
    }

    /// One group of link rows. Several spellings of one file arrive as several groups.
    fileprivate mutating func add(_ row: Row) {
        links += row["n"] as Int
        if row["embed"] as Bool { isEmbed = true }
    }

    fileprivate func mergingTwoWay(_ back: Neighbour) -> Neighbour {
        var merged = self
        merged.links += back.links
        merged.isEmbed = isEmbed || back.isEmbed
        merged.isTwoWay = true
        return merged
    }
}

extension AsyncStream {
    /// One signal for anything either stream emits, keeping one while the consumer is busy. Ends when the consumer stops.
    nonisolated func merged<Other: Sendable>(with other: AsyncStream<Other>) -> AsyncStream<Void> where Element: Sendable {
        AsyncStream<Void>(bufferingPolicy: .bufferingNewest(1)) { wake in
            let first = Task { for await _ in self { wake.yield() } }
            let second = Task { for await _ in other { wake.yield() } }
            wake.onTermination = { _ in first.cancel(); second.cancel() }
        }
    }
}
