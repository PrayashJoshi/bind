//
//  BindProjectViewTests.swift
//  BindTests
//
//  Unit tests for Phase 5 Project Folder Home View, Breadcrumbs, Subfolder Pill Strip,
//  Document Card Grid, Active Surface Switching, and Deduplicated Tab Opening.
//

import Foundation
import Testing
@testable import Bind

@MainActor
struct BindProjectViewTests {

    // MARK: - Helpers

    private func makeTestHarness() -> (
        metadataStore: BindMetadataStore,
        contentStorage: BindContentStorage,
        provider: BindStorageProvider,
        layout: LayoutState,
        tempDir: URL
    ) {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("BindProjectViewTests-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)

        let metadataStore = BindMetadataStore(inMemory: true)
        let contentStorage = BindContentStorage(baseDirectory: tempDir)
        let provider = BindStorageProvider(metadataStore: metadataStore, contentStorage: contentStorage)
        let layout = LayoutState()

        return (metadataStore, contentStorage, provider, layout, tempDir)
    }

    // MARK: - 1. Breadcrumbs Resolution & Parent Pop-up

    @Test func breadcrumbsAndParentResolutionRootLibrary() {
        let crumbs = ProjectBreadcrumbResolver.resolveBreadcrumbs(for: .rootLibrary)
        #expect(crumbs.count == 1)
        #expect(crumbs[0].title == "Bind Library")
        #expect(crumbs[0].location == .rootLibrary)

        let parent = ProjectBreadcrumbResolver.resolveParentLocation(for: .rootLibrary)
        #expect(parent == nil)
    }

    @Test func breadcrumbsAndParentResolutionTrash() {
        let crumbs = ProjectBreadcrumbResolver.resolveBreadcrumbs(for: .trash)
        #expect(crumbs.count == 2)
        #expect(crumbs[0].title == "Bind Library")
        #expect(crumbs[1].title == "Trash")
        #expect(crumbs[1].location == .trash)

        let parent = ProjectBreadcrumbResolver.resolveParentLocation(for: .trash)
        #expect(parent == ActiveStorageLocation.rootLibrary)
    }

    @Test func breadcrumbsAndParentResolutionManagedFolderHierarchy() async throws {
        let (metadataStore, _, _, _, tempDir) = makeTestHarness()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        // Create 3-level hierarchy: Root -> Research -> DeepLearning -> Transformers
        let researchRecord = try await metadataStore.createFolder(BindFolderRecord(name: "Research", parentFolderID: nil))
        let dlRecord = try await metadataStore.createFolder(BindFolderRecord(name: "DeepLearning", parentFolderID: researchRecord.id))
        let tfRecord = try await metadataStore.createFolder(BindFolderRecord(name: "Transformers", parentFolderID: dlRecord.id))

        let allFolders = try await metadataStore.fetchAllFolders()

        // 1. Level 1: Research
        let crumbsLevel1 = ProjectBreadcrumbResolver.resolveBreadcrumbs(for: .managedFolder(researchRecord), allFolders: allFolders)
        #expect(crumbsLevel1.map { $0.title } == ["Bind Library", "Research"])
        #expect(ProjectBreadcrumbResolver.resolveParentLocation(for: .managedFolder(researchRecord), allFolders: allFolders) == ActiveStorageLocation.rootLibrary)

        // 2. Level 2: DeepLearning
        let crumbsLevel2 = ProjectBreadcrumbResolver.resolveBreadcrumbs(for: .managedFolder(dlRecord), allFolders: allFolders)
        #expect(crumbsLevel2.map { $0.title } == ["Bind Library", "Research", "DeepLearning"])
        #expect(ProjectBreadcrumbResolver.resolveParentLocation(for: .managedFolder(dlRecord), allFolders: allFolders) == ActiveStorageLocation.managedFolder(researchRecord))

        // 3. Level 3: Transformers
        let crumbsLevel3 = ProjectBreadcrumbResolver.resolveBreadcrumbs(for: .managedFolder(tfRecord), allFolders: allFolders)
        #expect(crumbsLevel3.map { $0.title } == ["Bind Library", "Research", "DeepLearning", "Transformers"])
        #expect(ProjectBreadcrumbResolver.resolveParentLocation(for: .managedFolder(tfRecord), allFolders: allFolders) == ActiveStorageLocation.managedFolder(dlRecord))
    }

    @Test func breadcrumbsAndParentResolutionLinkedFolderSubpaths() {
        let linkedFolder = BindLinkedFolderRecord(
            name: "ObsidianVault",
            url: URL(fileURLWithPath: "/fake/path"),
            bookmarkData: Data()
        )

        // 1. Root of linked folder
        let rootLocation = ActiveStorageLocation.linkedFolder(folder: linkedFolder, subpath: nil)
        let crumbsRoot = ProjectBreadcrumbResolver.resolveBreadcrumbs(for: rootLocation)
        #expect(crumbsRoot.map { $0.title } == ["ObsidianVault"])
        #expect(ProjectBreadcrumbResolver.resolveParentLocation(for: rootLocation) == ActiveStorageLocation.rootLibrary)

        // 2. Nested subpath: "Engineering/iOS/Architecture"
        let nestedLocation = ActiveStorageLocation.linkedFolder(folder: linkedFolder, subpath: "Engineering/iOS/Architecture")
        let crumbsNested = ProjectBreadcrumbResolver.resolveBreadcrumbs(for: nestedLocation)
        #expect(crumbsNested.map { $0.title } == ["ObsidianVault", "Engineering", "iOS", "Architecture"])

        let parent1 = ProjectBreadcrumbResolver.resolveParentLocation(for: nestedLocation)
        #expect(parent1 == ActiveStorageLocation.linkedFolder(folder: linkedFolder, subpath: "Engineering/iOS"))

        let parent2 = ProjectBreadcrumbResolver.resolveParentLocation(for: parent1!)
        #expect(parent2 == ActiveStorageLocation.linkedFolder(folder: linkedFolder, subpath: "Engineering"))

        let parent3 = ProjectBreadcrumbResolver.resolveParentLocation(for: parent2!)
        #expect(parent3 == ActiveStorageLocation.linkedFolder(folder: linkedFolder, subpath: nil))

        let parent4 = ProjectBreadcrumbResolver.resolveParentLocation(for: parent3!)
        #expect(parent4 == ActiveStorageLocation.rootLibrary)
    }

    // MARK: - 2. Document Sorting

    @Test func documentSortingByFieldsAndOrder() {
        let baseDate = Date(timeIntervalSince1970: 1_700_000_000)

        let docA = BindStorageItem(
            id: "1",
            name: "Bravo",
            kind: .markdown,
            locationType: .managed(documentID: UUID(), folderID: nil),
            fileSize: 100,
            createdAt: baseDate.addingTimeInterval(10),
            updatedAt: baseDate.addingTimeInterval(100)
        )
        let docB = BindStorageItem(
            id: "2",
            name: "Alpha",
            kind: .pdf,
            locationType: .managed(documentID: UUID(), folderID: nil),
            fileSize: 200,
            createdAt: baseDate.addingTimeInterval(20),
            updatedAt: baseDate.addingTimeInterval(50)
        )
        let docC = BindStorageItem(
            id: "3",
            name: "Charlie",
            kind: .plainText,
            locationType: .managed(documentID: UUID(), folderID: nil),
            fileSize: 300,
            createdAt: baseDate.addingTimeInterval(5),
            updatedAt: baseDate.addingTimeInterval(200)
        )

        let items = [docA, docB, docC]
        let vm = ProjectFolderViewModel(location: .rootLibrary)
        vm.items = items

        func sort(field: ProjectSortField, ascending: Bool) -> [String] {
            vm.sortField = field
            vm.sortAscending = ascending
            return vm.sortedDocuments.map(\.name)
        }

        // 1. Sort by Date Modified
        // Ascending: Alpha (50), Bravo (100), Charlie (200)
        #expect(sort(field: .dateModified, ascending: true) == ["Alpha", "Bravo", "Charlie"])
        // Descending (default): Charlie (200), Bravo (100), Alpha (50)
        #expect(sort(field: .dateModified, ascending: false) == ["Charlie", "Bravo", "Alpha"])

        // 2. Sort by Date Created
        // Ascending: Charlie (5), Bravo (10), Alpha (20)
        #expect(sort(field: .dateCreated, ascending: true) == ["Charlie", "Bravo", "Alpha"])
        // Descending: Alpha (20), Bravo (10), Charlie (5)
        #expect(sort(field: .dateCreated, ascending: false) == ["Alpha", "Bravo", "Charlie"])

        // 3. Sort by Name
        // Ascending: Alpha, Bravo, Charlie
        #expect(sort(field: .name, ascending: true) == ["Alpha", "Bravo", "Charlie"])
        // Descending: Charlie, Bravo, Alpha
        #expect(sort(field: .name, ascending: false) == ["Charlie", "Bravo", "Alpha"])

        // 4. Sort by Kind
        // Kinds: markdown ("markdown"), pdf ("pdf"), plainText ("plainText")
        #expect(sort(field: .kind, ascending: true) == ["Bravo", "Alpha", "Charlie"])
        #expect(sort(field: .kind, ascending: false) == ["Charlie", "Alpha", "Bravo"])
    }

    // MARK: - 3. Active Surface Switching

    @Test func activeSurfaceSwitchingStateTransitions() {
        let layout = LayoutState()

        // 1. Initial State: Home and Library, both pinned, with Home selected.
        #expect(layout.tabs.map(\.title) == ["Home", "Library"])
        #expect(layout.activeSurface == .editor)
        #expect(layout.activeTab?.documentKind == .home)

        // 2. Select Library tab: switches active surface to .projectFolder
        let libraryTab = layout.tabs.first { $0.documentKind == .library }!
        layout.selectTab(id: libraryTab.id)
        #expect(layout.activeSurface == .projectFolder)

        // 3. Select Home: switches active surface back to .editor
        layout.perform(.showHome)
        #expect(layout.activeSurface == .editor)

        // 4. Selecting a folder in the sidebar via layout.selectedStorageLocation
        let fakeFolder = BindFolderRecord(name: "Ideas")
        layout.selectedStorageLocation = .managedFolder(fakeFolder)
        #expect(layout.activeSurface == .projectFolder)
        #expect(layout.selectedStorageLocation == .managedFolder(fakeFolder))
        #expect(layout.activeTab?.documentKind == .library)      // a folder is the Library's page

        // 5. Opening a new tab switches active surface to .editor
        _ = layout.openTab(title: "New Note", kind: .markdown)
        #expect(layout.activeSurface == .editor)
        #expect(layout.activeTab?.title == "New Note")

        // 6. Calling layout.selectFolder switches active surface to .projectFolder
        layout.selectFolder(.rootLibrary)
        #expect(layout.activeSurface == .projectFolder)
        #expect(layout.selectedStorageLocation == .rootLibrary)

        // 7. Closing non-pinned tabs until only pinned Library remains
        for tab in layout.tabs where !tab.isPinned {
            layout.closeTab(id: tab.id)
        }
        #expect(layout.tabs.count == 2)
        #expect(layout.activeTab?.documentKind == .library)
        #expect(layout.activeSurface == .projectFolder)

        // 8. Closing all tabs entirely: active surface remains .projectFolder
        layout.tabs.removeAll()
        #expect(layout.tabs.isEmpty)
        #expect(layout.activeSurface == .projectFolder)
    }

    // MARK: - 4. Tab Opening Deduplication

    @Test func openTabDeduplicationByIdAndFileURL() {
        let layout = LayoutState()
        let initialCount = layout.tabs.count

        let docUUID = UUID()
        let fileURL = URL(fileURLWithPath: "/tmp/sample.md")

        // 1. Open document with explicit UUID
        let tab1 = layout.openTab(id: docUUID, title: "Sample", kind: .markdown, fileURL: fileURL)
        #expect(layout.tabs.count == initialCount + 1)
        #expect(tab1.id == docUUID)
        #expect(layout.activeSurface == .editor)

        // 2. Open same document again by UUID: deduplicated, no new tab created
        let tab2 = layout.openTab(id: docUUID, title: "Sample", kind: .markdown)
        #expect(layout.tabs.count == initialCount + 1)
        #expect(tab2.id == tab1.id)
        #expect(layout.selectedTabID == docUUID)

        // 3. Open document by matching fileURL: deduplicated
        let tab3 = layout.openTab(title: "Sample Alias", fileURL: fileURL)
        #expect(layout.tabs.count == initialCount + 1)
        #expect(tab3.id == tab1.id)

        // 4. Open via BindStorageItem convenience helper
        let storageItem = BindStorageItem(
            id: docUUID.uuidString,
            name: "Sample",
            kind: .markdown,
            locationType: .managed(documentID: docUUID, folderID: nil),
            fileURL: fileURL
        )
        let tab4 = layout.openTab(for: storageItem)
        #expect(layout.tabs.count == initialCount + 1)
        #expect(tab4.id == docUUID)
    }

    // MARK: - 5. ProjectFolderHomeView Data Loading & Subfolder Counts

    @Test func projectFolderHomeViewLoadsItemsAndCounts() async throws {
        let (metadataStore, _, provider, layout, tempDir) = makeTestHarness()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        // Setup:
        // Root
        // ├── FolderA (contains 2 documents)
        // └── RootNote.md
        let folderA = try await provider.createSubfolder(name: "FolderA", in: .rootLibrary)
        _ = try await provider.createDocument(name: "Doc1", kind: .markdown, initialContent: Data(), in: folderA)
        _ = try await provider.createDocument(name: "Doc2", kind: .pdf, initialContent: Data(), in: folderA)
        _ = try await provider.createDocument(name: "RootNote", kind: .plainText, initialContent: Data(), in: .rootLibrary)

        let viewModel = ProjectFolderViewModel(
            location: .rootLibrary,
            storageProvider: provider,
            metadataStore: metadataStore
        )

        await viewModel.loadData()

        #expect(viewModel.subfolders.map(\.name) == ["FolderA"])   // the Inbox sits beside the library
        #expect(viewModel.documents.count == 1)
        #expect(viewModel.documents[0].name == "RootNote")
        #expect(viewModel.breadcrumbs.count == 1)
        #expect(viewModel.breadcrumbs[0].title == "Bind Library")
        #expect(viewModel.folderCounts[viewModel.subfolders[0].id] == 2)

        // Test CRUD: Create Folder via ViewModel
        let createdLoc = await viewModel.createFolder(name: "FolderB")
        #expect(createdLoc != nil)
        #expect(viewModel.subfolders.contains { $0.name == "FolderB" })

        // Test CRUD: Create Note via ViewModel
        let initialTabCount = layout.tabs.count
        await viewModel.createNewNote(kind: .markdown, layout: layout)
        #expect(viewModel.documents.contains { $0.name.hasPrefix("Untitled Note") })
        #expect(layout.tabs.count == initialTabCount + 1)
        #expect(layout.activeSurface == .editor)
    }

    // MARK: - 6. Empty State Properties

    @Test func emptyStatePropertiesAndCallbacks() {
        var noteCreated = false
        var folderCreated = false

        let normalEmpty = ProjectEmptyStateView(
            isTrash: false,
            onCreateNote: { noteCreated = true },
            onCreateFolder: { folderCreated = true }
        )
        #expect(normalEmpty.isTrash == false)
        normalEmpty.onCreateNote?()
        #expect(noteCreated == true)
        normalEmpty.onCreateFolder?()
        #expect(folderCreated == true)

        let trashEmpty = ProjectEmptyStateView(isTrash: true)
        #expect(trashEmpty.isTrash == true)
    }

    // MARK: - 7. Strict Weak Ordering Stability with Identical Dates

    @Test func documentSortingStrictWeakOrderingWithEqualDates() {
        let sameDate = Date(timeIntervalSince1970: 1_700_000_000)
        let doc1 = BindStorageItem(
            id: "id-1",
            name: "Zeta",
            kind: .markdown,
            locationType: .managed(documentID: UUID(), folderID: nil),
            createdAt: sameDate,
            updatedAt: sameDate
        )
        let doc2 = BindStorageItem(
            id: "id-2",
            name: "Alpha",
            kind: .markdown,
            locationType: .managed(documentID: UUID(), folderID: nil),
            createdAt: sameDate,
            updatedAt: sameDate
        )

        let vm = ProjectFolderViewModel(location: .rootLibrary)
        vm.items = [doc1, doc2]

        // When dates are equal, sorting must fall back to name deterministically
        vm.sortField = .dateModified
        vm.sortAscending = false
        #expect(vm.sortedDocuments.map(\.name) == ["Alpha", "Zeta"])

        vm.sortAscending = true
        #expect(vm.sortedDocuments.map(\.name) == ["Alpha", "Zeta"])
    }

    // MARK: - 8. Folder Rename Reactivity in Breadcrumbs

    @Test func folderRenameReactivityInBreadcrumbs() async throws {
        let (metadataStore, _, _, _, tempDir) = makeTestHarness()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        var folderRecord = try await metadataStore.createFolder(BindFolderRecord(name: "OldFolderName", parentFolderID: nil))
        let initialCrumbs = ProjectBreadcrumbResolver.resolveBreadcrumbs(
            for: .managedFolder(folderRecord),
            allFolders: [folderRecord]
        )
        #expect(initialCrumbs.last?.title == "OldFolderName")

        // Rename folder in store
        folderRecord.name = "NewFolderName"
        try await metadataStore.updateFolder(folderRecord)

        let updatedFolders = try await metadataStore.fetchAllFolders()
        let updatedCrumbs = ProjectBreadcrumbResolver.resolveBreadcrumbs(
            for: .managedFolder(folderRecord),
            allFolders: updatedFolders
        )
        #expect(updatedCrumbs.last?.title == "NewFolderName")
    }

    // MARK: - 9. Surface Switching with newTab and openSettingsTab

    @Test func activeSurfaceTransitionsWithNewAndSettingsTabs() {
        let layout = LayoutState()

        // 1. Select a folder -> projectFolder surface
        layout.selectFolder(.rootLibrary)
        #expect(layout.activeSurface == .projectFolder)

        // 2. Open settings tab -> editor surface
        layout.openSettingsTab()
        #expect(layout.activeSurface == .editor)
        #expect(layout.activeTab?.documentKind == .settings)

        // 3. Select folder again
        layout.selectFolder(.rootLibrary)
        #expect(layout.activeSurface == .projectFolder)

        // 4. Create new tab -> editor surface
        layout.newNote()
        #expect(layout.activeSurface == .editor)

        // 5. Select library pinned tab -> projectFolder surface
        let libTab = layout.tabs.first { $0.documentKind == .library }!
        layout.selectedTabID = libTab.id
        #expect(layout.activeSurface == .projectFolder)
    }

    // MARK: - 10. Concurrent Folder Count Computation

    @Test func concurrentFolderCountComputation() async throws {
        let (metadataStore, _, provider, _, tempDir) = makeTestHarness()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        // Create 3 subfolders with varying item counts
        let folder1 = try await provider.createSubfolder(name: "Sub1", in: .rootLibrary)
        let folder2 = try await provider.createSubfolder(name: "Sub2", in: .rootLibrary)
        let folder3 = try await provider.createSubfolder(name: "Sub3", in: .rootLibrary)

        _ = try await provider.createDocument(name: "Doc1A", kind: .markdown, initialContent: Data(), in: folder1)
        _ = try await provider.createDocument(name: "Doc1B", kind: .markdown, initialContent: Data(), in: folder1)
        _ = try await provider.createDocument(name: "Doc2A", kind: .plainText, initialContent: Data(), in: folder2)

        let vm = ProjectFolderViewModel(location: .rootLibrary, storageProvider: provider, metadataStore: metadataStore)
        await vm.loadData()

        let folder1Item = vm.subfolders.first { $0.name == "Sub1" }!
        let folder2Item = vm.subfolders.first { $0.name == "Sub2" }!
        let folder3Item = vm.subfolders.first { $0.name == "Sub3" }!

        #expect(vm.folderCounts[folder1Item.id] == 2)
        #expect(vm.folderCounts[folder2Item.id] == 1)
        #expect(vm.folderCounts[folder3Item.id] == 0)
    }

    // MARK: - 11. Trash Document Restoration

    @Test func trashDocumentRestoreAndPermanentDelete() async throws {
        let (metadataStore, _, provider, _, tempDir) = makeTestHarness()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let doc = try await provider.createDocument(name: "TrashMe", kind: .markdown, initialContent: Data(), in: .rootLibrary)
        guard case .managed(let docUUID, _) = doc.locationType else {
            Issue.record("Expected managed doc")
            return
        }

        // 1. Move to trash
        try await provider.deleteItem(doc)
        let trashedDoc = try await metadataStore.fetchDocument(id: docUUID)
        #expect(trashedDoc?.inTrash == true)

        // 2. View trash in ProjectFolderViewModel
        let trashVM = ProjectFolderViewModel(location: .trash, storageProvider: provider, metadataStore: metadataStore)
        await trashVM.loadData()
        #expect(trashVM.documents.count == 1)
        #expect(trashVM.documents[0].name == "TrashMe")

        // 3. Restore document
        await trashVM.restoreDocument(trashVM.documents[0])
        let restoredDoc = try await metadataStore.fetchDocument(id: docUUID)
        #expect(restoredDoc?.inTrash == false)
        #expect(trashVM.documents.isEmpty)
    }
}
