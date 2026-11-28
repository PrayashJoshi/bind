import Foundation
import os

/// One `DocumentSession` per source, refcounted by tab id. Loads off-main, forwards library events,
/// flushes and checkpoints on close.
@MainActor
public final class DocumentSessionStore {
    public static let shared = DocumentSessionStore(onOpen: DocumentSessionStore.requestIndexing)

    /// The index looks at a document the user just opened before anything else.
    nonisolated private static func requestIndexing(_ id: UUID) {
        Task { await IndexingService.shared.enqueue(id, .open) }
    }
    private static let logger = Logger(subsystem: "com.bind.app", category: "DocumentSessionStore")

    /// Builds the IO for a source. Default: through `BindStorageProvider`, else the plain file URL.
    public typealias IOResolver = @Sendable (UUID, URL?) async -> DocumentIO?

    private let resolveIO: IOResolver
    private let checkpoints: CheckpointService?
    private let metadataStore: BindMetadataStore?
    /// Called when a tab first opens a source (the app asks the index to look at it first).
    private let onOpen: (@Sendable (UUID) -> Void)?
    private var sessions: [UUID: DocumentSession] = [:]
    private var tabs: [UUID: UUID] = [:]            // tabID -> sourceID
    private var eventTask: Task<Void, Never>?

    public init(
        checkpoints: CheckpointService? = .shared,
        metadataStore: BindMetadataStore? = .shared,
        onOpen: (@Sendable (UUID) -> Void)? = nil,
        resolveIO: IOResolver? = nil
    ) {
        self.onOpen = onOpen
        self.checkpoints = checkpoints
        self.metadataStore = metadataStore
        self.resolveIO = resolveIO ?? Self.makeDefaultResolver()
    }

    private static func makeDefaultResolver() -> IOResolver {
        let provider = BindStorageProvider.shared
        return { id, url in
            if let item = await provider.item(forSourceID: id) {
                return ProviderDocumentIO(item: item, sourceID: id, provider: provider)
            }
            return url.map { FileDocumentIO(url: $0) }
        }
    }

    public func session(for sourceID: UUID?) -> DocumentSession? { sourceID.flatMap { sessions[$0] } }

    /// Opens (or joins) the session for `sourceID` on behalf of a tab.
    @discardableResult
    public func retain(sourceID: UUID, tabID: UUID, kind: DocumentKind, fileURL: URL?, ephemeralText: String? = nil) -> DocumentSession {
        tabs[tabID] = sourceID
        if let existing = sessions[sourceID] { return existing }
        let session = DocumentSession(sourceID: sourceID, kind: kind, fileURL: fileURL, checkpoints: checkpoints)
        sessions[sourceID] = session
        onOpen?(sourceID)
        session.onSettled = { LibraryEventHub.shared.publish([.settled(sourceID)]) }
        if let ephemeralText {
            session.startEphemeral(text: ephemeralText)
        } else {
            let resolve = resolveIO
            Task { [weak self] in
                let interval = BindSignposts.storage.beginInterval("document.open")
                let io = await resolve(sourceID, fileURL)
                // Before the text appears, so a locked note never shows an editable moment.
                if let store = self?.metadataStore, let record = try? await store.fetchSource(id: sourceID) { session.setLocked(record.locked) }
                await session.start(io: io)
                BindSignposts.storage.endInterval("document.open", interval)
                if let store = self?.metadataStore { try? await store.markOpened(sourceID: sourceID) }
                ActivityLog.shared.record(.opened, sourceID: sourceID)
            }
        }
        startListeningIfNeeded()
        return session
    }

    /// Releases a tab's hold. At zero the session flushes, prunes checkpoints and is dropped.
    public func release(tabID: UUID) {
        guard let sourceID = tabs.removeValue(forKey: tabID) else { return }
        guard !tabs.values.contains(sourceID), let session = sessions[sourceID] else { return }
        sessions[sourceID] = nil
        let checkpoints = self.checkpoints
        Task {
            await session.flush()
            try? await checkpoints?.prune(sourceID: sourceID)
        }
    }

    /// Open sessions whose title may still be half typed: notes that were drafts a moment ago.
    var sessionsAdoptingTitle: [DocumentSession] { sessions.values.filter(\.adoptsTitle) }

    /// The user moved away from this document: what it holds goes to disk and counts as settled.
    func settle(sourceID: UUID?) {
        guard let session = session(for: sourceID) else { return }
        Task { try? await session.saveNow() }
    }

    func settleAll() {
        for session in sessions.values { Task { try? await session.saveNow() } }
    }

    /// Flushes every open session (app quit).
    public func flushAll() async {
        for session in sessions.values { await session.flush() }
    }

    // MARK: Restore

    /// Restores a checkpoint: snapshots the current content first, then applies it through the open
    /// session (so the editor updates) or straight to the file when no session is open.
    public func restore(checkpointID: UUID, sourceID: UUID) async throws {
        guard let checkpoints else { return }
        if let session = sessions[sourceID] {
            let data = try await checkpoints.restore(checkpointID: checkpointID, sourceID: sourceID, current: Data(session.text.utf8))
            try await session.replaceText(TextFileCodec.decode(data).text)
        } else if let io = await resolveIO(sourceID, nil) {
            let current = (try? await io.read()) ?? Data()
            let data = try await checkpoints.restore(checkpointID: checkpointID, sourceID: sourceID, current: current)
            try await io.write(data)
            LibraryEventHub.shared.publish([.settled(sourceID)])
        }
    }

    // MARK: Library events

    private func startListeningIfNeeded() {
        guard eventTask == nil else { return }
        eventTask = Task { [weak self] in
            for await event in LibraryEventHub.shared.subscribe() { await self?.handle(event) }
        }
    }

    func handle(_ event: LibraryEvent) async {
        switch event {
        case .contentChanged(let id):
            await sessions[id]?.handleDiskChange()
        case .moved(let id):
            guard let session = sessions[id] else { return }
            session.handleMoved(to: await BindStorageProvider.shared.item(forSourceID: id)?.fileURL)
        case .missing(let id):
            sessions[id]?.handleMissing()
        case .added, .settled:
            break
        }
    }
}
