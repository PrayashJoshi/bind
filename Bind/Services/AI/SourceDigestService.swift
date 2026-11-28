import Foundation
import os

// MARK: - Records

/// A short model-written summary of a source. Text a model wrote about your material: label it
/// wherever it is shown, and never feed it back as if it were the source.
///
/// MVP: one request per source from its first passages. No chunked or hierarchical summaries.
nonisolated public struct SourceDigestRecord: Sendable, Equatable {
    public static let summaryLimit = 600

    public var sourceID: UUID
    public var fingerprint: String
    public var summary: String
    public var topicIDs: [UUID]
    public var model: String
    public var createdAt: Date

    public init(sourceID: UUID, fingerprint: String, summary: String, topicIDs: [UUID], model: String, createdAt: Date = Date()) {
        self.sourceID = sourceID
        self.fingerprint = fingerprint
        self.summary = summary
        self.topicIDs = topicIDs
        self.model = model
        self.createdAt = createdAt
    }
}

// MARK: - Service

/// Makes a digest in the background when a source settles. Only for sources you have opened, so a
/// linked folder of thousands of files isn't summarised unasked, and only when the text changed.
/// Jobs run one at a time and wait for chat, which always goes first. A failure waits for the next settle.
public actor SourceDigestService {
    public struct Input: Sendable {
        public let fingerprint: String
        public let text: String

        public init(fingerprint: String, text: String) {
            self.fingerprint = fingerprint
            self.text = text
        }
    }

    public struct Request: Sendable {
        public let text: String
        public let knownTopics: [String]
    }

    /// The model's reply, already parsed.
    public struct Response: Sendable {
        public let summary: String
        public let topics: [String]
        public let model: String

        public init(summary: String, topics: [String], model: String) {
            self.summary = summary
            self.topics = topics
            self.model = model
        }
    }

    public typealias LoadInput = @Sendable (UUID) async -> Input?
    public typealias Model = @Sendable (Request) async throws -> Response

    private let store: BindMetadataStore
    private let loadInput: LoadInput
    private let model: Model
    private let chatIsBusy: @Sendable () async -> Bool
    private let settleDelay: Duration
    private var jobs: [UUID: Task<Void, Never>] = [:]
    private var lastJob: Task<Void, Never>?

    public init(
        store: BindMetadataStore,
        loadInput: @escaping LoadInput,
        model: @escaping Model,
        chatIsBusy: @escaping @Sendable () async -> Bool = { false },
        settleDelay: Duration = .seconds(5)
    ) {
        self.store = store
        self.loadInput = loadInput
        self.model = model
        self.chatIsBusy = chatIsBusy
        self.settleDelay = settleDelay
    }

    /// A newer settle replaces a waiting job and cancels a running one, whose result is then dropped.
    public func sourceSettled(_ id: UUID) {
        jobs[id]?.cancel()
        let previous = lastJob
        let job = Task(priority: .utility) { [self] in
            try? await Task.sleep(for: settleDelay)
            guard !Task.isCancelled else { return }
            await previous?.value
            while await chatIsBusy(), !Task.isCancelled { try? await Task.sleep(for: .seconds(1)) }
            await makeDigest(for: id)
        }
        jobs[id] = job
        lastJob = job
    }

    private func makeDigest(for id: UUID) async {
        guard !Task.isCancelled,
              let source = try? await store.fetchSource(id: id), source.lastOpenedAt != nil,
              let input = await loadInput(id) else { return }
        let existing = try? await store.digest(sourceID: id)
        guard existing?.fingerprint != input.fingerprint, !Task.isCancelled else { return }
        do {
            let known = try await store.topics().map(\.name)
            let reply = try await model(Request(text: input.text, knownTopics: known))
            guard !Task.isCancelled else { return }
            var topics: [UUID] = []
            for name in reply.topics.prefix(3) where !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                topics.append(try await store.resolveOrCreateTopic(name: name).id)
            }
            guard !Task.isCancelled else { return }
            try await store.saveDigest(SourceDigestRecord(
                sourceID: id,
                fingerprint: input.fingerprint,
                summary: String(reply.summary.prefix(SourceDigestRecord.summaryLimit)),
                topicIDs: topics,
                model: reply.model
            ))
        } catch {
            Logger(subsystem: "com.bind.app", category: "SourceDigest").info("Digest failed: \(error.localizedDescription, privacy: .public)")
        }
    }
}

// MARK: - Live wiring

/// The model digests run on, as `provider/model` under `agent.backgroundModel`.
///
/// MVP: read from defaults because the model slots (roadmap 3.2) don't exist yet. With nothing set
/// no digests are made, so nothing is spent without being asked for.
enum DigestLive {
    private static let inputCharacters = 6_000

    static func makeService() -> SourceDigestService? {
        guard let setting = UserDefaults.standard.string(forKey: "agent.backgroundModel"),
              let slash = setting.firstIndex(of: "/") else { return nil }
        let provider = String(setting[..<slash])
        let modelID = String(setting[setting.index(after: slash)...])
        return SourceDigestService(
            store: .shared,
            loadInput: { id in await passages(of: id) },
            model: { request in try await complete(request, provider: provider, model: modelID) },
            chatIsBusy: { await ChatViewModel.shared.isStreaming }
        )
    }

    /// The index job's fingerprint and the source's first passages, once indexing has caught up.
    private static func passages(of id: UUID) async -> SourceDigestService.Input? {
        await IndexingService.shared.waitUntilIdle()
        guard let (fingerprint, text) = try? await IndexingService.shared.database.digestInput(sourceID: id, characters: inputCharacters) else { return nil }
        return SourceDigestService.Input(fingerprint: fingerprint, text: text)
    }

    private static func complete(_ request: SourceDigestService.Request, provider: String, model: String) async throws -> SourceDigestService.Response {
        let result = try await NodeBackend.shared.call(
            RPCMethod.complete,
            params: CompleteParams(
                providerId: provider,
                model: model,
                system: """
                    Summarise the document in at most 600 characters, and name up to three topics it covers. \
                    Prefer these existing topics when one fits: \(request.knownTopics.joined(separator: ", ")). \
                    Reply with JSON only: {"summary": "...", "topics": ["..."]}.
                    """,
                prompt: request.text,
                maxTokens: 400
            ),
            as: CompleteResult.self
        )
        struct Reply: Decodable { let summary: String; let topics: [String]? }
        let text = result.text ?? ""
        guard let start = text.firstIndex(of: "{"), let end = text.lastIndex(of: "}"), start < end else {
            throw CocoaError(.coderReadCorrupt)
        }
        let reply = try JSONDecoder().decode(Reply.self, from: Data(text[start...end].utf8))
        return .init(summary: reply.summary, topics: reply.topics ?? [], model: "\(provider)/\(model)")
    }
}
