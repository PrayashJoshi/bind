import AppKit
import Foundation
import Testing
@testable import Bind

/// Branch 1.4: Gallery is a view of every image, not a folder.
@Suite @MainActor struct BindGalleryTests {
    struct Env {
        let store: BindMetadataStore
        let provider: BindStorageProvider
        let viewModel: SidebarViewModel
        let layout: LayoutState
        let base: URL
        let root: URL
        let folder: BindLinkedFolderRecord
        func cleanup() { try? FileManager.default.removeItem(at: base) }
    }

    private func makeEnv() async throws -> Env {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("BindGallery-\(UUID().uuidString)", isDirectory: true)
        let root = base.appendingPathComponent("linked", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let store = BindMetadataStore(inMemory: true)
        let provider = BindStorageProvider(metadataStore: store, contentStorage: BindContentStorage(baseDirectory: base.appendingPathComponent("support", isDirectory: true)))
        let folder = try await store.createLinkedFolder(BindLinkedFolderRecord(name: "linked", url: root, bookmarkData: try BindSecurityScopedBookmark.createBookmark(for: root)))
        return Env(store: store, provider: provider, viewModel: SidebarViewModel(metadataStore: store, storageProvider: provider),
                   layout: LayoutState(), base: base, root: root, folder: folder)
    }

    private func png(at url: URL) throws {
        let rep = try #require(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 4, pixelsHigh: 4, bitsPerSample: 8, samplesPerPixel: 4,
                                                hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try #require(rep.representation(using: .png, properties: [:])).write(to: url)
    }

    @Test func galleryListsManagedAndLinkedImagesNewestFirst() async throws {
        let env = try await makeEnv(); defer { env.cleanup() }
        let managedFile = env.base.appendingPathComponent("first.png")
        try png(at: managedFile)
        _ = try await env.provider.importFiles([managedFile], into: .rootLibrary)
        try await Task.sleep(for: .milliseconds(20))
        let linkedFile = env.base.appendingPathComponent("second.png")
        try png(at: linkedFile)
        _ = try await env.provider.importFiles([linkedFile], into: .linkedFolder(folder: env.folder, subpath: "attachments"))
        _ = try await env.provider.createDocument(name: "A note", kind: .markdown, initialContent: Data("# A".utf8), in: .rootLibrary)

        let items = try await env.provider.listItems(in: .gallery)
        #expect(items.map(\.name) == ["second", "first"])
        #expect(items.allSatisfy { $0.kind == .image && $0.fileURL != nil })
    }

    @Test func everyWriteRefusesGallery() async throws {
        let env = try await makeEnv(); defer { env.cleanup() }
        let file = env.base.appendingPathComponent("a.png")
        try png(at: file)
        let item = try #require(try await env.provider.importFiles([file], into: .rootLibrary).first)

        await #expect(throws: BindStorageError.self) { try await env.provider.createDocument(name: "x", kind: .markdown, initialContent: Data(), in: .gallery) }
        await #expect(throws: BindStorageError.self) { try await env.provider.createSubfolder(name: "x", in: .gallery) }
        await #expect(throws: BindStorageError.self) { try await env.provider.importFiles([file], into: .gallery) }
        await #expect(throws: BindStorageError.self) { try await env.provider.moveItem(item, to: .gallery) }
        #expect(ActiveStorageLocation.gallery.holdsFiles == false)
        #expect(ActiveStorageLocation.trash.holdsFiles == false)
        #expect(ActiveStorageLocation.rootLibrary.holdsFiles)
    }

    @Test func galleryRowSitsUnderInboxAndIsNeverATarget() async throws {
        let env = try await makeEnv(); defer { env.cleanup() }
        await env.viewModel.loadData()
        let nodes = env.viewModel.allNodes
        let inbox = try #require(nodes.firstIndex { $0.isInbox })
        let gallery = try #require(nodes.firstIndex { $0.isGallery })
        #expect(gallery > inbox)
        let node = nodes[gallery]
        #expect(!node.isDirectory && node.depth == 0 && node.storageLocation == .gallery)
        #expect(env.viewModel.visibleNodes.contains { $0.isGallery })

        // One click shows it on the Library page; arrow keys do the same.
        env.viewModel.activateNode(node.id, layout: env.layout)
        #expect(env.layout.selectedStorageLocation == .gallery)
        env.layout.selectedStorageLocation = .rootLibrary
        env.viewModel.selectNode(node.id, layout: env.layout)
        #expect(env.layout.selectedStorageLocation == .gallery)

        // New notes and folders never aim at it, and nothing can be dropped, moved or dragged onto it.
        #expect(env.viewModel.currentTargetLocation() == .rootLibrary)
        #expect(env.viewModel.dropDestination(for: node) == nil)
        let folder = try await env.store.createFolder(BindFolderRecord(name: "F"))
        await env.viewModel.loadData()
        let folderNode = try #require(env.viewModel.allNodes.first { $0.storageLocation == .managedFolder(folder) })
        #expect(env.viewModel.moveCheck(of: folderNode, to: .gallery) == .invalid)
        #expect(env.viewModel.moveCheck(of: node, to: .managedFolder(folder)) == .invalid)
    }

    @Test func chipsFilterAgainstFixedEmbedCounts() {
        let vm = ProjectFolderViewModel(location: .gallery, storageProvider: BindStorageProvider(metadataStore: BindMetadataStore(inMemory: true)),
                                        metadataStore: BindMetadataStore(inMemory: true))
        func image(_ name: String) -> BindStorageItem {
            BindStorageItem(id: name, name: name, kind: .image, locationType: .managed(documentID: UUID(), folderID: nil),
                            fileURL: URL(fileURLWithPath: "/x/\(UUID().uuidString).png"))
        }
        vm.items = [image("Pasted image 1"), image("Diagram"), image("Photo")]
        // "Pasted image 1" is typed both ways in different notes; "Diagram" once; "Photo" nowhere.
        vm.embedCounts = [LinkKey.make("Pasted image 1"): 1, LinkKey.make("Pasted image 1.png"): 2, LinkKey.make("Diagram"): 1]

        #expect(vm.usedIn(vm.items[0]) == 3)
        #expect(vm.galleryCount(.all) == 3 && vm.galleryCount(.inNotes) == 2 && vm.galleryCount(.loose) == 1)
        vm.galleryFilter = .inNotes
        #expect(Set(vm.sortedDocuments.map(\.name)) == ["Pasted image 1", "Diagram"])
        vm.galleryFilter = .loose
        #expect(vm.sortedDocuments.map(\.name) == ["Photo"])
        // Gallery opens newest first.
        #expect(vm.sortField == .dateCreated && vm.sortAscending == false)
    }
}
