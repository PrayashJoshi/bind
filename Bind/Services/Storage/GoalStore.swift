import Foundation
import GRDB

// MARK: - Records

nonisolated public enum GoalStatus: String, Sendable, CaseIterable {
    case active, paused, done
}

nonisolated public enum GoalMemberKind: String, Sendable {
    case source, folder, linkedFolder = "linked_folder"
}

/// A few things you are working toward. Title, intent, status and members are yours; `agentNotes`
/// are the agent's own.
///
/// MVP: membership is explicit, nothing is inferred from links, and there is no list UI until Home.
nonisolated public struct GoalRecord: Sendable, Equatable, Identifiable {
    public static let intentLimit = 1_000
    public static let agentNotesLimit = 2_000

    public var id: UUID
    public var title: String
    public var status: GoalStatus
    public var intent: String
    public var agentNotes: String
    public var agentNotesUpdatedAt: Date?
    public var rank: Int
    public var createdAt: Date
    public var updatedAt: Date

    public init(id: UUID = UUID(), title: String, status: GoalStatus = .active, intent: String = "", rank: Int = 0, createdAt: Date = Date()) {
        self.id = id
        self.title = title
        self.status = status
        self.intent = intent
        self.agentNotes = ""
        self.agentNotesUpdatedAt = nil
        self.rank = rank
        self.createdAt = createdAt
        self.updatedAt = createdAt
    }
}

nonisolated public enum GoalError: LocalizedError, Equatable {
    case notFound(UUID)
    case notActive(UUID)
    case intentTooLong(Int)
    case notesTooLong(Int)

    public var errorDescription: String? {
        switch self {
        case .notFound(let id): return "No goal has the id \(id.uuidString)."
        case .notActive(let id): return "The goal \(id.uuidString) isn't active."
        case .intentTooLong(let count): return "The intent is \(count) characters; the limit is \(GoalRecord.intentLimit)."
        case .notesTooLong(let count): return "The notes are \(count) characters; the limit is \(GoalRecord.agentNotesLimit)."
        }
    }
}

// MARK: - Store

nonisolated extension BindMetadataStore {
    @discardableResult
    public func createGoal(_ goal: GoalRecord) async throws -> GoalRecord {
        guard goal.intent.count <= GoalRecord.intentLimit else { throw GoalError.intentTooLong(goal.intent.count) }
        return try await write { db in
            try db.execute(
                sql: """
                    INSERT INTO goal(id, title, status, intent, agent_notes, agent_notes_updated_at, rank, created_at, updated_at)
                    VALUES (?, ?, ?, ?, '', NULL, ?, ?, ?)
                    """,
                arguments: [goal.id.uuidString, goal.title, goal.status.rawValue, goal.intent, goal.rank, goal.createdAt, goal.updatedAt]
            )
            return goal
        }
    }

    public func fetchGoal(id: UUID) async throws -> GoalRecord? {
        try await read { db in
            try Row.fetchOne(db, sql: "SELECT * FROM goal WHERE id = ?", arguments: [id.uuidString]).flatMap(Self.goal)
        }
    }

    public func fetchGoals(status: GoalStatus? = nil) async throws -> [GoalRecord] {
        try await read { db in
            try Self.goals(status: status, db)
        }
    }

    /// The user's fields. An agent reaches this only through a confirmed proposal.
    public func updateGoal(id: UUID, title: String? = nil, intent: String? = nil, status: GoalStatus? = nil) async throws {
        if let intent, intent.count > GoalRecord.intentLimit { throw GoalError.intentTooLong(intent.count) }
        try await write { db in
            try db.execute(
                sql: """
                    UPDATE goal SET title = COALESCE(?, title), intent = COALESCE(?, intent), status = COALESCE(?, status), updated_at = ?
                    WHERE id = ?
                    """,
                arguments: [title, intent, status?.rawValue, Date(), id.uuidString]
            )
            guard db.changesCount == 1 else { throw GoalError.notFound(id) }
        }
    }

    /// Goal-scoped memory is kept as superseded history rather than orphaned.
    public func deleteGoal(id: UUID) async throws {
        try await write { db in
            try db.execute(
                sql: "UPDATE memory_item SET status = 'superseded', updated_at = ? WHERE scope = ? AND status != 'superseded'",
                arguments: [Date(), MemoryScope.goal(id).rawValue]
            )
            try db.execute(sql: "DELETE FROM goal WHERE id = ?", arguments: [id.uuidString])
        }
    }

    public func addGoalMember(goalID: UUID, kind: GoalMemberKind, memberID: UUID) async throws {
        try await write { db in
            try db.execute(
                sql: "INSERT OR IGNORE INTO goal_member(goal_id, member_kind, member_id, added_at) VALUES (?, ?, ?, ?)",
                arguments: [goalID.uuidString, kind.rawValue, memberID.uuidString, Date()]
            )
        }
    }

    /// Every file in the goal, expanding folder members, so a file added to a folder later belongs.
    public func goalSourceIDs(_ goalID: UUID) async throws -> Set<UUID> {
        try await read { db in
            let rows = try String.fetchAll(
                db,
                sql: """
                    WITH RECURSIVE members AS (
                        SELECT member_kind, member_id FROM goal_member WHERE goal_id = :goal
                    ),
                    managed(id) AS (
                        SELECT member_id FROM members WHERE member_kind = 'folder'
                        UNION
                        SELECT folder.id FROM folder JOIN managed ON folder.parent_folder_id = managed.id
                    ),
                    files AS (SELECT * FROM source WHERE is_directory = 0 AND state = 'present')
                    SELECT id FROM files WHERE storage = 'managed' AND folder_id IN managed
                    UNION
                    SELECT id FROM files WHERE linked_folder_id IN (SELECT member_id FROM members WHERE member_kind = 'linked_folder')
                    UNION
                    SELECT id FROM files WHERE id IN (SELECT member_id FROM members WHERE member_kind = 'source')
                    UNION
                    SELECT files.id FROM files
                    JOIN source AS directory ON directory.linked_folder_id = files.linked_folder_id
                    WHERE directory.is_directory = 1
                      AND directory.id IN (SELECT member_id FROM members WHERE member_kind = 'source')
                      AND files.rel_path > directory.rel_path || '/' AND files.rel_path < directory.rel_path || '0'
                    """,
                arguments: ["goal": goalID.uuidString]
            )
            return Set(rows.compactMap(UUID.init(uuidString:)))
        }
    }

    /// Replaces the whole block. The previous text goes in the event, so one undo restores it.
    public func updateGoalNotes(goalID: UUID, notes: String) async throws {
        guard notes.count <= GoalRecord.agentNotesLimit else { throw GoalError.notesTooLong(notes.count) }
        try await write { db in
            guard let previous = try String.fetchOne(db, sql: "SELECT agent_notes FROM goal WHERE id = ?", arguments: [goalID.uuidString]) else {
                throw GoalError.notFound(goalID)
            }
            try db.execute(
                sql: "UPDATE goal SET agent_notes = ?, agent_notes_updated_at = ? WHERE id = ?",
                arguments: [notes, Date(), goalID.uuidString]
            )
            let detail = String(data: try JSONEncoder().encode(["previous": previous]), encoding: .utf8)
            try Self.insertEvents([ActivityEventRecord(kind: .goalNotesChanged, goalID: goalID, detail: detail)], db)
        }
    }

    public func chatGoalID(chatID: UUID) async throws -> UUID? {
        try await read { db in
            try String.fetchOne(db, sql: "SELECT goal_id FROM chat_goal WHERE chat_id = ?", arguments: [chatID.uuidString])
                .flatMap(UUID.init(uuidString:))
        }
    }

    /// Refused unless the goal exists and is active. The previous goal goes in the event.
    public func setChatGoal(chatID: UUID, goalID: UUID) async throws {
        try await write { db in
            guard let status = try String.fetchOne(db, sql: "SELECT status FROM goal WHERE id = ?", arguments: [goalID.uuidString]) else {
                throw GoalError.notFound(goalID)
            }
            guard status == GoalStatus.active.rawValue else { throw GoalError.notActive(goalID) }
            let previous = try String.fetchOne(db, sql: "SELECT goal_id FROM chat_goal WHERE chat_id = ?", arguments: [chatID.uuidString])
            try db.execute(
                sql: "INSERT INTO chat_goal(chat_id, goal_id, set_at) VALUES (?, ?, ?) ON CONFLICT(chat_id) DO UPDATE SET goal_id = excluded.goal_id, set_at = excluded.set_at",
                arguments: [chatID.uuidString, goalID.uuidString, Date()]
            )
            let detail = previous.map { #"{"previous":"\#($0)"}"# }
            try Self.insertEvents([ActivityEventRecord(kind: .chatGoalChanged, goalID: goalID, ref: chatID.uuidString, detail: detail)], db)
        }
    }

    /// Prompt blocks for a chat: memory, the active goals, and the chat's own goal if it has one.
    public func promptContext(chatID: UUID) async throws -> AgentPromptContext {
        let (goals, current) = try await read { db -> ([GoalRecord], GoalRecord?) in
            let goals = try Self.goals(status: .active, db)
            let chosen = try String.fetchOne(db, sql: "SELECT goal_id FROM chat_goal WHERE chat_id = ?", arguments: [chatID.uuidString])
            return (goals, goals.first { $0.id.uuidString == chosen })
        }
        return AgentPromptContext(memory: try await renderedMemory(goalID: current?.id), goals: goals, currentGoal: current)
    }

    private static func goals(status: GoalStatus?, _ db: Database) throws -> [GoalRecord] {
        try Row.fetchAll(
            db,
            sql: "SELECT * FROM goal WHERE (?1 IS NULL OR status = ?1) ORDER BY rank, created_at",
            arguments: [status?.rawValue]
        ).compactMap(goal)
    }

    private static func goal(_ row: Row) -> GoalRecord? {
        guard let id = UUID(uuidString: row["id"]), let status = GoalStatus(rawValue: row["status"]) else { return nil }
        var goal = GoalRecord(id: id, title: row["title"], status: status, intent: row["intent"], rank: row["rank"], createdAt: row["created_at"])
        goal.agentNotes = row["agent_notes"]
        goal.agentNotesUpdatedAt = row["agent_notes_updated_at"]
        goal.updatedAt = row["updated_at"]
        return goal
    }
}

nonisolated public struct AgentPromptContext: Sendable, Equatable {
    public var memory: RenderedMemory
    public var goals: [GoalRecord]
    public var currentGoal: GoalRecord?

    public init(memory: RenderedMemory, goals: [GoalRecord] = [], currentGoal: GoalRecord? = nil) {
        self.memory = memory
        self.goals = goals
        self.currentGoal = currentGoal
    }

    /// Stable text: it changes only when memory or a goal does.
    public var promptSections: [String] {
        var sections: [String] = []
        if !memory.text.isEmpty {
            let more = memory.leftOut > 0 ? "\n(\(memory.leftOut) older items not shown.)" : ""
            sections.append("<memory>\nWhat the user has asked you to keep in mind. Each item starts with its ref. If two items conflict, follow the one listed first.\n\(memory.text)\(more)\n</memory>")
        }
        if !goals.isEmpty {
            let lines = goals.map { "- \($0.title) (\($0.id.uuidString))" }.joined(separator: "\n")
            sections.append("""
                <goals>
                The user's active goals:
                \(lines)
                If this chat's work clearly contributes to one, call `set_chat_goal` once you know which. Leave ordinary chats without one.
                </goals>
                """)
        }
        if let goal = currentGoal {
            let intent = goal.intent.isEmpty ? "" : "\nThe user's intent: \(goal.intent)"
            let notes = goal.agentNotes.isEmpty ? "" : "\nYour notes on this goal:\n\(goal.agentNotes)"
            sections.append("<current-goal id=\"\(goal.id.uuidString)\">\n\(goal.title)\(intent)\(notes)\n</current-goal>")
        }
        return sections
    }
}
