//
//  BindStorageTests.swift
//  BindTests
//
//  Unit tests for Phase 1 File System & Storage Architecture:
//  - BindStoragePaths hierarchy, metadata file path, and URL generators
//  - BindContentStorage discrete atomic comparison file I/O, path traversal security
//  - BindMetadataStore SwiftData CRUD, cascade folder deletion, and AI knowledge catalog export
//

import Foundation
import Testing
@testable import Bind

struct BindStorageTests {

    // MARK: - 1. Storage Paths & Directory Structure

    @Test func storagePathsHierarchyAndURLHelpers() throws {
        let tempBase = FileManager.default.temporaryDirectory
            .appendingPathComponent("BindTestSandbox-\(UUID().uuidString)", isDirectory: true)

        // Restore whatever was set before, so later tests keep the test-runner redirect.
        let previous = ProcessInfo.processInfo.environment[BindStoragePaths.overrideBaseDirectoryEnvVar]
        setenv(BindStoragePaths.overrideBaseDirectoryEnvVar, tempBase.path, 1)
        defer {
            if let previous {
                setenv(BindStoragePaths.overrideBaseDirectoryEnvVar, previous, 1)
            } else {
                unsetenv(BindStoragePaths.overrideBaseDirectoryEnvVar)
            }
            try? FileManager.default.removeItem(at: tempBase)
        }

        #expect(BindStoragePaths.baseDirectory.path == tempBase.path)
        #expect(BindStoragePaths.filesDirectory.lastPathComponent == "files")
        #expect(BindStoragePaths.mediaDirectory.lastPathComponent == "media")
        #expect(BindStoragePaths.checkpointsDirectory.lastPathComponent == "checkpoints")
        #expect(BindStoragePaths.previewsCacheDirectory.lastPathComponent == "previews")
        #expect(BindStoragePaths.metadataDatabaseFile.lastPathComponent == "Metadata.sqlite")

        let docID = UUID()
        let docURL = BindStoragePaths.documentFile(for: docID, ext: "binddoc")
        #expect(docURL.lastPathComponent == "\(docID.uuidString).binddoc")
        #expect(docURL.deletingLastPathComponent().path == BindStoragePaths.filesDirectory.path)

        let cpID = UUID()
        let cpURL = BindStoragePaths.checkpointFile(for: cpID)
        #expect(cpURL.lastPathComponent == "\(cpID.uuidString).checkpoint")

        let mediaID = UUID()
        let mediaURL = BindStoragePaths.mediaFile(for: mediaID, extension: "png")
        #expect(mediaURL.lastPathComponent == "\(mediaID.uuidString).png")

        try BindStoragePaths.ensureDirectoriesExist()

        let fm = FileManager.default
        #expect(fm.fileExists(atPath: BindStoragePaths.filesDirectory.path))
        #expect(fm.fileExists(atPath: BindStoragePaths.mediaDirectory.path))
        #expect(fm.fileExists(atPath: BindStoragePaths.checkpointsDirectory.path))
        #expect(fm.fileExists(atPath: BindStoragePaths.cacheDirectory.path))
        #expect(fm.fileExists(atPath: BindStoragePaths.previewsCacheDirectory.path))
    }

    // MARK: - 2. Content Storage Discrete Payloads & Atomic Comparison

    @Test func contentStorageSaveLoadAndComparison() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("BindContentTest-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let storage = BindContentStorage(baseDirectory: tempDir)
        let docID = UUID()
        let payload1 = try #require("Hello Bind Personal Knowledge Management".data(using: .utf8))

        // Initial save: should write and return wasModified == true
        let save1 = try await storage.saveDocument(content: payload1, id: docID, ext: "binddoc")
        #expect(save1.wasModified == true)
        #expect(save1.byteCount == payload1.count)
        #expect(save1.relativePath == "files/\(docID.uuidString).binddoc")

        let exists = await storage.documentExists(id: docID, ext: "binddoc")
        #expect(exists == true)

        let loaded1 = try await storage.loadDocument(id: docID, ext: "binddoc")
        #expect(loaded1 == payload1)

        // Duplicate save with identical bytes: should skip disk write!
        let save2 = try await storage.saveDocument(content: payload1, id: docID, ext: "binddoc")
        #expect(save2.wasModified == false)
        #expect(save2.byteCount == 0)

        // Modified save with new bytes: should rewrite and return wasModified == true
        let payload2 = try #require("Updated Bind Document Content with Canvas elements".data(using: .utf8))
        let save3 = try await storage.saveDocument(content: payload2, id: docID, ext: "binddoc")
        #expect(save3.wasModified == true)
        #expect(save3.byteCount == payload2.count)

        let loaded2 = try await storage.loadDocument(id: docID, ext: "binddoc")
        #expect(loaded2 == payload2)

        // Path-based operations
        let pathPayload = try #require("Path-based payload".data(using: .utf8))
        let customPath = "custom/subfolder/test.dat"
        let customSave = try await storage.saveContent(content: pathPayload, relativePath: customPath)
        #expect(customSave.wasModified == true)
        #expect(await storage.contentExists(relativePath: customPath) == true)

        let loadedPath = try await storage.loadContent(relativePath: customPath)
        #expect(loadedPath == pathPayload)

        try await storage.deleteContent(relativePath: customPath)
        #expect(await storage.contentExists(relativePath: customPath) == false)

        // Delete document
        try await storage.deleteDocument(id: docID, ext: "binddoc")
        let existsAfterDelete = await storage.documentExists(id: docID, ext: "binddoc")
        #expect(existsAfterDelete == false)

        // Loading deleted document throws fileNotFound
        await #expect(throws: BindStorageError.self) {
            try await storage.loadDocument(id: docID, ext: "binddoc")
        }
    }

    // MARK: - 3. Content Storage Security & Path Traversal Protection

    @Test func contentStorageSecurityAndPathTraversal() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("BindSecurityTest-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let storage = BindContentStorage(baseDirectory: tempDir)

        // Attempt path traversal attacks
        let maliciousPaths = [
            "../../etc/passwd",
            "../outside.txt",
            "/absolute/root/file",
            "files/../../secret.key"
        ]

        for badPath in maliciousPaths {
            // resolveURL should throw invalidPath
            #expect(throws: BindStorageError.self) {
                _ = try storage.resolveURL(for: badPath)
            }

            // saveContent should reject
            await #expect(throws: BindStorageError.self) {
                try await storage.saveContent(content: Data(), relativePath: badPath)
            }

            // loadContent should reject
            await #expect(throws: BindStorageError.self) {
                _ = try await storage.loadContent(relativePath: badPath)
            }
        }
    }

    // MARK: - 4. Checkpoint & Media Operations in Content Storage

    @Test func contentStorageCheckpointsMediaAndSize() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("BindMediaTest-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let storage = BindContentStorage(baseDirectory: tempDir)

        // Checkpoint operations
        let cpID = UUID()
        let cpData = try #require("checkpoint snapshot data".data(using: .utf8))
        let cpResult = try await storage.saveCheckpoint(content: cpData, id: cpID)
        #expect(cpResult.wasModified == true)
        #expect(await storage.checkpointExists(id: cpID) == true)

        let loadedCP = try await storage.loadCheckpoint(id: cpID)
        #expect(loadedCP == cpData)

        try await storage.deleteCheckpoint(id: cpID)
        #expect(await storage.checkpointExists(id: cpID) == false)

        // Media asset operations
        let mediaID = UUID()
        let mediaData = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]) // PNG magic bytes
        let mediaPath = try await storage.saveMediaItem(data: mediaData, id: mediaID, fileExtension: "png")
        #expect(mediaPath == "media/\(mediaID.uuidString).png")
        #expect(await storage.mediaItemExists(id: mediaID, fileExtension: "png") == true)

        let loadedMedia = try await storage.loadMediaItem(id: mediaID, fileExtension: "png")
        #expect(loadedMedia == mediaData)

        // Total storage size
        let totalSize = try await storage.totalStorageSize()
        #expect(totalSize >= Int64(mediaData.count))

        try await storage.deleteMediaItem(id: mediaID, fileExtension: "png")
        #expect(await storage.mediaItemExists(id: mediaID, fileExtension: "png") == false)
    }

    // MARK: - 5. Metadata Store Document CRUD & Checkpoint Cleanup

    @Test func metadataStoreDocumentCRUD() async throws {
        let store = BindMetadataStore(inMemory: true)

        let folderID = UUID()
        let docID = UUID()
        let doc = BindDocumentRecord(
            id: docID,
            name: "Research Synthesis",
            documentKind: .markdown,
            rank: 1,
            inTrash: false,
            folderID: folderID
        )

        // Create
        let created = try await store.createDocument(doc)
        #expect(created.id == docID)
        #expect(created.name == "Research Synthesis")
        #expect(created.documentKind == .markdown)

        // Fetch by ID
        let fetched = try await store.fetchDocument(id: docID)
        let foundDoc = try #require(fetched)
        #expect(foundDoc.name == "Research Synthesis")
        #expect(foundDoc.folderID == folderID)

        // Fetch in folder
        let inFolder = try await store.fetchDocuments(in: folderID)
        #expect(inFolder.count == 1)
        #expect(inFolder.first?.id == docID)

        // Update name
        var updatedRecord = foundDoc
        updatedRecord.name = "Research Synthesis v2"
        try await store.updateDocument(updatedRecord)

        let fetchedUpdated = try await store.fetchDocument(id: docID)
        #expect(fetchedUpdated?.name == "Research Synthesis v2")

        // Soft delete (move to trash)
        try await store.setTrashStatus(for: docID, inTrash: true)
        let activeAfterTrash = try await store.fetchDocuments(in: folderID, includeTrash: false)
        #expect(activeAfterTrash.isEmpty)

        let trashed = try await store.fetchTrashedDocuments()
        #expect(trashed.count == 1)
        #expect(trashed.first?.id == docID)

        // Restore from trash
        try await store.setTrashStatus(for: docID, inTrash: false)
        let activeRestored = try await store.fetchDocuments(in: folderID, includeTrash: false)
        #expect(activeRestored.count == 1)

        // Add a checkpoint for this document
        let cpID = UUID()
        try await store.createCheckpoint(BindCheckpointRecord(id: cpID, documentID: docID))
        #expect(try await store.fetchCheckpoints(for: docID).count == 1)

        // Permanent delete document - should also clean up its checkpoints
        try await store.deleteDocument(id: docID)
        let fetchedDeleted = try await store.fetchDocument(id: docID)
        #expect(fetchedDeleted == nil)

        let remainingCPs = try await store.fetchCheckpoints(for: docID)
        #expect(remainingCPs.isEmpty)
    }

    // MARK: - 6. Metadata Store Folder Hierarchy & Linked Storage

    @Test func metadataStoreFoldersAndLinkedStorage() async throws {
        let store = BindMetadataStore(inMemory: true)

        // Root Folder
        let rootID = UUID()
        let rootFolder = BindFolderRecord(id: rootID, name: "Projects", parentFolderID: nil, rank: 0)
        try await store.createFolder(rootFolder)

        // Subfolder
        let subID = UUID()
        let subFolder = BindFolderRecord(id: subID, name: "Bind-Ideas", parentFolderID: rootID, rank: 0)
        try await store.createFolder(subFolder)

        let roots = try await store.fetchFolders(parentFolderID: nil).filter { $0.id != BindFolderRecord.inboxID }
        #expect(roots.count == 1)
        #expect(roots.first?.name == "Projects")

        let subs = try await store.fetchFolders(parentFolderID: rootID)
        #expect(subs.count == 1)
        #expect(subs.first?.name == "Bind-Ideas")

        // Linked folder (external storage) with raw file path
        let linkedID = UUID()
        let dummyBookmark = Data("bookmark-data".utf8)
        let linked = BindLinkedFolderRecord(
            id: linkedID,
            name: "Obsidian Vault",
            url: URL(fileURLWithPath: "/Users/test/Vault"),
            bookmarkData: dummyBookmark
        )
        try await store.createLinkedFolder(linked)

        let linkedFolders = try await store.fetchLinkedFolders()
        #expect(linkedFolders.count == 1)
        #expect(linkedFolders.first?.name == "Obsidian Vault")
        #expect(linkedFolders.first?.url?.path == "/Users/test/Vault")

        try await store.deleteLinkedFolder(id: linkedID)
        let linkedAfterDelete = try await store.fetchLinkedFolders()
        #expect(linkedAfterDelete.isEmpty)
    }

    // MARK: - 7. Safe Folder Cascade Deletion & Orphan Prevention

    @Test func metadataStoreFolderHierarchyCascadeDelete() async throws {
        let store = BindMetadataStore(inMemory: true)

        // Build hierarchy: Root -> Child -> SubChild
        let rootID = UUID()
        let childID = UUID()
        let subChildID = UUID()

        try await store.createFolder(BindFolderRecord(id: rootID, name: "Root", parentFolderID: nil))
        try await store.createFolder(BindFolderRecord(id: childID, name: "Child", parentFolderID: rootID))
        try await store.createFolder(BindFolderRecord(id: subChildID, name: "SubChild", parentFolderID: childID))

        let docRootID = UUID()
        let docChildID = UUID()
        let docSubChildID = UUID()

        try await store.createDocument(BindDocumentRecord(id: docRootID, name: "RootDoc", folderID: rootID))
        try await store.createDocument(BindDocumentRecord(id: docChildID, name: "ChildDoc", folderID: childID))
        try await store.createDocument(BindDocumentRecord(id: docSubChildID, name: "SubChildDoc", folderID: subChildID))

        // Test Scenario A: Delete child with deleteContents = false
        // Expected: SubChild and ChildDoc should be re-parented to rootID, NOT left as orphaned ghosts
        try await store.deleteFolder(id: childID, deleteContents: false)

        let childDocAfter = try await store.fetchDocument(id: docChildID)
        #expect(childDocAfter?.folderID == rootID)

        let subChildFolderAfter = try await store.fetchFolder(id: subChildID)
        #expect(subChildFolderAfter?.parentFolderID == rootID)

        // Test Scenario B: Delete root with deleteContents = true
        // Expected: Root, SubChild deleted; RootDoc, ChildDoc, SubChildDoc all moved to trash
        try await store.deleteFolder(id: rootID, deleteContents: true)

        #expect(try await store.fetchFolder(id: rootID) == nil)
        #expect(try await store.fetchFolder(id: subChildID) == nil)

        let trashed = try await store.fetchTrashedDocuments()
        #expect(trashed.count == 3)
        let trashedIDs = Set(trashed.map(\.id))
        #expect(trashedIDs.contains(docRootID))
        #expect(trashedIDs.contains(docChildID))
        #expect(trashedIDs.contains(docSubChildID))
    }

    // MARK: - 8. Metadata Store Checkpoints

    @Test func metadataStoreCheckpoints() async throws {
        let store = BindMetadataStore(inMemory: true)
        let docID = UUID()

        let cp1 = BindCheckpointRecord(
            documentID: docID,
            source: "user",
            createdAt: Date().addingTimeInterval(-100),
            descriptionText: "Manual user edit"
        )
        let cp2 = BindCheckpointRecord(
            documentID: docID,
            source: "ai_pre",
            createdAt: Date(),
            descriptionText: "Pre-AI invocation anchor"
        )

        try await store.createCheckpoint(cp1)
        try await store.createCheckpoint(cp2)

        let checkpoints = try await store.fetchCheckpoints(for: docID)
        #expect(checkpoints.count == 2)
        // Verified sorted newest first
        #expect(checkpoints.first?.source == "ai_pre")

        let latest = try await store.fetchLatestCheckpoint(for: docID)
        #expect(latest?.source == "ai_pre")

        try await store.deleteCheckpoints(for: docID)
        let remaining = try await store.fetchCheckpoints(for: docID)
        #expect(remaining.isEmpty)
    }

    // MARK: - 9. AI Global Knowledge Catalog Export & XML Escaping

    @Test func aiKnowledgeCatalogExport() async throws {
        let store = BindMetadataStore(inMemory: true)

        let folderID = UUID()
        try await store.createFolder(BindFolderRecord(id: folderID, name: "Engineering & Science <2026>"))

        let doc1 = BindDocumentRecord(
            name: "Architecture & Spec \"Draft\"",
            documentKind: .markdown,
            folderID: folderID
        )
        let doc2 = BindDocumentRecord(
            name: "Data Flow Diagram",
            documentKind: .excalidraw,
            folderID: folderID
        )
        let unfiledDoc = BindDocumentRecord(
            name: "Quick Brainstorm <Q&A>",
            documentKind: .plainText,
            folderID: nil
        )

        try await store.createDocument(doc1)
        try await store.createDocument(doc2)
        try await store.createDocument(unfiledDoc)

        let catalog = try await store.exportKnowledgeCatalog()
        #expect(catalog.totalDocumentCount == 3)
        #expect(catalog.totalFolderCount == 2)   // includes the Inbox

        let xml = catalog.toXMLString()
        #expect(xml.contains("<bind_library total_documents=\"3\""))
        // Check XML escaping of special characters
        #expect(xml.contains("Engineering &amp; Science &lt;2026&gt;"))
        #expect(xml.contains("Architecture &amp; Spec &quot;Draft&quot;"))
        #expect(xml.contains("Quick Brainstorm &lt;Q&amp;A&gt;"))
        #expect(xml.contains("kind=\"markdown\""))
        #expect(xml.contains("kind=\"excalidraw\""))
    }

    // MARK: - 10. DocumentKind Inference Guard

    @Test func documentKindInference() {
        #expect(DocumentKind.infer(from: URL(fileURLWithPath: "file.md")) == .markdown)
        #expect(DocumentKind.infer(from: URL(fileURLWithPath: "file.pdf")) == .pdf)
        #expect(DocumentKind.infer(from: URL(fileURLWithPath: "file.html")) == .html)
        #expect(DocumentKind.infer(from: URL(fileURLWithPath: "diagram.excalidraw")) == .excalidraw)
        #expect(DocumentKind.infer(from: URL(fileURLWithPath: "note.txt")) == .plainText)
        // .binddoc is the generic payload container, must NOT be misinferred as .excalidraw
        #expect(DocumentKind.infer(from: URL(fileURLWithPath: "managed.binddoc")) != .excalidraw)
    }

    @Test func documentKindClassifiesRasterImages() {
        for ext in ["png", "jpg", "jpeg", "heic", "heif", "gif", "webp", "tiff", "tif", "bmp", "PNG"] {
            #expect(DocumentKind.infer(from: URL(fileURLWithPath: "pic.\(ext)")) == .image, "\(ext)")
        }
        #expect(DocumentKind.infer(from: URL(fileURLWithPath: "logo.svg")) != .image)
    }

    @Test func documentKindClassifiesBinariesAsOther() {
        let table: [(String, DocumentKind)] = [
            ("a.mp3", .other), ("b.epub", .other), ("c.ttf", .other), ("d.zip", .other), ("e.mp4", .other),
            ("f.txt", .plainText), ("g.md", .markdown), ("h.json", .code), ("i.swift", .code),
            ("Makefile", .plainText), ("LICENSE", .plainText), ("notes.unknownext", .plainText), ("c.csv", .plainText)
        ]
        for (name, kind) in table {
            #expect(DocumentKind.infer(from: URL(fileURLWithPath: name)) == kind, "\(name)")
        }
    }
}
