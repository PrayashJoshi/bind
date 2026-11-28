import Foundation
import GRDB
import os

// MARK: - Records

/// What an event says happened. A kind written by a later version is kept when read.
nonisolated public enum ActivityKind: Hashable, Sendable {
    case opened, edited, marked, asked, citedOpen, memoryChanged, goalNotesChanged, chatGoalChanged, evidenceRecorded
    case unknown(String)

    public init(rawValue: String) {
        switch rawValue {
        case "opened": self = .opened
        case "edited": self = .edited
        case "marked": self = .marked
        case "asked": self = .asked
        case "cited_open": self = .citedOpen
        case "memory_changed": self = .memoryChanged
        case "goal_notes_changed": self = .goalNotesChanged
        case "chat_goal_changed": self = .chatGoalChanged
        case "evidence_recorded": self = .evidenceRecorded
        default: self = .unknown(rawValue)
        }
    }

    public var rawValue: String {
        switch self {
        case .opened: return "opened"
        case .edited: return "edited"
        case .marked: return "marked"
        case .asked: return "asked"
        case .citedOpen: return "cited_open"
        case .memoryChanged: return "memory_changed"
        case .goalNotesChanged: return "goal_notes_changed"
        case .chatGoalChanged: return "chat_goal_changed"
        case .evidenceRecorded: return "evidence_recorded"
        case .unknown(let raw): return raw
        }
    }
}

nonisolated public struct ActivityEventRecord: Sendable, Equatable {
    public var id: Int64?
    public var time: Date
    public var kind: ActivityKind
    public var sourceID: UUID?
    public var goalID: UUID?
    /// The id of what the event is about: a mark, a chat, a memory item.
    public var ref: String?
    /// A small JSON string.
    public var detail: String?

    public init(id: Int64? = nil, time: Date = Date(), kind: ActivityKind, sourceID: UUID? = nil, goalID: UUID? = nil, ref: String? = nil, detail: String? = nil) {
        self.id = id
        self.time = time
        self.kind = kind
        self.sourceID = sourceID
        self.goalID = goalID
        self.ref = ref
        self.detail = detail
    }
}

nonisolated public struct TouchedSource: Sendable, Equatable {
    public let sourceID: UUID
    public let latest: Date
}

// MARK: - Store

nonisolated extension BindMetadataStore {
    /// One transaction for the batch. An event whose source has since been deleted is skipped.
    public func appendEvents(_ events: [ActivityEventRecord]) async throws {
        guard !events.isEmpty else { return }
        try await write { db in try Self.insertEvents(events, db) }
    }

    /// For writes that must land in the same transaction as the event they describe.
    static func insertEvents(_ events: [ActivityEventRecord], _ db: Database) throws {
        let statement = try db.cachedStatement(sql: """
            INSERT INTO event(time, kind, source_id, goal_id, ref, detail)
            SELECT :time, :kind, :source, :goal, :ref, :detail
            WHERE :source IS NULL OR EXISTS (SELECT 1 FROM source WHERE id = :source)
            """)
        for event in events {
            try statement.execute(arguments: [
                "time": event.time,
                "kind": event.kind.rawValue,
                "source": event.sourceID?.uuidString,
                "goal": event.goalID?.uuidString,
                "ref": event.ref,
                "detail": event.detail,
            ])
        }
    }

    /// Newest first.
    public func events(
        since: Date? = nil,
        until: Date? = nil,
        kinds: Set<ActivityKind>? = nil,
        sourceID: UUID? = nil,
        limit: Int = 200
    ) async throws -> [ActivityEventRecord] {
        try await read { db in
            var clauses: [String] = []
            var arguments: [any DatabaseValueConvertible] = []
            if let since { clauses.append("time >= ?"); arguments.append(since) }
            if let until { clauses.append("time < ?"); arguments.append(until) }
            if let sourceID { clauses.append("source_id = ?"); arguments.append(sourceID.uuidString) }
            if let kinds { Self.appendKinds(kinds, to: &clauses, &arguments) }
            let filter = clauses.isEmpty ? "" : "WHERE " + clauses.joined(separator: " AND ")
            arguments.append(limit)
            return try Row.fetchAll(
                db,
                sql: "SELECT * FROM event \(filter) ORDER BY time DESC, id DESC LIMIT ?",
                arguments: StatementArguments(arguments)
            ).map { row in
                ActivityEventRecord(
                    id: row["id"],
                    time: row["time"],
                    kind: ActivityKind(rawValue: row["kind"]),
                    sourceID: (row["source_id"] as String?).flatMap(UUID.init(uuidString:)),
                    goalID: (row["goal_id"] as String?).flatMap(UUID.init(uuidString:)),
                    ref: row["ref"],
                    detail: row["detail"]
                )
            }
        }
    }

    /// Each source with an event since `since`, once, with its latest time, newest first.
    public func sourcesTouched(since: Date, kinds: Set<ActivityKind>? = nil) async throws -> [TouchedSource] {
        try await read { db in
            var clauses = ["time >= ?", "source_id IS NOT NULL"]
            var arguments: [any DatabaseValueConvertible] = [since]
            if let kinds { Self.appendKinds(kinds, to: &clauses, &arguments) }
            return try Row.fetchAll(
                db,
                sql: """
                    SELECT source_id, MAX(time) AS latest FROM event
                    WHERE \(clauses.joined(separator: " AND "))
                    GROUP BY source_id ORDER BY latest DESC
                    """,
                arguments: StatementArguments(arguments)
            ).compactMap { row in
                guard let id = UUID(uuidString: row["source_id"]) else { return nil }
                return TouchedSource(sourceID: id, latest: row["latest"])
            }
        }
    }

    private static func appendKinds(_ kinds: Set<ActivityKind>, to clauses: inout [String], _ arguments: inout [any DatabaseValueConvertible]) {
        clauses.append("kind IN (\(Array(repeating: "?", count: kinds.count).joined(separator: ",")))")
        arguments += kinds.map(\.rawValue)
    }
}

// MARK: - Log

/// Buffers events and writes them in batches. Recording is a lock and an append: no await, no
/// transaction, nothing thrown to the caller. It records facts only; nothing reads this to decide
/// what you know.
///
/// MVP: no pruning. A few hundred rows a day stays small for years; revisit at a measured size.
public actor ActivityLog {
    public static let shared = ActivityLog(store: .shared)

    private struct Buffer {
        var pending: [ActivityEventRecord] = []
        var lastWritten: [String: Date] = [:]
    }

    /// How often one source can log these. A long writing session is a handful of rows, and
    /// opening a file through two paths at once is one.
    private static let minimumSpacing: [ActivityKind: TimeInterval] = [.edited: 600, .opened: 5]

    private let store: BindMetadataStore
    private let batchSize: Int
    private let flushDelay: Duration
    private let now: @Sendable () -> Date
    private nonisolated let buffer = OSAllocatedUnfairLock(initialState: Buffer())

    public init(
        store: BindMetadataStore,
        batchSize: Int = 32,
        flushDelay: Duration = .seconds(1),
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.store = store
        self.batchSize = batchSize
        self.flushDelay = flushDelay
        self.now = now
    }

    public nonisolated func record(
        _ kind: ActivityKind,
        sourceID: UUID? = nil,
        goalID: UUID? = nil,
        ref: String? = nil,
        detail: String? = nil
    ) {
        let time = now()
        let count = buffer.withLock { state -> Int? in
            if let spacing = Self.minimumSpacing[kind], let sourceID {
                let key = "\(kind.rawValue):\(sourceID.uuidString)"
                if let last = state.lastWritten[key], time.timeIntervalSince(last) < spacing { return nil }
                state.lastWritten[key] = time
            }
            state.pending.append(ActivityEventRecord(time: time, kind: kind, sourceID: sourceID, goalID: goalID, ref: ref, detail: detail))
            return state.pending.count
        }
        guard let count else { return }
        if count >= batchSize {
            Task { await self.flush() }
        } else if count == 1 {
            let delay = flushDelay
            Task {
                try? await Task.sleep(for: delay)
                await self.flush()
            }
        }
    }

    /// Writes whatever is buffered. A failed batch is logged and dropped; activity is not worth an error.
    public func flush() async {
        let batch = buffer.withLock { state -> [ActivityEventRecord] in
            defer { state.pending = [] }
            return state.pending
        }
        do {
            try await store.appendEvents(batch)
        } catch {
            Logger(subsystem: "com.bind.app", category: "ActivityLog")
                .error("Dropped \(batch.count) events: \(error.localizedDescription, privacy: .public)")
        }
    }
}
