import Foundation

/// Version snapshots for any source (managed or linked). Payloads are files; rows are in `checkpoint`.
public actor CheckpointService {
    public static let shared = CheckpointService(store: .shared, content: .shared)

    public static let maxBytes = 20 * 1024 * 1024
    static let keepNewest = 50
    static let aiRetention: TimeInterval = 30 * 24 * 3600

    private let store: BindMetadataStore
    private let content: BindContentStorage

    public init(store: BindMetadataStore, content: BindContentStorage) {
        self.store = store
        self.content = content
    }

    @discardableResult
    public func create(sourceID: UUID, source: String, payload: Data, description: String? = nil) async throws -> BindCheckpointRecord? {
        guard payload.count <= Self.maxBytes else { return nil }
        let id = UUID()
        try await content.saveCheckpoint(content: payload, id: id)
        return try await store.createCheckpoint(
            BindCheckpointRecord(id: id, documentID: sourceID, source: source, descriptionText: description))
    }

    public func list(sourceID: UUID) async throws -> [BindCheckpointRecord] {
        try await store.fetchCheckpoints(for: sourceID)
    }

    public func payload(of checkpointID: UUID) async throws -> Data {
        try await content.loadCheckpoint(id: checkpointID)
    }

    /// Snapshots the current content, then returns the checkpoint's payload for the caller to apply.
    public func restore(checkpointID: UUID, sourceID: UUID, current: Data) async throws -> Data {
        _ = try await create(sourceID: sourceID, source: "before_restore", payload: current)
        return try await content.loadCheckpoint(id: checkpointID)
    }

    /// Keeps the newest 50, plus any `ai_*` checkpoint younger than 30 days.
    public func prune(sourceID: UUID, now: Date = Date()) async throws {
        let all = try await store.fetchCheckpoints(for: sourceID)   // newest first
        for (index, cp) in all.enumerated() where index >= Self.keepNewest {
            if cp.source.hasPrefix("ai_"), now.timeIntervalSince(cp.createdAt) < Self.aiRetention { continue }
            try await store.deleteCheckpoint(id: cp.id)
            try? await content.deleteCheckpoint(id: cp.id)
        }
    }
}
