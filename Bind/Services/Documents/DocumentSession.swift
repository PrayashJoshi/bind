import Foundation
import Observation
import os

/// Size + mtime of a file on disk; used to tell our own writes from external ones.
nonisolated public struct DiskStamp: Equatable, Sendable {
    public let size: Int64
    public let mtime: Date

    public init(size: Int64, mtime: Date) {
        self.size = size
        self.mtime = mtime
    }

    public static func of(_ url: URL) -> DiskStamp? {
        guard let a = try? FileManager.default.attributesOfItem(atPath: url.path),
              let size = (a[.size] as? NSNumber)?.int64Value, let mtime = a[.modificationDate] as? Date else { return nil }
        return DiskStamp(size: size, mtime: mtime)
    }
}

/// Where a session reads and writes its bytes. Production uses `ProviderDocumentIO`; tests use plain files.
nonisolated public protocol DocumentIO: Sendable {
    func read() async throws -> Data
    func write(_ data: Data) async throws
    /// Current location of the file, if any (changes on rename/move).
    func stamp() async -> DiskStamp?
}

/// Reads and writes a plain file at a URL (tests, and sources the provider doesn't know).
nonisolated public struct FileDocumentIO: DocumentIO {
    public let url: URL
    public init(url: URL) { self.url = url }
    public func read() async throws -> Data { try Data(contentsOf: url) }
    public func write(_ data: Data) async throws { try data.write(to: url, options: .atomic) }
    public func stamp() async -> DiskStamp? { DiskStamp.of(url) }
}

/// Reads and writes through `BindStorageProvider` (bookmarks, file coordination, managed `touch`).
nonisolated public struct ProviderDocumentIO: DocumentIO {
    let item: BindStorageItem
    let sourceID: UUID
    let provider: BindStorageProvider

    public func read() async throws -> Data { try await provider.readContent(of: item) }
    public func write(_ data: Data) async throws { _ = try await provider.writeContent(data, to: item) }
    public func stamp() async -> DiskStamp? {
        guard let url = await provider.item(forSourceID: sourceID)?.fileURL ?? item.fileURL else { return nil }
        return DiskStamp.of(url)
    }
}

/// Owner of one open document's bytes and text: loads off-main, autosaves, and never loses typing.
@MainActor @Observable
public final class DocumentSession {
    public enum State: Equatable { case loading, ready, failed(String) }
    public enum Conflict: Equatable { case diskChangedWhileDirty(diskStamp: DiskStamp) }

    public static let autosaveDelay: Duration = .milliseconds(700)
    /// After this long without a save, what was written counts as settled even if the user stayed on the document.
    static let settleDelay: Duration = .seconds(30)
    private static let logger = Logger(subsystem: "com.bind.app", category: "DocumentSession")

    nonisolated static let cannotPreview = "Can't preview this file."
    nonisolated static let damagedText = "This file has damaged text and can't be edited safely."

    public let sourceID: UUID
    public let kind: DocumentKind
    public private(set) var state: State = .loading {
        didSet {
            guard state != .loading else { return }
            openWaiters.forEach { $0.resume() }
            openWaiters = []
        }
    }
    private var openWaiters: [CheckedContinuation<Void, Never>] = []
    /// Text kinds only (markdown, plainText, code, html source).
    public private(set) var text: String = ""
    /// Binary kinds (pdf) are read by the surface from this URL; they are never written.
    public internal(set) var fileURL: URL?
    public private(set) var isDirty = false
    /// A locked document refuses `edit` and `replaceText`. The session enforces it, not only the view, so tools
    /// added later can't write around it. A draft has no row, so it is never locked.
    public private(set) var isLocked = false
    func setLocked(_ locked: Bool) { isLocked = locked }
    public private(set) var conflict: Conflict?

    @ObservationIgnored private var io: DocumentIO?
    /// Encoding, BOM and line ending of the file as read; re-applied on save so bytes the user didn't touch survive.
    @ObservationIgnored private var fidelity: TextFileFidelity = .utf8LF
    @ObservationIgnored private var lastWrittenStamp: DiskStamp?
    @ObservationIgnored private var autosaveTask: Task<Void, Never>?
    /// Set by the store. An autosave only makes the text durable; this is when work derived from it should run.
    @ObservationIgnored var onSettled: (@MainActor () -> Void)?
    @ObservationIgnored private var hasUnsettledWrite = false
    @ObservationIgnored private var idleSettle: Task<Void, Never>?
    @ObservationIgnored private var pendingWrite: Task<Void, Error>?
    @ObservationIgnored private var hasCheckpointedThisOpen = false
    /// A quick note's first text. While set the session has no file, and `makeFile` is asked for one at a save with real writing.
    @ObservationIgnored private(set) var draftStarter: String?
    @ObservationIgnored private var makeFile: (@MainActor (String) async -> DraftFile?)?
    @ObservationIgnored private var creatingFile: Task<Void, Never>?
    /// Where a draft's file will go (Inbox if nil), so an image pasted before it exists lands beside it.
    @ObservationIgnored private(set) var draftLocation: ActiveStorageLocation?
    @ObservationIgnored let checkpoints: CheckpointService?
    /// Number of disk writes issued (tests assert the debounce collapses bursts).
    @ObservationIgnored public private(set) var writeCount = 0

    typealias DraftFile = (io: DocumentIO, url: URL?)

    var isUntouchedDraft: Bool { draftStarter == text }
    /// A draft with no writing of its own, though it may hold links added to its `about::` line. It makes no file.
    var isBlankDraft: Bool { draftStarter.map { !QuickNote.hasWriting(text, starter: $0) } ?? false }
    var hasBeenEdited: Bool { isDirty || writeCount > 0 }
    /// A draft that just became a file: its title may still have been half typed, so the name is checked once more
    /// when the user leaves it, wherever it lives.
    var adoptsTitle = false

    public var isTextKind: Bool { Self.textKinds.contains(kind) }
    static let textKinds: Set<DocumentKind> = [.markdown, .plainText, .code, .html]

    public init(sourceID: UUID, kind: DocumentKind, fileURL: URL? = nil, checkpoints: CheckpointService? = nil) {
        self.sourceID = sourceID
        self.kind = kind
        self.fileURL = fileURL
        self.checkpoints = checkpoints
    }

    /// A session with no backing file (agent-created tab): text lives in memory only.
    func startEphemeral(text: String) {
        self.text = text
        state = .ready
    }

    /// A session that stays in memory until it has something worth a file. Keeps its id when it gets one.
    func startDraft(starter: String, location: ActiveStorageLocation? = nil, makeFile: @escaping @MainActor (String) async -> DraftFile?) {
        draftStarter = starter
        draftLocation = location
        self.makeFile = makeFile
        startEphemeral(text: starter)
    }

    /// An untouched draft's starter changed because the document it names did.
    func followStarter(_ starter: String) {
        guard isUntouchedDraft else { return }
        draftStarter = starter
        text = starter
        isDirty = false
    }

    private func becomeFile() async {
        if let creatingFile { await creatingFile.value; return }
        guard let starter = draftStarter, let makeFile, QuickNote.hasWriting(text, starter: starter) else { return }
        let snapshot = text
        let task = Task { @MainActor in
            guard let file = await makeFile(snapshot) else { return }
            io = file.io
            fileURL = file.url
            lastWrittenStamp = await file.io.stamp()
            draftStarter = nil
            self.makeFile = nil
            adoptsTitle = true
            if text == snapshot { isDirty = false }
        }
        creatingFile = task
        await task.value
        creatingFile = nil
    }

    // MARK: Loading

    /// Returns once the document has finished loading or failed.
    public func opened() async {
        guard state == .loading else { return }
        await withCheckedContinuation { openWaiters.append($0) }
    }

    func start(io: DocumentIO?) async {
        self.io = io
        guard kind != .other else { state = .failed(Self.cannotPreview); return }
        guard isTextKind else {
            state = io == nil ? .failed("File is missing") : .ready
            return
        }
        guard let io else { state = .failed("File is missing"); return }
        await reload(from: io)
    }

    nonisolated static let maxEditableBytes: Int64 = 20 * 1024 * 1024

    private func reload(from io: DocumentIO) async {
        do {
            if let size = await io.stamp()?.size, size > Self.maxEditableBytes { state = .failed("File is too large to edit."); return }
            let data = try await io.read()
            let stamp = await io.stamp()
            guard !TextFileCodec.looksBinary(data) else { state = .failed(Self.cannotPreview); return }
            let decoded = TextFileCodec.decode(data)
            guard !decoded.fidelity.replacedInvalidUTF8 else { state = .failed(Self.damagedText); return }
            text = decoded.text
            fidelity = decoded.fidelity
            lastWrittenStamp = stamp
            isDirty = false
            conflict = nil
            state = .ready
        } catch {
            state = .failed(error.localizedDescription)
        }
    }

    // MARK: Editing and saving

    public func edit(_ edited: String) {
        guard isTextKind, state == .ready, !isLocked else { return }
        // The text view hands back an NSString-bridged String; comparing it with ours (twice: here and in
        // the observation setter) was half of a keystroke on a 200 KB note. One native copy makes both memcmp.
        let newText = String(decoding: Array(edited.utf8), as: UTF8.self)
        guard newText != text else { return }
        if !hasCheckpointedThisOpen, !isDirty, io != nil {
            hasCheckpointedThisOpen = true
            snapshot(source: "user", of: text)
        }
        text = newText
        isDirty = true
        scheduleAutosave()
    }

    private func scheduleAutosave() {
        autosaveTask?.cancel()
        autosaveTask = Task { [weak self] in
            try? await Task.sleep(for: Self.autosaveDelay)
            guard !Task.isCancelled else { return }
            try? await self?.saveNow(settling: false)
        }
    }

    private func settle() {
        idleSettle?.cancel()
        guard hasUnsettledWrite else { return }
        hasUnsettledWrite = false
        onSettled?()
    }

    private func settleWhenIdle() {
        idleSettle?.cancel()
        idleSettle = Task { [weak self] in
            try? await Task.sleep(for: Self.settleDelay)
            guard !Task.isCancelled else { return }
            self?.settle()
        }
    }

    /// Writes the buffer. Writes are chained so a newer save always lands last. Every save but the autosave's
    /// means the user is done for now, so it also settles, even with nothing left to write.
    public func saveNow(settling: Bool = true) async throws {
        autosaveTask?.cancel()
        if isDirty, draftStarter != nil {
            await becomeFile()
            if !isDirty {               // a new file is news at once
                hasUnsettledWrite = true
                settle()
            }
        }
        guard isDirty, conflict == nil, let io else {
            if settling { settle() }
            return
        }
        let snapshot = text
        let fidelity = self.fidelity
        let previous = pendingWrite
        writeCount += 1
        let write = Task { @MainActor in
            _ = try? await previous?.value
            let data = await Task.detached(priority: .userInitiated) { TextFileCodec.encode(snapshot, fidelity: fidelity).data }.value
            try await io.write(data)
        }
        pendingWrite = write
        try await write.value
        lastWrittenStamp = await io.stamp()
        if text == snapshot { isDirty = false }
        hasUnsettledWrite = true
        if settling { settle() } else { settleWhenIdle() }
    }

    /// Awaits any in-flight write, saving first when dirty (tab close, quit).
    public func flush() async {
        try? await saveNow()
        _ = try? await pendingWrite?.value
    }

    // MARK: External changes

    /// Called for `.contentChanged`. Our own writes are recognized by their stamp and ignored.
    func handleDiskChange() async {
        guard let io, isTextKind else { return }
        let stamp = await io.stamp()
        if stamp == lastWrittenStamp { return }
        if !isDirty {
            await reload(from: io)
        } else if let stamp, conflict == nil {
            conflict = .diskChangedWhileDirty(diskStamp: stamp)
            if let data = try? await io.read(), case let disk = TextFileCodec.decode(data).text { snapshot(source: "conflict_disk", of: disk) }
        }
    }

    public func resolveConflict(keepMine: Bool) async throws {
        guard conflict != nil, let io else { return }
        if keepMine {
            if let data = try? await io.read(), case let disk = TextFileCodec.decode(data).text { snapshot(source: "before_overwrite", of: disk) }
            conflict = nil
            isDirty = true
            try await saveNow()
        } else {
            snapshot(source: "conflict_mine", of: text)
            await reload(from: io)
        }
    }

    func handleMoved(to url: URL?) { if let url { fileURL = url } }

    func handleMissing() {
        guard !isDirty else { return }   // keep the user's buffer; Save As lands later
        state = .failed("File is missing")
    }

    private func snapshot(source: String, of content: String) {
        guard let checkpoints, content.utf8.count <= CheckpointService.maxBytes else { return }
        let id = sourceID
        Task { _ = try? await checkpoints.create(sourceID: id, source: source, payload: Data(content.utf8)) }
    }

    /// Applies text from outside the editor (restore) through the normal edit + save path.
    public func replaceText(_ newText: String) async throws {
        guard !isLocked else { throw BindStorageError.invalidOperation("This document is locked.") }
        edit(newText)
        try await saveNow()
    }
}
