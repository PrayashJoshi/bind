import Foundation

/// Manages reading chat transcripts (`chats/<sessionId>.jsonl`) and the conversation index (`chats/index.json`).
///
/// Transcripts are written exclusively by the `bind-backend` sidecar; the shell reads them via `SessionStore`.
public actor SessionStore {
    nonisolated public let baseDirectory: URL

    public init(baseDirectory: URL = BindStoragePaths.chatsDirectory) {
        self.baseDirectory = baseDirectory
    }

    nonisolated public func fileURL(for sessionId: UUID) -> URL {
        baseDirectory.appendingPathComponent("\(sessionId.uuidString).jsonl")
    }

    nonisolated public func sourcesURL(for sessionId: UUID) -> URL {
        baseDirectory.appendingPathComponent("\(sessionId.uuidString).sources.json")
    }

    nonisolated public var indexURL: URL {
        baseDirectory.appendingPathComponent("index.json")
    }

    // MARK: - Turns

    public func loadTurns(sessionId: UUID) throws -> [Turn] {
        let url = fileURL(for: sessionId)
        let entries = try PiSession.read(url)
        return PiSession.turns(from: entries)
    }

    // MARK: - Conversation Index

    public func loadConversations() throws -> [ConversationMeta] {
        guard FileManager.default.fileExists(atPath: indexURL.path) else {
            return []
        }
        let data = try Data(contentsOf: indexURL)
        guard !data.isEmpty else { return [] }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode([ConversationMeta].self, from: data)
    }

    public func saveConversation(_ meta: ConversationMeta) throws {
        var list = (try? loadConversations()) ?? []
        if let idx = list.firstIndex(where: { $0.id == meta.id }) {
            list[idx] = meta
        } else {
            list.insert(meta, at: 0)
        }
        try writeConversations(list)
    }

    public func deleteSession(_ sessionId: UUID) {
        let chatFile = fileURL(for: sessionId)
        let sourcesFile = sourcesURL(for: sessionId)
        try? FileManager.default.removeItem(at: chatFile)
        try? FileManager.default.removeItem(at: sourcesFile)

        if var list = try? loadConversations() {
            list.removeAll { $0.id == sessionId }
            try? writeConversations(list)
        }
    }

    private func writeConversations(_ list: [ConversationMeta]) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(list)
        try FileManager.default.createDirectory(at: baseDirectory, withIntermediateDirectories: true)
        try data.write(to: indexURL, options: .atomic)
    }
}
