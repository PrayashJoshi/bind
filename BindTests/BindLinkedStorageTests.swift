//
//  BindLinkedStorageTests.swift
//  BindTests
//
//  Unit tests for Phase 2 Linked Storage, Security-Scoped Bookmarks,
//  FSEvents Monitoring, and Unified Storage Provider.
//

import Foundation
import Testing
@testable import Bind

@MainActor
struct BindLinkedStorageTests {

    // MARK: - 1. Security-Scoped Bookmarks & Resource Scoping

    @Test func securityScopedBookmarkRoundTripAndScoping() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("BindBookmarkTest-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        // Create bookmark
        let bookmarkData = try BindSecurityScopedBookmark.createBookmark(for: tempDir)
        #expect(!bookmarkData.isEmpty)

        // Resolve bookmark
        let resolved = try BindSecurityScopedBookmark.resolveBookmark(from: bookmarkData)
        #expect(resolved.url.standardizedFileURL.path == tempDir.standardizedFileURL.path)
        #expect(resolved.isStale == false)

        // Scoped sync access
        let testFile = tempDir.appendingPathComponent("scoped_test.txt")
        let writtenContent = "Security-scoped sandboxed access verified"
        try BindSecurityScopedBookmark.withSecurityScopedAccess(to: tempDir) { scopedURL in
            try writtenContent.write(to: scopedURL.appendingPathComponent("scoped_test.txt"), atomically: true, encoding: .utf8)
        }
        #expect(FileManager.default.fileExists(atPath: testFile.path))

        // Scoped async access
        let readContent = try BindSecurityScopedBookmark.withSecurityScopedAccess(to: tempDir) { scopedURL in
            try String(contentsOf: scopedURL.appendingPathComponent("scoped_test.txt"), encoding: .utf8)
        }
        #expect(readContent == writtenContent)

        // Bookmark-scoped access
        let bookmarkRead = try BindSecurityScopedBookmark.withSecurityScopedBookmark(bookmarkData) { scopedURL, isStale in
            #expect(!isStale)
            return try String(contentsOf: scopedURL.appendingPathComponent("scoped_test.txt"), encoding: .utf8)
        }
        #expect(bookmarkRead == writtenContent)

        // Renew bookmark
        let renewed = try BindSecurityScopedBookmark.renewBookmark(from: bookmarkData)
        #expect(!renewed.bookmarkData.isEmpty)
        #expect(renewed.url.standardizedFileURL.path == tempDir.standardizedFileURL.path)

        // Verify directory exists
        let existsResult = BindSecurityScopedBookmark.verifyDirectoryExists(at: tempDir)
        if case .failure = existsResult {
            Issue.record("Expected directory verification to succeed for \(tempDir.path)")
        }

        let nonExistentDir = tempDir.appendingPathComponent("missing_folder_\(UUID().uuidString)")
        let missingResult = BindSecurityScopedBookmark.verifyDirectoryExists(at: nonExistentDir)
        if case .failure(let error) = missingResult {
            #expect(error == .targetNotFound(nonExistentDir))
        } else {
            Issue.record("Expected verifyDirectoryExists to fail with .targetNotFound")
        }

        // Empty bookmark error test
        #expect(throws: BindBookmarkError.self) {
            _ = try BindSecurityScopedBookmark.resolveBookmark(from: Data())
        }
    }

    // MARK: - 2. URL Rebasing & Containment

    @Test func urlRebasingAndContainmentHelpers() throws {
        let oldRoot = URL(fileURLWithPath: "/Users/alice/Documents/OldVault", isDirectory: true)
        let newRoot = URL(fileURLWithPath: "/Users/alice/Documents/NewVault", isDirectory: true)

        let childFile = oldRoot.appendingPathComponent("Notes/Meeting.md")
        let rebased = BindSecurityScopedBookmark.rebase(url: childFile, from: oldRoot, to: newRoot)
        #expect(rebased?.path == "/Users/alice/Documents/NewVault/Notes/Meeting.md")

        let rootRebased = BindSecurityScopedBookmark.rebase(url: oldRoot, from: oldRoot, to: newRoot)
        #expect(rootRebased?.path == newRoot.path)

        let outsideFile = URL(fileURLWithPath: "/Users/alice/Downloads/file.txt")
        let outsideRebased = BindSecurityScopedBookmark.rebase(url: outsideFile, from: oldRoot, to: newRoot)
        #expect(outsideRebased == nil)

        // URL extension methods
        #expect(childFile.rebased(from: oldRoot, to: newRoot)?.path == "/Users/alice/Documents/NewVault/Notes/Meeting.md")
        #expect(childFile.isContained(in: oldRoot))
        #expect(!outsideFile.isContained(in: oldRoot))

        // Root directory '/' containment and rebasing
        let systemRoot = URL(fileURLWithPath: "/", isDirectory: true)
        #expect(childFile.isContained(in: systemRoot))
        let rebaseFromRoot = BindSecurityScopedBookmark.rebase(
            url: URL(fileURLWithPath: "/Users/alice/Vault/Note.md"),
            from: systemRoot,
            to: URL(fileURLWithPath: "/Volumes/External", isDirectory: true)
        )
        #expect(rebaseFromRoot?.path == "/Volumes/External/Users/alice/Vault/Note.md")
    }

    // MARK: - 3. BindLinkedFolderRecord Convenience Extensions

    @Test func linkedFolderRecordExtensions() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("BindRecordExtTest-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let bookmarkData = try BindSecurityScopedBookmark.createBookmark(for: tempDir)
        let record = BindLinkedFolderRecord(
            name: "My Vault",
            url: tempDir,
            bookmarkData: bookmarkData
        )

        let resolved = try record.resolveURL()
        #expect(resolved.url.standardizedFileURL.path == tempDir.standardizedFileURL.path)

        let written = try record.withSecurityScopedAccess { scopedURL in
            let marker = scopedURL.appendingPathComponent("marker.txt")
            try "ok".write(to: marker, atomically: true, encoding: .utf8)
            return FileManager.default.fileExists(atPath: marker.path)
        }
        #expect(written == true)

        let asyncWritten = try await record.withSecurityScopedAccess { scopedURL in
            await Task.yield()
            let marker = scopedURL.appendingPathComponent("marker.txt")
            return FileManager.default.fileExists(atPath: marker.path)
        }
        #expect(asyncWritten == true)
    }

    // MARK: - 4. ActiveStorageLocation Enum

    @Test func activeStorageLocationProperties() {
        let root = ActiveStorageLocation.rootLibrary
        #expect(root.id == "root-library")
        #expect(root.displayName == "All Notes")
        #expect(root.isLinked == false)
        #expect(root.isTrash == false)
        #expect(root.folderID == nil)
        #expect(root.linkedSubpath == nil)

        let trash = ActiveStorageLocation.trash
        #expect(trash.id == "trash")
        #expect(trash.displayName == "Trash")
        #expect(trash.isTrash == true)

        let folderID = UUID()
        let managed = ActiveStorageLocation.managedFolder(
            BindFolderRecord(id: folderID, name: "Projects")
        )
        #expect(managed.id == "managed-\(folderID.uuidString)")
        #expect(managed.displayName == "Projects")
        #expect(managed.folderID == folderID)
        #expect(managed.isLinked == false)

        let linkedID = UUID()
        let linkedFolder = BindLinkedFolderRecord(id: linkedID, name: "Obsidian")
        let linkedRoot = ActiveStorageLocation.linkedFolder(folder: linkedFolder)
        #expect(linkedRoot.id == "linked-\(linkedID.uuidString)")
        #expect(linkedRoot.displayName == "Obsidian")
        #expect(linkedRoot.folderID == linkedID)
        #expect(linkedRoot.isLinked == true)
        #expect(linkedRoot.linkedSubpath == nil)

        let linkedSub = ActiveStorageLocation.linkedFolder(
            folder: linkedFolder,
            subpath: "Work/2026"
        )
        #expect(linkedSub.id == "linked-\(linkedID.uuidString)/Work/2026")
        #expect(linkedSub.displayName == "2026")
        #expect(linkedSub.linkedSubpath == "Work/2026")
    }

    // MARK: - 5. BindFolderMonitor FSEvents & Debounce

    @Test func folderMonitorEventDetectionAndDebouncing() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("BindMonitorTest-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let monitor = BindFolderMonitor(
            folderURL: tempDir,
            options: BindFolderMonitorOptions(
                debounceInterval: 0.1, // 100ms debounce
                maxDebounceInterval: 0.3,
                includedExtensions: ["md", "txt"],
                ignoreHiddenFiles: true
            )
        )

        try await monitor.start()
        let isRunning = await monitor.isMonitoring
        #expect(isRunning == true)

        // Prepare async listener for first batch
        let stream = await monitor.changes
        var iterator = stream.makeAsyncIterator()

        // Write a test markdown file
        let noteURL = tempDir.appendingPathComponent("Note1.md")
        try "Initial Note Content".write(to: noteURL, atomically: true, encoding: .utf8)

        // Await debounced batch
        let firstBatch = await iterator.next()
        #expect(firstBatch != nil)
        if let batch = firstBatch {
            #expect(batch.folderURL.standardizedFileURL.path == tempDir.standardizedFileURL.path)
            #expect(batch.changes.contains { $0.url.lastPathComponent == "Note1.md" })
        }

        // Modify the file
        try "Updated Note Content".write(to: noteURL, atomically: true, encoding: .utf8)

        let secondBatch = await iterator.next()
        #expect(secondBatch != nil)
        if let batch = secondBatch {
            #expect(batch.changes.contains { $0.url.lastPathComponent == "Note1.md" })
        }

        // Delete the file
        try FileManager.default.removeItem(at: noteURL)

        let thirdBatch = await iterator.next()
        #expect(thirdBatch != nil)
        if let batch = thirdBatch {
            #expect(batch.changes.contains { $0.url.lastPathComponent == "Note1.md" })
        }

        // Write a file in a hidden directory (.git/HEAD) - should be ignored by monitor
        let gitDir = tempDir.appendingPathComponent(".git", isDirectory: true)
        try FileManager.default.createDirectory(at: gitDir, withIntermediateDirectories: true)
        let gitHead = gitDir.appendingPathComponent("HEAD")
        try "ref: refs/heads/main".write(to: gitHead, atomically: true, encoding: .utf8)

        // Stop monitor and verify stream finishes cleanly (iterator.next() yields nil)
        await monitor.stop()
        let stopped = await monitor.isMonitoring
        #expect(stopped == false)

        let finished = await iterator.next()
        #expect(finished == nil)
    }

    // MARK: - 6. Unified Storage Provider Managed Operations

    @Test func unifiedStorageProviderManagedStorageFlow() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("BindProviderManagedTest-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let metadataStore = BindMetadataStore(inMemory: true)
        let contentStorage = BindContentStorage(baseDirectory: tempDir)
        let provider = BindStorageProvider(metadataStore: metadataStore, contentStorage: contentStorage)

        // 1. Create a root subfolder
        let subfolderLoc = try await provider.createSubfolder(name: "Research", in: .rootLibrary)
        #expect(subfolderLoc.displayName == "Research")
        _ = try #require(subfolderLoc.folderID)

        // 2. Create document in subfolder
        let initialData = try #require("Quantum Computing Notes".data(using: .utf8))
        let docItem = try await provider.createDocument(
            name: "Quantum",
            kind: .markdown,
            initialContent: initialData,
            in: subfolderLoc
        )
        #expect(docItem.name == "Quantum")
        #expect(docItem.kind == .markdown)
        #expect(docItem.isDirectory == false)

        // 3. List items in subfolder
        let items = try await provider.listItems(in: subfolderLoc)
        #expect(items.count == 1)
        #expect(items.first?.id == docItem.id)

        // 4. Read content
        let readData = try await provider.readContent(of: docItem)
        #expect(readData == initialData)

        // 5. Write content with dirty comparison
        // Identical data: wasModified == false
        let saveSame = try await provider.writeContent(initialData, to: docItem)
        #expect(saveSame.wasModified == false)
        #expect(saveSame.byteCount == 0)

        // Modified data: wasModified == true
        let newData = try #require("Updated Quantum Computing Notes".data(using: .utf8))
        let saveModified = try await provider.writeContent(newData, to: docItem)
        #expect(saveModified.wasModified == true)
        #expect(saveModified.byteCount == newData.count)

        let readUpdated = try await provider.readContent(of: docItem)
        #expect(readUpdated == newData)

        // 6. Reject document creation directly in trash
        await #expect(throws: BindStorageError.self) {
            _ = try await provider.createDocument(name: "Invalid", kind: .markdown, initialContent: Data(), in: .trash)
        }

        // 7. Cycle detection: moving a folder into itself must be rejected
        let subfolderItems = try await provider.listItems(in: .rootLibrary)
        let subfolderItem = try #require(subfolderItems.first { $0.isDirectory })
        await #expect(throws: BindStorageError.self) {
            _ = try await provider.moveItem(subfolderItem, to: subfolderLoc)
        }

        // 8. Rename item
        let renamed = try await provider.renameItem(docItem, to: "Quantum Physics")
        #expect(renamed.name == "Quantum Physics")

        // 9. Move item to rootLibrary
        let moved = try await provider.moveItem(renamed, to: .rootLibrary)
        #expect(moved.name == "Quantum Physics")

        let rootItems = try await provider.listItems(in: .rootLibrary)
        #expect(rootItems.contains { $0.id == moved.id })

        // 10. Move item to .trash using moveItem
        _ = try await provider.moveItem(moved, to: .trash)

        let rootItemsAfterDelete = try await provider.listItems(in: .rootLibrary)
        #expect(!rootItemsAfterDelete.contains { $0.id == moved.id })

        let trashedItems = try await provider.listItems(in: .trash)
        #expect(trashedItems.contains { $0.id == moved.id })

        // Verify payload still exists while soft-deleted in trash
        let docUUID = try #require(UUID(uuidString: moved.id))
        let payloadExists = await contentStorage.documentExists(id: docUUID, ext: "md")
        #expect(payloadExists == true)

        // 11. Delete item while already in trash -> permanent deletion (removes payload & metadata)
        try await provider.deleteItem(moved)

        let trashedAfterPermanent = try await provider.listItems(in: .trash)
        #expect(!trashedAfterPermanent.contains { $0.id == moved.id })

        let payloadAfterPermanent = await contentStorage.documentExists(id: docUUID, ext: "md")
        #expect(payloadAfterPermanent == false)
    }

    // MARK: - 7. Unified Storage Provider Linked Folder Operations

    @Test func unifiedStorageProviderLinkedStorageFlow() async throws {
        let externalDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("BindExternalVault-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: externalDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: externalDir) }

        let metadataStore = BindMetadataStore(inMemory: true)
        let contentStorage = BindContentStorage(baseDirectory: externalDir.appendingPathComponent("app-support"))
        let provider = BindStorageProvider(metadataStore: metadataStore, contentStorage: contentStorage)

        // 1. Create linked folder record
        let bookmarkData = try BindSecurityScopedBookmark.createBookmark(for: externalDir)
        let linkedFolderRecord = BindLinkedFolderRecord(
            name: "External Obsidian Vault",
            url: externalDir,
            bookmarkData: bookmarkData
        )
        let createdLinked = try await metadataStore.createLinkedFolder(linkedFolderRecord)
        let linkedLoc = ActiveStorageLocation.linkedFolder(folder: createdLinked)

        // 2. Create document in linked folder
        let docContent = try #require("# Project Architecture Spec\n\nDual storage active.".data(using: .utf8))
        let docItem = try await provider.createDocument(
            name: "Architecture",
            kind: .markdown,
            initialContent: docContent,
            in: linkedLoc
        )
        #expect(docItem.name == "Architecture")
        #expect(docItem.kind == .markdown)
        #expect(docItem.isLinked == true)

        // Verify physical file was created on disk with .md extension
        let physicalFile = externalDir.appendingPathComponent("Architecture.md")
        #expect(FileManager.default.fileExists(atPath: physicalFile.path))

        // 3. List items in linked folder
        let listedItems = try await provider.listItems(in: linkedLoc)
        #expect(listedItems.contains { $0.name == "Architecture" && $0.kind == .markdown })

        // 4. Read content from physical file
        let readBytes = try await provider.readContent(of: docItem)
        #expect(readBytes == docContent)

        // 5. Write content with atomic comparison
        // Identical: skip write
        let writeSame = try await provider.writeContent(docContent, to: docItem)
        #expect(writeSame.wasModified == false)

        // Modified: perform atomic write
        let modifiedDoc = try #require("# Project Architecture Spec\n\nUpdated with FSEvents.".data(using: .utf8))
        let writeNew = try await provider.writeContent(modifiedDoc, to: docItem)
        #expect(writeNew.wasModified == true)
        #expect(writeNew.byteCount == modifiedDoc.count)

        let reRead = try await provider.readContent(of: docItem)
        #expect(reRead == modifiedDoc)

        // 6. Create subfolder inside linked folder
        let subfolderLoc = try await provider.createSubfolder(name: "Diagrams", in: linkedLoc)
        #expect(subfolderLoc.displayName == "Diagrams")
        #expect(subfolderLoc.linkedSubpath == "Diagrams")

        let physicalSubfolder = externalDir.appendingPathComponent("Diagrams")
        var isDir: ObjCBool = false
        #expect(FileManager.default.fileExists(atPath: physicalSubfolder.path, isDirectory: &isDir) && isDir.boolValue)

        // 7. Create file inside subfolder
        let canvasData = try #require("{\"elements\": []}".data(using: .utf8))
        let canvasItem = try await provider.createDocument(
            name: "Flowchart",
            kind: .excalidraw,
            initialContent: canvasData,
            in: subfolderLoc
        )
        #expect(canvasItem.name == "Flowchart")
        #expect(canvasItem.kind == .excalidraw)

        let physicalCanvas = physicalSubfolder.appendingPathComponent("Flowchart.excalidraw")
        #expect(FileManager.default.fileExists(atPath: physicalCanvas.path))

        // 8. Rename linked item
        let renamedCanvas = try await provider.renameItem(canvasItem, to: "SystemFlow")
        #expect(renamedCanvas.name == "SystemFlow")
        let physicalRenamed = physicalSubfolder.appendingPathComponent("SystemFlow.excalidraw")
        #expect(FileManager.default.fileExists(atPath: physicalRenamed.path))
        #expect(!FileManager.default.fileExists(atPath: physicalCanvas.path))

        // 9. Move linked item between subfolder and root
        let movedCanvas = try await provider.moveItem(renamedCanvas, to: linkedLoc)
        let rootCanvas = externalDir.appendingPathComponent("SystemFlow.excalidraw")
        #expect(FileManager.default.fileExists(atPath: rootCanvas.path))
        #expect(!FileManager.default.fileExists(atPath: physicalRenamed.path))

        // 10. Permanently delete linked item from disk
        try await provider.deleteItem(movedCanvas, permanently: true)
        #expect(!FileManager.default.fileExists(atPath: rootCanvas.path))

        // 11. Path traversal protection: attempting to write outside the linked folder must throw
        await #expect(throws: BindStorageError.self) {
            _ = try await provider.createDocument(
                name: "../../outside",
                kind: .markdown,
                initialContent: Data(),
                in: linkedLoc
            )
        }

        // 12. Renaming a directory with a dot must not append artificial extensions
        let versionedSub = try await provider.createSubfolder(name: "Release-1.0", in: linkedLoc)
        let linkedItems = try await provider.listItems(in: linkedLoc)
        let versionedItem = try #require(linkedItems.first { $0.name == "Release-1.0" && $0.isDirectory })
        let renamedDir = try await provider.renameItem(versionedItem, to: "Release-2")
        #expect(renamedDir.name == "Release-2")
        let physicalRelease2 = externalDir.appendingPathComponent("Release-2")
        var isRelease2Dir: ObjCBool = false
        #expect(FileManager.default.fileExists(atPath: physicalRelease2.path, isDirectory: &isRelease2Dir) && isRelease2Dir.boolValue)

        // 13. Cycle protection in linked folder: moving directory into its own subfolder must fail
        let nestedSub = try await provider.createSubfolder(name: "Nested", in: .linkedFolder(folder: createdLinked, subpath: "Release-2"))
        await #expect(throws: BindStorageError.self) {
            _ = try await provider.moveItem(renamedDir, to: nestedSub)
        }

        // 14. Refresh linked folder location
        let refreshedFolder = try await provider.refreshLinkedFolderLocation(id: createdLinked.id)
        #expect(refreshedFolder != nil)
        #expect(refreshedFolder?.url?.standardizedFileURL.path == externalDir.standardizedFileURL.path)
    }

    // MARK: - Linked folder rename follows the bookmark

    @Test func renamedLinkedFolderAlwaysFollowsDisk() async throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("BindRename-\(UUID().uuidString)", isDirectory: true)
        let oldURL = base.appendingPathComponent("Old", isDirectory: true)
        let customURL = base.appendingPathComponent("Custom", isDirectory: true)
        for u in [oldURL, customURL] { try FileManager.default.createDirectory(at: u, withIntermediateDirectories: true) }
        defer { try? FileManager.default.removeItem(at: base) }

        let store = BindMetadataStore(inMemory: true)
        let defaultNamed = try await store.createLinkedFolder(BindLinkedFolderRecord(
            name: "Old", url: oldURL, bookmarkData: try BindSecurityScopedBookmark.createBookmark(for: oldURL)))
        let customNamed = try await store.createLinkedFolder(BindLinkedFolderRecord(
            name: "My Notes", url: customURL, bookmarkData: try BindSecurityScopedBookmark.createBookmark(for: customURL)))

        let newOld = base.appendingPathComponent("Renamed", isDirectory: true)
        let newCustom = base.appendingPathComponent("Renamed2", isDirectory: true)
        try FileManager.default.moveItem(at: oldURL, to: newOld)
        try FileManager.default.moveItem(at: customURL, to: newCustom)

        let a = try #require(try await store.refreshLinkedFolderLocation(id: defaultNamed.id))
        #expect(a.name == "Renamed")
        #expect(a.url?.standardizedFileURL.path == newOld.standardizedFileURL.resolvingSymlinksInPath().path
                || a.url?.resolvingSymlinksInPath().path == newOld.resolvingSymlinksInPath().path)
        let b = try #require(try await store.refreshLinkedFolderLocation(id: customNamed.id))
        #expect(b.name == "Renamed2")   // the name always mirrors the folder on disk
        #expect(b.url?.lastPathComponent == "Renamed2")
        // Persisted.
        #expect(try await store.fetchLinkedFolder(id: defaultNamed.id)?.name == "Renamed")
    }

    // MARK: - 8. Linked Delete Is Recoverable

    /// A non-permanent delete of a user's linked file must go to the system Trash, not vanish.
    @Test func linkedNonPermanentDeleteMovesFileToSystemTrash() async throws {
        let externalDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("BindExternalTrash-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: externalDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: externalDir) }

        let metadataStore = BindMetadataStore(inMemory: true)
        let contentStorage = BindContentStorage(baseDirectory: externalDir.appendingPathComponent("app-support"))
        let provider = BindStorageProvider(metadataStore: metadataStore, contentStorage: contentStorage)

        let linked = try await metadataStore.createLinkedFolder(BindLinkedFolderRecord(
            name: "Trash Vault",
            url: externalDir,
            bookmarkData: try BindSecurityScopedBookmark.createBookmark(for: externalDir)
        ))
        let uniqueName = "BindTrashTest-\(UUID().uuidString)"
        let item = try await provider.createDocument(
            name: uniqueName,
            kind: .markdown,
            initialContent: Data("keep me".utf8),
            in: .linkedFolder(folder: linked)
        )
        let original = externalDir.appendingPathComponent("\(uniqueName).md")
        #expect(FileManager.default.fileExists(atPath: original.path))

        try await provider.deleteItem(item)

        #expect(!FileManager.default.fileExists(atPath: original.path))
        let trashDir = try #require(FileManager.default.urls(for: .trashDirectory, in: .userDomainMask).first)
        let trashed = trashDir.appendingPathComponent("\(uniqueName).md")
        #expect(FileManager.default.fileExists(atPath: trashed.path))
        try? FileManager.default.removeItem(at: trashed)
    }
}
