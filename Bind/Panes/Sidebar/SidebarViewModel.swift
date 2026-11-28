//
//  SidebarViewModel.swift
//  Bind
//
//  State and navigation view model for the Bind Workspace sidebar outline tree.
//

import Foundation
import Observation
import SwiftUI

@Observable @MainActor
public final class SidebarViewModel {

    // MARK: - Dependencies

    public let metadataStore: BindMetadataStore
    public let storageProvider: BindStorageProvider

    // MARK: - State

    public var mode: SidebarMode = .library { didSet { visibleCache = nil } }
    public var filterText: String = "" { didSet { visibleCache = nil } }
    public var selectedNodeID: String? = "root-library"
    public var expandedFolderIDs: Set<String> = ["root-library", SidebarTreeNode.linkedGroupID] { didSet { visibleCache = nil } }

    public var managedFolders: [BindFolderRecord] = [] { didSet { dropTree() } }
    public var managedDocuments: [BindDocumentRecord] = [] { didSet { dropTree() } }
    public var linkedFolders: [BindLinkedFolderRecord] = [] { didSet { dropTree() } }
    public var trashedDocuments: [BindDocumentRecord] = [] { didSet { visibleCache = nil } }
    public var linkedItemsMap: [UUID: [BindStorageItem]] = [:] { didSet { dropTree() } }
    /// Children of expanded nested linked directories, keyed by the directory's node id. Loaded lazily.
    public var linkedSubItems: [String: [BindStorageItem]] = [:] { didSet { dropTree() } }
    /// Most recently opened files (managed and linked), newest first.
    public var recentItems: [BindStorageItem] = [] { didSet { visibleCache = nil } }

    /// Every node, built once per library change, so an arrow press costs a lookup and not a rebuild.
    private struct NodeTree {
        let all: [SidebarTreeNode]
        let byID: [String: SidebarTreeNode]
        let children: [String?: [SidebarTreeNode]]
    }
    private struct VisibleList {
        let nodes: [SidebarTreeNode]
        let index: [String: Int]
    }
    @ObservationIgnored private var treeCache: NodeTree?
    @ObservationIgnored private var visibleCache: VisibleList?

    private func dropTree() {
        treeCache = nil
        visibleCache = nil
    }

    private var tree: NodeTree {
        _ = (managedFolders, managedDocuments, linkedFolders, linkedItemsMap, linkedSubItems)     // a view reading through the cache still has to observe these
        if let treeCache { return treeCache }
        let all = buildAllNodes()
        let built = NodeTree(all: all, byID: Dictionary(all.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first }),
                             children: Dictionary(grouping: all, by: \.parentID))
        treeCache = built
        return built
    }

    private var visibleList: VisibleList {
        _ = (mode, filterText, expandedFolderIDs, recentItems, trashedDocuments, tree.all.count)
        if let visibleCache { return visibleCache }
        let nodes = computeVisibleNodes()
        let built = VisibleList(nodes: nodes, index: Dictionary(nodes.enumerated().map { ($1.id, $0) }, uniquingKeysWith: { first, _ in first }))
        visibleCache = built
        return built
    }

    /// Set by the app so link/unlink starts and stops watching; nil in tests.
    public var libraryWatcher: LibraryWatcher?
    /// Set by the tree view, so a library change reaches the file on the Library page.
    var browser: LibraryBrowser?

    public var isLoading: Bool = false
    public var errorMessage: String? = nil

    // Inline / dialog renaming
    public var nodePendingRename: SidebarTreeNode? = nil
    public var renameText: String = ""

    @ObservationIgnored private var pageFollow: Task<Void, Never>?
    @ObservationIgnored private var lookedNodeID: String?

    // MARK: - Initialization

    public init(
        metadataStore: BindMetadataStore = .shared,
        storageProvider: BindStorageProvider = .shared
    ) {
        self.metadataStore = metadataStore
        self.storageProvider = storageProvider
    }

    // MARK: - Data Loading

    /// Reloads whenever library tables change (live updates from disk, imports, renames).
    public func observeLibraryChanges() async {
        // Subscribe before loading so a reconcile that finishes in between is not missed.
        let changes = metadataStore.libraryChanges()
        await loadData()
        for await _ in changes {
            await loadData()
        }
    }

    public func loadData() async {
        isLoading = true
        errorMessage = nil
        do {
            async let fetchedFolders = metadataStore.fetchAllFolders()
            async let fetchedDocs = metadataStore.fetchAllDocuments(includeTrash: false)
            async let fetchedLinked = metadataStore.fetchLinkedFolders()
            async let fetchedTrash = metadataStore.fetchTrashedDocuments()
            async let fetchedRecents = storageProvider.recentItems(limit: 100)

            let (f, d, l, t) = try await (fetchedFolders, fetchedDocs, fetchedLinked, fetchedTrash)
            self.recentItems = (try? await fetchedRecents) ?? []
            self.managedFolders = f
            self.managedDocuments = d
            self.linkedFolders = l
            self.trashedDocuments = t

            // Pre-fetch direct children for linked folders
            var newLinkedItems: [UUID: [BindStorageItem]] = [:]
            for folder in l {
                if let items = try? await storageProvider.listItems(in: .linkedFolder(folder: folder, subpath: nil)) {
                    newLinkedItems[folder.id] = items
                }
            }
            self.linkedSubItems = await loadExpandedLinkedChildren(top: newLinkedItems)
            self.linkedItemsMap = newLinkedItems
        } catch {
            self.errorMessage = error.localizedDescription
        }
        isLoading = false
        refreshLook()
    }

    /// The file on the page can change underneath it: renamed, edited, moved or trashed.
    private func refreshLook() {
        guard let lookedNodeID, let browser else { return }
        if let item = findNode(id: lookedNodeID)?.storageItem {
            browser.update(item)
        } else {
            self.lookedNodeID = nil
            browser.clear()
        }
    }

    // MARK: - Node Lookups

    static func linkedItemNodeID(_ linked: BindLinkedFolderRecord, _ item: BindStorageItem) -> String {
        "linked-item-\(linked.id.uuidString)-\(item.id)"
    }

    /// Lists (DB-backed) the children of every expanded nested linked directory, level by level.
    func loadExpandedLinkedChildren(top: [UUID: [BindStorageItem]]) async -> [String: [BindStorageItem]] {
        var result: [String: [BindStorageItem]] = [:]
        var pending: [(BindLinkedFolderRecord, BindStorageItem)] = linkedFolders.flatMap { linked in
            (top[linked.id] ?? []).filter(\.isDirectory).map { (linked, $0) }
        }
        while let (linked, dir) = pending.popLast() {
            let nodeID = Self.linkedItemNodeID(linked, dir)
            guard expandedFolderIDs.contains(nodeID),
                  let kids = try? await storageProvider.listItems(in: .linkedFolder(folder: linked, subpath: dir.linkedRelativePath))
            else { continue }
            result[nodeID] = kids
            pending += kids.filter(\.isDirectory).map { (linked, $0) }
        }
        return result
    }

    private func reloadLinkedChildren(for nodeID: String) {
        guard nodeID.hasPrefix("linked-item-") else { return }
        Task { linkedSubItems = await loadExpandedLinkedChildren(top: linkedItemsMap) }
    }

    /// Where an import aimed at `node` lands: a folder row is itself, a file row its parent folder, and no
    /// node (blank tree area) the library root. Nil outside Library mode, where drops are refused.
    public func dropDestination(for node: SidebarTreeNode?) -> ActiveStorageLocation? {
        guard mode == .library else { return nil }
        guard let node else { return .rootLibrary }
        if node.isDirectory { return node.storageLocation }
        return node.parentID.flatMap { findNode(id: $0)?.storageLocation }
    }

    /// Drop on the Trash icon: trashes the item being dragged inside the sidebar.
    func trashDraggedNode() -> Bool {
        guard let id = draggedNodeID, let node = findNode(id: id), !node.isRoot, !node.isInbox, !node.isLinkedRoot, !node.isGallery else {
            return false
        }
        draggedNodeID = nil
        Task {
            do { try await moveToTrash(node: node) } catch { LibraryImporter.present(error: error) }
        }
        return true
    }

    // MARK: - Drag to move

    /// Node being dragged inside the sidebar. A drop only counts as a move when the dragged text matches it.
    public var draggedNodeID: String?

    public enum MoveCheck: Equatable { case allowed, crossStorage, invalid }

    /// Whether the dragged item can be moved into `destination`. Pure checks; nothing is touched.
    public func moveCheck(of node: SidebarTreeNode, to destination: ActiveStorageLocation) -> MoveCheck {
        if node.isInbox || node.isGallery { return .invalid }
        switch (node.kind, destination) {
        case (.managedFolder(let folder), .managedFolder(let target)):
            // Not into itself, a descendant, or where it already is.
            var current: UUID? = target.id
            while let id = current {
                if id == folder.id { return .invalid }
                current = managedFolders.first { $0.id == id }?.parentFolderID
            }
            return folder.parentFolderID == target.id ? .invalid : .allowed
        case (.managedFolder(let folder), .rootLibrary):
            return folder.parentFolderID == nil ? .invalid : .allowed
        case (.document(let item), .managedFolder(let target)) where !item.isLinked:
            if case .managed(_, let folderID) = item.locationType, folderID == target.id { return .invalid }
            return .allowed
        case (.document(let item), .rootLibrary) where !item.isLinked:
            if case .managed(_, let folderID) = item.locationType, folderID == nil { return .invalid }
            return .allowed
        case (.document(let item), .linkedFolder(let target, let subpath)) where item.isLinked:
            return linkedMoveCheck(item, to: target, subpath: subpath)
        case (.linkedSubdirectory(let root, _), .linkedFolder(let target, let subpath)):
            guard let item = node.storageItem, root.id == target.id else { return .crossStorage }
            return linkedMoveCheck(item, to: target, subpath: subpath)
        case (.rootWorkspace, _), (.linkedFolder, _), (_, .trash), (_, .gallery):
            return .invalid
        default:
            return .crossStorage
        }
    }

    private func linkedMoveCheck(_ item: BindStorageItem, to target: BindLinkedFolderRecord, subpath: String?) -> MoveCheck {
        guard case .linked(let rootID, let rel) = item.locationType, rootID == target.id else { return .crossStorage }
        let dest = subpath ?? ""
        let parent = (rel as NSString).deletingLastPathComponent
        if dest == parent { return .invalid }
        if item.isDirectory, dest == rel || dest.hasPrefix(rel + "/") { return .invalid }
        return .allowed
    }

    /// Handles a drop of the sidebar's own drag. Returns true when a move was started.
    public func moveDraggedNode(onto target: SidebarTreeNode?, layout: LayoutState) -> Bool {
        guard let dragID = draggedNodeID, let node = findNode(id: dragID),
              let destination = dropDestination(for: target) else { return false }
        draggedNodeID = nil
        switch moveCheck(of: node, to: destination) {
        case .allowed:
            Task { await move(node, to: destination, layout: layout) }
            return true
        case .crossStorage:
            LibraryImporter.present(message: "Items can't be moved between the library and a linked folder yet.")
            return false
        case .invalid:
            return false
        }
    }

    func move(_ node: SidebarTreeNode, to destination: ActiveStorageLocation, layout: LayoutState? = nil) async {
        let item: BindStorageItem
        if let existing = node.storageItem {
            item = existing
        } else if case .managedFolder(let folder) = node.kind {
            item = BindStorageItem(
                id: folder.id.uuidString, name: folder.name, kind: .plainText,
                locationType: .managed(documentID: folder.id, folderID: folder.parentFolderID), isDirectory: true)
        } else {
            return
        }
        do {
            _ = try await storageProvider.moveItem(item, to: destination)
            await loadData()
            selectedNodeID = node.id
            await layout?.refreshTabs(using: storageProvider)
        } catch {
            LibraryImporter.present(error: error)
        }
    }

    /// Selects (without opening) the row of a just-imported item and expands its ancestors.
    public func reveal(itemID: String) async {
        await loadData()
        let nodes = allNodes
        guard let node = nodes.first(where: { $0.storageItem?.id == itemID }) else { return }
        var parent = node.parentID
        while let pid = parent {
            expandedFolderIDs.insert(pid)
            parent = nodes.first { $0.id == pid }?.parentID
        }
        selectedNodeID = node.id
        lookedNodeID = nil
        browser?.clear()
    }

    public func findNode(id: String) -> SidebarTreeNode? {
        let visible = visibleList
        if let index = visible.index[id] { return visible.nodes[index] }
        if let match = tree.byID[id] { return match }
        if let recentMatch = computeVisibleRecentNodes(query: "").first(where: { $0.id == id }) {
            return recentMatch
        }
        if let trashMatch = computeVisibleTrashNodes(query: "").first(where: { $0.id == id }) {
            return trashMatch
        }
        return nil
    }

    /// All nodes across the entire library workspace hierarchy.
    public var allNodes: [SidebarTreeNode] { tree.all }

    private func buildAllNodes() -> [SidebarTreeNode] {
        var result: [SidebarTreeNode] = []
        let foldersByParent = Dictionary(grouping: managedFolders, by: \.parentFolderID)
        let documentsByFolder = Dictionary(grouping: managedDocuments.filter { !$0.inTrash }, by: \.folderID)
        let filesDirectory = BindStoragePaths.filesDirectory      // reading it copies the environment: once, not per note
        func appendManagedNodes(parentFolderID: UUID?, parentNodeID: String, depth: Int, into result: inout [SidebarTreeNode]) {
            self.appendManagedNodes(parentFolderID: parentFolderID, parentNodeID: parentNodeID, depth: depth, filesDirectory: filesDirectory,
                                    foldersByParent: foldersByParent, documentsByFolder: documentsByFolder, into: &result)
        }

        // The Inbox sits beside the library (above it), not inside it.
        if let inbox = managedFolders.first(where: { $0.id == BindFolderRecord.inboxID }) {
            let inboxNodeID = "folder-\(inbox.id.uuidString)"
            result.append(SidebarTreeNode(
                id: inboxNodeID,
                name: inbox.name,
                kind: .managedFolder(inbox),
                documentKind: .plainText,
                isDirectory: true,
                depth: 0,
                parentID: nil,
                updatedAt: inbox.updatedAt,
                storageLocation: .managedFolder(inbox)
            ))
            appendManagedNodes(parentFolderID: inbox.id, parentNodeID: inboxNodeID, depth: 1, into: &result)
            // Gallery sits under Inbox (and its folders): one click shows every image on the Library page.
            result.append(SidebarTreeNode(
                id: SidebarTreeNode.galleryID, name: "Gallery", kind: .gallery, documentKind: .image,
                isDirectory: false, depth: 0, parentID: nil, storageLocation: .gallery
            ))
        }

        // Root workspace node
        let rootNode = SidebarTreeNode(
            id: "root-library",
            name: "Bind Library",
            kind: .rootWorkspace,
            documentKind: .library,
            isDirectory: true,
            depth: 0,
            parentID: nil,
            storageLocation: .rootLibrary
        )
        result.append(rootNode)

        // Managed folders & documents
        appendManagedNodes(parentFolderID: nil, parentNodeID: "root-library", depth: 1, into: &result)

        // Linked folders stay on disk, outside the library, so they get their own section.
        guard !linkedFolders.isEmpty else { return result }
        result.append(SidebarTreeNode(
            id: SidebarTreeNode.linkedGroupID,
            name: "Linked Folders",
            kind: .linkedGroup,
            isDirectory: true
        ))

        for linked in linkedFolders {
            let linkedNodeID = "linked-\(linked.id.uuidString)"
            let linkedRootNode = SidebarTreeNode(
                id: linkedNodeID,
                name: linked.name,
                kind: .linkedFolder(linked),
                documentKind: .plainText,
                isDirectory: true,
                depth: 1,
                parentID: SidebarTreeNode.linkedGroupID,
                fileURL: linked.url,
                updatedAt: linked.updatedAt,
                storageLocation: .linkedFolder(folder: linked, subpath: nil)
            )
            result.append(linkedRootNode)

            appendLinkedNodes(linkedItemsMap[linked.id] ?? [], of: linked, parentNodeID: linkedNodeID, depth: 2, into: &result)
        }

        return result
    }

    private func appendLinkedNodes(
        _ items: [BindStorageItem],
        of linked: BindLinkedFolderRecord,
        parentNodeID: String,
        depth: Int,
        into result: inout [SidebarTreeNode]
    ) {
        for item in items {
            let itemNodeID = Self.linkedItemNodeID(linked, item)
            result.append(SidebarTreeNode(
                id: itemNodeID,
                name: item.name,
                kind: item.isDirectory
                    ? .linkedSubdirectory(rootFolder: linked, relativePath: item.linkedRelativePath)
                    : .document(item),
                documentKind: item.kind,
                isDirectory: item.isDirectory,
                depth: depth,
                parentID: parentNodeID,
                fileURL: item.fileURL,
                updatedAt: item.updatedAt,
                storageLocation: item.isDirectory
                    ? .linkedFolder(folder: linked, subpath: item.linkedRelativePath)
                    : nil,
                storageItem: item
            ))
            if item.isDirectory, let kids = linkedSubItems[itemNodeID] {
                appendLinkedNodes(kids, of: linked, parentNodeID: itemNodeID, depth: depth + 1, into: &result)
            }
        }
    }

    private func appendManagedNodes(
        parentFolderID: UUID?,
        parentNodeID: String,
        depth: Int,
        filesDirectory: URL,
        foldersByParent: [UUID?: [BindFolderRecord]],
        documentsByFolder: [UUID?: [BindDocumentRecord]],
        into result: inout [SidebarTreeNode]
    ) {
        // Child folders
        let childFolders = (foldersByParent[parentFolderID] ?? []).filter { !(parentFolderID == nil && $0.id == BindFolderRecord.inboxID) }
        for folder in childFolders {
            let folderNodeID = "folder-\(folder.id.uuidString)"
            let folderNode = SidebarTreeNode(
                id: folderNodeID,
                name: folder.name,
                kind: .managedFolder(folder),
                documentKind: .plainText,
                isDirectory: true,
                depth: depth,
                parentID: parentNodeID,
                updatedAt: folder.updatedAt,
                storageLocation: .managedFolder(folder)
            )
            result.append(folderNode)

            // Recurse into subfolders and documents
            appendManagedNodes(parentFolderID: folder.id, parentNodeID: folderNodeID, depth: depth + 1, filesDirectory: filesDirectory,
                               foldersByParent: foldersByParent, documentsByFolder: documentsByFolder, into: &result)
        }

        // Child documents
        let childDocs = documentsByFolder[parentFolderID] ?? []
        for doc in childDocs {
            let docNodeID = "doc-\(doc.id.uuidString)"
            let fileURL = filesDirectory.appendingPathComponent("\(doc.id.uuidString).\(doc.payloadExtension)")
            let storageItem = BindStorageItem(
                id: doc.id.uuidString,
                name: doc.name,
                kind: doc.documentKind,
                locationType: .managed(documentID: doc.id, folderID: parentFolderID),
                isDirectory: false,
                fileSize: 0,
                createdAt: doc.createdAt,
                updatedAt: doc.updatedAt,
                fileURL: fileURL
            )
            let docNode = SidebarTreeNode(
                id: docNodeID,
                name: doc.name,
                kind: .document(storageItem),
                documentKind: doc.documentKind,
                isDirectory: false,
                depth: depth,
                parentID: parentNodeID,
                fileURL: fileURL,
                updatedAt: doc.updatedAt,
                storageItem: storageItem
            )
            result.append(docNode)
        }
    }

    // MARK: - Visible Nodes Calculation

    /// Flat array of visible nodes rendered in the outline tree.
    public var visibleNodes: [SidebarTreeNode] { visibleList.nodes }

    private func computeVisibleNodes() -> [SidebarTreeNode] {
        let trimmedQuery = filterText.trimmingCharacters(in: .whitespacesAndNewlines)

        switch mode {
        case .library:
            return computeVisibleLibraryNodes(query: trimmedQuery)

        case .recents:
            return computeVisibleRecentNodes(query: trimmedQuery)

        case .trash:
            return computeVisibleTrashNodes(query: trimmedQuery)

        case .info, .marks, .outline:
            return []
        }
    }

    private func computeVisibleLibraryNodes(query: String) -> [SidebarTreeNode] {
        let tree = tree
        let all = tree.all

        if query.isEmpty {
            // Standard outline expansion
            var visible: [SidebarTreeNode] = []

            func walkChildren(parentID: String?) {
                for node in tree.children[parentID] ?? [] {
                    visible.append(node)
                    if node.isDirectory && expandedFolderIDs.contains(node.id) {
                        walkChildren(parentID: node.id)
                    }
                }
            }

            // Start with root (parentID == nil)
            walkChildren(parentID: nil)
            return visible
        } else {
            // Live text filtering: include matching nodes, their ancestors, and matching folders' descendants
            let matchingNodes = all.filter { $0.name.localizedCaseInsensitiveContains(query) }
            let matchingIDs = Set(matchingNodes.map(\.id))
            var includedIDs = matchingIDs

            // 1. Walk ancestors up to root
            for node in matchingNodes {
                var currentParentID = node.parentID
                while let pID = currentParentID {
                    includedIDs.insert(pID)
                    currentParentID = tree.byID[pID]?.parentID
                }
            }

            // 2. Include all descendants of matching folders so their contents are inspectable
            let matchingFolderIDs = Set(matchingNodes.filter(\.isDirectory).map(\.id))
            if !matchingFolderIDs.isEmpty {
                func collectDescendants(parentID: String) {
                    for node in tree.children[parentID] ?? [] {
                        includedIDs.insert(node.id)
                        if node.isDirectory {
                            collectDescendants(parentID: node.id)
                        }
                    }
                }
                for folderID in matchingFolderIDs {
                    collectDescendants(parentID: folderID)
                }
            }

            // Return matching nodes preserving pre-order hierarchical sequence
            return all.filter { includedIDs.contains($0.id) }
        }
    }

    private func computeVisibleRecentNodes(query: String) -> [SidebarTreeNode] {
        var items = recentItems
        if !query.isEmpty {
            items = items.filter { $0.name.localizedCaseInsensitiveContains(query) }
        }
        // Already ordered by last opened (newest first).
        return items.map { item in
            SidebarTreeNode(
                id: "recent-\(item.id)",
                name: item.name,
                kind: .document(item),
                documentKind: item.kind,
                isDirectory: false,
                depth: 0,
                parentID: nil,
                fileURL: item.fileURL,
                updatedAt: item.updatedAt,
                storageItem: item
            )
        }
    }

    private func computeVisibleTrashNodes(query: String) -> [SidebarTreeNode] {
        var trashed = trashedDocuments
        if !query.isEmpty {
            trashed = trashed.filter { $0.name.localizedCaseInsensitiveContains(query) }
        }
        trashed.sort { $0.updatedAt > $1.updatedAt }

        return trashed.map { doc in
            let docNodeID = "trash-\(doc.id.uuidString)"
            let fileURL = BindStoragePaths.documentFile(for: doc.id, ext: doc.payloadExtension)
            let storageItem = BindStorageItem(
                id: doc.id.uuidString,
                name: doc.name,
                kind: doc.documentKind,
                locationType: .managed(documentID: doc.id, folderID: doc.folderID),
                isDirectory: false,
                fileSize: 0,
                createdAt: doc.createdAt,
                updatedAt: doc.updatedAt,
                fileURL: fileURL
            )
            return SidebarTreeNode(
                id: docNodeID,
                name: doc.name,
                kind: .document(storageItem),
                documentKind: doc.documentKind,
                isDirectory: false,
                depth: 0,
                parentID: nil,
                fileURL: fileURL,
                updatedAt: doc.updatedAt,
                storageLocation: .trash,
                storageItem: storageItem
            )
        }
    }

    // MARK: - Expansion State

    public func isExpanded(_ nodeID: String) -> Bool {
        if !filterText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return true
        }
        return expandedFolderIDs.contains(nodeID)
    }

    public func toggleExpand(_ nodeID: String) {
        // Suppress mutating persistent expansion set while live filter is applied
        guard filterText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        if expandedFolderIDs.contains(nodeID) {
            expandedFolderIDs.remove(nodeID)
        } else {
            expandedFolderIDs.insert(nodeID)
            reloadLinkedChildren(for: nodeID)
        }
    }

    public func expand(_ nodeID: String) {
        expandedFolderIDs.insert(nodeID)
        reloadLinkedChildren(for: nodeID)
    }

    public func collapse(_ nodeID: String) {
        expandedFolderIDs.remove(nodeID)
    }

    // MARK: - Mode Switching

    public func setMode(_ newMode: SidebarMode, layout: LayoutState) {
        mode = newMode
        if !SidebarMode.viewNative.contains(newMode) {       // the page goes back to its folder until a row in the new list is looked at
            lookedNodeID = nil
            layout.browser.clear()
        }
        switch newMode {
        case .library:
            if selectedNodeID == nil || !allNodes.contains(where: { $0.id == selectedNodeID }) {
                selectedNodeID = "root-library"
            }
            // The location is the Library page's, and setting it goes there. On a document, the tree just shows.
            guard layout.activeTab?.documentKind == .library else { break }
            if let currentID = selectedNodeID, let node = findNode(id: currentID), let location = node.storageLocation {
                layout.selectedStorageLocation = location
            } else {
                layout.selectedStorageLocation = .rootLibrary
            }
        case .recents:
            selectedNodeID = visibleNodes.first?.id
        case .trash:
            layout.selectedStorageLocation = .trash
            selectedNodeID = visibleNodes.first?.id
        case .info, .marks, .outline:
            break       // follows the main view, and leaves the tree's selection for coming back
        }
    }

    // MARK: - Selection & Activation

    /// Selects a node in the tree.
    /// When selecting a folder: updates `layout.selectedStorageLocation` without opening a tab.
    public func selectNode(_ id: String?, layout: LayoutState) {
        pageFollow?.cancel()
        selectedNodeID = id
        guard let id, let node = findNode(id: id) else { return }

        if node.isDirectory || node.isGallery {
            _ = show(node, layout: layout)
            if let location = node.storageLocation {
                layout.selectedStorageLocation = location
            }
        }
    }

    /// Activates a node (via mouse click or Return key).
    /// - Document: opens editor tab via `layout.openTab(...)`.
    /// - Folder: toggles expansion and selects folder for Project View.
    public func activateNode(_ id: String, layout: LayoutState) {
        pageFollow?.cancel()
        selectedNodeID = id
        if mode == .trash {
            selectNode(id, layout: layout)
            return
        }
        guard let node = findNode(id: id) else { return }

        if node.isGallery {
            _ = show(node, layout: layout)
            layout.selectedStorageLocation = .gallery
        } else if node.isDirectory {
            _ = show(node, layout: layout)
            toggleExpand(id)
            if let location = node.storageLocation {
                layout.selectedStorageLocation = location
            }
        } else {
            let tab: TabModel
            if let storageItem = node.storageItem {
                markOpened(storageItem.sourceID)
                tab = layout.openTab(for: storageItem)
            } else if let doc = managedDocuments.first(where: { "doc-\($0.id.uuidString)" == id || "recent-\($0.id.uuidString)" == id }) {
                let docURL = node.fileURL ?? BindStoragePaths.documentFile(for: doc.id, ext: doc.payloadExtension)
                markOpened(doc.id)
                tab = layout.openTab(for: doc, fileURL: docURL)
            } else {
                tab = layout.openTab(
                    title: node.name,
                    kind: node.documentKind,
                    fileURL: node.fileURL
                )
            }
            layout.setSidebarMode(mode, forTab: tab.id)     // browsing the tree: it stays for the next click
        }
    }

    private func markOpened(_ sourceID: UUID?) {
        guard let sourceID else { return }
        let store = metadataStore
        Task { try? await store.markOpened(sourceID: sourceID) }
        ActivityLog.shared.record(.opened, sourceID: sourceID)
    }

    // MARK: - Full Keyboard Navigation

    /// How long an arrow must rest on a row before the Library page follows it.
    static let pageFollowDelay: Duration = .milliseconds(100)

    /// Where the Library page should be for a row: a folder is itself, and a file is the folder it sits in.
    private func pageLocation(for node: SidebarTreeNode) -> ActiveStorageLocation? {
        if let location = node.storageLocation { return location }
        return node.parentID.flatMap { findNode(id: $0)?.storageLocation }
    }

    /// A file row shows on the page and a folder row ends the look. Returns where the page should be.
    private func show(_ node: SidebarTreeNode, layout: LayoutState) -> ActiveStorageLocation? {
        let location = pageLocation(for: node)
        if let item = node.storageItem, !node.isDirectory {
            lookedNodeID = node.id
            layout.browser.look(at: item, in: location)
        } else {
            lookedNodeID = nil
            layout.browser.clear()
        }
        return location
    }

    /// On the Library tab one click looks at a file and a double-click opens it, like the page's own cards. A document
    /// tab has no page to look in, so there a click opens.
    func looksOnClick(_ node: SidebarTreeNode, layout: LayoutState) -> Bool {
        node.storageItem != nil && !node.isDirectory && layout.activeTab?.documentKind == .library
    }

    private func showOnPage(_ node: SidebarTreeNode, layout: LayoutState) {
        if let location = show(node, layout: layout), layout.selectedStorageLocation != location { layout.selectedStorageLocation = location }
    }

    /// A click is intentional, so unlike an arrow the page doesn't wait. The keyboard stays with the row.
    func click(_ node: SidebarTreeNode, layout: LayoutState) {
        pageFollow?.cancel()
        selectedNodeID = node.id
        showOnPage(node, layout: layout)
        if !layout.sidebarTreeHasFocus { layout.sidebarFocusRequest = true }
    }

    /// An arrow only moves the selection. The Library page follows once the arrow rests, and only while it's the page
    /// showing: walking the tree beside an open document leaves the document where it is.
    private func arrow(to id: String, layout: LayoutState) {
        pageFollow?.cancel()
        selectedNodeID = id
        guard layout.activeTab?.documentKind == .library, let node = findNode(id: id) else { return }
        pageFollow = Task { [weak self, weak layout] in
            try? await Task.sleep(for: Self.pageFollowDelay)
            guard !Task.isCancelled, let self, let layout, layout.activeTab?.documentKind == .library else { return }
            self.showOnPage(node, layout: layout)
        }
    }

    public func moveSelectionUp(layout: LayoutState) {
        let visible = visibleList, nodes = visible.nodes
        guard !nodes.isEmpty else { return }

        if let currentID = selectedNodeID, let currentIndex = visible.index[currentID] {
            let nextIndex = max(0, currentIndex - 1)
            arrow(to: nodes[nextIndex].id, layout: layout)
        } else if let first = nodes.first {
            arrow(to: first.id, layout: layout)
        }
    }

    public func moveSelectionDown(layout: LayoutState) {
        let visible = visibleList, nodes = visible.nodes
        guard !nodes.isEmpty else { return }

        if let currentID = selectedNodeID, let currentIndex = visible.index[currentID] {
            let nextIndex = min(nodes.count - 1, currentIndex + 1)
            arrow(to: nodes[nextIndex].id, layout: layout)
        } else if let first = nodes.first {
            arrow(to: first.id, layout: layout)
        }
    }

    public func handleRightArrow(layout: LayoutState) {
        guard let currentID = selectedNodeID, let node = findNode(id: currentID) else { return }

        if node.isDirectory {
            if !isExpanded(node.id) {
                expand(node.id)
            } else {
                // If already expanded, move selection to its first child
                let nodes = visibleNodes
                if let currentIndex = nodes.firstIndex(where: { $0.id == currentID }),
                   currentIndex + 1 < nodes.count,
                   nodes[currentIndex + 1].parentID == node.id {
                    arrow(to: nodes[currentIndex + 1].id, layout: layout)
                }
            }
        } else if node.storageItem != nil, layout.activeTab?.documentKind == .library {
            pageFollow?.cancel()        // no waiting for the rest: this is a decision
            showOnPage(node, layout: layout)
            layout.browser.enterPage()
        }
    }

    /// Space on a file on the Library tab puts it in the Quick Look panel. False leaves the key to the system.
    func handleSpace(layout: LayoutState) -> Bool {
        guard let id = selectedNodeID, let node = findNode(id: id), node.storageItem != nil, !node.isDirectory,
              layout.activeTab?.documentKind == .library else { return false }
        pageFollow?.cancel()
        showOnPage(node, layout: layout)
        Task { await layout.browser.toggleQuickLook() }
        return true
    }

    public func handleLeftArrow(layout: LayoutState) {
        guard let currentID = selectedNodeID, let node = findNode(id: currentID) else { return }

        if node.isDirectory && isExpanded(node.id) {
            // Collapse currently expanded folder
            collapse(node.id)
        } else if let parentID = node.parentID {
            // If already collapsed or on a document, jump to parent folder
            arrow(to: parentID, layout: layout)
        }
    }

    public func handleReturn(layout: LayoutState) {
        guard let currentID = selectedNodeID else { return }
        activateNode(currentID, layout: layout)
    }

    // MARK: - Current Location Resolver

    public func currentTargetLocation() -> ActiveStorageLocation {
        if mode == .trash || mode == .recents {
            return .rootLibrary
        }
        guard let currentID = selectedNodeID, let node = findNode(id: currentID) else {
            return .rootLibrary
        }
        if let location = node.storageLocation {
            return location.holdsFiles ? location : .rootLibrary
        }
        if let parentID = node.parentID, let parent = findNode(id: parentID), let parentLocation = parent.storageLocation {
            return parentLocation.holdsFiles ? parentLocation : .rootLibrary
        }
        return .rootLibrary
    }

    // MARK: - CRUD Operations

    /// A note starts as a draft, so nothing appears here until it has writing. The folder is open by then.
    public func newNote(in destination: ActiveStorageLocation? = nil, layout: LayoutState) {
        if mode != .library { mode = .library }
        let target = destination ?? currentTargetLocation()
        expandToShow(target)
        layout.newNote(in: target)
    }

    /// Auto-expand parent folder so a new document is immediately visible.
    private func expandToShow(_ target: ActiveStorageLocation) {
        switch target {
        case .managedFolder(let record):
            expand("folder-\(record.id.uuidString)")
        case .linkedFolder(let folder, _):
            expand(SidebarTreeNode.linkedGroupID)
            expand("linked-\(folder.id.uuidString)")
        case .rootLibrary:
            expand("root-library")
        case .trash, .gallery:
            break
        }
    }

    @discardableResult
    public func createDocument(
        name: String,
        kind: DocumentKind = .markdown,
        in destination: ActiveStorageLocation? = nil,
        layout: LayoutState? = nil
    ) async throws -> BindStorageItem {
        if mode != .library {
            mode = .library
        }
        let target = destination ?? currentTargetLocation()
        expandToShow(target)

        let content: Data
        switch kind {
        case .markdown:
            content = "# \(name)\n\n".data(using: .utf8) ?? Data()
        case .excalidraw:
            content = "{\"elements\": []}".data(using: .utf8) ?? Data()
        case .html:
            content = "<!DOCTYPE html><html><body><h1>\(name)</h1></body></html>".data(using: .utf8) ?? Data()
        default:
            content = Data()
        }

        let item = try await storageProvider.createDocument(
            name: name,
            kind: kind,
            initialContent: content,
            in: target
        )

        await loadData()

        let docNodeID = "doc-\(item.id)"
        selectedNodeID = docNodeID

        if let layout {
            layout.openTab(for: item)
        }

        return item
    }

    @discardableResult
    public func createFolder(
        name: String,
        in destination: ActiveStorageLocation? = nil
    ) async throws -> ActiveStorageLocation {
        if mode != .library {
            mode = .library
        }
        let target = destination ?? currentTargetLocation()

        // Auto-expand parent folder
        switch target {
        case .managedFolder(let record):
            expand("folder-\(record.id.uuidString)")
        case .linkedFolder(let folder, _):
            expand(SidebarTreeNode.linkedGroupID)
            expand("linked-\(folder.id.uuidString)")
        case .rootLibrary:
            expand("root-library")
        case .trash, .gallery:
            break
        }

        let newLocation = try await storageProvider.createSubfolder(name: name, in: target)
        await loadData()

        if let folderID = newLocation.folderID {
            let nodeID = "folder-\(folderID.uuidString)"
            selectedNodeID = nodeID
            expand(nodeID)
        }

        return newLocation
    }

    public func rename(node: SidebarTreeNode, to newName: String, layout: LayoutState? = nil) async throws {
        let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != node.name, !node.isRoot, !node.isGallery else { return }

        switch node.kind {
        case .managedFolder(var record):
            record.name = trimmed
            record.updatedAt = Date()
            try await metadataStore.updateFolder(record)

        case .document(let item):
            _ = try await storageProvider.renameItem(item, to: trimmed)

        case .linkedFolder(var record):
            record.name = trimmed
            record.updatedAt = Date()
            try await metadataStore.updateLinkedFolder(record)

        case .linkedSubdirectory:
            if let item = node.storageItem {
                _ = try await storageProvider.renameItem(item, to: trimmed)
            }

        case .rootWorkspace, .linkedGroup, .gallery:
            break
        }

        // Open tabs follow the new name (and file URL for linked files).
        await layout?.refreshTabs(using: storageProvider)

        await loadData()
    }

    public func moveToTrash(node: SidebarTreeNode) async throws {
        guard !node.isRoot, !node.isGallery else { return }

        switch node.kind {
        case .managedFolder(let record):
            try await metadataStore.deleteFolder(id: record.id, deleteContents: true)

        case .document(let item):
            try await storageProvider.deleteItem(item, permanently: false)

        case .linkedFolder(let folder):
            await libraryWatcher?.remove(linkedFolderID: folder.id)
            try await metadataStore.deleteLinkedFolder(id: folder.id)

        case .linkedSubdirectory:
            if let item = node.storageItem {
                try await storageProvider.deleteItem(item, permanently: false)
            }

        case .rootWorkspace, .linkedGroup, .gallery:
            break
        }

        await loadData()
    }

    public func restoreFromTrash(documentID: UUID) async throws {
        try await metadataStore.setTrashStatus(for: documentID, inTrash: false)
        await loadData()
    }

    public func permanentlyDelete(documentID: UUID) async throws {
        let doc = trashedDocuments.first(where: { $0.id == documentID })
        let fileURL = BindStoragePaths.filesDirectory.appendingPathComponent("\(documentID.uuidString).binddoc")
        let item = BindStorageItem(
            id: documentID.uuidString,
            name: doc?.name ?? "Document",
            kind: doc?.documentKind ?? .plainText,
            locationType: .managed(documentID: documentID, folderID: doc?.folderID),
            isDirectory: false,
            fileSize: 0,
            createdAt: doc?.createdAt ?? Date(),
            updatedAt: doc?.updatedAt ?? Date(),
            fileURL: fileURL
        )
        try await storageProvider.deleteItem(item, permanently: true)
        await loadData()
    }

    public func emptyTrash() async throws {
        for doc in trashedDocuments {
            let fileURL = BindStoragePaths.documentFile(for: doc.id, ext: doc.payloadExtension)
            let item = BindStorageItem(
                id: doc.id.uuidString,
                name: doc.name,
                kind: doc.documentKind,
                locationType: .managed(documentID: doc.id, folderID: doc.folderID),
                isDirectory: false,
                fileSize: 0,
                createdAt: doc.createdAt,
                updatedAt: doc.updatedAt,
                fileURL: fileURL
            )
            try await storageProvider.deleteItem(item, permanently: true)
        }
        await loadData()
    }

    public func addLinkedFolder(url: URL) async throws {
        let bookmark = try BindSecurityScopedBookmark.createBookmark(for: url)
        let record = BindLinkedFolderRecord(
            name: url.lastPathComponent,
            url: url,
            bookmarkData: bookmark
        )
        let created = try await metadataStore.createLinkedFolder(record)
        await libraryWatcher?.add(linkedFolderID: created.id)
        await loadData()
        let linkedNodeID = "linked-\(created.id.uuidString)"
        expand(SidebarTreeNode.linkedGroupID)
        expand(linkedNodeID)
        selectedNodeID = linkedNodeID
    }

    public func promptAddLinkedFolder() {
        guard let url = LibraryImporter.chooseFolderToLink() else { return }
        Task {
            do { try await addLinkedFolder(url: url) } catch { LibraryImporter.present(error: error) }
        }
    }
}
