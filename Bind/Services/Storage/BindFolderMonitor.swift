import Foundation
import CoreServices
import os

// MARK: - Monitor Errors

nonisolated public enum BindFolderMonitorError: LocalizedError, Sendable, Equatable {
    case streamCreationFailed(URL)
    case pathNotDirectory(URL)
    case accessDenied(URL)

    public var errorDescription: String? {
        switch self {
        case .streamCreationFailed(let url):
            return "Failed to create FSEventStream for directory: \(url.path)"
        case .pathNotDirectory(let url):
            return "Path is not a directory: \(url.path)"
        case .accessDenied(let url):
            return "Access denied to directory: \(url.path)"
        }
    }
}

// MARK: - Event Types

/// Detailed file change event detected by the folder monitor.
nonisolated public struct BindFileChange: Sendable, Hashable {
    public enum Kind: String, Sendable, Hashable, Codable {
        case created
        case modified
        case deleted
        case renamed
        case rootChanged
        case rescanRequired
    }

    public let url: URL
    public let kind: Kind
    public let isDirectory: Bool
    public let timestamp: Date
    /// Inode reported by FSEvents (`UseExtendedData`); both halves of a rename carry the same ID.
    public let fileID: UInt64?

    public init(url: URL, kind: Kind, isDirectory: Bool = false, timestamp: Date = Date(), fileID: UInt64? = nil) {
        self.url = url
        self.kind = kind
        self.isDirectory = isDirectory
        self.timestamp = timestamp
        self.fileID = fileID
    }
}

/// Consolidated, debounced batch of file changes for a watched root directory.
nonisolated public struct BindFolderChangeBatch: Sendable {
    public let folderURL: URL
    public let changes: [BindFileChange]
    public let timestamp: Date

    public init(folderURL: URL, changes: [BindFileChange], timestamp: Date = Date()) {
        self.folderURL = folderURL
        self.changes = changes
        self.timestamp = timestamp
    }
}

/// Configuration options for folder monitoring.
nonisolated public struct BindFolderMonitorOptions: Sendable {
    /// Debounce delay before publishing aggregated events (default 150ms).
    public var debounceInterval: TimeInterval
    /// Maximum delay before forcing a flush even under continuous events (default 1.0s).
    public var maxDebounceInterval: TimeInterval
    /// Optional whitelist of file extensions to include (lowercased without leading dot).
    public var includedExtensions: Set<String>?
    /// Whether to ignore hidden files and directories starting with `.` (default true).
    public var ignoreHiddenFiles: Bool

    public init(
        debounceInterval: TimeInterval = 0.15,
        maxDebounceInterval: TimeInterval = 1.0,
        includedExtensions: Set<String>? = nil,
        ignoreHiddenFiles: Bool = true
    ) {
        self.debounceInterval = debounceInterval
        self.maxDebounceInterval = maxDebounceInterval
        self.includedExtensions = includedExtensions
        self.ignoreHiddenFiles = ignoreHiddenFiles
    }
}

// MARK: - Internal Raw FSEvent & Trampoline Bridge

nonisolated private struct BindFolderRawEvent: Sendable {
    let path: String
    let flags: UInt32
    let id: UInt64
    let fileID: UInt64?
}

nonisolated private final class BindFSEventStreamBridge: @unchecked Sendable {
    private let handler: @Sendable ([BindFolderRawEvent]) -> Void

    init(handler: @escaping @Sendable ([BindFolderRawEvent]) -> Void) {
        self.handler = handler
    }

    func forward(events: [BindFolderRawEvent]) {
        handler(events)
    }
}

nonisolated private func fsEventStreamCallback(
    streamRef: ConstFSEventStreamRef,
    clientCallBackInfo: UnsafeMutableRawPointer?,
    numEvents: Int,
    eventPaths: UnsafeMutableRawPointer,
    eventFlags: UnsafePointer<FSEventStreamEventFlags>,
    eventIds: UnsafePointer<FSEventStreamEventId>
) {
    guard let clientCallBackInfo else { return }
    let bridge = Unmanaged<BindFSEventStreamBridge>.fromOpaque(clientCallBackInfo).takeUnretainedValue()
    // With `UseCFTypes | UseExtendedData`, `eventPaths` is a CFArray of CFDictionary.
    let entries = unsafeBitCast(eventPaths, to: CFArray.self) as? [[String: Any]] ?? []
    var events: [BindFolderRawEvent] = []
    events.reserveCapacity(numEvents)

    for i in 0..<min(numEvents, entries.count) {
        guard let path = entries[i]["path"] as? String else { continue }
        let fileID = (entries[i]["fileID"] as? NSNumber)?.uint64Value
        events.append(BindFolderRawEvent(path: path, flags: eventFlags[i], id: eventIds[i], fileID: fileID))
    }

    bridge.forward(events: events)
}

nonisolated private final class StreamHolder: @unchecked Sendable {
    var stream: FSEventStreamRef?

    func stopAndRelease() {
        if let s = stream {
            stream = nil
            FSEventStreamStop(s)
            FSEventStreamSetDispatchQueue(s, nil)
            FSEventStreamInvalidate(s)
            FSEventStreamRelease(s)
        }
    }

    deinit {
        stopAndRelease()
    }
}

// MARK: - Bind Folder Monitor Actor

/// Swift actor wrapping macOS `FSEventStream` to watch linked folder directories
/// and publish debounced change notifications completely off the main thread without polling.
///
/// Engineering highlights:
/// - Native `FSEventStreamCreate` attached to a dedicated background `DispatchQueue`;
/// - Coalesced 150ms debounce window to prevent UI stutter during Git branch switches or bulk writes;
/// - Asynchronous `AsyncStream<BindFolderChangeBatch>` for clean `for await` iteration;
/// - Retains security-scoped resource access for the duration of the monitoring session;
public actor BindFolderMonitor {
    private let logger = Logger(subsystem: "com.bind.app", category: "BindFolderMonitor")

    public let folderURL: URL
    private let bookmarkData: Data?
    public let options: BindFolderMonitorOptions
    private let onBatch: (@Sendable (BindFolderChangeBatch) async -> Void)?

    // Runtime state
    public private(set) var isMonitoring: Bool = false
    private var streamHolder: StreamHolder?
    private var streamQueue: DispatchQueue?
    private var bridge: BindFSEventStreamBridge?
    private var activeSecurityScopedURL: URL?
    private var isAccessingSecurityScope: Bool = false

    // Debounce & Coalescing state
    private var pendingChanges: [URL: BindFileChange] = [:]
    private var firstEventTime: Date?
    private var debounceTask: Task<Void, Never>?
    private var processingTask: Task<Void, Never>?

    // Streams
    private var rawEventContinuation: AsyncStream<[BindFolderRawEvent]>.Continuation?
    private var changeContinuation: AsyncStream<BindFolderChangeBatch>.Continuation?
    public let changes: AsyncStream<BindFolderChangeBatch>

    // MARK: - Initialization

    public init(
        folderURL: URL,
        bookmarkData: Data? = nil,
        options: BindFolderMonitorOptions = .init(),
        onBatch: (@Sendable (BindFolderChangeBatch) async -> Void)? = nil
    ) {
        self.folderURL = folderURL.standardizedFileURL
        self.bookmarkData = bookmarkData
        self.options = options
        self.onBatch = onBatch

        var continuation: AsyncStream<BindFolderChangeBatch>.Continuation?
        self.changes = AsyncStream<BindFolderChangeBatch> { c in
            continuation = c
        }
        self.changeContinuation = continuation
    }

    // MARK: - Lifecycle Control

    /// Starts watching the target folder for filesystem events.
    public func start() async throws {
        guard !isMonitoring else {
            logger.debug("Folder monitor already running for: \(self.folderURL.path, privacy: .public)")
            return
        }

        // 1. Resolve security scope if bookmark data was provided
        if let bookmarkData {
            do {
                let resolved = try BindSecurityScopedBookmark.resolveBookmark(from: bookmarkData)
                self.activeSecurityScopedURL = resolved.url
                self.isAccessingSecurityScope = resolved.url.startAccessingSecurityScopedResource()
            } catch {
                logger.warning("Failed to resolve bookmark before monitoring: \(error.localizedDescription, privacy: .public)")
                self.activeSecurityScopedURL = folderURL
                self.isAccessingSecurityScope = folderURL.startAccessingSecurityScopedResource()
            }
        } else {
            self.activeSecurityScopedURL = folderURL
            self.isAccessingSecurityScope = folderURL.startAccessingSecurityScopedResource()
        }

        // 2. Verify target directory exists
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: folderURL.path, isDirectory: &isDir), isDir.boolValue else {
            if isAccessingSecurityScope, let activeSecurityScopedURL {
                activeSecurityScopedURL.stopAccessingSecurityScopedResource()
                isAccessingSecurityScope = false
            }
            throw BindFolderMonitorError.pathNotDirectory(folderURL)
        }

        // 3. Set up raw event stream pipeline
        let (rawStream, rawContinuation) = AsyncStream.makeStream(of: [BindFolderRawEvent].self)
        self.rawEventContinuation = rawContinuation

        let bridge = BindFSEventStreamBridge { [rawContinuation] events in
            rawContinuation.yield(events)
        }
        self.bridge = bridge

        var context = FSEventStreamContext(
            version: 0,
            info: UnsafeMutableRawPointer(Unmanaged.passRetained(bridge).toOpaque()),
            retain: { ptr in
                guard let ptr else { return nil }
                let unmanaged = Unmanaged<BindFSEventStreamBridge>.fromOpaque(ptr)
                _ = unmanaged.retain()
                return ptr
            },
            release: { ptr in
                guard let ptr else { return }
                let unmanaged = Unmanaged<BindFSEventStreamBridge>.fromOpaque(ptr)
                unmanaged.release()
            },
            copyDescription: nil
        )

        let flags: FSEventStreamCreateFlags = UInt32(
            kFSEventStreamCreateFlagFileEvents |
            kFSEventStreamCreateFlagNoDefer |
            kFSEventStreamCreateFlagWatchRoot |
            kFSEventStreamCreateFlagUseCFTypes |
            kFSEventStreamCreateFlagUseExtendedData
        )

        let pathsToWatch = [folderURL.path as NSString] as CFArray

        guard let stream = FSEventStreamCreate(
            kCFAllocatorDefault,
            fsEventStreamCallback,
            &context,
            pathsToWatch,
            FSEventStreamEventId(kFSEventStreamEventIdSinceNow),
            0.05, // 50ms underlying stream latency
            flags
        ) else {
            if isAccessingSecurityScope, let activeSecurityScopedURL {
                activeSecurityScopedURL.stopAccessingSecurityScopedResource()
                isAccessingSecurityScope = false
            }
            throw BindFolderMonitorError.streamCreationFailed(folderURL)
        }

        let queue = DispatchQueue(label: "com.bind.foldermonitor.\(folderURL.lastPathComponent)")
        self.streamQueue = queue

        let holder = StreamHolder()
        holder.stream = stream
        self.streamHolder = holder

        FSEventStreamSetDispatchQueue(stream, queue)
        guard FSEventStreamStart(stream) else {
            holder.stopAndRelease()
            self.streamHolder = nil
            self.streamQueue = nil
            self.bridge = nil
            if isAccessingSecurityScope, let activeSecurityScopedURL {
                activeSecurityScopedURL.stopAccessingSecurityScopedResource()
                isAccessingSecurityScope = false
            }
            throw BindFolderMonitorError.streamCreationFailed(folderURL)
        }
        self.isMonitoring = true
        logger.info("Started FSEvents monitoring for: \(self.folderURL.path, privacy: .public)")

        // 4. Start processing task
        self.processingTask = Task { [weak self] in
            await self?.processRawEvents(from: rawStream)
        }
    }

    /// Stops monitoring the folder and tears down stream resources.
    public func stop() async {
        guard isMonitoring else { return }
        isMonitoring = false

        debounceTask?.cancel()
        debounceTask = nil

        streamHolder?.stopAndRelease()
        self.streamHolder = nil
        self.streamQueue = nil
        self.bridge = nil

        rawEventContinuation?.finish()
        rawEventContinuation = nil
        processingTask?.cancel()
        processingTask = nil

        if isAccessingSecurityScope, let activeSecurityScopedURL {
            activeSecurityScopedURL.stopAccessingSecurityScopedResource()
            self.isAccessingSecurityScope = false
        }

        // Flush any remaining accumulated changes before closing
        flushPendingChanges()
        changeContinuation?.finish()
        changeContinuation = nil
        logger.info("Stopped FSEvents monitoring for: \(self.folderURL.path, privacy: .public)")
    }

    // MARK: - Internal Processing & Debounce Pipeline

    private func processRawEvents(from stream: AsyncStream<[BindFolderRawEvent]>) async {
        for await events in stream {
            guard isMonitoring else { break }
            accumulateRawEvents(events)
            scheduleDebounce()
        }
    }

    private func accumulateRawEvents(_ rawEvents: [BindFolderRawEvent]) {
        let fm = FileManager.default

        for raw in rawEvents {
            let url = URL(fileURLWithPath: raw.path).standardizedFileURL

            // Ignore events on the watched root directory itself unless rootChanged
            let isRootEvent = (raw.flags & UInt32(kFSEventStreamEventFlagRootChanged)) != 0
            if url.path == folderURL.standardizedFileURL.path && !isRootEvent {
                continue
            }

            // Filter hidden files and files inside hidden subdirectories if enabled
            if options.ignoreHiddenFiles {
                let folderPath = folderURL.standardizedFileURL.path
                let currentPath = url.standardizedFileURL.path
                if currentPath.hasPrefix(folderPath) {
                    let relativeComponents = currentPath.dropFirst(folderPath.count).split(separator: "/")
                    if relativeComponents.contains(where: { $0.hasPrefix(".") }) {
                        continue
                    }
                } else if url.lastPathComponent.hasPrefix(".") {
                    continue
                }
            }

            let isDir = (raw.flags & UInt32(kFSEventStreamEventFlagItemIsDir)) != 0

            // Filter file extensions for regular files if whitelist provided
            if !isDir, let included = options.includedExtensions {
                let ext = url.pathExtension.lowercased()
                if !included.contains(ext) {
                    continue
                }
            }

            // Determine change kind
            let kind: BindFileChange.Kind
            if (raw.flags & UInt32(kFSEventStreamEventFlagRootChanged)) != 0 {
                kind = .rootChanged
            } else if (raw.flags & UInt32(kFSEventStreamEventFlagMustScanSubDirs)) != 0 {
                kind = .rescanRequired
            } else if (raw.flags & UInt32(kFSEventStreamEventFlagItemRemoved)) != 0 {
                kind = .deleted
            } else if (raw.flags & UInt32(kFSEventStreamEventFlagItemCreated)) != 0 {
                kind = .created
            } else if (raw.flags & UInt32(kFSEventStreamEventFlagItemRenamed)) != 0 {
                // In macOS FSEvents, rename flag fires for both old path (deleted) and new path (created)
                kind = fm.fileExists(atPath: raw.path) ? .created : .deleted
            } else {
                kind = .modified
            }

            // Intelligent coalescing:
            // - If pending item was .created and now gets .modified -> remains .created
            // - If pending item was .created and now gets .deleted -> remove altogether
            // - If pending item was .modified and now gets .deleted -> becomes .deleted
            // - If pending item was .deleted and now gets .created -> becomes .modified
            if let existing = pendingChanges[url] {
                switch (existing.kind, kind) {
                case (.created, .modified):
                    // Keep .created
                    break
                case (.created, .deleted):
                    pendingChanges.removeValue(forKey: url)
                    continue
                case (.modified, .deleted):
                    pendingChanges[url] = BindFileChange(url: url, kind: .deleted, isDirectory: isDir, fileID: raw.fileID)
                    continue
                case (.deleted, .created):
                    pendingChanges[url] = BindFileChange(url: url, kind: .modified, isDirectory: isDir, fileID: raw.fileID)
                    continue
                default:
                    pendingChanges[url] = BindFileChange(url: url, kind: kind, isDirectory: isDir, fileID: raw.fileID)
                    continue
                }
            } else {
                pendingChanges[url] = BindFileChange(url: url, kind: kind, isDirectory: isDir, fileID: raw.fileID)
            }
        }
    }

    private func scheduleDebounce() {
        if firstEventTime == nil {
            firstEventTime = Date()
        }

        let elapsed = Date().timeIntervalSince(firstEventTime ?? Date())
        if elapsed >= options.maxDebounceInterval {
            // Reached max latency cap; force flush immediately
            debounceTask?.cancel()
            debounceTask = nil
            flushPendingChanges()
            return
        }

        debounceTask?.cancel()
        debounceTask = Task { [weak self, delay = options.debounceInterval] in
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            guard !Task.isCancelled else { return }
            await self?.flushPendingChanges()
        }
    }

    private func flushPendingChanges() {
        guard !pendingChanges.isEmpty else { return }

        let changesList = Array(pendingChanges.values)
        pendingChanges.removeAll()
        firstEventTime = nil
        debounceTask = nil

        let batch = BindFolderChangeBatch(
            folderURL: folderURL,
            changes: changesList,
            timestamp: Date()
        )

        // 1. Yield to AsyncStream
        changeContinuation?.yield(batch)

        // 2. Invoke async callback
        if let onBatch {
            Task {
                await onBatch(batch)
            }
        }
    }
}
