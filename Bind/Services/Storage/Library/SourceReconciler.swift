import Foundation
import os

/// Observable consequence of a reconcile pass, published to interested features (FS-8a subscribes).
nonisolated public enum LibraryEvent: Sendable, Equatable {
    case contentChanged(UUID)
    case moved(UUID)
    case missing(UUID)
    case added(UUID)
    /// Bind's own writing has come to rest: ⌘S, leaving the document, the app losing focus, a long pause.
    case settled(UUID)
}

/// Brings `source` rows for linked folders in line with the filesystem.
///
/// The filesystem is the truth; events are only hints about where to look. Identity is kept by
/// path first, then by `file_id`, `document_id`, and finally size + quick hash.
public actor SourceReconciler {
    private let store: BindMetadataStore
    private static let logger = Logger(subsystem: "com.bind.app", category: "SourceReconciler")
    private static let chunkSize = 500
    /// Above this many changed paths an event batch is cheaper as a full reconcile.
    static let fullReconcileThreshold = 1_000

    public init(store: BindMetadataStore) {
        self.store = store
    }

    // MARK: Entry points

    /// Scans the whole linked folder and reconciles every row.
    @discardableResult
    public func fullReconcile(folder: BindLinkedFolderRecord) async throws -> [LibraryEvent] {
        let interval = BindSignposts.storage.beginInterval("library.reconcileFull")
        defer { BindSignposts.storage.endInterval("library.reconcileFull", interval) }
        return try await BindSecurityScopedBookmark.withSecurityScopedBookmark(folder.bookmarkData) { root, _ in
            guard let scanned = LinkedFolderScanner.scan(root: root) else { return Self.abort(folder) }
            let existing = try await store.fetchAllSources(linkedFolderID: folder.id)
            return try await commit(Self.plan(
                folderID: folder.id, existing: existing, scanned: scanned, scope: { _ in true },
                hash: LinkedFolderScanner.quickHash(of:)))
        }
    }

    /// Shallow self-heal: reconciles only the direct children of one directory.
    @discardableResult
    public func verifyDirectory(folder: BindLinkedFolderRecord, relDir: String) async throws -> [LibraryEvent] {
        try await BindSecurityScopedBookmark.withSecurityScopedBookmark(folder.bookmarkData) { root, _ in
            guard let scanned = LinkedFolderScanner.scanDirectory(root: root, relDir: relDir) else { return Self.abort(folder) }
            let existing = try await store.fetchAllSources(linkedFolderID: folder.id)
            return try await commit(Self.plan(
                folderID: folder.id, existing: existing, scanned: scanned,
                scope: { $0.parentRelPath == relDir }, hash: LinkedFolderScanner.quickHash(of:)))
        }
    }

    /// Reconciles specific paths (FSEvents hints or Bind's own writes). Each path is `stat`ed now.
    /// `root` skips resolving the bookmark when the caller already holds the resolved folder. `newID` is the
    /// identity a new file takes, for a note that was a draft under that id.
    @discardableResult
    public func apply(folder: BindLinkedFolderRecord, urls: [URL], root: URL? = nil, newID: UUID? = nil) async throws -> [LibraryEvent] {
        let interval = BindSignposts.storage.beginInterval("library.reconcileBatch")
        defer { BindSignposts.storage.endInterval("library.reconcileBatch", interval) }
        func body(_ root: URL) async throws -> [LibraryEvent] {
            var rels = Set<String>()
            var scanned: [ScannedEntry] = []
            for url in urls {
                guard let rel = LinkedFolderScanner.relPath(of: url, under: root), !rel.isEmpty,
                      !IgnoreRules.isIgnored(relPath: rel) else { continue }
                if !rels.insert(rel).inserted { continue }
                // Stat via the root so the entry is addressed by its path under the bookmark URL.
                let target = root.appendingPathComponent(rel)
                if let e = LinkedFolderScanner.entry(at: target, relPath: rel) { scanned.append(e) }
            }
            guard !rels.isEmpty else { return [] }
            if rels.count > Self.fullReconcileThreshold { return try await fullReconcile(folder: folder) }
            let existing = try await store.fetchReconcileCandidates(
                linkedFolderID: folder.id, relPaths: Array(rels),
                fileIDs: scanned.compactMap(\.fileID), documentIDs: scanned.compactMap(\.documentID))
            // Rows found only through a shared file_id are candidates when their old path is gone.
            let extra = Set(existing.filter { r in
                guard let p = r.relPath, !rels.contains(p), r.state == .present else { return false }
                return !FileManager.default.fileExists(atPath: root.appendingPathComponent(p).path)
            }.map(\.id))
            let plan = Self.plan(
                folderID: folder.id, existing: existing, scanned: scanned,
                scope: { rels.contains($0.relPath ?? "") || extra.contains($0.id) },
                hash: LinkedFolderScanner.quickHash(of:), newID: newID)
            var events = try await commit(plan)
            // A vanished directory takes descendants with it that no event named; resolve them with a full pass.
            if plan.vanishedDirectory { events += try await fullReconcile(folder: folder) }
            return events
        }
        if let root { return try await BindSecurityScopedBookmark.withSecurityScopedAccess(to: root) { try await body($0) } }
        return try await BindSecurityScopedBookmark.withSecurityScopedBookmark(folder.bookmarkData) { root, _ in try await body(root) }
    }

    /// An unreachable root says nothing about the files in it: change nothing.
    private static func abort(_ folder: BindLinkedFolderRecord) -> [LibraryEvent] {
        logger.error("Linked folder \(folder.name, privacy: .public) is unreachable; reconcile skipped")
        return []
    }

    // MARK: Commit

    private func commit(_ plan: Plan) async throws -> [LibraryEvent] {
        var set = plan.changes
        guard !set.isEmpty else { return plan.events }
        // Directory rewrites first (they cover descendants), then rows in chunks.
        var first = SourceChangeSet(dirRewrites: set.dirRewrites)
        set.dirRewrites = []
        var updates = set.updates[...], inserts = set.inserts[...]
        while !updates.isEmpty || !inserts.isEmpty || !first.isEmpty {
            var budget = Self.chunkSize
            let u = updates.prefix(budget); updates = updates.dropFirst(u.count); budget -= u.count
            let i = inserts.prefix(budget); inserts = inserts.dropFirst(i.count)
            first.updates = Array(u); first.inserts = Array(i)
            try await store.apply(first)
            first = SourceChangeSet()
            await Task.yield()
        }
        return plan.events
    }

    // MARK: Planning (pure)

    struct Plan {
        var changes = SourceChangeSet()
        var events: [LibraryEvent] = []
        var vanishedDirectory = false
    }

    /// Computes the changes needed to make `existing` match `scanned` within `scope`.
    static func plan(
        folderID: UUID,
        existing: [SourceRecord],
        scanned: [ScannedEntry],
        scope: (SourceRecord) -> Bool,
        hash: (URL) -> String?,
        newID: UUID? = nil,
        now: Date = Date()
    ) -> Plan {
        var plan = Plan()
        var rows = existing
        var byPath: [String: Int] = [:]
        byPath.reserveCapacity(rows.count)
        for (i, r) in rows.enumerated() { if let p = r.relPath { byPath[p] = i } }
        let scannedPaths = Set(scanned.map(\.relPath))

        var touched = Set<Int>()   // rows whose fields changed and must be written
        var consumed = Set<Int>()  // vanished rows already claimed by a move

        // Vanished candidates: in scope and not scanned, or already missing anywhere (relinking).
        func isUnseen(_ i: Int) -> Bool {
            let r = rows[i]
            guard r.state != .trashed, let p = r.relPath, !scannedPaths.contains(p), !consumed.contains(i) else { return false }
            return r.state == .missing || scope(r)
        }
        var byFileID: [Int64: [Int]] = [:], byDocID: [Int64: [Int]] = [:], bySize: [Int64: [Int]] = [:]
        for i in rows.indices where isUnseen(i) {
            if let f = rows[i].fileID { byFileID[f, default: []].append(i) }
            if let d = rows[i].documentID { byDocID[d, default: []].append(i) }
            if let sz = rows[i].size, !rows[i].isDirectory { bySize[sz, default: []].append(i) }
        }

        func claim(_ list: [Int]?, _ e: ScannedEntry) -> Int? {
            list?.first { !consumed.contains($0) && rows[$0].isDirectory == e.isDirectory }
        }

        func match(_ e: ScannedEntry) -> Int? {
            if let m = claim(e.fileID.flatMap { byFileID[$0] }, e) ?? claim(e.documentID.flatMap { byDocID[$0] }, e) { return m }
            guard !e.isDirectory, let candidates = bySize[e.size] else { return nil }
            let withHash = candidates.filter { !consumed.contains($0) && rows[$0].quickHash != nil }
            guard !withHash.isEmpty, let h = hash(e.url) else { return nil }
            return withHash.first { rows[$0].quickHash == h }
        }

        func move(_ i: Int, to e: ScannedEntry) {
            let old = rows[i].relPath ?? ""
            consumed.insert(i)
            if rows[i].isDirectory, old != e.relPath {
                plan.changes.dirRewrites.append(.init(linkedFolderID: folderID, old: old, new: e.relPath))
                // Keep the in-memory view consistent so descendants are matched by their new path.
                let prefix = old + "/", newPrefix = e.relPath + "/"
                for j in rows.indices where j != i {
                    if let p = rows[j].relPath, p.hasPrefix(prefix) {
                        let np = newPrefix + p.dropFirst(prefix.count)
                        rows[j].relPath = np
                        let parent = (np as NSString).deletingLastPathComponent
                        rows[j].parentRelPath = parent
                        byPath[np] = j
                    }
                }
            }
            rows[i].relPath = e.relPath
            rows[i].parentRelPath = e.parentRelPath
            byPath[e.relPath] = i
            copyEvidence(e, to: &rows[i], now: now)
            touched.insert(i)
            plan.events.append(.moved(rows[i].id))
        }

        // Stage 1: moved directories first, so descendants resolve by path afterwards.
        for e in scanned where e.isDirectory && byPath[e.relPath] == nil {
            if let m = match(e) { move(m, to: e) }
        }
        // Stage 2: known paths are updated in place; the rest are moves or inserts.
        var inserts: [ScannedEntry] = []
        for e in scanned {
            if let i = byPath[e.relPath], rows[i].relPath == e.relPath {
                if consumed.contains(i) { continue }
                let old = rows[i]
                var r = old
                let contentChanged = !e.isDirectory && (old.size != e.size || !sameDate(old.mtime, e.mtime))
                copyEvidence(e, to: &r, now: now)
                if contentChanged { r.quickHash = nil }
                if differs(r, old) {
                    rows[i] = r; touched.insert(i)
                    if old.state == .missing { plan.events.append(.added(r.id)) }
                    else if contentChanged { plan.events.append(.contentChanged(r.id)) }
                }
            } else if let m = match(e) {
                move(m, to: e)
            } else {
                inserts.append(e)
            }
        }
        // Unmatched vanished rows become missing, never deleted.
        for i in rows.indices where isUnseen(i) && rows[i].state == .present {
            rows[i].state = .missing
            if rows[i].isDirectory { plan.vanishedDirectory = true }
            touched.insert(i)
            plan.events.append(.missing(rows[i].id))
        }
        for e in inserts {
            let r = SourceRecord(
                id: e.isDirectory ? UUID() : newID ?? UUID(), storage: .linked, kind: e.kind, isDirectory: e.isDirectory, name: e.displayName, ext: e.ext,
                linkedFolderID: folderID, relPath: e.relPath, parentRelPath: e.parentRelPath,
                fileID: e.fileID, documentID: e.documentID, size: e.isDirectory ? nil : e.size, mtime: e.mtime,
                createdAt: e.created ?? now, updatedAt: e.mtime ?? now)
            plan.changes.inserts.append(r)
            plan.events.append(.added(r.id))
        }
        plan.changes.updates = touched.sorted().map { rows[$0] }
        return plan
    }

    /// Dates are stored at millisecond precision; compare with a 2 ms tolerance.
    private static func sameDate(_ a: Date?, _ b: Date?) -> Bool {
        switch (a, b) {
        case (nil, nil): return true
        case let (a?, b?): return abs(a.timeIntervalSince(b)) < 0.002
        default: return false
        }
    }

    private static func differs(_ a: SourceRecord, _ b: SourceRecord) -> Bool {
        a.fileID != b.fileID || a.documentID != b.documentID || a.size != b.size || a.name != b.name
            || a.ext != b.ext || a.kind != b.kind || a.state != b.state || a.quickHash != b.quickHash
            || !sameDate(a.mtime, b.mtime)
    }

    /// Copies the on-disk locator/evidence fields of `e` onto `row` and marks it present.
    private static func copyEvidence(_ e: ScannedEntry, to row: inout SourceRecord, now: Date) {
        row.fileID = e.fileID
        row.documentID = e.documentID
        row.size = e.isDirectory ? nil : e.size
        if !sameDate(row.mtime, e.mtime) { row.mtime = e.mtime; row.updatedAt = e.mtime ?? now }
        row.name = e.displayName
        row.ext = e.ext
        if !e.isDirectory { row.kind = e.kind }
        row.state = .present
    }
}
