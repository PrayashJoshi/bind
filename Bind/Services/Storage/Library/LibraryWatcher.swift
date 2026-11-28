import Foundation
import os

/// Keeps `source` rows in sync with every linked folder while the app runs: a full reconcile on start,
/// then one `BindFolderMonitor` per folder feeding event-driven reconciles.
public actor LibraryWatcher {
    public static let shared = LibraryWatcher(store: .shared)

    private static let logger = Logger(subsystem: "com.bind.app", category: "LibraryWatcher")

    private let store: BindMetadataStore
    public let reconciler: SourceReconciler
    private var monitors: [UUID: BindFolderMonitor] = [:]
    private var tasks: [UUID: Task<Void, Never>] = [:]

    /// Single-consumer stream of reconcile outcomes; `LibraryEventHub` fans it out on the main actor.
    public let events: AsyncStream<LibraryEvent>
    private let eventContinuation: AsyncStream<LibraryEvent>.Continuation

    public init(store: BindMetadataStore) {
        self.store = store
        self.reconciler = SourceReconciler(store: store)
        (events, eventContinuation) = AsyncStream.makeStream(of: LibraryEvent.self)
    }

    /// Reconciles and starts watching every linked folder.
    public func start() async {
        guard let folders = try? await store.fetchLinkedFolders() else { return }
        for folder in folders { await add(folder) }
    }

    public func add(linkedFolderID: UUID) async {
        guard let folder = try? await store.fetchLinkedFolder(id: linkedFolderID) else { return }
        await add(folder)
    }

    public func remove(linkedFolderID: UUID) async {
        tasks.removeValue(forKey: linkedFolderID)?.cancel()
        if let monitor = monitors.removeValue(forKey: linkedFolderID) { await monitor.stop() }
    }

    public func stop() async {
        for id in Array(monitors.keys) { await remove(linkedFolderID: id) }
    }

    /// Re-resolves every watched folder's location and name (cheap: one bookmark resolution each).
    /// Called when the app becomes active, which also covers renames made while the Mac slept.
    public func refreshLocations() async {
        for id in Array(monitors.keys) {
            let old = try? await store.fetchLinkedFolder(id: id)
            guard let fresh = try? await store.refreshLinkedFolderLocation(id: id), fresh.url != old?.url else { continue }
            await restart(id)
        }
    }

    /// Stops and re-adds a folder (after it was renamed/moved) so it is watched at its new path.
    private func restart(_ id: UUID) async {
        await remove(linkedFolderID: id)
        await add(linkedFolderID: id)
    }

    private func add(_ stored: BindLinkedFolderRecord) async {
        guard monitors[stored.id] == nil else { return }
        // The bookmark follows a folder renamed in Finder; the stored URL does not. Refresh before watching.
        var folder = stored
        do {
            if let fresh = try await store.refreshLinkedFolderLocation(id: stored.id) { folder = fresh }
        } catch {
            Self.logger.error("Cannot resolve \(stored.name, privacy: .public): \(error.localizedDescription, privacy: .public)")
        }
        guard let url = folder.url else { return }
        let monitor = BindFolderMonitor(folderURL: url, bookmarkData: folder.bookmarkData)
        do {
            // Start watching first so nothing between the scan and the stream is missed.
            try await monitor.start()
        } catch {
            Self.logger.error("Cannot watch \(folder.name, privacy: .public): \(error.localizedDescription, privacy: .public)")
        }
        monitors[folder.id] = monitor

        let reconciler = self.reconciler
        let continuation = eventContinuation
        let changes = monitor.changes
        tasks[folder.id] = Task.detached(priority: .utility) { [weak self] in
            do {
                for event in try await reconciler.fullReconcile(folder: folder) { continuation.yield(event) }
            } catch {
                Self.logger.error("Initial reconcile failed: \(error.localizedDescription, privacy: .public)")
            }
            for await batch in changes {
                if Task.isCancelled { break }
                if batch.changes.contains(where: { $0.kind == .rootChanged }) {
                    // The folder itself was renamed or moved: watch the new path (restart also reconciles).
                    await self?.restart(folder.id)
                    break
                }
                let needsFull = batch.changes.contains { $0.kind == .rescanRequired }
                do {
                    let produced: [LibraryEvent]
                    if needsFull {
                        produced = try await reconciler.fullReconcile(folder: folder)
                    } else {
                        let urls = batch.changes.map(\.url)
                        produced = try await reconciler.apply(folder: folder, urls: urls)
                    }
                    for event in produced { continuation.yield(event) }
                } catch {
                    Self.logger.error("Reconcile failed: \(error.localizedDescription, privacy: .public)")
                }
            }
        }
    }
}

/// Fans the watcher's single event stream out to any number of main-actor subscribers.
@MainActor
public final class LibraryEventHub {
    public static let shared = LibraryEventHub()

    private var continuations: [UUID: AsyncStream<LibraryEvent>.Continuation] = [:]

    public func subscribe() -> AsyncStream<LibraryEvent> {
        let id = UUID()
        let (stream, continuation) = AsyncStream.makeStream(of: LibraryEvent.self)
        continuations[id] = continuation
        continuation.onTermination = { [weak self] _ in Task { @MainActor in self?.continuations[id] = nil } }
        return stream
    }

    public func publish(_ events: [LibraryEvent]) {
        for event in events { continuations.values.forEach { $0.yield(event) } }
    }

    /// Wakes when some file's contents changed, in Bind or on disk. Moves, additions and removals are in the tables.
    func contentChanges() -> AsyncStream<Void> {
        let events = subscribe()
        return AsyncStream(bufferingPolicy: .bufferingNewest(1)) { wake in
            let forwarding = Task {
                for await event in events {
                    switch event {
                    case .contentChanged, .settled: wake.yield()
                    case .moved, .missing, .added: break
                    }
                }
            }
            wake.onTermination = { _ in forwarding.cancel() }
        }
    }

    /// Starts forwarding `watcher.events` to subscribers.
    public func attach(to watcher: LibraryWatcher) {
        let stream = watcher.events
        Task { [weak self] in
            for await event in stream { self?.publish([event]) }
        }
    }
}
