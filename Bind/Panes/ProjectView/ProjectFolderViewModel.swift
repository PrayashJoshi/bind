//
//  ProjectFolderViewModel.swift
//  Bind
//
//  Observable view model powering ProjectFolderHomeView.
//  Separates storage queries, sort states, and mutations from SwiftUI view hierarchy.
//

import Foundation
import Observation

/// Gallery's filter chips: all images, those a note embeds, and those no note does.
public enum GalleryFilter: String, CaseIterable, Identifiable, Sendable {
    case all = "All", inNotes = "In notes", loose = "Loose"
    public var id: String { rawValue }
}

@Observable @MainActor
public final class ProjectFolderViewModel {
    public var location: ActiveStorageLocation {
        didSet {
            // Gallery opens newest first.
            if location == .gallery, oldValue != .gallery { sortField = .dateCreated; sortAscending = false }
        }
    }

    public var galleryFilter: GalleryFilter = .all
    /// How many notes embed each target, by `LinkKey`. Only loaded for Gallery.
    public var embedCounts: [String: Int] = [:]

    public var items: [BindStorageItem] = []
    public var folderCounts: [String: Int] = [:]
    public var allFolders: [BindFolderRecord] = []
    public var isLoading: Bool = false
    public var errorMessage: String? = nil

    public var sortField: ProjectSortField = .dateModified
    public var sortAscending: Bool = false
    public var selectedDocID: String? = nil

    public let storageProvider: BindFileProviderProtocol
    public let metadataStore: BindMetadataStore

    public init(
        location: ActiveStorageLocation,
        storageProvider: BindFileProviderProtocol? = nil,
        metadataStore: BindMetadataStore? = nil
    ) {
        self.location = location
        if location == .gallery { sortField = .dateCreated }
        self.storageProvider = storageProvider ?? BindStorageProvider.shared
        self.metadataStore = metadataStore ?? BindMetadataStore.shared
    }

    public var subfolders: [BindStorageItem] {
        items.filter(\.isDirectory)
    }

    public var documents: [BindStorageItem] {
        items.filter { !$0.isDirectory }
    }

    /// How many notes embed this image. Either spelling can be typed (`![[Name]]` or `![[Name.png]]`), so both count.
    public func usedIn(_ item: BindStorageItem) -> Int {
        Self.embedKeys(for: item).reduce(0) { $0 + (embedCounts[$1] ?? 0) }
    }

    static func embedKeys(for item: BindStorageItem) -> [String] {
        let ext = item.fileURL?.pathExtension ?? ""
        return ext.isEmpty ? [LinkKey.make(item.name)] : [LinkKey.make(item.name), LinkKey.make("\(item.name).\(ext)")]
    }

    func galleryCount(_ filter: GalleryFilter) -> Int { documents.filter { passes($0, filter) }.count }

    private func passes(_ item: BindStorageItem, _ filter: GalleryFilter) -> Bool {
        switch filter {
        case .all: return true
        case .inNotes: return usedIn(item) > 0
        case .loose: return usedIn(item) == 0
        }
    }

    public var sortedDocuments: [BindStorageItem] {
        documents.filter { location != .gallery || passes($0, galleryFilter) }.sorted { a, b in
            let areInOrder: Bool
            switch sortField {
            case .dateModified:
                if a.updatedAt != b.updatedAt {
                    areInOrder = sortAscending ? (a.updatedAt < b.updatedAt) : (a.updatedAt > b.updatedAt)
                } else {
                    areInOrder = a.name.localizedStandardCompare(b.name) == .orderedAscending
                }
            case .dateCreated:
                if a.createdAt != b.createdAt {
                    areInOrder = sortAscending ? (a.createdAt < b.createdAt) : (a.createdAt > b.createdAt)
                } else {
                    areInOrder = a.name.localizedStandardCompare(b.name) == .orderedAscending
                }
            case .name:
                let comp = a.name.localizedStandardCompare(b.name)
                if comp != .orderedSame {
                    areInOrder = sortAscending ? (comp == .orderedAscending) : (comp == .orderedDescending)
                } else {
                    areInOrder = a.id < b.id
                }
            case .kind:
                if a.kind.rawValue != b.kind.rawValue {
                    areInOrder = sortAscending ? (a.kind.rawValue < b.kind.rawValue) : (a.kind.rawValue > b.kind.rawValue)
                } else {
                    let comp = a.name.localizedStandardCompare(b.name)
                    if comp != .orderedSame {
                        areInOrder = comp == .orderedAscending
                    } else {
                        areInOrder = a.id < b.id
                    }
                }
            }
            return areInOrder
        }
    }

    public var breadcrumbs: [ProjectBreadcrumb] {
        ProjectBreadcrumbResolver.resolveBreadcrumbs(for: location, allFolders: allFolders)
    }

    public var parentLocation: ActiveStorageLocation? {
        ProjectBreadcrumbResolver.resolveParentLocation(for: location, allFolders: allFolders)
    }

    /// Reloads when what's in the folder changes, and when a file's contents do, since its date and cover show here.
    public func observeLibraryChanges() async {
        // Subscribe before loading so a reconcile that finishes in between is not missed.
        let changes = metadataStore.libraryChanges().merged(with: LibraryEventHub.shared.contentChanges())
        await loadData()
        for await _ in changes {
            await loadData()
        }
    }

    /// Shallow check of the opened linked directory to catch events the watcher missed.
    public func selfHeal() async {
        guard location.isLinked else { return }
        await storageProvider.verifyDirectory(in: location)
    }

    public func loadData() async {
        isLoading = true
        defer { isLoading = false }
        do {
            async let fetchedItemsTask = storageProvider.listItems(in: location)
            async let fetchedFoldersTask = metadataStore.fetchAllFolders()
            let (fetchedItems, fetchedFolders) = (try await fetchedItemsTask, (try? await fetchedFoldersTask) ?? [])
            guard !Task.isCancelled else { return }
            if location == .gallery {
                embedCounts = (try? await IndexingService.shared.searchService().embedCounts()) ?? [:]
            }
            self.items = fetchedItems
            self.allFolders = fetchedFolders
            await updateFolderCounts(for: fetchedItems.filter(\.isDirectory))
        } catch {
            guard !Task.isCancelled else { return }
            self.errorMessage = error.localizedDescription
        }
    }

    public func updateFolderCounts(for folderItems: [BindStorageItem]) async {
        let store = self.metadataStore
        let counts = await withTaskGroup(of: (String, Int)?.self) { group in
            for folder in folderItems {
                group.addTask {
                    if case .managed(let folderID, _) = folder.locationType {
                        let docs = (try? await store.fetchDocuments(in: folderID, includeTrash: false)) ?? []
                        let subdirs = (try? await store.fetchFolders(parentFolderID: folderID)) ?? []
                        return (folder.id, docs.count + subdirs.count)
                    } else if case .linked(let rootFolderID, let relPath) = folder.locationType {
                        let children = (try? await store.fetchSources(linkedFolderID: rootFolderID, parentRelPath: relPath)) ?? []
                        return (folder.id, children.count)
                    }
                    return nil
                }
            }

            var result: [String: Int] = [:]
            for await item in group {
                if let (id, count) = item {
                    result[id] = count
                }
            }
            return result
        }
        guard !Task.isCancelled else { return }
        self.folderCounts = counts
    }

    public func drillDown(into folder: BindStorageItem, layout: LayoutState) {
        switch folder.locationType {
        case .managed(let folderID, _):
            if let record = allFolders.first(where: { $0.id == folderID }) {
                layout.selectedStorageLocation = .managedFolder(record)
            } else {
                Task {
                    if let record = try? await metadataStore.fetchFolder(id: folderID) {
                        layout.selectedStorageLocation = .managedFolder(record)
                    }
                }
            }
        case .linked(let rootFolderID, let relPath):
            if case .linkedFolder(let currentFolder, _) = location, currentFolder.id == rootFolderID {
                layout.selectedStorageLocation = .linkedFolder(folder: currentFolder, subpath: relPath)
            } else {
                Task {
                    if let folderRecord = try? await metadataStore.fetchLinkedFolder(id: rootFolderID) {
                        layout.selectedStorageLocation = .linkedFolder(folder: folderRecord, subpath: relPath)
                    }
                }
            }
        }
    }

    public func openDocument(_ doc: BindStorageItem, layout: LayoutState) async {
        // Bytes are loaded (and `markOpened` recorded) by the session store, off the main actor.
        layout.openTab(
            id: doc.resolvedSourceID,
            title: doc.name,
            kind: doc.kind,
            fileURL: doc.fileURL
        )
    }

    public func createNewNote(kind: DocumentKind, layout: LayoutState) async {
        let baseName: String
        switch kind {
        case .markdown: baseName = "Untitled Note"
        case .plainText: baseName = "Untitled Text"
        case .excalidraw: baseName = "Untitled Canvas"
        case .html: baseName = "Untitled HTML"
        default: baseName = "Untitled Document"
        }

        var finalName = baseName
        var counter = 2
        while items.contains(where: { $0.name.lowercased() == finalName.lowercased() }) {
            finalName = "\(baseName) \(counter)"
            counter += 1
        }

        let initialData: Data
        if kind == .markdown {
            initialData = "# \(finalName)\n\n".data(using: .utf8) ?? Data()
        } else if kind == .html {
            initialData = "<!DOCTYPE html>\n<html>\n<head><title>\(finalName)</title></head>\n<body>\n<h1>\(finalName)</h1>\n</body>\n</html>".data(using: .utf8) ?? Data()
        } else {
            initialData = Data()
        }

        do {
            let created = try await storageProvider.createDocument(
                name: finalName,
                kind: kind,
                initialContent: initialData,
                in: location
            )
            await loadData()
            await openDocument(created, layout: layout)
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    @discardableResult
    public func createFolder(name: String) async -> ActiveStorageLocation? {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        do {
            let created = try await storageProvider.createSubfolder(name: trimmed, in: location)
            await loadData()
            return created
        } catch {
            errorMessage = error.localizedDescription
            return nil
        }
    }

    /// Names of the notes that embed this image, for the warning before it is deleted. Empty when none do.
    public func embeddingNoteNames(of doc: BindStorageItem) async -> [String] {
        let ids = (try? await IndexingService.shared.searchService().embeddingNotes(of: Self.embedKeys(for: doc))) ?? []
        return ids.compactMap { SourceNameIndex.shared.source(id: $0)?.name }.sorted()
    }

    /// What dropping this image on a note writes: `![[Name.png]]`, with folders added if another file shares the name.
    public func embedText(for doc: BindStorageItem) -> String {
        if let id = doc.sourceID, let source = SourceNameIndex.shared.source(id: id) {
            return "![[\(SourceNameIndex.shared.linkTarget(for: source))]]"
        }
        return "![[\(doc.name).\(doc.fileURL?.pathExtension ?? "")]]"
    }

    public func deleteDocument(_ doc: BindStorageItem) async {
        do {
            try await storageProvider.deleteItem(doc)
            await loadData()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    public func restoreDocument(_ doc: BindStorageItem) async {
        guard case .managed(let docID, _) = doc.locationType else { return }
        do {
            try await metadataStore.setTrashStatus(for: docID, inTrash: false)
            await loadData()
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}
