import AppKit
import Testing
@testable import Bind

/// Arrow keys and clicks look at files on the Library tab without opening them.
@MainActor
struct BindLibraryBrowserTests {
    @MainActor private struct Env {
        let store = BindMetadataStore(inMemory: true)
        let dir: URL
        let provider: BindStorageProvider
        let tree: SidebarViewModel
        let layout = LayoutState()

        init() throws {
            dir = FileManager.default.temporaryDirectory.appendingPathComponent("BindLibraryBrowserTests-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            provider = BindStorageProvider(metadataStore: store, contentStorage: BindContentStorage(baseDirectory: dir))
            tree = SidebarViewModel(metadataStore: store, storageProvider: provider)
            tree.browser = layout.browser
        }

        func goToLibrary() throws {
            layout.selectedTabID = try #require(layout.tabs.first { $0.documentKind == .library }).id
        }

        func note(_ name: String, in place: ActiveStorageLocation = .rootLibrary) async throws -> String {
            let item = try await provider.createDocument(name: name, kind: .markdown, initialContent: Data("# \(name)\n".utf8), in: place)
            return "doc-\(item.id)"
        }

        func press(_ down: Bool = true) {
            if down { tree.moveSelectionDown(layout: layout) } else { tree.moveSelectionUp(layout: layout) }
        }

        func settle() async throws { try await Task.sleep(for: SidebarViewModel.pageFollowDelay * 3) }

        var looked: String? { layout.browser.looked?.name }
    }

    private func item(_ name: String, _ kind: DocumentKind, ext: String) -> BindStorageItem {
        BindStorageItem(id: name, name: name, kind: kind, locationType: .managed(documentID: UUID(), folderID: nil),
                        fileURL: URL(fileURLWithPath: "/tmp/\(name).\(ext)"))
    }

    @Test func anArrowLooksAtAFileAndAFolderEndsTheLook() async throws {
        let env = try Env()
        defer { try? FileManager.default.removeItem(at: env.dir) }
        let folder = try await env.provider.createSubfolder(name: "A", in: .rootLibrary)
        let doc = try await env.note("Doc")
        await env.tree.loadData()
        try env.goToLibrary()

        env.tree.selectNode("folder-\(folder.folderID!.uuidString)", layout: env.layout)
        env.press()
        #expect(env.tree.selectedNodeID == doc)
        #expect(env.layout.browser.looked == nil)       // the page waits for the arrow to rest
        try await env.settle()
        #expect(env.looked == "Doc")

        env.press(false)
        try await env.settle()
        #expect(env.layout.browser.looked == nil)

        env.press()
        try await env.settle()
        #expect(env.looked == "Doc")
    }

    @Test func aFileBringsItsFolderAfterTheRestAndKeepsTheLook() async throws {
        let env = try Env()
        defer { try? FileManager.default.removeItem(at: env.dir) }
        let folder = try await env.provider.createSubfolder(name: "A", in: .rootLibrary)
        let doc = try await env.note("Inside", in: folder)
        await env.tree.loadData()
        try env.goToLibrary()
        env.tree.expand("folder-\(folder.folderID!.uuidString)")

        env.tree.selectNode("folder-\(folder.folderID!.uuidString)", layout: env.layout)
        env.layout.selectedStorageLocation = .rootLibrary
        env.press()
        #expect(env.tree.selectedNodeID == doc)
        #expect(env.layout.selectedStorageLocation == .rootLibrary)     // not yet: the arrow hasn't rested
        try await env.settle()
        #expect(env.layout.selectedStorageLocation.id == folder.id)
        #expect(env.looked == "Inside")                                 // arriving at its folder doesn't end the look

        env.layout.selectedStorageLocation = .rootLibrary               // a breadcrumb: the page went elsewhere
        #expect(env.layout.browser.looked == nil)

        env.tree.click(try #require(env.tree.findNode(id: doc)), layout: env.layout)
        #expect(env.layout.selectedStorageLocation.id == folder.id)     // a click doesn't wait
        #expect(env.looked == "Inside")
        env.tree.selectNode("folder-\(folder.folderID!.uuidString)", layout: env.layout)
        #expect(env.layout.browser.looked == nil)                       // clicking its own folder ends the look too
    }

    @Test func fastArrowsSetTheLocationOnce() async throws {
        let env = try Env()
        defer { try? FileManager.default.removeItem(at: env.dir) }
        let a = try await env.provider.createSubfolder(name: "A", in: .rootLibrary)
        let b = try await env.provider.createSubfolder(name: "B", in: .rootLibrary)
        _ = try await env.note("In A", in: a)
        _ = try await env.note("In B", in: b)
        await env.tree.loadData()
        try env.goToLibrary()
        env.tree.expand("folder-\(a.folderID!.uuidString)")
        env.tree.expand("folder-\(b.folderID!.uuidString)")
        env.tree.selectNode("root-library", layout: env.layout)

        var seen: [String] = [env.layout.selectedStorageLocation.id]
        for _ in 0..<4 {
            env.press()
            if seen.last != env.layout.selectedStorageLocation.id { seen.append(env.layout.selectedStorageLocation.id) }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(seen.count == 1)
        for _ in 0..<30 where env.layout.selectedStorageLocation.id != b.id { try await Task.sleep(for: .milliseconds(10)) }
        #expect(env.layout.selectedStorageLocation.id == b.id)
    }

    @Test func aDocumentTabIsLeftAlone() async throws {
        let env = try Env()
        defer { try? FileManager.default.removeItem(at: env.dir) }
        let first = try await env.note("One")
        _ = try await env.note("Two")
        await env.tree.loadData()
        env.tree.activateNode(first, layout: env.layout)
        let tab = env.layout.selectedTabID

        env.press()
        try await env.settle()
        #expect(env.layout.browser.looked == nil)
        #expect(env.layout.selectedTabID == tab)
    }

    @Test func aClickLooksOnTheLibraryTabAndOpensElsewhere() async throws {
        let env = try Env()
        defer { try? FileManager.default.removeItem(at: env.dir) }
        let id = try await env.note("Doc")
        await env.tree.loadData()
        let node = try #require(env.tree.findNode(id: id))

        try env.goToLibrary()
        #expect(env.tree.looksOnClick(node, layout: env.layout))
        env.tree.click(node, layout: env.layout)
        #expect(env.looked == "Doc")
        #expect(env.layout.activeTab?.documentKind == .library)

        env.layout.selectedTabID = try #require(env.layout.tabs.first { $0.documentKind == .home }).id
        #expect(!env.tree.looksOnClick(node, layout: env.layout))
    }

    @Test func aRowWithoutAFileIsNotLookedAt() async throws {
        let env = try Env()
        defer { try? FileManager.default.removeItem(at: env.dir) }
        _ = try await env.provider.createSubfolder(name: "A", in: .rootLibrary)
        await env.tree.loadData()
        try env.goToLibrary()
        let gallery = SidebarTreeNode(id: SidebarTreeNode.galleryID, name: "Gallery", kind: .gallery, documentKind: .image,
                                      isDirectory: false, depth: 0, parentID: nil, storageLocation: .gallery)
        #expect(!env.tree.looksOnClick(gallery, layout: env.layout))
    }

    @Test func recentsAndTrashLookToo() async throws {
        let env = try Env()
        defer { try? FileManager.default.removeItem(at: env.dir) }
        let id = try await env.note("Gone")
        let keep = try await env.note("Kept")
        let kept = try #require(UUID(uuidString: String(keep.dropFirst(4))))
        try await env.store.markOpened(sourceID: kept)
        await env.tree.loadData()
        try await env.tree.moveToTrash(node: try #require(env.tree.findNode(id: id)))
        await env.tree.loadData()
        try env.goToLibrary()

        env.tree.setMode(.recents, layout: env.layout)
        #expect(env.layout.browser.looked == nil)
        env.tree.selectedNodeID = nil
        env.press()
        try await env.settle()
        #expect(env.looked == "Kept")

        env.tree.setMode(.trash, layout: env.layout)
        #expect(env.layout.browser.looked == nil)
        env.tree.selectedNodeID = nil
        env.press()
        try await env.settle()
        #expect(env.looked == "Gone")
        #expect(env.layout.selectedStorageLocation == .trash)
    }

    @Test func aLibraryChangeReachesTheFileOnThePage() async throws {
        let env = try Env()
        defer { try? FileManager.default.removeItem(at: env.dir) }
        let id = try await env.note("Before")
        await env.tree.loadData()
        try env.goToLibrary()
        env.tree.selectNode("root-library", layout: env.layout)
        env.press()
        try await env.settle()
        #expect(env.looked == "Before")
        let doc = try #require(UUID(uuidString: String(id.dropFirst(4))))
        let item = BindStorageItem(id: doc.uuidString, name: "Before", kind: .markdown, locationType: .managed(documentID: doc, folderID: nil))

        _ = try await env.provider.renameItem(item, to: "After")
        await env.tree.loadData()
        #expect(env.looked == "After")

        try await env.tree.moveToTrash(node: try #require(env.tree.findNode(id: id)))
        await env.tree.loadData()
        #expect(env.layout.browser.looked == nil)
    }

    @Test func rightArrowOnAFileEntersThePageAtOnceAndOpensNothing() async throws {
        let env = try Env()
        defer { try? FileManager.default.removeItem(at: env.dir) }
        let folder = try await env.provider.createSubfolder(name: "A", in: .rootLibrary)
        let doc = try await env.note("Doc")
        await env.tree.loadData()
        try env.goToLibrary()
        env.tree.selectNode("folder-\(folder.folderID!.uuidString)", layout: env.layout)

        env.press()
        #expect(env.tree.selectedNodeID == doc)
        #expect(env.layout.browser.looked == nil)       // still resting
        env.tree.handleRightArrow(layout: env.layout)
        #expect(env.looked == "Doc")                    // a decision doesn't wait
        #expect(env.layout.browser.focus == .centre)
        let id = try #require(env.layout.browser.centreID)
        #expect(env.layout.sessions.session(for: id) == nil)
        #expect(try await env.store.fetchSource(id: id)?.lastOpenedAt == nil)
        #expect(env.layout.tabs.count == 2)
    }

    @Test func rightArrowOnAFileDoesNothingBesideADocument() async throws {
        let env = try Env()
        defer { try? FileManager.default.removeItem(at: env.dir) }
        let doc = try await env.note("Doc")
        await env.tree.loadData()
        env.tree.selectedNodeID = doc
        env.layout.selectedTabID = try #require(env.layout.tabs.first { $0.documentKind != .library }).id
        env.tree.handleRightArrow(layout: env.layout)
        #expect(env.layout.browser.looked == nil)
        #expect(env.layout.browser.focus == .tree)
    }

    @Test func rightArrowOnAFolderStillExpands() async throws {
        let env = try Env()
        defer { try? FileManager.default.removeItem(at: env.dir) }
        let folder = try await env.provider.createSubfolder(name: "A", in: .rootLibrary)
        await env.tree.loadData()
        try env.goToLibrary()
        let id = "folder-\(folder.folderID!.uuidString)"
        env.tree.selectNode(id, layout: env.layout)
        env.tree.handleRightArrow(layout: env.layout)
        #expect(env.tree.isExpanded(id))
        #expect(env.layout.browser.focus == .tree)
    }

    @Test func lookingWritesNothing() async throws {
        let env = try Env()
        defer { try? FileManager.default.removeItem(at: env.dir) }
        var ids: [UUID] = []
        for i in 0..<30 {
            let id = try await env.note(String(format: "Note %02d", i))
            ids.append(try #require(UUID(uuidString: String(id.dropFirst(4)))))
        }
        await env.tree.loadData()
        try env.goToLibrary()
        env.tree.selectNode("root-library", layout: env.layout)

        let wakesDuring = env.store.libraryChanges()
        let during = Task { var count = 0; for await _ in wakesDuring { count += 1 }; return count }
        try await Task.sleep(for: .milliseconds(50))
        for id in ids {
            env.press()
            env.tree.click(try #require(env.tree.findNode(id: "doc-\(id.uuidString)")), layout: env.layout)
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(env.layout.browser.looked != nil)
        try await env.settle()
        during.cancel()
        #expect(await during.value == 0)

        for id in ids {
            #expect(env.layout.sessions.session(for: id) == nil)
            let record = try await env.store.fetchSource(id: id)
            #expect(record?.lastOpenedAt == nil)
        }
        #expect(env.layout.tabs.count == 2)
    }

    @Test func aHeldArrowShowsOnlyTheLastFile() async throws {
        let env = try Env()
        defer { try? FileManager.default.removeItem(at: env.dir) }
        for i in 0..<10 { _ = try await env.note("Note \(i)") }
        await env.tree.loadData()
        try env.goToLibrary()
        env.tree.selectNode("root-library", layout: env.layout)

        for _ in 0..<10 {
            env.press()
            #expect(env.layout.browser.looked == nil)
            try await Task.sleep(for: .milliseconds(5))
        }
        try await env.settle()
        let selected = try #require(env.tree.selectedNodeID)
        #expect(env.looked == env.tree.findNode(id: selected)?.name)
    }

    @Test func eachKindChoosesCoverOrLive() {
        #expect(LibraryBrowser.hasLivePreview(item("a", .pdf, ext: "pdf")))
        #expect(LibraryBrowser.hasLivePreview(item("a", .markdown, ext: "md")))
        #expect(LibraryBrowser.hasLivePreview(item("a", .plainText, ext: "txt")))
        #expect(LibraryBrowser.hasLivePreview(item("a", .code, ext: "swift")))
        #expect(LibraryBrowser.hasLivePreview(item("a", .image, ext: "png")))
        #expect(LibraryBrowser.hasLivePreview(item("a", .other, ext: "zip")))

        #expect(!LibraryBrowser.hasLivePreview(item("a", .html, ext: "html")))
        #expect(!LibraryBrowser.hasLivePreview(item("a", .excalidraw, ext: "excalidraw")))
        #expect(!LibraryBrowser.hasLivePreview(item("a", .artifact, ext: "html")))
        #expect(!LibraryBrowser.hasLivePreview(item("a", .other, ext: "svg")))
        #expect(!LibraryBrowser.hasLivePreview(item("a", .other, ext: "webarchive")))

        let noFile = BindStorageItem(id: "x", name: "x", kind: .pdf, locationType: .managed(documentID: UUID(), folderID: nil))
        #expect(!LibraryBrowser.hasLivePreview(noFile))
    }

    private func spin(seconds: Double) async {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end { try? await Task.sleep(for: .milliseconds(10)) }
    }

    @Test func quickLookNeverTakesTheKeyboard() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("BindQuickLook-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("a.txt")
        try Data("Hello".utf8).write(to: file)

        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 500, height: 400), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let holder = NSTextView(frame: NSRect(x: 0, y: 0, width: 100, height: 100))
        window.contentView!.addSubview(holder)
        #expect(window.makeFirstResponder(holder))

        let container = QuickLookContainer(frame: NSRect(x: 100, y: 0, width: 400, height: 400))
        window.contentView!.addSubview(container)
        defer { container.close() }
        let item = BindStorageItem(id: "a", name: "A", kind: .plainText, locationType: .managed(documentID: UUID(), folderID: nil), fileURL: file)
        #expect(container.hitTest(NSPoint(x: 200, y: 200)) == nil)     // nothing to show: clicks reach the folder page

        container.show(item)
        let built = try #require(container.preview)
        await spin(seconds: 0.5)
        #expect(window.firstResponder === holder)

        container.show(nil)
        container.show(item)
        await spin(seconds: 0.3)
        #expect(window.firstResponder === holder)
        #expect(container.preview === built)                // one view, reused
    }
}
