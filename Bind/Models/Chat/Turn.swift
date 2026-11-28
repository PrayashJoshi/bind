import Foundation

// MARK: - Turn

nonisolated public struct Turn: Identifiable, Codable, Equatable, Sendable {
    public var id: UUID
    public var role: Role
    public var content: String
    public var timestamp: Date
    public var isStreaming: Bool
    public var metadata: [String: String]
    public var error: String?
    public var attachments: [TurnAttachment]
    public var toolUses: [ToolUseRecord]
    /// Extended thinking content from reasoning models.
    public var thinking: String?
    /// Measured time in seconds from first thinking token to first response token or tool call.
    public var thinkingSeconds: Double?
    /// What the provider reported for this assistant message.
    public var usage: TurnUsage?

    public enum Role: String, Codable, Sendable {
        case user
        case assistant
        case system
    }

    public init(
        id: UUID = UUID(),
        role: Role,
        content: String,
        timestamp: Date = Date(),
        isStreaming: Bool = false,
        metadata: [String: String] = [:],
        error: String? = nil,
        attachments: [TurnAttachment] = [],
        toolUses: [ToolUseRecord] = [],
        thinking: String? = nil,
        thinkingSeconds: Double? = nil,
        usage: TurnUsage? = nil
    ) {
        self.id = id
        self.role = role
        self.content = content
        self.timestamp = timestamp
        self.isStreaming = isStreaming
        self.metadata = metadata
        self.error = error
        self.attachments = attachments
        self.toolUses = toolUses
        self.thinking = thinking
        self.thinkingSeconds = thinkingSeconds
        self.usage = usage
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        role = try container.decode(Role.self, forKey: .role)
        content = try container.decode(String.self, forKey: .content)
        timestamp = try container.decode(Date.self, forKey: .timestamp)
        isStreaming = try container.decodeIfPresent(Bool.self, forKey: .isStreaming) ?? false
        error = try container.decodeIfPresent(String.self, forKey: .error)
        attachments = try container.decodeIfPresent([TurnAttachment].self, forKey: .attachments) ?? []
        toolUses = try container.decodeIfPresent([ToolUseRecord].self, forKey: .toolUses) ?? []
        thinking = try container.decodeIfPresent(String.self, forKey: .thinking)
        thinkingSeconds = try container.decodeIfPresent(Double.self, forKey: .thinkingSeconds)
        usage = try container.decodeIfPresent(TurnUsage.self, forKey: .usage)
        metadata = try container.decodeIfPresent([String: String].self, forKey: .metadata) ?? [:]
    }

    private enum CodingKeys: String, CodingKey {
        case id, role, content, timestamp, isStreaming, metadata, error, attachments, toolUses, thinking, thinkingSeconds, usage
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(role, forKey: .role)
        try container.encode(content, forKey: .content)
        try container.encode(timestamp, forKey: .timestamp)
        try container.encode(isStreaming, forKey: .isStreaming)
        try container.encode(metadata, forKey: .metadata)
        try container.encodeIfPresent(error, forKey: .error)
        try container.encode(attachments, forKey: .attachments)
        try container.encode(toolUses, forKey: .toolUses)
        try container.encodeIfPresent(thinking, forKey: .thinking)
        try container.encodeIfPresent(thinkingSeconds, forKey: .thinkingSeconds)
        try container.encodeIfPresent(usage, forKey: .usage)
    }
}

nonisolated extension Turn {
    /// The sidecar writes this key too, in the reply's `bind.display` entry.
    private static let modelNoteKey = "modelNote"

    /// Says which model wrote this reply, when it wasn't the one the message was sent to.
    public var modelNote: String? {
        get { metadata[Self.modelNoteKey] }
        set { metadata[Self.modelNoteKey] = newValue }
    }

    private static let compactedKey = "compacted"

    /// Whether the context was compacted right after this turn, so its usage no longer describes it.
    public var isCompacted: Bool { metadata[Self.compactedKey] != nil }

    public mutating func markCompacted() {
        metadata[Self.compactedKey] = "true"
        usage = nil
    }
}

// MARK: - Usage

nonisolated public struct TurnUsage: Codable, Equatable, Sendable {
    public var input: Int
    public var output: Int
    public var cacheRead: Int
    public var cacheWrite: Int

    public init(input: Int, output: Int, cacheRead: Int = 0, cacheWrite: Int = 0) {
        self.input = input
        self.output = output
        self.cacheRead = cacheRead
        self.cacheWrite = cacheWrite
    }

    /// How much of the model's window the conversation filled at this message.
    public var contextTokens: Int { input + output + cacheRead + cacheWrite }
}

// MARK: - Turn Attachment

nonisolated public struct TurnAttachment: Identifiable, Codable, Equatable, Sendable {
    public let id: UUID
    public let type: AttachmentType
    public let label: String
    public let textContent: String?
    /// Relative file path for image attachments stored on disk.
    public let filePath: String?
    /// Inline image data for in-memory / pending attachments.
    public let imageData: Data?
    public let pageIndex: Int?

    public enum AttachmentType: String, Codable, Sendable {
        case textSelection
        case imageCapture
    }

    public init(
        id: UUID = UUID(),
        type: AttachmentType,
        label: String,
        textContent: String? = nil,
        filePath: String? = nil,
        imageData: Data? = nil,
        pageIndex: Int? = nil
    ) {
        self.id = id
        self.type = type
        self.label = label
        self.textContent = textContent
        self.filePath = filePath
        self.imageData = imageData
        self.pageIndex = pageIndex
    }
}
