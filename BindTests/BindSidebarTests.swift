//
//  BindSidebarTests.swift
//  BindTests
//
//  Unit tests for Phase 4 Sidebar Navigation Pane, Expandable Outline Tree,
//  Top Navigator Bar, Keyboard Navigation, and Tab Interaction Model.
//

import Foundation
import Testing
@testable import Bind

@MainActor
struct BindSidebarTests {

    // MARK: - Helpers

    private func makeTestHarness() -> (
        metadataStore: BindMetadataStore,
        contentStorage: BindContentStorage,
        provider: BindStorageProvider,
        viewModel: SidebarViewModel,
        layout: LayoutState,
        tempDir: URL
    ) {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("BindSidebarTests-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)

        let metadataStore = BindMetadataStore(inMemory: true)
        let contentStorage = BindContentStorage(baseDirectory: tempDir)
        let provider = BindStorageProvider(metadataStore: metadataStore, contentStorage: contentStorage)
        let viewModel = SidebarViewModel(metadataStore: metadataStore, storageProvider: provider)
        let layout = LayoutState()

        return (metadataStore, contentStorage, provider, viewModel, layout, tempDir)
    }

    // MARK: - Observing library changes

    @Test func observeLibraryChangesLoadsAndReloads() async throws {
        let (metadataStore, _, _, viewModel, _, tempDir) = makeTestHarness()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let task = Task { await viewModel.observeLibraryChanges() }
        defer { task.cancel() }

        let dir = tempDir.appendingPathComponent("linked", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        _ = try await metadataStore.createLinkedFolder(BindLinkedFolderRecord(
            name: "L", url: dir, bookmarkData: try BindSecurityScopedBookmark.createBookmark(for: dir)))

        for _ in 0..<50 where viewModel.linkedFolders.isEmpty { try await Task.sleep(for: .milliseconds(100)) }
        #expect(viewModel.linkedFolders.count == 1)
    }

    // MARK: - Nested linked folders

    @Test func nestedLinkedDirectoriesLoadLazilyWhenExpanded() async throws {
        let (metadataStore, _, _, viewModel, _, tempDir) = makeTestHarness()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let root = tempDir.appendingPathComponent("linked", isDirectory: true)
        try FileManager.default.createDirectory(at: root.appendingPathComponent("a/b"), withIntermediateDirectories: true)
        try "x".write(to: root.appendingPathComponent("a/b/c.md"), atomically: true, encoding: .utf8)
        let linked = try await metadataStore.createLinkedFolder(BindLinkedFolderRecord(
            name: "L", url: root, bookmarkData: try BindSecurityScopedBookmark.createBookmark(for: root)))
        try await SourceReconciler(store: metadataStore).fullReconcile(folder: linked)

        await viewModel.loadData()
        let linkedID = "linked-\(linked.id.uuidString)"
        viewModel.expandedFolderIDs.insert(linkedID)
        let aNode = try #require(viewModel.allNodes.first { $0.name == "a" && $0.parentID == linkedID })
        #expect(viewModel.allNodes.contains { $0.name == "b" } == false)

        viewModel.expandedFolderIDs.insert(aNode.id)
        await viewModel.loadData()
        let bNode = try #require(viewModel.allNodes.first { $0.name == "b" })
        #expect(bNode.parentID == aNode.id && bNode.depth == 3)

        viewModel.expandedFolderIDs.insert(bNode.id)
        await viewModel.loadData()
        let cNode = try #require(viewModel.allNodes.first { $0.name == "c" })
        #expect(cNode.parentID == bNode.id)
        // Ids are built from source UUIDs, never paths.
        #expect(cNode.id == "linked-item-\(linked.id.uuidString)-\(try #require(cNode.storageItem?.sourceID).uuidString)")
        #expect(viewModel.visibleNodes.contains { $0.id == cNode.id })
    }

    // MARK: - Linked Folders section

    private func makeFolder(_ name: String, in tempDir: URL) throws -> URL {
        let url = tempDir.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    @Test func linkedFoldersGetTheirOwnSectionBesideTheLibrary() async throws {
        let (_, _, provider, viewModel, _, tempDir) = makeTestHarness()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        _ = try await provider.createSubfolder(name: "Managed", in: .rootLibrary)
        await viewModel.loadData()
        #expect(!viewModel.allNodes.contains { $0.isLinkedGroup })

        viewModel.expandedFolderIDs.remove(SidebarTreeNode.linkedGroupID)
        try await viewModel.addLinkedFolder(url: try makeFolder("repo", in: tempDir))

        let group = try #require(viewModel.allNodes.first { $0.isLinkedGroup })
        #expect(group.name == "Linked Folders" && group.depth == 0 && group.parentID == nil)
        let linked = try #require(viewModel.allNodes.first { $0.isLinkedRoot })
        #expect(linked.parentID == group.id && linked.depth == 1)

        // Linking reveals the new folder, after everything in the library.
        let visible = viewModel.visibleNodes.map(\.name)
        #expect(visible.suffix(2) == ["Linked Folders", "repo"])
        #expect(try #require(visible.firstIndex(of: "Managed")) < (visible.firstIndex(of: "Linked Folders") ?? 0))

        viewModel.collapse(group.id)
        #expect(!viewModel.visibleNodes.contains { $0.isLinkedRoot })
        #expect(viewModel.visibleNodes.contains { $0.name == "Managed" })
    }

    @Test func theLinkedFoldersHeaderIsNotAPlaceOrAnItem() async throws {
        let (_, _, _, viewModel, _, tempDir) = makeTestHarness()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        try await viewModel.addLinkedFolder(url: try makeFolder("repo", in: tempDir))
        let group = try #require(viewModel.allNodes.first { $0.isLinkedGroup })

        #expect(group.isRoot && !group.isLinked)
        #expect(viewModel.dropDestination(for: group) == nil)

        try await viewModel.moveToTrash(node: group)
        try await viewModel.rename(node: group, to: "Repos")
        await viewModel.loadData()
        #expect(viewModel.linkedFolders.count == 1)
        #expect(viewModel.allNodes.first { $0.isLinkedGroup }?.name == "Linked Folders")
    }

    @Test func creatingInsideALinkedFolderOpensACollapsedSection() async throws {
        let (_, _, _, viewModel, _, tempDir) = makeTestHarness()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        try await viewModel.addLinkedFolder(url: try makeFolder("repo", in: tempDir))
        let linked = try #require(viewModel.linkedFolders.first)
        viewModel.collapse(SidebarTreeNode.linkedGroupID)

        _ = try await viewModel.createFolder(name: "New", in: .linkedFolder(folder: linked, subpath: nil))
        #expect(viewModel.isExpanded(SidebarTreeNode.linkedGroupID))
    }

    @Test func linkingTheSameFolderTwiceKeepsOneRow() async throws {
        let (_, _, _, viewModel, _, tempDir) = makeTestHarness()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let repo = try makeFolder("repo", in: tempDir)
        try await viewModel.addLinkedFolder(url: repo)
        let first = try #require(viewModel.linkedFolders.first?.id)

        try await viewModel.addLinkedFolder(url: repo)
        #expect(viewModel.linkedFolders.map(\.id) == [first])
        #expect(viewModel.selectedNodeID == "linked-\(first.uuidString)")
    }

    @Test func droppedFoldersSkipThePromptWhenTheCallerLinksThem() async throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let repo = try makeFolder("repo", in: tempDir)
        var linked: [URL] = []
        let imported = await LibraryImporter.importURLs([repo], into: .rootLibrary, link: { linked.append($0) })

        #expect(linked == [repo])
        #expect(imported.isEmpty)
    }

    // MARK: - Drop and import destinations

    @Test func dropDestinationAndImportDestinationFollowSelection() async throws {
        let (_, _, provider, viewModel, layout, tempDir) = makeTestHarness()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let folderX = try await provider.createSubfolder(name: "X", in: .rootLibrary)
        let folderY = try await provider.createSubfolder(name: "Y", in: .rootLibrary)
        _ = try await provider.createDocument(name: "inY", kind: .markdown, initialContent: Data(), in: folderY)
        await viewModel.loadData()
        viewModel.expandedFolderIDs.formUnion(viewModel.allNodes.map(\.id))

        let nodes = viewModel.allNodes
        let xNode = try #require(nodes.first { $0.name == "X" })
        let docNode = try #require(nodes.first { $0.name == "inY" })
        let root = try #require(nodes.first { $0.isRoot })

        #expect(viewModel.dropDestination(for: xNode)?.id == folderX.id)
        #expect(viewModel.dropDestination(for: docNode)?.id == folderY.id)   // file row -> its parent folder
        #expect(viewModel.dropDestination(for: root)?.id == ActiveStorageLocation.rootLibrary.id)
        #expect(viewModel.dropDestination(for: nil)?.id == ActiveStorageLocation.rootLibrary.id)

        // Selecting a file row never retargets the grid.
        viewModel.selectNode(xNode.id, layout: layout)
        viewModel.selectNode(docNode.id, layout: layout)
        #expect(layout.selectedStorageLocation.id == folderX.id)

        // Trash and Recents refuse drops.
        viewModel.mode = .trash
        #expect(viewModel.dropDestination(for: nil) == nil)
        viewModel.mode = .recents
        #expect(viewModel.dropDestination(for: xNode) == nil)
    }

    // MARK: - Arrow keys

    @Test func arrowingToAFileShowsItsFolderOnTheLibraryPage() async throws {
        let (_, _, provider, viewModel, layout, tempDir) = makeTestHarness()
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let folder = try await provider.createSubfolder(name: "A", in: .rootLibrary)
        let doc = try await provider.createDocument(name: "Doc", kind: .markdown, initialContent: Data(), in: .rootLibrary)
        await viewModel.loadData()
        layout.selectedTabID = try #require(layout.tabs.first { $0.documentKind == .library }).id

        let folderID = "folder-\(folder.folderID!.uuidString)"
        viewModel.selectNode(folderID, layout: layout)
        #expect(layout.selectedStorageLocation.id == folder.id)

        viewModel.moveSelectionDown(layout: layout)
        #expect(viewModel.selectedNodeID == "doc-\(doc.id)")
        for _ in 0..<100 where layout.selectedStorageLocation != .rootLibrary { try await Task.sleep(for: .milliseconds(10)) }
        #expect(layout.selectedStorageLocation == .rootLibrary)

        // A quick pass over a folder never reaches the page.
        viewModel.moveSelectionUp(layout: layout)
        viewModel.moveSelectionDown(layout: layout)
        try await Task.sleep(for: SidebarViewModel.pageFollowDelay * 3)
        #expect(layout.selectedStorageLocation == .rootLibrary)
    }

    @Test func arrowingOverAFolderLeavesAnOpenDocumentAlone() async throws {
        let (_, _, provider, viewModel, layout, tempDir) = makeTestHarness()
        defer { try? FileManager.default.removeItem(at: tempDir) }
        _ = try await provider.createSubfolder(name: "A", in: .rootLibrary)
        let doc = try await provider.createDocument(name: "Doc", kind: .markdown, initialContent: Data(), in: .rootLibrary)
        await viewModel.loadData()
        viewModel.activateNode("doc-\(doc.id)", layout: layout)
        let tab = layout.selectedTabID, surface = layout.activeSurface

        viewModel.moveSelectionUp(layout: layout)
        try await Task.sleep(for: SidebarViewModel.pageFollowDelay * 3)
        #expect(viewModel.findNode(id: viewModel.selectedNodeID!)?.isDirectory == true)
        #expect(layout.selectedTabID == tab)
        #expect(layout.activeSurface == surface)
    }

    // MARK: - Drag to move

    @Test func movingManagedItemsValidatesAndMoves() async throws {
        let (metadataStore, _, provider, viewModel, _, tempDir) = makeTestHarness()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let a = try await provider.createSubfolder(name: "A", in: .rootLibrary)
        let b = try await provider.createSubfolder(name: "B", in: .rootLibrary)
        let child = try await provider.createSubfolder(name: "Child", in: b)
        let doc = try await provider.createDocument(name: "Doc", kind: .markdown, initialContent: Data(), in: .rootLibrary)
        await viewModel.loadData()
        viewModel.expandedFolderIDs.formUnion(viewModel.allNodes.map(\.id))

        func node(_ name: String) throws -> SidebarTreeNode { try #require(viewModel.allNodes.first { $0.name == name }) }

        // Rejected: into itself, into a descendant, where it already is, onto Trash.
        #expect(viewModel.moveCheck(of: try node("B"), to: b) == .invalid)
        #expect(viewModel.moveCheck(of: try node("B"), to: child) == .invalid)
        #expect(viewModel.moveCheck(of: try node("Doc"), to: .rootLibrary) == .invalid)
        #expect(viewModel.moveCheck(of: try node("Doc"), to: .trash) == .invalid)
        #expect(viewModel.moveCheck(of: try node("Doc"), to: a) == .allowed)

        await viewModel.move(try node("Doc"), to: a)
        let docID = try #require(doc.sourceID)
        let moved = try #require(try await metadataStore.fetchDocument(id: docID))
        #expect(moved.folderID == a.folderID)

        await viewModel.move(try node("B"), to: a)
        let bID = try #require(b.folderID)
        let bRecord = try #require(try await metadataStore.fetchFolder(id: bID))
        #expect(bRecord.parentFolderID == a.folderID)
    }

    @Test func movingWithinLinkedFolderKeepsSourceAndRejectsCrossStorage() async throws {
        let (metadataStore, _, provider, viewModel, _, tempDir) = makeTestHarness()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let root = tempDir.appendingPathComponent("linked", isDirectory: true)
        try FileManager.default.createDirectory(at: root.appendingPathComponent("dest"), withIntermediateDirectories: true)
        try "x".write(to: root.appendingPathComponent("note.md"), atomically: true, encoding: .utf8)
        let linked = try await metadataStore.createLinkedFolder(BindLinkedFolderRecord(
            name: "L", url: root, bookmarkData: try BindSecurityScopedBookmark.createBookmark(for: root)))
        try await SourceReconciler(store: metadataStore).fullReconcile(folder: linked)
        let managed = try await provider.createSubfolder(name: "M", in: .rootLibrary)

        await viewModel.loadData()
        viewModel.expandedFolderIDs.formUnion(viewModel.allNodes.map(\.id))
        let note = try #require(viewModel.allNodes.first { $0.name == "note" })
        let sourceID = try #require(note.storageItem?.sourceID)
        let dest = ActiveStorageLocation.linkedFolder(folder: linked, subpath: "dest")

        #expect(viewModel.moveCheck(of: note, to: .linkedFolder(folder: linked, subpath: nil)) == .invalid)
        #expect(viewModel.moveCheck(of: note, to: managed) == .crossStorage)
        #expect(viewModel.moveCheck(of: note, to: dest) == .allowed)

        await viewModel.move(note, to: dest)
        let row = try #require(try await metadataStore.fetchSource(id: sourceID))
        #expect(row.relPath == "dest/note.md")
    }

    // MARK: - Tabs follow renames

    @Test func openTabsFollowExternalRenameButNotOtherTabs() async throws {
        let (metadataStore, _, provider, _, layout, tempDir) = makeTestHarness()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let root = tempDir.appendingPathComponent("linked", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try "a".write(to: root.appendingPathComponent("old.md"), atomically: true, encoding: .utf8)
        try "b".write(to: root.appendingPathComponent("other.md"), atomically: true, encoding: .utf8)
        let linked = try await metadataStore.createLinkedFolder(BindLinkedFolderRecord(
            name: "L", url: root, bookmarkData: try BindSecurityScopedBookmark.createBookmark(for: root)))
        let reconciler = SourceReconciler(store: metadataStore)
        try await reconciler.fullReconcile(folder: linked)

        let items = try await provider.listItems(in: .linkedFolder(folder: linked, subpath: nil))
        let old = try #require(items.first { $0.name == "old" })
        let other = try #require(items.first { $0.name == "other" })
        let oldTab = layout.openTab(for: old)
        let otherTab = layout.openTab(for: other)
        let otherURL = otherTab.fileURL

        try FileManager.default.moveItem(at: root.appendingPathComponent("old.md"), to: root.appendingPathComponent("new.md"))
        try await reconciler.fullReconcile(folder: linked)
        await layout.refreshTabs(using: provider)

        let updated = try #require(layout.tabs.first { $0.id == oldTab.id })
        #expect(updated.title == "new")
        #expect(updated.fileURL?.lastPathComponent == "new.md")
        #expect(layout.tabs.first { $0.id == otherTab.id }?.fileURL == otherURL)

        // A missing file keeps its tab untouched.
        try FileManager.default.removeItem(at: root.appendingPathComponent("new.md"))
        try await reconciler.fullReconcile(folder: linked)
        await layout.refreshTabs(using: provider)
        #expect(layout.tabs.first { $0.id == oldTab.id }?.title == "new")
    }

    // MARK: - 1. Format-Specific SF Symbols

    @Test func formatSpecificSFSymbols() {
        #expect(DocumentKind.markdown.sidebarIcon == "doc.text")
        #expect(DocumentKind.pdf.sidebarIcon == "doc.richtext")
        #expect(DocumentKind.excalidraw.sidebarIcon == "pencil.and.outline")
        #expect(DocumentKind.html.sidebarIcon == "globe")
        #expect(DocumentKind.plainText.sidebarIcon == "text.alignleft")
        #expect(DocumentKind.untitled.sidebarIcon == "text.alignleft")

        // Root workspace and folder icons
        let rootNode = SidebarTreeNode(
            id: "root-library",
            name: "Bind Library",
            kind: .rootWorkspace,
            documentKind: .library,
            isDirectory: true
        )
        #expect(rootNode.isRoot == true)
        #expect(rootNode.iconName == "building.columns.fill")

        let folderRecord = BindFolderRecord(name: "Projects")
        let folderNode = SidebarTreeNode(
            id: "folder-\(folderRecord.id.uuidString)",
            name: folderRecord.name,
            kind: .managedFolder(folderRecord),
            documentKind: .plainText,
            isDirectory: true
        )
        #expect(folderNode.isFolder == true)
        #expect(folderNode.iconName == "folder.fill")
    }

    // MARK: - 2. Mode Switching (Library, Recents, Trash)

    @Test func sidebarModeSwitching() async throws {
        let (metadataStore, _, provider, viewModel, layout, tempDir) = makeTestHarness()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        // Create 2 normal documents and 1 trashed document
        let active1 = try await provider.createDocument(
            name: "Active Doc 1",
            kind: .markdown,
            initialContent: Data(),
            in: .rootLibrary
        )
        let active2 = try await provider.createDocument(
            name: "Active Doc 2",
            kind: .pdf,
            initialContent: Data(),
            in: .rootLibrary
        )
        // Recents lists opened files (FS-7): opening is what puts a document there.
        try await metadataStore.markOpened(sourceID: try #require(active1.sourceID))
        try await metadataStore.markOpened(sourceID: try #require(active2.sourceID))

        let trashedDoc = try await provider.createDocument(
            name: "Old Draft",
            kind: .plainText,
            initialContent: Data(),
            in: .rootLibrary
        )
        try await metadataStore.setTrashStatus(for: UUID(uuidString: trashedDoc.id)!, inTrash: true)

        await viewModel.loadData()

        // Mode 1: Library Mode
        viewModel.mode = .library
        #expect(viewModel.mode.icon == "folder.fill")
        let libraryNodes = viewModel.visibleNodes
        #expect(libraryNodes.contains { $0.id == "root-library" })
        #expect(libraryNodes.contains { $0.name == "Active Doc 1" && $0.documentKind == .markdown })
        #expect(libraryNodes.contains { $0.name == "Active Doc 2" && $0.documentKind == .pdf })
        #expect(!libraryNodes.contains { $0.name == "Old Draft" })

        // Mode 2: Recents Mode
        viewModel.mode = .recents
        #expect(viewModel.mode.icon == "clock")
        let recentNodes = viewModel.visibleNodes
        #expect(!recentNodes.contains { $0.id == "root-library" })
        #expect(recentNodes.contains { $0.name == "Active Doc 1" })
        #expect(recentNodes.contains { $0.name == "Active Doc 2" })
        #expect(!recentNodes.contains { $0.name == "Old Draft" })

        // Mode 3: Trash Mode
        viewModel.mode = .trash
        #expect(viewModel.mode.icon == "trash")
        let trashNodes = viewModel.visibleNodes
        #expect(trashNodes.count == 1)
        #expect(trashNodes.first?.name == "Old Draft")
        #expect(!trashNodes.contains { $0.name == "Active Doc 1" })
    }

    // MARK: - 3. Expandable Outline Tree Hierarchy & Disclosure Chevrons

    @Test func outlineTreeHierarchyAndDisclosureChevrons() async throws {
        let (_, _, provider, viewModel, _, tempDir) = makeTestHarness()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        // Root Folder: Engineering
        let engLocation = try await provider.createSubfolder(name: "Engineering", in: .rootLibrary)
        let engFolderID = try #require(engLocation.folderID)

        // Nested Subfolder: Frontend
        let frontendLocation = try await provider.createSubfolder(name: "Frontend", in: engLocation)
        let frontendFolderID = try #require(frontendLocation.folderID)

        // Document in Frontend: App.swift
        _ = try await provider.createDocument(
            name: "AppNotes",
            kind: .markdown,
            initialContent: Data(),
            in: frontendLocation
        )

        // Document in Root
        _ = try await provider.createDocument(
            name: "RootReadme",
            kind: .markdown,
            initialContent: Data(),
            in: .rootLibrary
        )

        await viewModel.loadData()

        let engNodeID = "folder-\(engFolderID.uuidString)"
        let frontendNodeID = "folder-\(frontendFolderID.uuidString)"

        // Initially, root-library is expanded, but Engineering is collapsed
        #expect(viewModel.isExpanded("root-library") == true)
        #expect(viewModel.isExpanded(engNodeID) == false)

        var visible = viewModel.visibleNodes
        #expect(visible.contains { $0.id == "root-library" && $0.depth == 0 })
        #expect(visible.contains { $0.id == engNodeID && $0.depth == 1 })
        #expect(visible.contains { $0.name == "RootReadme" && $0.depth == 1 })
        // Subfolder and its document should NOT be visible while Engineering is collapsed
        #expect(!visible.contains { $0.id == frontendNodeID })
        #expect(!visible.contains { $0.name == "AppNotes" })

        // Expand Engineering
        viewModel.expand(engNodeID)
        #expect(viewModel.isExpanded(engNodeID) == true)

        visible = viewModel.visibleNodes
        #expect(visible.contains { $0.id == frontendNodeID && $0.depth == 2 })
        // Frontend subfolder is collapsed, so AppNotes is still hidden
        #expect(!visible.contains { $0.name == "AppNotes" })

        // Expand Frontend
        viewModel.expand(frontendNodeID)
        visible = viewModel.visibleNodes
        #expect(visible.contains { $0.name == "AppNotes" && $0.depth == 3 })

        // Collapse Engineering -> hides Frontend and AppNotes
        viewModel.collapse(engNodeID)
        visible = viewModel.visibleNodes
        #expect(!visible.contains { $0.id == frontendNodeID })
        #expect(!visible.contains { $0.name == "AppNotes" })
    }

    // MARK: - 4. Live Text Filtering & Auto-Expansion of Ancestors

    @Test func liveTextFilteringAutoExpandsAncestors() async throws {
        let (_, _, provider, viewModel, _, tempDir) = makeTestHarness()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        // Hierarchy: Root -> Research -> DeepLearning -> VisionTransformer.md
        let researchLoc = try await provider.createSubfolder(name: "Research", in: .rootLibrary)
        let deepLearningLoc = try await provider.createSubfolder(name: "DeepLearning", in: researchLoc)
        _ = try await provider.createDocument(
            name: "VisionTransformer",
            kind: .markdown,
            initialContent: Data(),
            in: deepLearningLoc
        )
        _ = try await provider.createDocument(
            name: "UnrelatedFile",
            kind: .plainText,
            initialContent: Data(),
            in: .rootLibrary
        )

        await viewModel.loadData()

        // Engineering and DeepLearning are collapsed initially
        let researchNodeID = "folder-\(researchLoc.folderID!.uuidString)"
        #expect(viewModel.expandedFolderIDs.contains(researchNodeID) == false)

        // Filter for "Vision"
        viewModel.filterText = "Vision"
        let filtered = viewModel.visibleNodes

        // VisionTransformer is matched, and its ancestors (DeepLearning, Research, Bind Library) are included
        #expect(filtered.contains { $0.name == "VisionTransformer" })
        #expect(filtered.contains { $0.name == "DeepLearning" })
        #expect(filtered.contains { $0.name == "Research" })
        #expect(filtered.contains { $0.name == "Bind Library" })
        #expect(!filtered.contains { $0.name == "UnrelatedFile" })

        // Clear filter: normal collapse state restored
        viewModel.filterText = ""
        let unfiltered = viewModel.visibleNodes
        #expect(!unfiltered.contains { $0.name == "VisionTransformer" })
        #expect(unfiltered.contains { $0.name == "UnrelatedFile" })
    }

    // MARK: - 5. Keyboard Navigation (Arrows & Return)

    @Test func keyboardNavigationArrowsAndReturn() async throws {
        let (_, _, provider, viewModel, layout, tempDir) = makeTestHarness()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        // Setup: Root -> FolderA -> FileA.md
        let folderA = try await provider.createSubfolder(name: "FolderA", in: .rootLibrary)
        let fileA = try await provider.createDocument(name: "FileA", kind: .markdown, initialContent: Data(), in: folderA)
        let rootFile = try await provider.createDocument(name: "RootFile", kind: .pdf, initialContent: Data(), in: .rootLibrary)

        await viewModel.loadData()

        let folderNodeID = "folder-\(folderA.folderID!.uuidString)"

        // 1. Initial selection is root-library
        #expect(viewModel.selectedNodeID == "root-library")

        // 2. Down Arrow moves selection to next visible node (FolderA; the Inbox sits above the library)
        viewModel.moveSelectionDown(layout: layout)
        #expect(viewModel.selectedNodeID == folderNodeID)

        // 3. Right Arrow on collapsed FolderA expands it
        #expect(viewModel.isExpanded(folderNodeID) == false)
        viewModel.handleRightArrow(layout: layout)
        #expect(viewModel.isExpanded(folderNodeID) == true)
        #expect(viewModel.selectedNodeID == folderNodeID)

        // 4. Right Arrow on already-expanded FolderA moves selection to first child (FileA)
        viewModel.handleRightArrow(layout: layout)
        #expect(viewModel.selectedNodeID == "doc-\(fileA.id)")

        // 5. Left Arrow on document jumps to parent folder (FolderA)
        viewModel.handleLeftArrow(layout: layout)
        #expect(viewModel.selectedNodeID == folderNodeID)

        // 6. Left Arrow on expanded FolderA collapses it
        viewModel.handleLeftArrow(layout: layout)
        #expect(viewModel.isExpanded(folderNodeID) == false)

        // 7. Left Arrow on collapsed FolderA jumps to root workspace
        viewModel.handleLeftArrow(layout: layout)
        #expect(viewModel.selectedNodeID == "root-library")

        // 8. Down arrow to RootFile and Return key to open tab
        // Expand root and move down
        viewModel.moveSelectionDown(layout: layout) // FolderA
        viewModel.moveSelectionDown(layout: layout) // RootFile
        #expect(viewModel.selectedNodeID == "doc-\(rootFile.id)")

        let tabCountBefore = layout.tabs.count
        viewModel.handleReturn(layout: layout)
        #expect(layout.tabs.count == tabCountBefore + 1)
        #expect(layout.activeTab?.title == "RootFile")
        #expect(layout.activeTab?.documentKind == .pdf)
    }

    // MARK: - 6. Interaction & Tab Model: Folders vs Documents

    @Test func interactionAndTabModelFolderDoesNotSpamTabs() async throws {
        let (_, _, provider, viewModel, layout, tempDir) = makeTestHarness()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let folder = try await provider.createSubfolder(name: "Notebook", in: .rootLibrary)
        let doc = try await provider.createDocument(name: "Entry", kind: .markdown, initialContent: Data(), in: folder)

        await viewModel.loadData()

        let folderNodeID = "folder-\(folder.folderID!.uuidString)"
        let docNodeID = "doc-\(doc.id)"
        let initialTabCount = layout.tabs.count

        // 1. Clicking a folder: selects active folder for Project View, does NOT open tab
        viewModel.selectNode(folderNodeID, layout: layout)
        #expect(layout.tabs.count == initialTabCount)
        if case .managedFolder(let record) = layout.selectedStorageLocation {
            #expect(record.id == folder.folderID)
        } else {
            Issue.record("Expected layout.selectedStorageLocation to be .managedFolder")
        }

        // 2. Activating (clicking) a document: opens editor tab via layout.openTab(...)
        viewModel.activateNode(docNodeID, layout: layout)
        #expect(layout.tabs.count == initialTabCount + 1)
        #expect(layout.activeTab?.title == "Entry")
        #expect(layout.activeTab?.documentKind == .markdown)

        // 3. Activating the same document again: switches to existing tab without duplicating!
        viewModel.activateNode(docNodeID, layout: layout)
        #expect(layout.tabs.count == initialTabCount + 1)
        #expect(layout.activeTab?.title == "Entry")
    }

    // MARK: - 7. CRUD Operations in Sidebar

    @Test func sidebarCRUDOperations() async throws {
        let (_, _, _, viewModel, layout, tempDir) = makeTestHarness()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        await viewModel.loadData()

        // 1. Create Folder
        let createdFolderLoc = try await viewModel.createFolder(name: "Science")
        #expect(createdFolderLoc.displayName == "Science")
        #expect(viewModel.managedFolders.contains { $0.name == "Science" })

        // 2. Create Note inside folder
        let createdDoc = try await viewModel.createDocument(
            name: "Physics",
            kind: .markdown,
            in: createdFolderLoc,
            layout: layout
        )
        #expect(createdDoc.name == "Physics")
        #expect(viewModel.managedDocuments.contains { $0.name == "Physics" })
        #expect(layout.activeTab?.title == "Physics")

        // 3. Rename Note
        let docNode = try #require(viewModel.findNode(id: "doc-\(createdDoc.id)"))
        try await viewModel.rename(node: docNode, to: "Quantum Physics")
        #expect(viewModel.managedDocuments.contains { $0.name == "Quantum Physics" })

        // 4. Move Note to Trash
        let updatedDocNode = try #require(viewModel.findNode(id: "doc-\(createdDoc.id)"))
        try await viewModel.moveToTrash(node: updatedDocNode)
        #expect(!viewModel.managedDocuments.filter { !$0.inTrash }.contains { $0.name == "Quantum Physics" })
        #expect(viewModel.trashedDocuments.contains { $0.name == "Quantum Physics" })

        // 5. Restore Note from Trash
        let trashedUUID = UUID(uuidString: createdDoc.id)!
        try await viewModel.restoreFromTrash(documentID: trashedUUID)
        #expect(viewModel.managedDocuments.filter { !$0.inTrash }.contains { $0.name == "Quantum Physics" })
        #expect(viewModel.trashedDocuments.isEmpty)

        // 6. Move back to Trash and Empty Trash
        let restoredDocNode = try #require(viewModel.findNode(id: "doc-\(createdDoc.id)"))
        try await viewModel.moveToTrash(node: restoredDocNode)
        #expect(viewModel.trashedDocuments.count == 1)

        try await viewModel.emptyTrash()
        #expect(viewModel.trashedDocuments.isEmpty)
    }

    // MARK: - 8. Linked Folder Addition & Display

    @Test func linkedFolderAdditionAndDisplay() async throws {
        let (_, _, _, viewModel, _, tempDir) = makeTestHarness()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        // Create an external directory
        let externalVault = tempDir.appendingPathComponent("ExternalVault", isDirectory: true)
        try FileManager.default.createDirectory(at: externalVault, withIntermediateDirectories: true)
        let noteFile = externalVault.appendingPathComponent("ObsidianNote.md")
        try "External note text".write(to: noteFile, atomically: true, encoding: .utf8)

        // Add linked folder
        try await viewModel.addLinkedFolder(url: externalVault)
        #expect(viewModel.linkedFolders.contains { $0.name == "ExternalVault" })

        // Verify linked folder in visible nodes
        viewModel.mode = .library
        let visible = viewModel.visibleNodes
        let linkedNode = try #require(visible.first { $0.name == "ExternalVault" })
        #expect(linkedNode.isLinked == true)
        #expect(linkedNode.iconName == "folder.badge.gearshape")
    }

    // MARK: - 9. Recents Mode Activation & Keyboard Navigation

    @Test func recentsModeActivationAndKeyboardNavigation() async throws {
        let (metadataStore, _, provider, viewModel, layout, tempDir) = makeTestHarness()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let doc1 = try await provider.createDocument(name: "Recent1", kind: .markdown, initialContent: Data(), in: .rootLibrary)
        let doc2 = try await provider.createDocument(name: "Recent2", kind: .pdf, initialContent: Data(), in: .rootLibrary)
        // Recents is ordered by last opened (FS-7), not by last updated.
        try await metadataStore.markOpened(sourceID: try #require(doc1.sourceID))
        try await Task.sleep(for: .milliseconds(5))
        try await metadataStore.markOpened(sourceID: try #require(doc2.sourceID))

        await viewModel.loadData()

        // Switch to recents using setMode
        viewModel.setMode(.recents, layout: layout)
        #expect(viewModel.mode == .recents)
        #expect(viewModel.selectedNodeID == "recent-\(doc2.id)") // Most recently opened is first

        let tabCountBefore = layout.tabs.count

        // 1. Activating a recent document opens an editor tab (previously broken due to findNode bug)
        let recentNodeID = "recent-\(doc2.id)"
        viewModel.activateNode(recentNodeID, layout: layout)
        #expect(layout.tabs.count == tabCountBefore + 1)
        #expect(layout.activeTab?.title == "Recent2")
        #expect(layout.activeTab?.documentKind == .pdf)

        // 2. Keyboard navigation in Recents mode
        viewModel.moveSelectionDown(layout: layout)
        #expect(viewModel.selectedNodeID == "recent-\(doc1.id)")

        // Return key opens editor tab for selected recent item
        viewModel.handleReturn(layout: layout)
        #expect(layout.tabs.count == tabCountBefore + 2)
        #expect(layout.activeTab?.title == "Recent1")
    }

    // MARK: - 10. Trash Mode Safety & Location Synchronization

    @Test func trashModeSafetyAndLocationSync() async throws {
        let (metadataStore, _, provider, viewModel, layout, tempDir) = makeTestHarness()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let doc = try await provider.createDocument(name: "Discarded", kind: .markdown, initialContent: Data(), in: .rootLibrary)
        try await metadataStore.setTrashStatus(for: UUID(uuidString: doc.id)!, inTrash: true)

        await viewModel.loadData()

        // Switching mode to Trash sets layout.selectedStorageLocation to .trash
        viewModel.setMode(.trash, layout: layout)
        #expect(viewModel.mode == .trash)
        #expect(layout.selectedStorageLocation == .trash)

        let initialTabCount = layout.tabs.count

        // Activating a document in Trash mode must NOT open an editor tab
        let trashNodeID = "trash-\(doc.id)"
        viewModel.activateNode(trashNodeID, layout: layout)
        #expect(layout.tabs.count == initialTabCount)

        // Switching back to Library mode restores library location
        viewModel.setMode(.library, layout: layout)
        #expect(viewModel.mode == .library)
        #expect(layout.selectedStorageLocation == .rootLibrary)
    }

    // MARK: - 11. Creating Item in Trash Mode Defaults to Library

    @Test func createItemInTrashModeDefaultsToLibrary() async throws {
        let (_, _, _, viewModel, layout, tempDir) = makeTestHarness()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        await viewModel.loadData()
        viewModel.setMode(.trash, layout: layout)
        #expect(viewModel.mode == .trash)

        // Creating document while in Trash mode must safely redirect to root library and switch mode to .library
        let created = try await viewModel.createDocument(name: "RecoveredThought", kind: .markdown, layout: layout)
        #expect(viewModel.mode == .library)
        #expect(viewModel.isExpanded("root-library") == true)
        #expect(created.name == "RecoveredThought")
        #expect(layout.activeTab?.title == "RecoveredThought")
    }

    // MARK: - 12. Create Document Inside Collapsed Folder Auto-Expands Parent

    @Test func createDocumentInsideCollapsedFolderAutoExpandsParent() async throws {
        let (_, _, provider, viewModel, layout, tempDir) = makeTestHarness()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let folderLoc = try await provider.createSubfolder(name: "CollapsedFolder", in: .rootLibrary)
        let folderID = try #require(folderLoc.folderID)
        let folderNodeID = "folder-\(folderID.uuidString)"

        await viewModel.loadData()
        viewModel.collapse(folderNodeID)
        #expect(viewModel.isExpanded(folderNodeID) == false)

        // Create doc in collapsed folder
        let doc = try await viewModel.createDocument(name: "NestedDoc", kind: .markdown, in: folderLoc, layout: layout)

        // Parent folder must now be auto-expanded
        #expect(viewModel.isExpanded(folderNodeID) == true)
        let visible = viewModel.visibleNodes
        #expect(visible.contains { $0.id == "doc-\(doc.id)" })
    }

    // MARK: - 13. Rename Document Updates Open Tab Title

    @Test func renameDocumentUpdatesOpenTabTitle() async throws {
        let (_, _, _, viewModel, layout, tempDir) = makeTestHarness()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        await viewModel.loadData()

        let doc = try await viewModel.createDocument(name: "InitialDraft", kind: .markdown, layout: layout)
        #expect(layout.activeTab?.title == "InitialDraft")

        let docNode = try #require(viewModel.findNode(id: "doc-\(doc.id)"))
        try await viewModel.rename(node: docNode, to: "FinalManuscript", layout: layout)

        // Tab title in layout must be synchronized
        #expect(layout.activeTab?.title == "FinalManuscript")
    }

    // MARK: - 14. Permanent Deletion Cleans Physical Files From Disk

    @Test func permanentDeletionCleansPhysicalFilesFromDisk() async throws {
        let (metadataStore, contentStorage, provider, viewModel, layout, tempDir) = makeTestHarness()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let doc = try await provider.createDocument(
            name: "SecretFile",
            kind: .markdown,
            initialContent: "Classified data".data(using: .utf8)!,
            in: .rootLibrary
        )
        let docUUID = try #require(UUID(uuidString: doc.id))
        let physicalFile = contentStorage.documentURL(id: docUUID, ext: "md")

        #expect(FileManager.default.fileExists(atPath: physicalFile.path) == true)

        // Move to trash
        try await metadataStore.setTrashStatus(for: docUUID, inTrash: true)
        await viewModel.loadData()

        // Permanently delete
        try await viewModel.permanentlyDelete(documentID: docUUID)

        // Both DB record AND physical disk payload must be removed
        let fetchedDoc = try await metadataStore.fetchDocument(id: docUUID)
        #expect(fetchedDoc == nil)
        #expect(FileManager.default.fileExists(atPath: physicalFile.path) == false)
    }

    // MARK: - 15. Live Text Filtering Matching Folder Includes Descendants

    @Test func liveTextFilteringMatchingFolderIncludesDescendants() async throws {
        let (_, _, provider, viewModel, _, tempDir) = makeTestHarness()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let aiFolder = try await provider.createSubfolder(name: "ArtificialIntelligence", in: .rootLibrary)
        _ = try await provider.createDocument(name: "Backpropagation", kind: .markdown, initialContent: Data(), in: aiFolder)
        _ = try await provider.createDocument(name: "CookingRecipe", kind: .plainText, initialContent: Data(), in: .rootLibrary)

        await viewModel.loadData()

        // Search for folder name
        viewModel.filterText = "Intelligence"
        let visible = viewModel.visibleNodes

        #expect(visible.contains { $0.name == "ArtificialIntelligence" })
        // Descendant document must be included so user can see folder contents
        #expect(visible.contains { $0.name == "Backpropagation" })
        #expect(!visible.contains { $0.name == "CookingRecipe" })
    }

    // MARK: - 16. Linked Subdirectory Rename & Delete

    @Test func linkedSubdirectoryRenameAndDelete() async throws {
        let (_, _, provider, viewModel, _, tempDir) = makeTestHarness()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let externalDir = tempDir.appendingPathComponent("VaultRoot", isDirectory: true)
        try FileManager.default.createDirectory(at: externalDir, withIntermediateDirectories: true)

        try await viewModel.addLinkedFolder(url: externalDir)
        let linkedFolder = try #require(viewModel.linkedFolders.first { $0.name == "VaultRoot" })

        // Create subfolder inside linked folder
        let subfolderLoc = try await provider.createSubfolder(name: "SubNotes", in: .linkedFolder(folder: linkedFolder, subpath: nil))
        let subfolderURL = externalDir.appendingPathComponent("SubNotes")
        #expect(FileManager.default.fileExists(atPath: subfolderURL.path) == true)

        await viewModel.loadData()
        let linkedNodeID = "linked-\(linkedFolder.id.uuidString)"
        viewModel.expand(linkedNodeID)

        // Rename subdirectory
        let subNode = try #require(viewModel.visibleNodes.first { $0.name == "SubNotes" })
        try await viewModel.rename(node: subNode, to: "ArchivedNotes")

        let renamedURL = externalDir.appendingPathComponent("ArchivedNotes")
        #expect(FileManager.default.fileExists(atPath: renamedURL.path) == true)
        #expect(FileManager.default.fileExists(atPath: subfolderURL.path) == false)

        // Delete subdirectory
        await viewModel.loadData()
        let renamedNode = try #require(viewModel.visibleNodes.first { $0.name == "ArchivedNotes" })
        try await viewModel.moveToTrash(node: renamedNode)

        #expect(FileManager.default.fileExists(atPath: renamedURL.path) == false)
    }
}
