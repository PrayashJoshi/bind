import AppKit
import Foundation
import Testing
@testable import Bind

/// Branch 1.4: what a paste carries, and where a pasted image is stored.
@Suite @MainActor struct BindPastedImageTests {
    struct Env {
        let store: BindMetadataStore
        let provider: BindStorageProvider
        let base: URL
        let root: URL
        let folder: BindLinkedFolderRecord
        func cleanup() { try? FileManager.default.removeItem(at: base) }
    }

    private func makeEnv() async throws -> Env {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("BindPaste-\(UUID().uuidString)", isDirectory: true)
        let root = base.appendingPathComponent("linked", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let store = BindMetadataStore(inMemory: true)
        let provider = BindStorageProvider(metadataStore: store, contentStorage: BindContentStorage(baseDirectory: base.appendingPathComponent("support", isDirectory: true)))
        let folder = try await store.createLinkedFolder(BindLinkedFolderRecord(name: "linked", url: root, bookmarkData: try BindSecurityScopedBookmark.createBookmark(for: root)))
        return Env(store: store, provider: provider, base: base, root: root, folder: folder)
    }

    private func pasteboard() -> NSPasteboard { NSPasteboard(name: NSPasteboard.Name("bind.test.\(UUID().uuidString)")) }

    private func pngData() throws -> Data {
        let rep = try #require(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 8, pixelsHigh: 8, bitsPerSample: 8, samplesPerPixel: 4,
                                                hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        return try #require(rep.representation(using: .png, properties: [:]))
    }

    // MARK: What a paste carries

    @Test func aScreenshotBecomesAStampedPngEmbed() throws {
        let pb = pasteboard(); defer { pb.releaseGlobally() }
        pb.clearContents()
        pb.setData(try pngData(), forType: .png)
        let image = try #require(PastedImage.read(pb, at: Date(timeIntervalSince1970: 0)))
        #expect(image.name.hasPrefix("Pasted image 19700101-") && image.name.hasSuffix(".png"))
        #expect(image.embed == "![[\(image.name)]]")
        #expect(PastedImage.stamp(Date()).count == "yyyyMMdd-HHmmssSSS".count)
    }

    @Test func aCopiedImageFileIsImportedAsItselfNotItsIcon() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("BindPasteSrc-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("anim.GIF")
        try Data("GIF89a".utf8).write(to: file)
        let pb = pasteboard(); defer { pb.releaseGlobally() }
        pb.clearContents()
        pb.writeObjects([file as NSURL])
        pb.setData(try pngData(), forType: .png)            // the file's icon
        let image = try #require(PastedImage.read(pb))
        #expect(image.name.hasSuffix(".gif"))
        guard case .file(let url) = image.payload else { Issue.record("expected the file"); return }
        #expect(url.lastPathComponent == "anim.GIF")
    }

    @Test func textWinsOverAPictureOfThatText() throws {
        let pb = pasteboard(); defer { pb.releaseGlobally() }
        pb.clearContents()
        pb.setString("some styled words", forType: .string)
        pb.setData(NSImage(size: NSSize(width: 4, height: 4), flipped: false) { _ in true }.tiffRepresentation ?? Data(), forType: .tiff)
        #expect(PastedImage.read(pb) == nil)
    }

    @Test func anOversizedPayloadIsRefused() throws {
        let pb = pasteboard(); defer { pb.releaseGlobally() }
        pb.clearContents()
        pb.setData(Data(count: PastedImage.maxBytes + 1), forType: .png)
        #expect(PastedImage.read(pb) == nil)
    }

    // MARK: Where it goes

    @Test func linkedNoteGetsAnAttachmentsFolderBesideIt() async throws {
        let env = try await makeEnv(); defer { env.cleanup() }
        let location = ActiveStorageLocation.linkedFolder(folder: env.folder, subpath: "notes")
        let note = try await env.provider.createDocument(name: "Idea", kind: .markdown, initialContent: Data("# Idea".utf8), in: location)
        let image = PastedImage(name: "Pasted image 20261107-120000123.png", payload: .data(try pngData()))

        let noteID = try #require(note.sourceID)
        let item = try #require(try await image.store(besides: noteID, draftLocation: nil, using: env.provider))
        #expect(FileManager.default.fileExists(atPath: env.root.appendingPathComponent("notes/attachments/Pasted image 20261107-120000123.png").path))
        #expect(item.kind == .image)
        #expect(item.name + ".png" == "Pasted image 20261107-120000123.png")     // the embed already written resolves to it
        // The name index gets its file from here, so the embed can draw.
        let urls = await env.provider.imageURLs()
        #expect(urls[try #require(item.sourceID)]?.lastPathComponent == "Pasted image 20261107-120000123.png")
    }

    @Test func managedNoteGetsOneAttachmentsChildFolderReusedEachTime() async throws {
        let env = try await makeEnv(); defer { env.cleanup() }
        let project = try await env.store.createFolder(BindFolderRecord(name: "Project"))
        let note = try await env.provider.createDocument(name: "Idea", kind: .markdown, initialContent: Data("# Idea".utf8), in: .managedFolder(project))
        let id = try #require(note.sourceID)

        let first = try await env.provider.attachmentsLocation(besides: id, draftLocation: nil)
        let second = try await env.provider.attachmentsLocation(besides: id, draftLocation: nil)
        #expect(first.folderID == second.folderID)
        let children = try await env.store.fetchFolders(parentFolderID: project.id)
        #expect(children.map(\.name) == ["attachments"])
        #expect(first.folderID == children.first?.id)
    }

    @Test func twoPastesAtOnceMakeOneAttachmentsFolder() async throws {
        let env = try await makeEnv(); defer { env.cleanup() }
        let project = try await env.store.createFolder(BindFolderRecord(name: "Project"))
        let note = try await env.provider.createDocument(name: "Idea", kind: .markdown, initialContent: Data("# Idea".utf8), in: .managedFolder(project))
        let id = try #require(note.sourceID)
        async let a = env.provider.attachmentsLocation(besides: id, draftLocation: nil)
        async let b = env.provider.attachmentsLocation(besides: id, draftLocation: nil)
        let (first, second) = try await (a, b)
        #expect(first.folderID == second.folderID)
        #expect(try await env.store.fetchFolders(parentFolderID: project.id).count == 1)
    }

    @Test func aDraftsImageGoesWhereTheDraftWillGo() async throws {
        let env = try await makeEnv(); defer { env.cleanup() }
        let draft = UUID()
        // Inbox when the draft names no place.
        let inboxAttachments = try await env.provider.attachmentsLocation(besides: draft, draftLocation: nil)
        let inbox = try await env.store.fetchFolders(parentFolderID: BindFolderRecord.inboxID)
        #expect(inbox.map(\.name) == ["attachments"])
        #expect(inboxAttachments.folderID == inbox.first?.id)
        // Its own place when it has one.
        let project = try await env.store.createFolder(BindFolderRecord(name: "Project"))
        let there = try await env.provider.attachmentsLocation(besides: draft, draftLocation: .managedFolder(project))
        #expect(try await env.store.fetchFolders(parentFolderID: project.id).first?.id == there.folderID)
        // A linked place, even one that doesn't exist yet.
        let linked = try await env.provider.attachmentsLocation(besides: draft, draftLocation: .linkedFolder(folder: env.folder, subpath: "new"))
        if case .linkedFolder(_, let subpath) = linked { #expect(subpath == "new/attachments") } else { Issue.record("expected linked") }
    }
}
