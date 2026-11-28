import Foundation
import os

/// Short handles for marks, `m1`, `m2`, …, stable within one chat, so the agent never handles UUIDs (Q3).
nonisolated final class MarkHandles: Sendable {
    static let shared = MarkHandles()
    private let state = OSAllocatedUnfairLock<[UUID: [UUID]]>(initialState: [:])
    /// For a tool run outside a chat.
    private static let noSession = UUID(uuidString: "00000000-0000-0000-0000-000000000000")!

    /// The handle of a mark in a chat, given the first time it is shown.
    func handle(_ markID: UUID, session: UUID?) -> String {
        let key = session ?? Self.noSession
        return state.withLock { all in
            var list = all[key] ?? []
            if let at = list.firstIndex(of: markID) { return "m\(at + 1)" }
            list.append(markID)
            all[key] = list
            return "m\(list.count)"
        }
    }

    func markID(_ handle: String, session: UUID?) -> UUID? {
        let key = session ?? Self.noSession
        let trimmed = handle.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard trimmed.hasPrefix("m"), let n = Int(trimmed.dropFirst()), n > 0 else { return nil }
        return state.withLock { all in all[key].flatMap { n <= $0.count ? $0[n - 1] : nil } }
    }
}

/// How the mark tools write a mark: "m3 · Explain · Algorithms.pdf p. 41".
nonisolated enum MarkCard {
    static func place(_ mark: MarkRecord, name: String) -> String {
        for case let .pdfPage(index, label, _) in mark.anchor.selectors { return "\(name) p. \(label ?? "\(index + 1)")" }
        if let section = mark.section ?? heading(mark.anchor) { return "\(name) § \(section)" }
        return name
    }

    static func heading(_ anchor: Anchor) -> String? {
        for case let .headingPath(path) in anchor.selectors { return path.last }
        return nil
    }

    static func cut(_ text: String, _ limit: Int) -> String {
        let flat = text.replacingOccurrences(of: "\n", with: " ").trimmingCharacters(in: .whitespaces)
        return flat.count <= limit ? flat : String(flat.prefix(limit)) + "…"
    }

    static func title(_ mark: MarkRecord) -> String {
        let intent = mark.intent.rawValue.capitalized
        return mark.author == .agent ? "\(intent) (agent)" : intent
    }
}

/// `find_marks`: the user's marks across the library or in the document in view, filtered, grouped, paged, as
/// compact cards with handles. Read-only (Q6). Words match quote, note, replies, heading or chapter and file name,
/// any word, best first (Q7's measured default).
///
/// MVP: no date ranges beyond "the last N days"; no embeddings.
nonisolated struct FindMarksTool: AgentTool, Sendable {
    let name = "find_marks"
    let description = """
        Find the user's marks: passages they flagged in their documents with an intent (revisit = come back to it, \
        explain = they want it explained, note = they wrote a note on it). Use it when the user asks what they marked, \
        flagged, highlighted, noted or wanted explained, in the document in view or across the library. Returns cards \
        with short handles (m1, m2) to pass to open_marks for full detail, replies and connections. Words match the \
        quote, the note, the heading or chapter and the file name; any word counts, best matches first.
        """

    static let pageSize = 20
    private let store: BindMetadataStore
    private let inView: @Sendable () async -> UUID?
    private let names: @Sendable (UUID) -> String

    var inputSchema: [String: Any] {
        [
            "type": "object",
            "properties": [
                "query": ["type": "string", "description": "Words to look for. Leave out to list by the other filters, newest first."],
                "intent": ["type": "string", "enum": ["revisit", "explain", "note"]],
                "status": ["type": "string", "enum": ["current", "orphaned", "proposed", "removed"],
                           "description": "current (default) is shown marks, including orphaned ones whose place was lost; proposed are the agent's, not yet accepted."],
                "in_view": ["type": "boolean", "description": "Only the document in view."],
                "file": ["type": "string", "description": "Only files whose name contains this."],
                "days": ["type": "integer", "description": "Only marks made in the last N days."],
                "group_by": ["type": "string", "enum": ["file", "intent", "none"], "description": "Default file."],
                "detail": ["type": "string", "enum": ["concise", "detailed"], "description": "concise (default) cuts quotes to 200 characters."],
                "cursor": ["type": "integer", "description": "From the previous result's 'More' line."]
            ]
        ]
    }

    init(targets: WorkspaceTargets, store: BindMetadataStore = .shared) {
        self.init(store: store, inView: { await targets.current().active?.sourceID },
                  names: { SourceNameIndex.shared.source(id: $0)?.fileName ?? "Untitled" })
    }

    init(store: BindMetadataStore, inView: @escaping @Sendable () async -> UUID?, names: @escaping @Sendable (UUID) -> String) {
        self.store = store
        self.inView = inView
        self.names = names
    }

    func execute(input: ToolInput, context: ToolExecutionContext) async throws -> ToolOutput {
        let statuses: Set<MarkStatus> = switch input["status"] {
        case "orphaned": [.orphaned]
        case "proposed": [.proposed]
        case "removed": [.archived]
        default: [.active, .orphaned]
        }
        let intent = input["intent"].flatMap(MarkIntent.init(rawValue:))
        var source: UUID?
        if input.bool(forKey: "in_view") == true {
            guard let id = await inView() else { return .error("No document is in view. Leave out in_view to search the library.") }
            source = id
        }
        let since = input.int(forKey: "days").map { Date().addingTimeInterval(-Double(max(1, $0)) * 86_400) }
        let query = input["query"]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        var marks = query.isEmpty
            ? try await store.marks(intents: intent.map { [$0] }, statuses: statuses, from: since, sourceIDs: source.map { [$0] }, limit: 500)
            : try await store.searchMarks(query, sourceID: source, statuses: statuses, matching: .anyWord, limit: 200)
        marks = marks.filter { mark in
            (intent == nil || mark.intent == intent) && (since == nil || mark.createdAt >= since!)
        }
        if let file = input["file"]?.trimmingCharacters(in: .whitespacesAndNewlines), !file.isEmpty {
            marks = marks.filter { names($0.sourceID).localizedCaseInsensitiveContains(file) }
        }
        guard !marks.isEmpty else {
            return .success(query.isEmpty ? "No marks match those filters." : "No marks match \"\(query)\". A keyword search found nothing; try other words or fewer filters.")
        }
        let start = max(0, input.int(forKey: "cursor") ?? 0)
        guard start < marks.count else { return .success("No more marks: \(marks.count) in all.") }
        let page = Array(marks[start..<min(start + Self.pageSize, marks.count)])
        let detailed = input["detail"] == "detailed"
        let groupBy = input["group_by"] ?? "file"

        var groups: [(key: String, marks: [MarkRecord])] = []
        for mark in page {
            let key = switch groupBy {
            case "intent": mark.intent.rawValue.capitalized
            case "none": ""
            default: names(mark.sourceID)
            }
            if let at = groups.firstIndex(where: { $0.key == key }) { groups[at].marks.append(mark) } else { groups.append((key, [mark])) }
        }
        var out = "\(marks.count) mark\(marks.count == 1 ? "" : "s")\(query.isEmpty ? ", newest first" : ", best match first"); showing \(start + 1)–\(start + page.count)."
        for group in groups {
            if !group.key.isEmpty { out += "\n\n## \(group.key) (\(group.marks.count))" } else { out += "\n" }
            for mark in group.marks { out += "\n" + card(mark, detailed: detailed, session: context.sessionId) }
        }
        if start + page.count < marks.count { out += "\n\nMore: cursor=\(start + page.count)" }
        return .success(ToolOutput.capped(out))
    }

    private func card(_ mark: MarkRecord, detailed: Bool, session: UUID?) -> String {
        let handle = MarkHandles.shared.handle(mark.id, session: session)
        var line = "\(handle) · \(MarkCard.title(mark)) · \(MarkCard.place(mark, name: names(mark.sourceID)))"
        if mark.status == .orphaned { line += " · place lost" }
        line += "\n  \"\(MarkCard.cut(mark.quote, detailed ? 600 : 200))\""
        if let note = mark.noteText { line += "\n  note: \(MarkCard.cut(note, detailed ? 600 : 160))" }
        var counts: [String] = []
        if mark.replyCount > 0 { counts.append("\(mark.replyCount) repl\(mark.replyCount == 1 ? "y" : "ies")") }
        if mark.attachmentCount > 0 { counts.append("attached in \(mark.attachmentCount) note paragraph\(mark.attachmentCount == 1 ? "" : "s")") }
        if detailed { counts.append("marked \(mark.createdAt.formatted(date: .abbreviated, time: .omitted))") }
        if !counts.isEmpty { line += "\n  " + counts.joined(separator: " · ") }
        return line
    }
}

/// `open_marks`: the full detail of marks by handle: the whole quote with the words around it, the note, the
/// replies, and the note paragraphs each is attached in, with the other marks those paragraphs attach (a connection,
/// Q2). Read-only.
nonisolated struct OpenMarksTool: AgentTool, Sendable {
    let name = "open_marks"
    let description = """
        Full detail of marks found with find_marks, by handle (m1, m3): the whole quote with the words around it, the \
        note, replies, and the note paragraphs each mark is attached in, with the other marks those paragraphs attach. \
        A paragraph attaching two marks is a connection the user or the agent wrote; its text says how they relate.
        """

    static let maxMarks = 10
    private let store: BindMetadataStore
    private let names: @Sendable (UUID) -> String

    var inputSchema: [String: Any] {
        [
            "type": "object",
            "properties": [
                "handles": ["type": "array", "items": ["type": "string"], "description": "Handles from find_marks, up to 10."]
            ],
            "required": ["handles"]
        ]
    }

    init(store: BindMetadataStore = .shared, names: @escaping @Sendable (UUID) -> String = { SourceNameIndex.shared.source(id: $0)?.fileName ?? "Untitled" }) {
        self.store = store
        self.names = names
    }

    func execute(input: ToolInput, context: ToolExecutionContext) async throws -> ToolOutput {
        let raw: [String] = input.values["handles"]?.arrayValue?.compactMap(\.scalarString)
            ?? input["handles"].map { $0.split(whereSeparator: { $0 == "," || $0 == " " }).map(String.init) } ?? []
        let handles = Array(raw.prefix(Self.maxMarks))
        guard !handles.isEmpty else { return .error("open_marks needs handles from find_marks, such as [\"m1\", \"m3\"].") }
        let session = context.sessionId
        let ids = handles.compactMap { MarkHandles.shared.markID($0, session: session) }
        let unknown = handles.filter { MarkHandles.shared.markID($0, session: session) == nil }
        let marks = try await store.marks(ids: ids)
        var out: [String] = []
        for id in ids {
            guard let mark = marks.first(where: { $0.id == id }) else { continue }
            out.append(try await detail(mark, session: session))
        }
        if !unknown.isEmpty { out.append("Unknown handles: \(unknown.joined(separator: ", ")). Use handles from find_marks in this chat.") }
        return .success(ToolOutput.capped(out.joined(separator: "\n\n")))
    }

    private func detail(_ mark: MarkRecord, session: UUID?) async throws -> String {
        let handle = MarkHandles.shared.handle(mark.id, session: session)
        var text = "### \(handle) · \(MarkCard.title(mark)) · \(MarkCard.place(mark, name: names(mark.sourceID)))"
        if mark.status != .active { text += " · \(mark.status == .orphaned ? "place lost" : mark.status.rawValue)" }
        var context: (prefix: String, suffix: String)?
        for case let .textQuote(_, prefix, suffix) in mark.anchor.selectors where !(prefix.isEmpty && suffix.isEmpty) { context = (prefix, suffix) }
        text += "\nQuote: \(context.map { "…\($0.prefix)[" } ?? "\"")\(MarkCard.cut(mark.quote, 2000))\(context.map { "]\($0.suffix)…" } ?? "\"")"
        if let note = mark.noteText { text += "\nNote: \(note)" }
        let replies = try await store.replies(markID: mark.id)
        if !replies.isEmpty {
            text += "\nReplies:" + replies.map { "\n- \($0.author == .agent ? "agent" : "user"): \(MarkCard.cut($0.body, 600))" }.joined()
        }
        let attachments = try await store.attachments(markID: mark.id).filter { $0.status == .active }
        if !attachments.isEmpty {
            text += "\nAttached in:"
            for attachment in attachments {
                let paragraph = attachment.anchor.selectors.lazy.compactMap { if case let .textQuote(exact, _, _) = $0 { exact } else { nil } }.first ?? ""
                text += "\n- \(names(attachment.noteSourceID)): \"\(MarkCard.cut(paragraph, 400))\""
                // The other marks the same paragraph attaches: a connection.
                let others = try await store.attachments(noteSourceID: attachment.noteSourceID)
                    .filter { $0.markID != mark.id && $0.status == .active && $0.anchor.textStart == attachment.anchor.textStart }
                if !others.isEmpty {
                    let linked = try await store.marks(ids: others.map(\.markID))
                    text += "\n  also attaches: " + linked.map {
                        "\(MarkHandles.shared.handle($0.id, session: session)) (\(MarkCard.title($0)) · \(MarkCard.place($0, name: names($0.sourceID))): \"\(MarkCard.cut($0.quote, 120))\")"
                    }.joined(separator: "; ")
                }
            }
        }
        return text
    }
}
