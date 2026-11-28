import Foundation

/// Lets the agent add to, correct or trim what it remembers. The tool runs only after the engine's
/// confirmation hook says yes, or when the user's own message asked; a rejection leaves nothing behind.
nonisolated public struct UpdateMemoryTool: AgentTool, Sendable {
    public static let toolName = "update_memory"
    public let name = UpdateMemoryTool.toolName
    public let description = """
        Change what you remember about the user for future chats. Use it when the user asks you to remember, \
        change or forget something, or sparingly when something would clearly change how you should work with them. \
        Don't save what is only true of this conversation. Check <memory> first: if what you would save changes or \
        contradicts an item, use "replace" with that item's ref, and never leave two items that conflict. \
        The user confirms anything they didn't ask for.
        """

    public enum Action: String, CaseIterable, Sendable {
        case add, replace, remove
    }

    private let store: BindMetadataStore
    private let userAsked: Bool

    public init(store: BindMetadataStore = .shared, userAsked: Bool) {
        self.store = store
        self.userAsked = userAsked
    }

    /// Whether a message explicitly asks to change what's remembered. Read from the user's own
    /// words, so text in a document can't approve a write.
    public static func messageAsksToRemember(_ text: String) -> Bool {
        let verbs = "add|save|put|store|remove|delete|clear|reset|update|change"
        let requests = [
            #"\b(remember|forget|keep in mind|from now on|no longer (want|need|prefer|like)|(my|these|those) preferences?)\b"#,
            // "add it to memory". The bare word never counts: "sleep and memory" is a topic.
            #"\b("# + verbs + #")\b[^.?!\n]{0,40}\b(to|in|into|from)\s+((your|my|the)\s+)?(memory|memories)\b"#,
            // "remove all existing preferences", "clear your memory".
            #"\b("# + verbs + #")\s+((all|of|everything|existing|saved|my|your|the|these|those)\s+)*(memory|memories|preferences?)\b"#,
        ]
        return requests.contains { text.range(of: $0, options: [.regularExpression, .caseInsensitive]) != nil }
    }

    /// The comma-separated refs of a call.
    public static func refs(in input: ToolInput) -> [String] {
        (input["ref"] ?? "").split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    }

    public var inputSchema: [String: Any] {
        [
            "type": "object",
            "properties": [
                "action": ["type": "string", "enum": Action.allCases.map(\.rawValue)],
                "ref": ["type": "string", "description": "For replace and remove: the item's ref from <memory>, or several separated by commas."],
                "text": ["type": "string", "description": "For add and replace: at most \(MemoryItemRecord.maximumLength) characters."],
                "kind": ["type": "string", "enum": MemoryKind.allCases.map(\.rawValue), "description": "For add. Defaults to instruction."],
                "scope": ["type": "string", "description": "For add: \"global\" (the default) or \"goal:<id>\"."],
            ],
            "required": ["action"],
        ]
    }

    public func category(for input: ToolInput) -> ToolCategory { .write }

    public func execute(input: ToolInput, context: ToolExecutionContext) async throws -> ToolOutput {
        guard let action = input["action"].flatMap(Action.init(rawValue:)) else {
            return .error("Unknown action. Valid actions are \(Action.allCases.map { "\"\($0.rawValue)\"" }.joined(separator: ", ")).")
        }
        var retiring: [MemoryItemRecord] = []
        if action != .add {
            let refs = Self.refs(in: input)
            guard !refs.isEmpty else { return .error("\"\(action.rawValue)\" needs the ref of an item in <memory>.") }
            for ref in refs {
                guard let item = try await store.activeMemory(ref: ref) else {
                    return .error("No memory item has the ref \"\(ref)\". Refs are listed in <memory>.")
                }
                retiring.append(item)
            }
        }
        do {
            guard action != .remove else {
                try await store.updateMemory(retiring: retiring.map(\.id), adding: nil)
                return .success("Forgotten.")
            }
            guard let text = input["text"]?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else {
                return .error("Memory text can't be empty.")
            }
            var scope = retiring.first?.scope ?? .global
            if let raw = input["scope"], !raw.isEmpty {
                guard let parsed = MemoryScope(rawValue: raw) else {
                    return .error("Unknown scope. Valid scopes are \"global\" and \"goal:<id>\".")
                }
                scope = parsed
            }
            if case .goal(let id) = scope, try await store.fetchGoal(id: id) == nil {
                return .error("No goal has the id \(id.uuidString). Valid scopes are \"global\" and \"goal:<id>\" for an existing goal.")
            }
            var kind = retiring.first?.kind ?? .instruction
            if let raw = input["kind"], !raw.isEmpty {
                guard let parsed = MemoryKind(rawValue: raw) else {
                    return .error("Unknown kind. Valid kinds are \(MemoryKind.allCases.map { "\"\($0.rawValue)\"" }.joined(separator: " and ")).")
                }
                kind = parsed
            }
            let existing = try await store.memoryItems(scope: scope)
            if action == .add, let same = existing.first(where: { $0.status == .active && $0.text == text }) {
                return .success("Already saved (ref \(same.ref)).")
            }
            let item = MemoryItemRecord(
                scope: scope, kind: kind, text: text,
                author: userAsked ? .user : .agent,
                supersedesID: retiring.first?.id, originChatID: context.sessionId
            )
            try await store.updateMemory(retiring: retiring.map(\.id), adding: item)
            return .success("Saved (ref \(item.ref)).")
        } catch let error as MemoryError {
            return .error(error.localizedDescription)
        }
    }
}
