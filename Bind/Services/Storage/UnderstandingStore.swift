import Foundation
import GRDB

// MARK: - Records

/// The one user-facing word for this data, while the terminology is settled.
enum UnderstandingTitle {
    static let word = "Understanding"
}

nonisolated public enum EvidenceKind: String, Sendable {
    case practice, probe, explain, `self`
}

nonisolated public enum EvidenceGrader: String, Sendable {
    case rule, model, `self`
}

nonisolated public enum ObservationKind: String, Sendable {
    case misconception, strength, note
}

nonisolated public struct TopicRecord: Sendable, Equatable, Identifiable {
    public let id: UUID
    public let name: String
}

/// One recorded outcome of the user answering something. A fact with a time, a grader and a place.
nonisolated public struct EvidenceRecord: Sendable, Equatable {
    public var id: Int64?
    public var time: Date
    public var topicID: UUID
    public var kind: EvidenceKind
    /// 0 to 1. Nil for `explain`, which has no outcome.
    public var outcome: Double?
    public var grader: EvidenceGrader?
    /// 0 to 1, stated before the result was seen.
    public var confidence: Double?
    public var hints: Int?
    public var latencyMS: Int?
    public var sourceID: UUID?
    public var anchor: Anchor?
    public var chatID: UUID?
    public var detail: String?

    public init(
        id: Int64? = nil, time: Date = Date(), topicID: UUID, kind: EvidenceKind, outcome: Double? = nil,
        grader: EvidenceGrader? = nil, confidence: Double? = nil, hints: Int? = nil, latencyMS: Int? = nil,
        sourceID: UUID? = nil, anchor: Anchor? = nil, chatID: UUID? = nil, detail: String? = nil
    ) {
        self.id = id
        self.time = time
        self.topicID = topicID
        self.kind = kind
        self.outcome = outcome
        self.grader = grader
        self.confidence = confidence
        self.hints = hints
        self.latencyMS = latencyMS
        self.sourceID = sourceID
        self.anchor = anchor
        self.chatID = chatID
        self.detail = detail
    }
}

/// A short agent-written remark about a topic. It must cite evidence, and it is never a level.
nonisolated public struct ObservationRecord: Sendable, Equatable, Identifiable {
    public let id: UUID
    public let topicID: UUID
    public let kind: ObservationKind
    public let text: String
    public let evidenceIDs: [Int64]
    public let isActive: Bool
    public let supersedesID: UUID?
    public let createdAt: Date
}

/// Computed from evidence on every read; nothing about it is stored.
///
/// MVP: no bands, Elo or retention. Those arrive with practice in Group 7.
nonisolated public struct TopicState: Sendable, Equatable {
    public let topicID: UUID
    public let name: String
    /// Every row, `explain` included.
    public let attempts: Int
    /// Over the last ten graded rows; nil with none.
    public let accuracy: Double?
    /// Average confidence minus average outcome. Positive means you think you know it better than you do.
    public let calibrationGap: Double?
    public let lastEvidenceAt: Date?
}

nonisolated public enum UnderstandingError: LocalizedError, Equatable {
    case noEvidenceCited
    case unknownEvidence([Int64])
    case textTooLong(Int)

    public var errorDescription: String? {
        switch self {
        case .noEvidenceCited: return "An observation must cite at least one evidence id."
        case .unknownEvidence(let ids): return "No evidence has the ids \(ids.map(String.init).joined(separator: ", "))."
        case .textTooLong(let count): return "The observation is \(count) characters; the limit is 280."
        }
    }
}

// MARK: - Store

nonisolated extension BindMetadataStore {
    /// The existing topic for `name`, by name or alias however it's cased, or a new one.
    public func resolveOrCreateTopic(name: String) async throws -> TopicRecord {
        let display = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let key = LinkKey.make(display)
        return try await write { db in
            let found = try Row.fetchOne(
                db,
                sql: "SELECT id, name FROM topic WHERE match_key = ?1 OR EXISTS (SELECT 1 FROM json_each(topic.aliases) WHERE value = ?1) LIMIT 1",
                arguments: [key]
            )
            if let found, let id = UUID(uuidString: found["id"]) {
                return TopicRecord(id: id, name: found["name"])
            }
            let topic = TopicRecord(id: UUID(), name: display)
            try db.execute(
                sql: "INSERT INTO topic(id, name, match_key, aliases, created_at) VALUES (?, ?, ?, '[]', ?)",
                arguments: [topic.id.uuidString, topic.name, key, Date()]
            )
            return topic
        }
    }

    public func topics() async throws -> [TopicRecord] {
        try await read { db in
            try Row.fetchAll(db, sql: "SELECT id, name FROM topic ORDER BY name").compactMap { row in
                UUID(uuidString: row["id"]).map { TopicRecord(id: $0, name: row["name"]) }
            }
        }
    }

    @discardableResult
    public func recordEvidence(_ evidence: EvidenceRecord) async throws -> EvidenceRecord {
        let anchorJSON = try evidence.anchor.map { String(decoding: try JSONEncoder().encode($0), as: UTF8.self) }
        return try await write { db in
            try db.execute(
                sql: """
                    INSERT INTO evidence(time, topic_id, kind, outcome, grader, confidence, hints, latency_ms, source_id, anchor_json, chat_id, detail)
                    VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                    """,
                arguments: [
                    evidence.time, evidence.topicID.uuidString, evidence.kind.rawValue, evidence.outcome, evidence.grader?.rawValue,
                    evidence.confidence, evidence.hints, evidence.latencyMS, evidence.sourceID?.uuidString, anchorJSON,
                    evidence.chatID?.uuidString, evidence.detail,
                ]
            )
            var saved = evidence
            saved.id = db.lastInsertedRowID
            try Self.insertEvents([ActivityEventRecord(time: evidence.time, kind: .evidenceRecorded, sourceID: evidence.sourceID, ref: String(db.lastInsertedRowID))], db)
            return saved
        }
    }

    /// Refuses a remark that cites nothing, or cites evidence that doesn't exist. A newer
    /// observation supersedes an older one, so two can't contradict each other.
    @discardableResult
    public func observe(
        topicID: UUID, kind: ObservationKind, text: String, evidenceIDs: [Int64], supersedes: UUID? = nil
    ) async throws -> ObservationRecord {
        guard !evidenceIDs.isEmpty else { throw UnderstandingError.noEvidenceCited }
        guard text.count <= 280 else { throw UnderstandingError.textTooLong(text.count) }
        let cited = String(decoding: try JSONEncoder().encode(evidenceIDs), as: UTF8.self)
        return try await write { db in
            let known = Set(try Int64.fetchAll(db, sql: "SELECT id FROM evidence WHERE id IN (SELECT value FROM json_each(?))", arguments: [cited]))
            let missing = evidenceIDs.filter { !known.contains($0) }
            guard missing.isEmpty else { throw UnderstandingError.unknownEvidence(missing) }
            if let supersedes {
                try db.execute(sql: "UPDATE observation SET status = 'superseded' WHERE id = ?", arguments: [supersedes.uuidString])
            }
            let observation = ObservationRecord(
                id: UUID(), topicID: topicID, kind: kind, text: text, evidenceIDs: evidenceIDs,
                isActive: true, supersedesID: supersedes, createdAt: Date()
            )
            try db.execute(
                sql: "INSERT INTO observation(id, topic_id, kind, text, evidence_ids, status, supersedes_id, created_at) VALUES (?, ?, ?, ?, ?, 'active', ?, ?)",
                arguments: [observation.id.uuidString, topicID.uuidString, kind.rawValue, text, cited, supersedes?.uuidString, observation.createdAt]
            )
            return observation
        }
    }

    public func observations(topicID: UUID, includeSuperseded: Bool = false) async throws -> [ObservationRecord] {
        try await read { db in
            try Row.fetchAll(
                db,
                sql: "SELECT * FROM observation WHERE topic_id = ? AND (? OR status = 'active') ORDER BY created_at DESC, rowid DESC",
                arguments: [topicID.uuidString, includeSuperseded]
            ).compactMap { row in
                guard let id = UUID(uuidString: row["id"]), let kind = ObservationKind(rawValue: row["kind"]) else { return nil }
                let ids = (try? JSONDecoder().decode([Int64].self, from: Data((row["evidence_ids"] as String).utf8))) ?? []
                return ObservationRecord(
                    id: id, topicID: topicID, kind: kind, text: row["text"], evidenceIDs: ids,
                    isActive: (row["status"] as String) == "active",
                    supersedesID: (row["supersedes_id"] as String?).flatMap(UUID.init(uuidString:)),
                    createdAt: row["created_at"]
                )
            }
        }
    }

    public func state(topicID: UUID) async throws -> TopicState? {
        try await read { db in
            try Row.fetchOne(db, sql: "SELECT * FROM v_topic_state WHERE topic_id = ?", arguments: [topicID.uuidString]).flatMap(Self.topicState)
        }
    }

    /// Topics with evidence anchored in these sources.
    public func state(forSources sourceIDs: Set<UUID>) async throws -> [TopicState] {
        let list = String(decoding: try JSONEncoder().encode(sourceIDs.map(\.uuidString)), as: UTF8.self)
        return try await read { db in
            try Row.fetchAll(
                db,
                sql: """
                    SELECT * FROM v_topic_state WHERE topic_id IN (
                        SELECT DISTINCT topic_id FROM evidence WHERE source_id IN (SELECT value FROM json_each(?))
                    ) ORDER BY last_evidence_at DESC
                    """,
                arguments: [list]
            ).compactMap(Self.topicState)
        }
    }

    /// Newest first.
    public func evidence(topicID: UUID, limit: Int = 50) async throws -> [EvidenceRecord] {
        try await read { db in
            try Row.fetchAll(
                db,
                sql: "SELECT * FROM evidence WHERE topic_id = ? ORDER BY time DESC, id DESC LIMIT ?",
                arguments: [topicID.uuidString, limit]
            ).compactMap { row in
                guard let topic = UUID(uuidString: row["topic_id"]), let kind = EvidenceKind(rawValue: row["kind"]) else { return nil }
                return EvidenceRecord(
                    id: row["id"], time: row["time"], topicID: topic, kind: kind, outcome: row["outcome"],
                    grader: (row["grader"] as String?).flatMap(EvidenceGrader.init(rawValue:)),
                    confidence: row["confidence"], hints: row["hints"], latencyMS: row["latency_ms"],
                    sourceID: (row["source_id"] as String?).flatMap(UUID.init(uuidString:)),
                    anchor: (row["anchor_json"] as String?).flatMap { try? JSONDecoder().decode(Anchor.self, from: Data($0.utf8)) },
                    chatID: (row["chat_id"] as String?).flatMap(UUID.init(uuidString:)),
                    detail: row["detail"]
                )
            }
        }
    }

    /// Forgets everything recorded about a topic, in one call. Observations go with the evidence they cite.
    public func deleteEvidence(topicID: UUID) async throws {
        try await write { db in
            try db.execute(sql: "DELETE FROM observation WHERE topic_id = ?", arguments: [topicID.uuidString])
            try db.execute(sql: "DELETE FROM evidence WHERE topic_id = ?", arguments: [topicID.uuidString])
        }
    }

    private static func topicState(_ row: Row) -> TopicState? {
        guard let id = UUID(uuidString: row["topic_id"]) else { return nil }
        return TopicState(
            topicID: id, name: row["name"], attempts: row["attempts"], accuracy: row["accuracy"],
            calibrationGap: row["calibration_gap"], lastEvidenceAt: row["last_evidence_at"]
        )
    }
}
