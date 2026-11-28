import Foundation

/// Lightweight metadata for a conversation session, persisted in `chats/index.json`.
nonisolated public struct ConversationMeta: Identifiable, Codable, Sendable, Hashable, Equatable {
    public let id: UUID
    public var title: String
    public var createdAt: Date
    public var updatedAt: Date
    public var targetDocumentId: UUID?
    public var targetTabId: UUID?
    public var messageCount: Int
    public var snippet: String?

    public init(
        id: UUID = UUID(),
        title: String = "New Chat",
        createdAt: Date = Date(),
        updatedAt: Date = Date(),
        targetDocumentId: UUID? = nil,
        targetTabId: UUID? = nil,
        messageCount: Int = 0,
        snippet: String? = nil
    ) {
        self.id = id
        self.title = title
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.targetDocumentId = targetDocumentId
        self.targetTabId = targetTabId
        self.messageCount = messageCount
        self.snippet = snippet
    }
}
