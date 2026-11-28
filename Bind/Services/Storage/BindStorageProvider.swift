import Foundation
import os

// MARK: - File Provider Protocol

/// Unified contract for storage operations across internal managed libraries and external linked folders.
public protocol BindFileProviderProtocol: Sendable {
    /// Lists all documents and subdirectories contained in the specified storage location.
    func listItems(in location: ActiveStorageLocation) async throws -> [BindStorageItem]

    /// Loads the raw content payload of a storage item into memory.
    func readContent(of item: BindStorageItem) async throws -> Data

    /// Atomically writes content to a storage item, performing dirty comparison to prevent redundant I/O.
    func writeContent(_ content: Data, to item: BindStorageItem) async throws -> BindSaveResult

    /// Creates a new document within the specified storage location.
    func createDocument(
        name: String,
        kind: DocumentKind,
        initialContent: Data,
        in location: ActiveStorageLocation
    ) async throws -> BindStorageItem

    /// Creates a new child subfolder within the specified storage location.
    func createSubfolder(
        name: String,
        in location: ActiveStorageLocation
    ) async throws -> ActiveStorageLocation

    /// Renames a storage item.
    func renameItem(_ item: BindStorageItem, to newName: String) async throws -> BindStorageItem

    /// Deletes a storage item (soft-delete to trash for managed items unless permanently requested; removal for external files).
    func deleteItem(_ item: BindStorageItem) async throws
    func deleteItem(_ item: BindStorageItem, permanently: Bool) async throws

    /// Moves a storage item into a new storage location.
    func moveItem(_ item: BindStorageItem, to destination: ActiveStorageLocation) async throws -> BindStorageItem

    /// Copies files into a location (managed library payloads, or the linked directory on disk). Originals are untouched.
    func importFiles(_ urls: [URL], into location: ActiveStorageLocation) async throws -> [BindStorageItem]
}

extension BindFileProviderProtocol {
    public func deleteItem(_ item: BindStorageItem) async throws {
        try await deleteItem(item, permanently: false)
    }

    /// Reconciles one linked directory with disk (self-heal for missed events). Default: nothing to do.
    public func verifyDirectory(in location: ActiveStorageLocation) async {}
}

// MARK: - Bind Storage Provider Actor

/// Unified storage provider implementing the dual-source filesystem architecture:
/// 1. Sandboxed SQLite + discrete atomic payloads (`BindContentStorage` & `BindMetadataStore`)
/// 2. External linked directories via security-scoped bookmarks & FSEvents (`BindSecurityScopedBookmark`)
public actor BindStorageProvider: BindFileProviderProtocol {
    public static let shared = BindStorageProvider()

    private let logger = Logger(subsystem: "com.bind.app", category: "BindStorageProvider")
    private let metadataStore: BindMetadataStore
    private let contentStorage: BindContentStorage
    private let reconciler: SourceReconciler

    public init(
        metadataStore: BindMetadataStore? = nil,
        contentStorage: BindContentStorage? = nil
    ) {
        let store = metadataStore ?? .shared
        self.metadataStore = store
        self.contentStorage = contentStorage ?? .shared
        self.reconciler = SourceReconciler(store: store)
    }

    // MARK: - Resolved bookmark cache

    private var resolvedRoots: [UUID: (data: Data, resolved: BindResolvedBookmark)] = [:]
    /// Bookmark resolutions performed since launch (tests assert one per folder).
    private(set) var bookmarkResolutions = 0

    /// Resolves a linked folder's bookmark once; a changed bookmark (re-link, renewal) resolves again, and so does a
    /// root that's gone from its path, because the bookmark follows a moved folder and a write must not recreate the old path.
    private func resolvedRoot(of folder: BindLinkedFolderRecord) throws -> BindResolvedBookmark {
        if let hit = resolvedRoots[folder.id], hit.data == folder.bookmarkData,
           FileManager.default.fileExists(atPath: hit.resolved.url.path) { return hit.resolved }
        let resolved = try BindSecurityScopedBookmark.resolveBookmark(from: folder.bookmarkData)
        bookmarkResolutions += 1
        resolvedRoots[folder.id] = (folder.bookmarkData, resolved)
        return resolved
    }

    // MARK: - List Items

    public func listItems(in location: ActiveStorageLocation) async throws -> [BindStorageItem] {
        switch location {
        case .rootLibrary:
            return try await listManagedItems(folderID: nil)

        case .managedFolder(let record):
            return try await listManagedItems(folderID: record.id)

        case .trash:
            let trashed = try await metadataStore.fetchTrashedDocuments()
            return trashed.map { doc in
                BindStorageItem(
                    id: doc.id.uuidString,
                    name: doc.name,
                    kind: doc.documentKind,
                    locationType: .managed(documentID: doc.id, folderID: doc.folderID),
                    isDirectory: false,
                    fileSize: 0,
                    createdAt: doc.createdAt,
                    updatedAt: doc.updatedAt,
                    fileURL: contentStorage.documentURL(id: doc.id, ext: doc.payloadExtension),
                    sourceID: doc.id
                )
            }

        case .linkedFolder(let folderRecord, let subpath):
            return try await listLinkedItems(folderRecord: folderRecord, subpath: subpath)

        case .gallery:
            return try await imageItems()
        }
    }

    private func listManagedItems(folderID: UUID?) async throws -> [BindStorageItem] {
        // 1. Fetch child folders
        // The Inbox sits beside the library, not inside it.
        let childFolders = try await metadataStore.fetchFolders(parentFolderID: folderID)
            .filter { folderID != nil || $0.id != BindFolderRecord.inboxID }

        let folderItems = childFolders.map { folder in
            BindStorageItem(
                id: "folder-\(folder.id.uuidString)",
                name: folder.name,
                kind: .plainText,
                locationType: .managed(documentID: folder.id, folderID: folderID),
                isDirectory: true,
                fileSize: 0,
                createdAt: folder.createdAt,
                updatedAt: folder.updatedAt,
                fileURL: nil
            )
        }

        // 2. Fetch documents (untrashed)
        let documents = try await metadataStore.fetchDocuments(in: folderID, includeTrash: false)
        let docItems = documents.map { doc in
            BindStorageItem(
                id: doc.id.uuidString,
                name: doc.name,
                kind: doc.documentKind,
                locationType: .managed(documentID: doc.id, folderID: folderID),
                isDirectory: false,
                fileSize: 0,
                createdAt: doc.createdAt,
                updatedAt: doc.updatedAt,
                fileURL: contentStorage.documentURL(id: doc.id, ext: doc.payloadExtension),
                sourceID: doc.id
            )
        }

        return folderItems + docItems
    }

    // MARK: - Path Resolution & Security Boundaries

    /// Resolves and validates a relative path inside a linked folder root, strictly preventing path traversal escapes.
    nonisolated private func resolveLinkedURL(rootURL: URL, relativePath: String) throws -> URL {
        let trimmed = relativePath.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard !trimmed.isEmpty else {
            return rootURL.standardizedFileURL
        }
        let targetURL = rootURL.appendingPathComponent(trimmed).standardizedFileURL
        let rootPath = rootURL.standardizedFileURL.path
        let normalizedRoot = rootPath == "/" ? "/" : (rootPath.hasSuffix("/") ? rootPath : rootPath + "/")

        guard targetURL.path == rootPath || (rootPath == "/" ? targetURL.path.hasPrefix("/") : targetURL.path.hasPrefix(normalizedRoot)) else {
            throw BindStorageError.invalidPath(relativePath)
        }
        return targetURL
    }

    /// Computes safe standardized relative path of a child URL relative to a root URL.
    private func computeRelativePath(childURL: URL, relativeTo rootURL: URL) -> String {
        let childPath = childURL.standardizedFileURL.path
        let rootPath = rootURL.standardizedFileURL.path
        let normalizedRoot = rootPath == "/" ? "/" : (rootPath.hasSuffix("/") ? rootPath : rootPath + "/")
        if childPath.hasPrefix(normalizedRoot) {
            return String(childPath.dropFirst(normalizedRoot.count))
        } else if childPath == rootPath {
            return ""
        }
        return childURL.lastPathComponent
    }

    /// Lists a linked directory from the database; the filesystem is only consulted for the directory itself.
    /// Rows are kept current by `LibraryWatcher` and by the provider's own writes.
    private func listLinkedItems(folderRecord: BindLinkedFolderRecord, subpath: String?) async throws -> [BindStorageItem] {
        let rootURL = try resolvedRoot(of: folderRecord).url
        let relDir = (subpath ?? "").trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let targetURL = relDir.isEmpty ? rootURL : try resolveLinkedURL(rootURL: rootURL, relativePath: relDir)
        guard FileManager.default.fileExists(atPath: targetURL.path) else {
            throw BindStorageError.fileNotFound(targetURL.path)
        }

        var rows = try await metadataStore.fetchSources(linkedFolderID: folderRecord.id, parentRelPath: relDir)
        if rows.isEmpty, try await metadataStore.fetchAllSources(linkedFolderID: folderRecord.id).isEmpty {
            // Never scanned (just linked, or the watcher has not run yet): index once.
            try await reconciler.fullReconcile(folder: folderRecord)
            rows = try await metadataStore.fetchSources(linkedFolderID: folderRecord.id, parentRelPath: relDir)
        }

        var dirs: [BindStorageItem] = [], files: [BindStorageItem] = []
        for row in rows {
            let item = linkedItem(from: row, rootURL: rootURL)
            if row.isDirectory { dirs.append(item) } else { files.append(item) }
        }
        dirs.sort { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        files.sort { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        return dirs + files
    }

    private func linkedItem(from row: SourceRecord, rootURL: URL) -> BindStorageItem {
        let rel = row.relPath ?? ""
        return BindStorageItem(
            id: row.id.uuidString,
            name: row.name,
            kind: row.kind,
            locationType: .linked(rootFolderID: row.linkedFolderID ?? UUID(), relativePath: rel),
            isDirectory: row.isDirectory,
            fileSize: row.size ?? 0,
            createdAt: row.createdAt,
            updatedAt: row.updatedAt,
            fileURL: rel.isEmpty ? rootURL : rootURL.appendingPathComponent(rel),
            sourceID: row.id)
    }

    /// Most recently opened files across managed and linked storage.
    public func recentItems(limit: Int = 100) async throws -> [BindStorageItem] {
        let sources = try await metadataStore.fetchRecents(limit: limit)
        var roots: [UUID: URL] = [:]
        var items: [BindStorageItem] = []
        for s in sources {
            if let item = try await storageItem(for: s, roots: &roots) { items.append(item) }
        }
        return items
    }

    /// Every image in the library, newest first, across managed and linked storage (Gallery).
    public func imageItems() async throws -> [BindStorageItem] {
        var roots: [UUID: URL] = [:]
        var items: [BindStorageItem] = []
        for s in try await metadataStore.fetchImages() {
            if let item = try await storageItem(for: s, roots: &roots) { items.append(item) }
        }
        return items
    }

    /// Each image's file by source id, for the link name index.
    func imageURLs() async -> [UUID: URL] {
        var urls: [UUID: URL] = [:]
        for item in (try? await imageItems()) ?? [] {
            if let id = item.sourceID, let url = item.fileURL { urls[id] = url }
        }
        return urls
    }

    /// The current item (name and location) for a permanent source id; nil when unknown or not present.
    public func item(forSourceID id: UUID) async -> BindStorageItem? {
        guard let source = try? await metadataStore.fetchSource(id: id), source.state == .present else { return nil }
        var roots: [UUID: URL] = [:]
        return try? await storageItem(for: source, roots: &roots)
    }

    private func storageItem(for s: SourceRecord, roots: inout [UUID: URL]) async throws -> BindStorageItem? {
        switch s.storage {
        case .managed:
            guard let doc = try await metadataStore.fetchDocument(id: s.id) else { return nil }
            return BindStorageItem(
                id: doc.id.uuidString, name: doc.name, kind: doc.documentKind,
                locationType: .managed(documentID: doc.id, folderID: doc.folderID),
                createdAt: doc.createdAt, updatedAt: doc.updatedAt,
                fileURL: contentStorage.documentURL(id: doc.id, ext: doc.payloadExtension), sourceID: doc.id)
        case .linked:
            guard let fid = s.linkedFolderID else { return nil }
            if roots[fid] == nil, let folder = try await metadataStore.fetchLinkedFolder(id: fid),
               let r = try? resolvedRoot(of: folder) {
                roots[fid] = r.url
            }
            return roots[fid].map { linkedItem(from: s, rootURL: $0) }
        case .web:
            return nil
        }
    }

    // MARK: - Linked helpers

    public func verifyDirectory(in location: ActiveStorageLocation) async {
        guard case .linkedFolder(let folder, let subpath) = location else { return }
        let relDir = (subpath ?? "").trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard let events = try? await reconciler.verifyDirectory(folder: folder, relDir: LinkedFolderScanner.normalize(relDir)) else { return }
        await LibraryEventHub.shared.publish(events)
    }

    private func linkedFolder(_ id: UUID, path: String) async throws -> BindLinkedFolderRecord {
        guard let folder = try await metadataStore.fetchLinkedFolder(id: id) else {
            throw BindStorageError.fileNotFound(path)
        }
        return folder
    }

    /// The item's current path: identity wins over the (possibly stale) locator carried by the item.
    private func currentRelPath(of item: BindStorageItem, fallback: String) async -> (path: String, record: SourceRecord?) {
        guard let sid = item.sourceID, let rec = try? await metadataStore.fetchSource(id: sid),
              rec.state == .present || rec.state == .missing, let rel = rec.relPath else { return (fallback, nil) }
        return (rel, rec)
    }

    /// Updates rows for paths Bind just touched, inside the same call, so the follow-up FSEvent changes nothing.
    private func reconcile(_ folder: BindLinkedFolderRecord, urls: [URL], newID: UUID? = nil) async {
        do {
            try await reconciler.apply(folder: folder, urls: urls, root: try? resolvedRoot(of: folder).url, newID: newID)
        } catch {
            logger.error("Reconcile failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    private func sourceItem(folder: BindLinkedFolderRecord, rootURL: URL, relPath: String, fallback: BindStorageItem) async -> BindStorageItem {
        let rel = LinkedFolderScanner.normalize(relPath)
        if let row = try? await metadataStore.fetchSource(linkedFolderID: folder.id, relPath: rel) {
            return linkedItem(from: row, rootURL: rootURL)
        }
        return fallback
    }

    // MARK: - Read Content

    public func readContent(of item: BindStorageItem) async throws -> Data {
        switch item.locationType {
        case .managed(let documentID, _):
            let ext = try await metadataStore.fetchDocument(id: documentID)?.payloadExtension ?? "binddoc"
            return try await contentStorage.loadDocument(id: documentID, ext: ext)

        case .linked(let rootFolderID, let relativePath):
            let (relPath, record) = await currentRelPath(of: item, fallback: relativePath)
            let folder = try await linkedFolder(rootFolderID, path: relPath)

            let root = try resolvedRoot(of: folder).url
            let target = try resolveLinkedURL(rootURL: root, relativePath: relPath)
            // Blocking coordinated read runs off this actor so other callers (reconciler, indexer, covers) aren't serialized behind it.
            let data = try await Task.detached(priority: .userInitiated) {
                try BindSecurityScopedBookmark.withSecurityScopedAccess(to: root) { _ in
                    guard FileManager.default.fileExists(atPath: target.path) else { throw BindStorageError.fileNotFound(target.path) }
                    return try Self.coordinatedRead(target)
                }
            }.value
            // Hash lazily, only for files that are actually opened (used to relink after moves). Never on the open path.
            if let record, record.quickHash == nil {
                let store = metadataStore, id = record.id
                Task.detached(priority: .utility) {
                    try? await store.setQuickHash(LinkedFolderScanner.quickHash(of: data), for: id)
                }
            }
            return data
        }
    }

    // MARK: - Write Content

    public func writeContent(_ content: Data, to item: BindStorageItem) async throws -> BindSaveResult {
        switch item.locationType {
        case .managed(let documentID, _):
            let ext = try await metadataStore.fetchDocument(id: documentID)?.payloadExtension ?? "binddoc"
            let result = try await contentStorage.saveDocument(content: content, id: documentID, ext: ext)
            if result.wasModified {
                let stamp = managedStamp(id: documentID, ext: ext)
                try await metadataStore.touchDocument(id: documentID, size: stamp.size, mtime: stamp.mtime)
            }
            return result

        case .linked(let rootFolderID, let relativePath):
            let (relPath, _) = await currentRelPath(of: item, fallback: relativePath)
            let folder = try await linkedFolder(rootFolderID, path: relPath)

            let root = try resolvedRoot(of: folder).url
            let target = try resolveLinkedURL(rootURL: root, relativePath: relPath)
            // Blocking coordinated write runs off this actor; `DocumentSession` chains its saves, so they stay in order.
            let wasModified = try await Task.detached(priority: .userInitiated) {
                try BindSecurityScopedBookmark.withSecurityScopedAccess(to: root) { _ in
                    try Self.coordinatedWrite(content, to: target)
                }
            }.value
            // Atomic saves give the file a new inode at the same path; refresh the row now (same id).
            if wasModified { await reconcile(folder, urls: [target]) }
            return BindSaveResult(relativePath: relPath, wasModified: wasModified, byteCount: wasModified ? content.count : 0)
        }
    }

    // MARK: - Rewrite

    /// Edits a closed text file in one step: `edits` sees its current text, and the file is written only if those
    /// edits exist and nothing touched the file since the read. A linked file holds one coordinated write throughout.
    func rewriteText(of item: BindStorageItem, edits: @escaping @Sendable (String) -> [QuickNote.TextEdit]) async throws -> TextRewrite {
        switch item.locationType {
        case .managed(let documentID, _):
            let ext = try await metadataStore.fetchDocument(id: documentID)?.payloadExtension ?? "binddoc"
            let spans = try await contentStorage.rewriteDocument(id: documentID, ext: ext) { data in
                Self.rewrite(data, edits: edits).map { (data: $0.data, result: $0.spans) }
            }
            guard let spans else { return .unchanged }
            let stamp = managedStamp(id: documentID, ext: ext)
            try await metadataStore.touchDocument(id: documentID, size: stamp.size, mtime: stamp.mtime)
            return .written(spans)

        case .linked(let rootFolderID, let relativePath):
            let (relPath, _) = await currentRelPath(of: item, fallback: relativePath)
            let folder = try await linkedFolder(rootFolderID, path: relPath)
            let root = try resolvedRoot(of: folder).url
            let target = try resolveLinkedURL(rootURL: root, relativePath: relPath)
            let result = try await Task.detached(priority: .userInitiated) {
                try BindSecurityScopedBookmark.withSecurityScopedAccess(to: root) { _ in try Self.coordinatedRewrite(target, edits: edits) }
            }.value
            if case .written = result { await reconcile(folder, urls: [target]) }
            return result
        }
    }

    nonisolated private static func rewrite(_ data: Data, edits: (String) -> [QuickNote.TextEdit]) -> (data: Data, spans: [RepairSpan])? {
        let decoded = TextFileCodec.decode(data)
        guard !TextFileCodec.looksBinary(data), !decoded.fidelity.replacedInvalidUTF8 else { return nil }
        let wanted = edits(decoded.text)
        guard !wanted.isEmpty else { return nil }
        let text = LinkRewriter.applied(wanted, to: decoded.text)
        return (TextFileCodec.encode(text, fidelity: decoded.fidelity).data, LinkRewriter.spans(of: wanted, in: decoded.text))
    }

    nonisolated private static func coordinatedRewrite(_ target: URL, edits: (String) -> [QuickNote.TextEdit]) throws -> TextRewrite {
        var coordinatorError: NSError?
        var result: Result<TextRewrite, Error>?
        NSFileCoordinator().coordinate(writingItemAt: target, options: [], error: &coordinatorError) { url in
            result = Result {
                let stamp = DiskStamp.of(url)
                guard let change = rewrite(try Data(contentsOf: url), edits: edits) else { return .unchanged }
                guard DiskStamp.of(url) == stamp else { return .changedOnDisk }
                try change.data.write(to: url, options: .atomic)
                return .written(change.spans)
            }
        }
        if let coordinatorError { throw BindStorageError.writeFailed(coordinatorError.localizedDescription) }
        guard let result else { throw BindStorageError.writeFailed(target.path) }
        return try result.get()
    }

    /// Size and mtime of a managed payload, read right after saving it. The index compares these with `index_state`.
    private func managedStamp(id: UUID, ext: String) -> (size: Int64?, mtime: Date?) {
        let values = try? contentStorage.documentURL(id: id, ext: ext).resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
        return (values?.fileSize.map(Int64.init), values?.contentModificationDate)
    }

    /// Every managed folder, for choosing where a note goes.
    func libraryFolders() async throws -> [BindFolderRecord] { try await metadataStore.fetchAllFolders() }

    // MARK: - Create Document

    /// `id` is chosen by the caller when something already goes by it, such as a quick note's draft.
    func createManagedDocument(id: UUID, name: String, kind: DocumentKind, initialContent: Data, folderID: UUID?) async throws -> BindStorageItem {
        let docRecord = BindDocumentRecord(
            id: id,
            name: name,
            documentKind: kind,
            folderID: folderID,
            fileExtension: kind.managedPayloadExtension
        )
        try await metadataStore.createDocument(docRecord)
        _ = try await contentStorage.saveDocument(content: initialContent, id: docRecord.id, ext: docRecord.payloadExtension)
        let stamp = managedStamp(id: docRecord.id, ext: docRecord.payloadExtension)
        try? await metadataStore.fillFileStamp(size: stamp.size, mtime: stamp.mtime, for: docRecord.id)

        return BindStorageItem(
            id: docRecord.id.uuidString,
            name: docRecord.name,
            kind: kind,
            locationType: .managed(documentID: docRecord.id, folderID: folderID),
            isDirectory: false,
            fileSize: Int64(initialContent.count),
            createdAt: docRecord.createdAt,
            updatedAt: docRecord.updatedAt,
            fileURL: contentStorage.documentURL(id: docRecord.id, ext: docRecord.payloadExtension),
            sourceID: docRecord.id
        )
    }

    public func createDocument(
        name: String,
        kind: DocumentKind,
        initialContent: Data,
        in location: ActiveStorageLocation
    ) async throws -> BindStorageItem {
        switch location {
        case .trash, .gallery:
            throw BindStorageError.invalidOperation("Cannot create a document in \(location.displayName).")

        case .rootLibrary, .managedFolder:
            let folderID = location.folderID
            guard !name.contains("/") && !name.contains("\\") && !name.contains("..") else {
                throw BindStorageError.invalidPath(name)
            }
            let sanitizedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !sanitizedName.isEmpty && sanitizedName != "." else {
                throw BindStorageError.invalidPath(name)
            }
            return try await createManagedDocument(id: UUID(), name: sanitizedName, kind: kind, initialContent: initialContent, folderID: folderID)

        case .linkedFolder(let folderRecord, let subpath):
            return try await createLinkedDocument(id: nil, name: name, kind: kind, initialContent: initialContent, in: folderRecord, subpath: subpath)
        }
    }

    /// A note that already has an identity, because it began as a draft. No `location` means Inbox.
    func createNote(id: UUID, name: String, content: Data, in location: ActiveStorageLocation?) async throws -> BindStorageItem {
        switch location {
        case .linkedFolder(let folder, let subpath):
            return try await createLinkedDocument(id: id, name: name, kind: .markdown, initialContent: content, in: folder, subpath: subpath)
        case .some(let location):
            return try await createManagedDocument(id: id, name: name, kind: .markdown, initialContent: content, folderID: location.folderID)
        case nil:
            return try await createManagedDocument(id: id, name: name, kind: .markdown, initialContent: content, folderID: BindFolderRecord.inboxID)
        }
    }

    private func createLinkedDocument(
        id: UUID?, name: String, kind: DocumentKind, initialContent: Data, in folderRecord: BindLinkedFolderRecord, subpath: String?
    ) async throws -> BindStorageItem {
        let (rootURL, destinationURL) = try BindSecurityScopedBookmark.withSecurityScopedBookmark(folderRecord.bookmarkData) { rootURL, _ in
            let targetDir: URL
            if let subpath, !subpath.isEmpty {
                targetDir = try self.resolveLinkedURL(rootURL: rootURL, relativePath: subpath)
            } else {
                targetDir = rootURL
            }

            let fm = FileManager.default
            if !fm.fileExists(atPath: targetDir.path) {
                try fm.createDirectory(at: targetDir, withIntermediateDirectories: true)
            }

            let ext = kind.defaultFileExtension
            guard !name.contains("/") && !name.contains("\\") && !name.contains("..") else {
                throw BindStorageError.invalidPath(name)
            }
            let sanitizedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !sanitizedName.isEmpty && sanitizedName != "." else {
                throw BindStorageError.invalidPath(name)
            }
            let baseName = sanitizedName.hasSuffix(".\(ext)") ? String(sanitizedName.dropLast(ext.count + 1)) : sanitizedName
            var filename = "\(baseName).\(ext)"
            var destinationURL = targetDir.appendingPathComponent(filename)

            // Deduplicate if name collisions occur
            var counter = 1
            while fm.fileExists(atPath: destinationURL.path) {
                filename = "\(baseName) \(counter).\(ext)"
                destinationURL = targetDir.appendingPathComponent(filename)
                counter += 1
            }

            var coordinatorError: NSError?
            var writeError: Error?
            let coordinator = NSFileCoordinator()
            coordinator.coordinate(writingItemAt: destinationURL, options: [.forReplacing], error: &coordinatorError) { url in
                do {
                    try initialContent.write(to: url, options: .atomic)
                } catch {
                    writeError = error
                }
            }

            if let coordinatorError {
                throw BindStorageError.writeFailed(coordinatorError.localizedDescription)
            }
            if let writeError {
                throw BindStorageError.writeFailed(writeError.localizedDescription)
            }
            return (rootURL, destinationURL)
        }

        await reconcile(folderRecord, urls: [destinationURL], newID: id)
        let relPath = computeRelativePath(childURL: destinationURL, relativeTo: rootURL)
        let fallback = BindStorageItem(
            id: "pending", name: destinationURL.deletingPathExtension().lastPathComponent, kind: kind,
            locationType: .linked(rootFolderID: folderRecord.id, relativePath: relPath),
            fileSize: Int64(initialContent.count), fileURL: destinationURL)
        return await sourceItem(folder: folderRecord, rootURL: rootURL, relPath: relPath, fallback: fallback)
    }

    // MARK: - Create Subfolder

    public func createSubfolder(
        name: String,
        in location: ActiveStorageLocation
    ) async throws -> ActiveStorageLocation {
        guard !name.contains("/") && !name.contains("\\") && !name.contains("..") else {
            throw BindStorageError.invalidPath(name)
        }
        let sanitizedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !sanitizedName.isEmpty && sanitizedName != "." else {
            throw BindStorageError.invalidPath(name)
        }

        switch location {
        case .rootLibrary:
            let folder = BindFolderRecord(name: sanitizedName, parentFolderID: nil)
            let created = try await metadataStore.createFolder(folder)
            return .managedFolder(created)

        case .managedFolder(let record):
            let child = BindFolderRecord(name: sanitizedName, parentFolderID: record.id)
            let created = try await metadataStore.createFolder(child)
            return .managedFolder(created)

        case .trash, .gallery:
            throw BindStorageError.invalidOperation("Cannot create a subfolder in \(location.displayName).")

        case .linkedFolder(let folderRecord, let subpath):
            let (targetDir, newSubpath) = try BindSecurityScopedBookmark.withSecurityScopedBookmark(folderRecord.bookmarkData) { rootURL, _ in
                let parentDir: URL
                if let subpath, !subpath.isEmpty {
                    parentDir = try self.resolveLinkedURL(rootURL: rootURL, relativePath: subpath)
                } else {
                    parentDir = rootURL
                }

                let targetDir = parentDir.appendingPathComponent(sanitizedName, isDirectory: true)
                try FileManager.default.createDirectory(at: targetDir, withIntermediateDirectories: true)

                let newSubpath: String
                if let subpath, !subpath.isEmpty {
                    newSubpath = "\(subpath)/\(sanitizedName)"
                } else {
                    newSubpath = sanitizedName
                }
                return (targetDir, newSubpath)
            }
            await reconcile(folderRecord, urls: [targetDir])
            return .linkedFolder(folder: folderRecord, subpath: newSubpath)
        }
    }

    // MARK: - Attachments

    /// Where a pasted image goes: an `attachments` folder beside the note, in managed and linked storage alike, so
    /// images never sit among the notes in Inbox. `note` is a saved note's id. A draft has no file yet, so it
    /// uses the place it will go: `draftLocation`, or Inbox. The folder is found, or made if managed; a linked
    /// one is made by the import itself.
    func attachmentsLocation(besides note: UUID?, draftLocation: ActiveStorageLocation?) async throws -> ActiveStorageLocation {
        let parent: ActiveStorageLocation
        if let note, let item = await item(forSourceID: note) {
            switch item.locationType {
            case .managed(_, let folderID):
                if let folderID, let folder = try await metadataStore.fetchFolder(id: folderID) { parent = .managedFolder(folder) }
                else { parent = .rootLibrary }
            case .linked(let rootFolderID, let relativePath):
                let folder = try await linkedFolder(rootFolderID, path: relativePath)
                let dir = (relativePath as NSString).deletingLastPathComponent
                parent = .linkedFolder(folder: folder, subpath: dir.isEmpty ? nil : dir)
            }
        } else if let draftLocation, draftLocation.holdsFiles {
            parent = draftLocation
        } else if let inbox = try await metadataStore.fetchFolder(id: BindFolderRecord.inboxID) {
            parent = .managedFolder(inbox)
        } else {
            parent = .rootLibrary
        }

        switch parent {
        case .linkedFolder(let folder, let subpath):
            return .linkedFolder(folder: folder, subpath: [subpath, Self.attachmentsName].compactMap { $0 }.joined(separator: "/"))
        default:
            // The actor lets other calls run at each await, so two quick pastes could both find no folder and both
            // make one. The second waits on the first's task instead.
            let key = parent.folderID?.uuidString ?? "root"
            if let pending = attachmentFolderTasks[key] { return try await pending.value }
            let task = Task { () -> ActiveStorageLocation in
                let children = try await metadataStore.fetchFolders(parentFolderID: parent.folderID)
                if let existing = children.first(where: { $0.name.caseInsensitiveCompare(Self.attachmentsName) == .orderedSame }) {
                    return .managedFolder(existing)
                }
                return try await createSubfolder(name: Self.attachmentsName, in: parent)
            }
            attachmentFolderTasks[key] = task
            defer { attachmentFolderTasks[key] = nil }
            return try await task.value
        }
    }

    private var attachmentFolderTasks: [String: Task<ActiveStorageLocation, Error>] = [:]

    nonisolated static let attachmentsName = "attachments"

    // MARK: - Rename Item

    public func renameItem(_ item: BindStorageItem, to newName: String) async throws -> BindStorageItem {
        guard !newName.contains("/") && !newName.contains("\\") && !newName.contains("..") else {
            throw BindStorageError.invalidPath(newName)
        }
        let sanitizedName = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !sanitizedName.isEmpty && sanitizedName != "." else {
            throw BindStorageError.invalidPath(newName)
        }

        switch item.locationType {
        case .managed(let id, _):
            if item.isDirectory {
                if var folder = try await metadataStore.fetchFolder(id: id) {
                    folder.name = sanitizedName
                    folder.updatedAt = Date()
                    try await metadataStore.updateFolder(folder)
                    return BindStorageItem(
                        id: item.id,
                        name: sanitizedName,
                        kind: item.kind,
                        locationType: item.locationType,
                        isDirectory: true,
                        fileSize: 0,
                        createdAt: item.createdAt,
                        updatedAt: folder.updatedAt,
                        fileURL: nil
                    )
                }
            } else {
                if var doc = try await metadataStore.fetchDocument(id: id) {
                    doc.name = sanitizedName
                    doc.updatedAt = Date()
                    try await metadataStore.updateDocument(doc)
                    return BindStorageItem(
                        id: item.id,
                        name: sanitizedName,
                        kind: item.kind,
                        locationType: item.locationType,
                        isDirectory: false,
                        fileSize: item.fileSize,
                        createdAt: item.createdAt,
                        updatedAt: doc.updatedAt,
                        fileURL: item.fileURL,
                        sourceID: item.sourceID
                    )
                }
            }
            throw BindStorageError.fileNotFound(item.id)

        case .linked(let rootFolderID, let relativePath):
            let (relPath, _) = await currentRelPath(of: item, fallback: relativePath)
            let folder = try await linkedFolder(rootFolderID, path: relPath)

            let (rootURL, sourceURL, destURL) = try BindSecurityScopedBookmark.withSecurityScopedBookmark(folder.bookmarkData) { rootURL, _ in
                let sourceURL = try self.resolveLinkedURL(rootURL: rootURL, relativePath: relPath)
                let parentDir = sourceURL.deletingLastPathComponent()

                // Only append extension for regular files; folders must not have artificial extensions
                let ext = item.isDirectory ? "" : sourceURL.pathExtension
                let finalName: String
                if !ext.isEmpty && !sanitizedName.hasSuffix(".\(ext)") {
                    finalName = "\(sanitizedName).\(ext)"
                } else {
                    finalName = sanitizedName
                }
                let destURL = parentDir.appendingPathComponent(finalName)
                guard destURL != sourceURL else { return (rootURL, sourceURL, sourceURL) }

                var coordinatorError: NSError?
                var moveError: Error?
                let coordinator = NSFileCoordinator()
                coordinator.coordinate(writingItemAt: sourceURL, options: .forMoving, writingItemAt: destURL, options: .forReplacing, error: &coordinatorError) { src, dst in
                    do {
                        try FileManager.default.moveItem(at: src, to: dst)
                    } catch {
                        moveError = error
                    }
                }

                if let coordinatorError {
                    throw BindStorageError.writeFailed(coordinatorError.localizedDescription)
                }
                if let moveError {
                    throw BindStorageError.writeFailed(moveError.localizedDescription)
                }
                return (rootURL, sourceURL, destURL)
            }
            guard destURL != sourceURL else { return item }

            // Same inode, new path: the reconciler pairs old and new by file_id and keeps the source id.
            await reconcile(folder, urls: [sourceURL, destURL])
            let newRelPath = computeRelativePath(childURL: destURL, relativeTo: rootURL)
            let fallback = BindStorageItem(
                id: item.id, name: destURL.deletingPathExtension().lastPathComponent, kind: item.kind,
                locationType: .linked(rootFolderID: folder.id, relativePath: newRelPath),
                isDirectory: item.isDirectory, fileSize: item.fileSize, createdAt: item.createdAt,
                updatedAt: Date(), fileURL: destURL, sourceID: item.sourceID)
            return await sourceItem(folder: folder, rootURL: rootURL, relPath: newRelPath, fallback: fallback)
        }
    }

    // MARK: - Delete Item

    public func deleteItem(_ item: BindStorageItem) async throws {
        try await deleteItem(item, permanently: false)
    }

    public func deleteItem(_ item: BindStorageItem, permanently: Bool) async throws {
        switch item.locationType {
        case .managed(let id, _):
            if item.isDirectory {
                try await metadataStore.deleteFolder(id: id, deleteContents: true)
            } else {
                let existingDoc = try await metadataStore.fetchDocument(id: id)
                if permanently || existingDoc?.inTrash == true {
                    try await metadataStore.deleteDocument(id: id)
                    try await contentStorage.deleteDocument(id: id, ext: existingDoc?.payloadExtension ?? "binddoc")
                } else {
                    try await metadataStore.setTrashStatus(for: id, inTrash: true)
                }
            }

        case .linked(let rootFolderID, let relativePath):
            let (relPath, _) = await currentRelPath(of: item, fallback: relativePath)
            let folder = try await linkedFolder(rootFolderID, path: relPath)

            let targetURL = try BindSecurityScopedBookmark.withSecurityScopedBookmark(folder.bookmarkData) { rootURL, _ in
                let targetURL = try self.resolveLinkedURL(rootURL: rootURL, relativePath: relPath)
                let fm = FileManager.default
                guard fm.fileExists(atPath: targetURL.path) else { return targetURL }

                var coordinatorError: NSError?
                var deleteError: Error?
                let coordinator = NSFileCoordinator()
                coordinator.coordinate(writingItemAt: targetURL, options: .forDeleting, error: &coordinatorError) { url in
                    do {
                        guard fm.fileExists(atPath: url.path) else { return }
                        // Linked items are the user's own files: a non-permanent delete
                        // must be recoverable from the system Trash, never a hard delete.
                        if permanently {
                            try fm.removeItem(at: url)
                        } else {
                            try fm.trashItem(at: url, resultingItemURL: nil)
                        }
                    } catch {
                        deleteError = error
                    }
                }

                if let coordinatorError {
                    throw BindStorageError.deleteFailed(coordinatorError.localizedDescription)
                }
                if let deleteError {
                    throw BindStorageError.deleteFailed(deleteError.localizedDescription)
                }
                return targetURL
            }
            // The row becomes `missing` (never deleted). A directory takes its descendants with it.
            if item.isDirectory {
                _ = try? await reconciler.fullReconcile(folder: folder)
            } else {
                await reconcile(folder, urls: [targetURL])
            }
        }
    }

    // MARK: - Move Item

    public func moveItem(_ item: BindStorageItem, to destination: ActiveStorageLocation) async throws -> BindStorageItem {
        if case .gallery = destination { throw BindStorageError.invalidOperation("Cannot move into Gallery.") }
        // Moving to trash deletes the item
        if case .trash = destination {
            try await deleteItem(item, permanently: false)
            return item
        }

        switch (item.locationType, destination) {
        case (.managed(let docID, _), .managedFolder(let targetFolder)):
            if item.isDirectory {
                // Prevent cycle: cannot move folder into itself or any descendant subfolder
                if docID == targetFolder.id {
                    throw BindStorageError.invalidOperation("Cannot move a folder into itself.")
                }
                var currentParentID = targetFolder.parentFolderID
                while let pid = currentParentID {
                    if pid == docID {
                        throw BindStorageError.invalidOperation("Cannot move a folder into one of its subfolders.")
                    }
                    currentParentID = try await metadataStore.fetchFolder(id: pid)?.parentFolderID
                }

                if var folder = try await metadataStore.fetchFolder(id: docID) {
                    folder.parentFolderID = targetFolder.id
                    folder.updatedAt = Date()
                    try await metadataStore.updateFolder(folder)
                }
            } else {
                if var doc = try await metadataStore.fetchDocument(id: docID) {
                    doc.folderID = targetFolder.id
                    doc.inTrash = false
                    doc.updatedAt = Date()
                    try await metadataStore.updateDocument(doc)
                }
            }
            return BindStorageItem(
                id: item.id,
                name: item.name,
                kind: item.kind,
                locationType: .managed(documentID: docID, folderID: targetFolder.id),
                isDirectory: item.isDirectory,
                fileSize: item.fileSize,
                createdAt: item.createdAt,
                updatedAt: Date(),
                fileURL: item.fileURL,
                sourceID: item.sourceID
            )

        case (.managed(let docID, _), .rootLibrary):
            if item.isDirectory {
                if var folder = try await metadataStore.fetchFolder(id: docID) {
                    folder.parentFolderID = nil
                    folder.updatedAt = Date()
                    try await metadataStore.updateFolder(folder)
                }
            } else {
                if var doc = try await metadataStore.fetchDocument(id: docID) {
                    doc.folderID = nil
                    doc.inTrash = false
                    doc.updatedAt = Date()
                    try await metadataStore.updateDocument(doc)
                }
            }
            return BindStorageItem(
                id: item.id,
                name: item.name,
                kind: item.kind,
                locationType: .managed(documentID: docID, folderID: nil),
                isDirectory: item.isDirectory,
                fileSize: item.fileSize,
                createdAt: item.createdAt,
                updatedAt: Date(),
                fileURL: item.fileURL,
                sourceID: item.sourceID
            )

        case (.linked(let rootFolderID, let relativePath), .linkedFolder(let folderRecord, let subpath)) where rootFolderID == folderRecord.id:
            // Moving within the same linked folder root
            let (relPath, _) = await currentRelPath(of: item, fallback: relativePath)
            let (rootURL, sourceURL, destURL) = try BindSecurityScopedBookmark.withSecurityScopedBookmark(folderRecord.bookmarkData) { rootURL, _ in
                let sourceURL = try self.resolveLinkedURL(rootURL: rootURL, relativePath: relPath)
                let targetDir: URL
                if let subpath, !subpath.isEmpty {
                    targetDir = try self.resolveLinkedURL(rootURL: rootURL, relativePath: subpath)
                } else {
                    targetDir = rootURL
                }

                // If moving a directory, prevent moving into itself or its own subdirectory
                if item.isDirectory {
                    let sourcePath = sourceURL.standardizedFileURL.path
                    let targetPath = targetDir.standardizedFileURL.path
                    if targetPath == sourcePath || targetPath.hasPrefix(sourcePath + "/") {
                        throw BindStorageError.invalidOperation("Cannot move a folder into itself or one of its subfolders.")
                    }
                }

                let destURL = targetDir.appendingPathComponent(sourceURL.lastPathComponent)
                guard destURL != sourceURL else { return (rootURL, sourceURL, sourceURL) }

                var coordinatorError: NSError?
                var moveError: Error?
                let coordinator = NSFileCoordinator()
                coordinator.coordinate(writingItemAt: sourceURL, options: .forMoving, writingItemAt: destURL, options: .forReplacing, error: &coordinatorError) { src, dst in
                    do {
                        try FileManager.default.moveItem(at: src, to: dst)
                    } catch {
                        moveError = error
                    }
                }

                if let coordinatorError {
                    throw BindStorageError.writeFailed(coordinatorError.localizedDescription)
                }
                if let moveError {
                    throw BindStorageError.writeFailed(moveError.localizedDescription)
                }
                return (rootURL, sourceURL, destURL)
            }
            guard destURL != sourceURL else { return item }

            await reconcile(folderRecord, urls: [sourceURL, destURL])
            let newRelPath = computeRelativePath(childURL: destURL, relativeTo: rootURL)
            let fallback = BindStorageItem(
                id: item.id, name: destURL.deletingPathExtension().lastPathComponent, kind: item.kind,
                locationType: .linked(rootFolderID: folderRecord.id, relativePath: newRelPath),
                isDirectory: item.isDirectory, fileSize: item.fileSize, createdAt: item.createdAt,
                updatedAt: Date(), fileURL: destURL, sourceID: item.sourceID)
            return await sourceItem(folder: folderRecord, rootURL: rootURL, relPath: newRelPath, fallback: fallback)

        default:
            throw BindStorageError.invalidOperation("Cross-storage move between managed and linked folders is not supported directly.")
        }
    }

    // MARK: - Import

    /// Copies files into `location`; originals are never moved or deleted. Directories are skipped
    /// (the UI offers to link them instead).
    public func importFiles(_ urls: [URL], into location: ActiveStorageLocation) async throws -> [BindStorageItem] {
        let files = urls.filter { (try? $0.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory != true }
        var imported: [BindStorageItem] = []

        switch location {
        case .trash, .gallery:
            throw BindStorageError.invalidOperation("Cannot import into \(location.displayName).")

        case .rootLibrary, .managedFolder:
            for url in files {
                let kind = DocumentKind.infer(from: url)
                let sourceExt = url.pathExtension.lowercased()
                let keepsExtension = (kind == .code || kind == .image) && !sourceExt.isEmpty
                let ext = keepsExtension ? sourceExt : kind.managedPayloadExtension
                let data = try Self.coordinatedRead(url)
                let record = BindDocumentRecord(
                    name: url.deletingPathExtension().lastPathComponent, documentKind: kind,
                    folderID: location.folderID, fileExtension: ext)
                _ = try await contentStorage.saveDocument(content: data, id: record.id, ext: ext)
                let stored = try await metadataStore.createDocument(record)
                let stamp = managedStamp(id: stored.id, ext: ext)
                try? await metadataStore.fillFileStamp(size: stamp.size, mtime: stamp.mtime, for: stored.id)
                imported.append(BindStorageItem(
                    id: stored.id.uuidString, name: stored.name, kind: kind,
                    locationType: .managed(documentID: stored.id, folderID: stored.folderID),
                    fileSize: Int64(data.count), createdAt: stored.createdAt, updatedAt: stored.updatedAt,
                    fileURL: contentStorage.documentURL(id: stored.id, ext: ext), sourceID: stored.id))
            }

        case .linkedFolder(let folder, let subpath):
            let (rootURL, copies) = try BindSecurityScopedBookmark.withSecurityScopedBookmark(folder.bookmarkData) { rootURL, _ in
                let dir = (subpath?.isEmpty == false) ? try self.resolveLinkedURL(rootURL: rootURL, relativePath: subpath ?? "") : rootURL
                // An import or paste is the user's own act, so it may create the folder it lands in (attachments).
                try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                var copies: [URL] = []
                for url in files {
                    let dest = Self.uniqueURL(in: dir, name: url.deletingPathExtension().lastPathComponent, ext: url.pathExtension)
                    try Self.coordinatedCopy(from: url, to: dest)
                    copies.append(dest)
                }
                return (rootURL, copies)
            }
            await reconcile(folder, urls: copies)
            for dest in copies {
                let rel = computeRelativePath(childURL: dest, relativeTo: rootURL)
                let fallback = BindStorageItem(
                    id: "pending", name: dest.deletingPathExtension().lastPathComponent, kind: .infer(from: dest),
                    locationType: .linked(rootFolderID: folder.id, relativePath: rel), fileURL: dest)
                imported.append(await sourceItem(folder: folder, rootURL: rootURL, relPath: rel, fallback: fallback))
            }
        }
        return imported
    }

    /// "Name.ext", then "Name 2.ext", "Name 3.ext", ...
    nonisolated private static func uniqueURL(in dir: URL, name: String, ext: String) -> URL {
        let fm = FileManager.default
        func candidate(_ n: String) -> URL { ext.isEmpty ? dir.appendingPathComponent(n) : dir.appendingPathComponent(n).appendingPathExtension(ext) }
        var url = candidate(name)
        var counter = 2
        while fm.fileExists(atPath: url.path) {
            url = candidate("\(name) \(counter)")
            counter += 1
        }
        return url
    }

    nonisolated private static func coordinatedRead(_ url: URL) throws -> Data {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        var coordinatorError: NSError?
        var result: Result<Data, Error>?
        NSFileCoordinator().coordinate(readingItemAt: url, options: [], error: &coordinatorError) { readURL in
            result = Result { try Data(contentsOf: readURL) }
        }
        if let coordinatorError { throw BindStorageError.readFailed(coordinatorError.localizedDescription) }
        guard let result else { throw BindStorageError.readFailed(url.path) }
        return try result.mapError { BindStorageError.readFailed($0.localizedDescription) }.get()
    }

    /// Writes `content` unless the file already holds it; returns whether it wrote. Only a same-size file is
    /// read back, so an autosave doesn't load the old file to learn it changed.
    nonisolated private static func coordinatedWrite(_ content: Data, to target: URL) throws -> Bool {
        let fm = FileManager.default
        if let size = (try? fm.attributesOfItem(atPath: target.path))?[.size] as? Int, size == content.count,
           let existing = try? Data(contentsOf: target), existing == content { return false }
        let parent = target.deletingLastPathComponent()
        if !fm.fileExists(atPath: parent.path) {
            try fm.createDirectory(at: parent, withIntermediateDirectories: true)
        }
        var coordinatorError: NSError?
        var writeError: Error?
        NSFileCoordinator().coordinate(writingItemAt: target, options: [.forReplacing], error: &coordinatorError) { url in
            do { try content.write(to: url, options: .atomic) } catch { writeError = error }
        }
        if let coordinatorError { throw BindStorageError.writeFailed(coordinatorError.localizedDescription) }
        if let writeError { throw BindStorageError.writeFailed(writeError.localizedDescription) }
        return true
    }

    nonisolated private static func coordinatedCopy(from src: URL, to dest: URL) throws {
        let scoped = src.startAccessingSecurityScopedResource()
        defer { if scoped { src.stopAccessingSecurityScopedResource() } }
        var coordinatorError: NSError?
        var failure: Error?
        NSFileCoordinator().coordinate(readingItemAt: src, options: [], writingItemAt: dest, options: [], error: &coordinatorError) { r, w in
            do { try FileManager.default.copyItem(at: r, to: w) } catch { failure = error }
        }
        if let coordinatorError { throw BindStorageError.writeFailed(coordinatorError.localizedDescription) }
        if let failure { throw BindStorageError.writeFailed(failure.localizedDescription) }
    }

    // MARK: - Linked Folder Refresh

    /// Re-resolves a linked folder's security-scoped bookmark, updating stored location and bookmark data if moved or stale.
    public func refreshLinkedFolderLocation(id: UUID) async throws -> BindLinkedFolderRecord? {
        try await metadataStore.refreshLinkedFolderLocation(id: id)
    }
}
