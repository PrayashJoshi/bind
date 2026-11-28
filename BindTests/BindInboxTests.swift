import Foundation
import Testing
@testable import Bind

@Suite @MainActor struct BindInboxTests {
    @Test func inboxExistsAndSortsFirst() async throws {
        let store = BindMetadataStore(inMemory: true)
        _ = try await store.createFolder(BindFolderRecord(name: "A", rank: 0))
        let all = try await store.fetchAllFolders()
        #expect(all.first?.id == BindFolderRecord.inboxID)
        #expect(all.first?.name == "Inbox")
        #expect(all.first?.parentFolderID == nil)
    }

    @Test func inboxCannotBeRenamedMovedOrDeleted() async throws {
        let store = BindMetadataStore(inMemory: true)
        let other = try await store.createFolder(BindFolderRecord(name: "Other"))
        var inbox = try #require(try await store.fetchFolder(id: BindFolderRecord.inboxID))

        inbox.name = "Renamed"
        await #expect(throws: BindStorageError.self) { try await store.updateFolder(inbox) }
        inbox.name = "Inbox"
        inbox.parentFolderID = other.id
        await #expect(throws: BindStorageError.self) { try await store.updateFolder(inbox) }
        await #expect(throws: BindStorageError.self) { try await store.deleteFolder(id: inbox.id, deleteContents: true) }
        await #expect(throws: BindStorageError.self) { try await store.deleteFolder(id: inbox.id) }

        #expect(try await store.fetchFolder(id: BindFolderRecord.inboxID)?.name == "Inbox")
    }

    @Test func importsLandInInboxAndRepeatsCreateNewDocuments() async throws {
        let store = BindMetadataStore(inMemory: true)
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("BindInbox-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("note.md")
        try Data("hi".utf8).write(to: file)

        let provider = BindStorageProvider(metadataStore: store, contentStorage: BindContentStorage(baseDirectory: dir.appendingPathComponent("lib", isDirectory: true)))
        let inbox = try #require(try await store.fetchFolder(id: BindFolderRecord.inboxID))
        _ = try await provider.importFiles([file], into: .managedFolder(inbox))
        _ = try await provider.importFiles([file], into: .managedFolder(inbox))
        let docs = try await store.fetchDocuments(in: inbox.id, includeTrash: false)
        #expect(docs.count == 2)
    }
}

@Suite @MainActor struct BindInboxSidebarTests {
    @Test func inboxSitsBesideLibraryAndDraggedItemsCanBeTrashed() async throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("BindInboxTree-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let store = BindMetadataStore(inMemory: true)
        let provider = BindStorageProvider(metadataStore: store, contentStorage: BindContentStorage(baseDirectory: tempDir))
        let viewModel = SidebarViewModel(metadataStore: store, storageProvider: provider)
        let inbox = try #require(try await store.fetchFolder(id: BindFolderRecord.inboxID))
        let doc = try await provider.createDocument(name: "Loose", kind: .markdown, initialContent: Data(), in: .managedFolder(inbox))
        await viewModel.loadData()

        let nodes = viewModel.allNodes
        let inboxNode = try #require(nodes.first { $0.isInbox })
        #expect(inboxNode.depth == 0 && inboxNode.parentID == nil)
        #expect(nodes.first?.id == inboxNode.id)
        #expect(nodes.first { $0.id == "root-library" }?.depth == 0)
        let root = try await provider.listItems(in: .rootLibrary)
        #expect(!root.contains { $0.name == "Inbox" })

        let docNode = try #require(nodes.first { $0.id == "doc-\(doc.id)" })
        #expect(docNode.parentID == inboxNode.id)

        viewModel.draggedNodeID = inboxNode.id
        #expect(viewModel.trashDraggedNode() == false)   // the Inbox is never trashed
        viewModel.draggedNodeID = docNode.id
        #expect(viewModel.trashDraggedNode() == true)
    }
}
