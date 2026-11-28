import Foundation
import GRDB

nonisolated extension BindMetadataStore {
    public func saveDigest(_ digest: SourceDigestRecord) async throws {
        let topics = String(decoding: try JSONEncoder().encode(digest.topicIDs), as: UTF8.self)
        try await write { db in
            try db.execute(
                sql: "INSERT OR REPLACE INTO source_digest(source_id, fingerprint, summary, topic_ids, model, created_at) VALUES (?, ?, ?, ?, ?, ?)",
                arguments: [digest.sourceID.uuidString, digest.fingerprint, digest.summary, topics, digest.model, digest.createdAt]
            )
        }
    }

    public func digest(sourceID: UUID) async throws -> SourceDigestRecord? {
        try await read { db in
            guard let row = try Row.fetchOne(db, sql: "SELECT * FROM source_digest WHERE source_id = ?", arguments: [sourceID.uuidString]) else { return nil }
            let topics = (try? JSONDecoder().decode([UUID].self, from: Data((row["topic_ids"] as String).utf8))) ?? []
            return SourceDigestRecord(sourceID: sourceID, fingerprint: row["fingerprint"], summary: row["summary"], topicIDs: topics, model: row["model"], createdAt: row["created_at"])
        }
    }
}
