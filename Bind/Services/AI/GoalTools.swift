import Foundation

/// The agent's own working notes inside a goal. Applies at once; the event keeps the old text.
nonisolated public struct UpdateGoalNotesTool: AgentTool, Sendable {
    public let name = "update_goal_notes"
    public let description = """
        Replace your own working notes for a goal: what you've learned about how to help with it. \
        These notes are yours and never change what the user wrote.
        """
    private let store: BindMetadataStore

    public init(store: BindMetadataStore = .shared) { self.store = store }

    public var inputSchema: [String: Any] {
        [
            "type": "object",
            "properties": [
                "goal_id": ["type": "string"],
                "notes": ["type": "string", "description": "The whole new text, at most \(GoalRecord.agentNotesLimit) characters."],
            ],
            "required": ["goal_id", "notes"],
        ]
    }

    public func category(for input: ToolInput) -> ToolCategory { .workspaceUI }

    public func execute(input: ToolInput, context: ToolExecutionContext) async throws -> ToolOutput {
        guard let id = input["goal_id"].flatMap(UUID.init(uuidString:)) else { return .error("\"goal_id\" must be a goal's id.") }
        guard let notes = input["notes"] else { return .error("\"notes\" is required.") }
        do {
            try await store.updateGoalNotes(goalID: id, notes: notes)
            return .success("Notes updated.")
        } catch let error as GoalError {
            return .error(error.localizedDescription)
        }
    }
}

/// Ties the current chat to the goal it contributes to. Needs no confirmation and can be changed.
nonisolated public struct SetChatGoalTool: AgentTool, Sendable {
    public let name = "set_chat_goal"
    public let description = "Set which of the user's active goals this chat contributes to. Only when the work clearly belongs to one."
    private let store: BindMetadataStore

    public init(store: BindMetadataStore = .shared) { self.store = store }

    public var inputSchema: [String: Any] {
        ["type": "object", "properties": ["goal_id": ["type": "string"]], "required": ["goal_id"]]
    }

    public func category(for input: ToolInput) -> ToolCategory { .workspaceUI }

    public func execute(input: ToolInput, context: ToolExecutionContext) async throws -> ToolOutput {
        guard let chat = context.sessionId else { return .error("This chat has no id yet.") }
        guard let id = input["goal_id"].flatMap(UUID.init(uuidString:)) else { return .error("\"goal_id\" must be a goal's id.") }
        do {
            try await store.setChatGoal(chatID: chat, goalID: id)
            return .success("This chat now belongs to that goal.")
        } catch let error as GoalError {
            return .error(error.localizedDescription)
        }
    }
}

/// Suggests new wording or status for a goal. The user confirms before anything changes.
nonisolated public struct ProposeGoalChangeTool: AgentTool, Sendable {
    public static let toolName = "propose_goal_change"
    public let name = ProposeGoalChangeTool.toolName
    public let description = "Suggest a clearer title or intent for a goal, or a new status. The user confirms it first."
    private let store: BindMetadataStore

    public init(store: BindMetadataStore = .shared) { self.store = store }

    public var inputSchema: [String: Any] {
        [
            "type": "object",
            "properties": [
                "goal_id": ["type": "string"],
                "title": ["type": "string"],
                "intent": ["type": "string"],
                "status": ["type": "string", "enum": GoalStatus.allCases.map(\.rawValue)],
            ],
            "required": ["goal_id"],
        ]
    }

    public func category(for input: ToolInput) -> ToolCategory { .write }

    public func execute(input: ToolInput, context: ToolExecutionContext) async throws -> ToolOutput {
        guard let id = input["goal_id"].flatMap(UUID.init(uuidString:)) else { return .error("\"goal_id\" must be a goal's id.") }
        var status: GoalStatus?
        if let raw = input["status"] {
            guard let parsed = GoalStatus(rawValue: raw) else {
                return .error("Unknown status. Valid statuses are \(GoalStatus.allCases.map(\.rawValue).joined(separator: ", ")).")
            }
            status = parsed
        }
        do {
            try await store.updateGoal(id: id, title: input["title"], intent: input["intent"], status: status)
            return .success("The user approved this and the goal is updated.")
        } catch let error as GoalError {
            return .error(error.localizedDescription)
        }
    }
}
