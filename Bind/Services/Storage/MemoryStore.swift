import Foundation
import GRDB

// MARK: - Records

nonisolated public enum MemoryScope: Hashable, Sendable {
    case global
    case goal(UUID)

    /// Nil for anything but `global` or `goal:<id>`.
    public init?(rawValue: String) {
        if rawValue == "global" {
            self = .global
        } else if rawValue.hasPrefix("goal:"), let id = UUID(uuidString: String(rawValue.dropFirst(5))) {
            self = .goal(id)
        } else {
            return nil
        }
    }

    public var rawValue: String {
        switch self {
        case .global: return "global"
        case .goal(let id): return "goal:\(id.uuidString)"
        }
    }
}

nonisolated public enum MemoryKind: String, Sendable, CaseIterable {
    case instruction, fact
}

nonisolated public enum MemoryAuthor: String, Sendable {
    case user, agent
}

nonisolated public enum MemoryStatus: String, Sendable {
    case active, proposed, superseded
}

/// MVP: no retrieval, embeddings or background extraction; everything active is rendered. Later
/// steps are tracked outside this repository.
nonisolated public struct MemoryItemRecord: Sendable, Equatable {
    public static let maximumLength = 280

    /// The short, stable name the agent uses for this item.
    public var ref: String { String(id.uuidString.prefix(8)).lowercased() }

    public var id: UUID
    public var scope: MemoryScope
    public var kind: MemoryKind
    public var text: String
    public var author: MemoryAuthor
    public var status: MemoryStatus
    public var supersedesID: UUID?
    public var originChatID: UUID?
    public var createdAt: Date
    public var updatedAt: Date

    public init(
        id: UUID = UUID(),
        scope: MemoryScope = .global,
        kind: MemoryKind,
        text: String,
        author: MemoryAuthor,
        status: MemoryStatus = .active,
        supersedesID: UUID? = nil,
        originChatID: UUID? = nil,
        createdAt: Date = Date()
    ) {
        self.id = id
        self.scope = scope
        self.kind = kind
        self.text = text
        self.author = author
        self.status = status
        self.supersedesID = supersedesID
        self.originChatID = originChatID
        self.createdAt = createdAt
        self.updatedAt = createdAt
    }
}

nonisolated public struct RenderedMemory: Sendable, Equatable {
    /// Empty when there is nothing to inject.
    public let text: String
    public let leftOut: Int
}

nonisolated public enum MemoryError: LocalizedError, Equatable {
    case textTooLong(Int)
    case lineTooLong(line: Int, length: Int)
    case nothingToSupersede(UUID)

    public var errorDescription: String? {
        switch self {
        case .textTooLong(let count):
            return "Memory text is \(count) characters; the limit is \(MemoryItemRecord.maximumLength)."
        case .lineTooLong(let line, let length):
            return "Line \(line) is \(length) characters; the limit is \(MemoryItemRecord.maximumLength)."
        case .nothingToSupersede(let id):
            return "No active memory item has the id \(id.uuidString)."
        }
    }
}

// MARK: - Store

nonisolated extension BindMetadataStore {
    /// Tokens of memory a chat prompt can carry.
    public static let chatMemoryBudget = 600

    /// Saves an item, retiring the one it supersedes in the same transaction.
    @discardableResult
    public func addMemory(_ item: MemoryItemRecord) async throws -> MemoryItemRecord {
        try await updateMemory(retiring: item.supersedesID.map { [$0] } ?? [], adding: item)
        return item
    }

    /// Retires items and optionally adds one, all or nothing.
    public func updateMemory(retiring ids: [UUID], adding item: MemoryItemRecord?) async throws {
        if let item, item.text.count > MemoryItemRecord.maximumLength {
            throw MemoryError.textTooLong(item.text.count)
        }
        try await write { db in
            for id in ids { try Self.retireMemory(id, at: item?.createdAt ?? Date(), db) }
            if let item { try Self.insertMemory(item, db) }
        }
    }

    /// Applies an edit of the plain-text list. Only what changed between `before` and `after` is
    /// touched, so an item the agent saved while the page was open survives.
    public func editGlobalMemory(from before: [String], to after: [String], at now: Date = Date()) async throws {
        let clean = { (lines: [String]) in
            lines.map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        }
        let wanted = clean(after)
        for (index, line) in after.enumerated() where line.trimmingCharacters(in: .whitespaces).count > MemoryItemRecord.maximumLength {
            throw MemoryError.lineTooLong(line: index + 1, length: line.count)
        }
        let removed = Set(clean(before)).subtracting(wanted)
        try await write { db in
            let active = try Row.fetchAll(db, sql: "SELECT id, text FROM memory_item WHERE scope = 'global' AND status = 'active'")
                .map { (id: $0["id"] as String, text: $0["text"] as String) }
            for item in active where removed.contains(item.text) {
                if let id = UUID(uuidString: item.id) { try Self.retireMemory(id, at: now, db) }
            }
            var present = Set(active.map(\.text))
            // Oldest row first, so the top line of the edit reads as the newest.
            var additions: [String] = []
            for line in wanted where present.insert(line).inserted { additions.append(line) }
            for line in additions.reversed() {
                try Self.insertMemory(MemoryItemRecord(kind: .instruction, text: line, author: .user, createdAt: now), db)
            }
        }
    }

    /// The active item a ref names, or nil.
    public func activeMemory(ref: String) async throws -> MemoryItemRecord? {
        try await read { db in
            try Row.fetchOne(
                db,
                sql: "SELECT * FROM memory_item WHERE status = 'active' AND lower(id) LIKE ? ORDER BY created_at DESC LIMIT 1",
                arguments: [ref.lowercased() + "%"]
            ).flatMap(Self.memoryItem)
        }
    }

    /// The active global items' text, newest first.
    public func globalMemoryLines() async throws -> [String] {
        try await read { db in
            try String.fetchAll(
                db,
                sql: "SELECT text FROM memory_item WHERE scope = 'global' AND status = 'active' ORDER BY created_at DESC, rowid DESC"
            )
        }
    }

    private static func retireMemory(_ id: UUID, at time: Date, _ db: Database) throws {
        try db.execute(
            sql: "UPDATE memory_item SET status = 'superseded', updated_at = ? WHERE id = ? AND status = 'active'",
            arguments: [time, id.uuidString]
        )
        guard db.changesCount == 1 else { throw MemoryError.nothingToSupersede(id) }
        try insertEvents([ActivityEventRecord(kind: .memoryChanged, ref: id.uuidString)], db)
    }

    private static func insertMemory(_ item: MemoryItemRecord, _ db: Database) throws {
        try db.execute(
            sql: """
                INSERT INTO memory_item(id, scope, kind, text, author, status, supersedes_id, origin_chat_id, created_at, updated_at)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                """,
            arguments: [
                item.id.uuidString, item.scope.rawValue, item.kind.rawValue, item.text, item.author.rawValue,
                item.status.rawValue, item.supersedesID?.uuidString, item.originChatID?.uuidString,
                item.createdAt, item.updatedAt,
            ]
        )
        try insertEvents([ActivityEventRecord(kind: .memoryChanged, ref: item.id.uuidString)], db)
    }

    /// Every item in a scope, history included, newest first.
    public func memoryItems(scope: MemoryScope) async throws -> [MemoryItemRecord] {
        try await read { db in
            try Row.fetchAll(
                db,
                sql: "SELECT * FROM memory_item WHERE scope = ? ORDER BY created_at DESC, rowid DESC",
                arguments: [scope.rawValue]
            ).compactMap(Self.memoryItem)
        }
    }

    /// The block injected into a prompt: active global items plus the goal's, instructions first
    /// and then newest first, cut at `budget` tokens (characters over four).
    public func renderedMemory(goalID: UUID? = nil, budget: Int = chatMemoryBudget) async throws -> RenderedMemory {
        try await read { db in
            let goalScope = goalID.map { MemoryScope.goal($0).rawValue } ?? ""
            let rows = try Row.fetchAll(
                db,
                sql: """
                    SELECT id, kind, text FROM memory_item
                    WHERE status = 'active' AND (scope = 'global' OR scope = ?)
                    ORDER BY kind = 'instruction' DESC, created_at DESC, rowid DESC
                    """,
                arguments: [goalScope]
            )
            var characters = budget * 4
            var lines: [String] = []
            for row in rows {
                let ref = String((row["id"] as String).prefix(8)).lowercased()
                let line = "- [\(ref)] \(row["text"] as String)"
                guard line.count + 1 <= characters else { break }
                characters -= line.count + 1
                lines.append(line)
            }
            return RenderedMemory(text: lines.joined(separator: "\n"), leftOut: rows.count - lines.count)
        }
    }

    private static func memoryItem(_ row: Row) -> MemoryItemRecord? {
        guard let id = UUID(uuidString: row["id"]),
              let scope = MemoryScope(rawValue: row["scope"]),
              let kind = MemoryKind(rawValue: row["kind"]),
              let author = MemoryAuthor(rawValue: row["author"]),
              let status = MemoryStatus(rawValue: row["status"]) else { return nil }
        var item = MemoryItemRecord(
            id: id, scope: scope, kind: kind, text: row["text"], author: author, status: status,
            supersedesID: (row["supersedes_id"] as String?).flatMap(UUID.init(uuidString:)),
            originChatID: (row["origin_chat_id"] as String?).flatMap(UUID.init(uuidString:)),
            createdAt: row["created_at"]
        )
        item.updatedAt = row["updated_at"]
        return item
    }
}
