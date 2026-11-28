import AppKit
import Foundation
import Testing
@testable import Bind

/// FS-8a: one owner for an open document's text: off-main load, safe autosave, conflicts, checkpoints.
@MainActor
struct BindDocumentSessionTests {
    struct Env {
        let base: URL
        let file: URL
        let sourceID = UUID()
        let checkpoints: CheckpointService
        let store: DocumentSessionStore

        func disk() throws -> String { try String(contentsOf: file, encoding: .utf8) }
        func cleanup() { try? FileManager.default.removeItem(at: base) }
    }

    private func makeEnv(_ initial: Data = Data("hello".utf8), name: String = "a.md") throws -> Env {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("BindSessionTest-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        let file = base.appendingPathComponent(name)
        try initial.write(to: file)
        let cp = CheckpointService(store: BindMetadataStore(inMemory: true), content: BindContentStorage(baseDirectory: base.appendingPathComponent("support")))
        let store = DocumentSessionStore(checkpoints: cp, metadataStore: nil, resolveIO: { _, url in url.map { FileDocumentIO(url: $0) } })
        return Env(base: base, file: file, checkpoints: cp, store: store)
    }

    @Test func anAutosaveIsDurableButOnlyAnIntentionalSaveSettles() async throws {
        let env = try makeEnv()
        defer { try? FileManager.default.removeItem(at: env.base) }
        let s = await open(env)
        var settled = 0
        s.onSettled = { settled += 1 }

        s.edit("hello there")
        await waitUntil { s.writeCount == 1 && !s.isDirty }
        #expect(try String(contentsOf: env.file, encoding: .utf8) == "hello there")
        #expect(settled == 0)

        try await s.saveNow()                                       // nothing left to write, but the writing has settled
        #expect(settled == 1)
        try await s.saveNow()                                       // and once is enough
        #expect(settled == 1)

        s.edit("hello again")
        await waitUntil { s.writeCount == 2 && !s.isDirty }
        env.store.settle(sourceID: env.sourceID)                    // leaving the tab
        await waitUntil { settled == 2 }
        #expect(settled == 2)
    }

    private func open(_ env: Env, tab: UUID = UUID()) async -> DocumentSession {
        let s = env.store.retain(sourceID: env.sourceID, tabID: tab, kind: .markdown, fileURL: env.file)
        await waitUntil { s.state != .loading }
        return s
    }

    /// Snapshots are fire-and-forget tasks; poll instead of sleeping a fixed time (flaky under a loaded full run).
    private func waitForCheckpoint(_ env: Env, _ source: String) async {
        for _ in 0..<300 {
            if (try? await env.checkpoints.list(sourceID: env.sourceID))?.contains(where: { $0.source == source }) == true { return }
            try? await Task.sleep(for: .milliseconds(10))
        }
    }

    private func waitUntil(_ cond: @MainActor () -> Bool) async {
        for _ in 0..<400 where !cond() { try? await Task.sleep(for: .milliseconds(10)) }
    }

    @Test func loadsTextAndDecodesUTF8WithBOM() async throws {
        let env = try makeEnv(Data([0xEF, 0xBB, 0xBF]) + Data("héllo\r\nworld".utf8)); defer { env.cleanup() }
        let s = await open(env)
        #expect(s.state == .ready)
        #expect(s.text == "héllo\nworld")      // normalized to LF in memory; the CRLF is re-applied on save
    }

    @Test func rejectsBinaryAndDamagedText() async throws {
        let bin = try makeEnv(Data([0x41, 0x00, 0x42, 0x80])); defer { bin.cleanup() }
        let b = await open(bin)
        #expect(b.state == .failed(DocumentSession.cannotPreview))
        #expect(b.text.isEmpty)

        let damaged = Data("caf".utf8) + Data([0xC3, 0xA9]) + Data(" ok ".utf8) + Data([0xE9]) + Data(" x".utf8)
        let env = try makeEnv(damaged); defer { env.cleanup() }
        let d = await open(env)
        #expect(d.state == .failed(DocumentSession.damagedText))
        #expect(try Data(contentsOf: env.file) == damaged)
    }

    /// Byte-exact round trip: edit, revert, save. Every untouched byte (BOM, line endings, 8-bit encoding) must survive.
    private func roundTrip(_ original: Data, name: String = "a.md") async throws -> (s: DocumentSession, saved: Data, env: Env) {
        let env = try makeEnv(original, name: name)
        let s = await open(env)
        let before = s.text
        s.edit(before + "x"); s.edit(before)
        try await s.saveNow()
        s.edit(before + "\nend"); try await s.saveNow()
        return (s, try Data(contentsOf: env.file), env)
    }

    @Test func lineEndingsSurviveSave() async throws {
        for ending in ["\n", "\r\n", "\r"] {
            let original = Data("one\(ending)two\(ending)".utf8)
            let r = try await roundTrip(original); defer { r.env.cleanup() }
            #expect(r.s.text == "one\ntwo\n\nend")
            #expect(r.saved == Data("one\(ending)two\(ending)\(ending)end".utf8))
        }
    }

    @Test func bomAndEightBitEncodingsSurviveSave() async throws {
        let bom = Data([0xEF, 0xBB, 0xBF]) + Data("héllo\n".utf8)
        let a = try await roundTrip(bom); defer { a.env.cleanup() }
        #expect(a.saved.starts(with: [0xEF, 0xBB, 0xBF]))
        #expect(a.saved == bom + Data("\nend".utf8))

        let cp1252 = Data([0x63, 0x61, 0x66, 0xE9, 0x20, 0x93, 0x71, 0x94, 0x0A])      // café “q”
        let b = try await roundTrip(cp1252); defer { b.env.cleanup() }
        #expect(b.saved == cp1252 + Data("\nend".utf8))

        let latin1 = Data([0x63, 0x61, 0x66, 0xE9, 0x0A])
        let c = try await roundTrip(latin1); defer { c.env.cleanup() }
        #expect(c.saved == latin1 + Data("\nend".utf8))
    }

    @Test func unrepresentableCharacterFallsBackToUTF8() async throws {
        let env = try makeEnv(Data([0x63, 0x61, 0x66, 0xE9, 0x0A])); defer { env.cleanup() }
        let s = await open(env)
        s.edit(s.text + "😀")
        try await s.saveNow()
        let saved = try Data(contentsOf: env.file)
        #expect(String(data: saved, encoding: .utf8) == "café\n😀")
        #expect(!saved.contains(0x3F))
    }

    @Test func utf16WithBOMReadsAndSavesAsUTF8() async throws {
        let original = "héllo\nworld".data(using: .utf16)!      // BOM-tagged
        let env = try makeEnv(original); defer { env.cleanup() }
        let s = await open(env)
        #expect(s.text == "héllo\nworld")
        s.edit(s.text + "!")
        try await s.saveNow()
        #expect(try Data(contentsOf: env.file) == Data("héllo\nworld!".utf8))
    }

    @Test func autosaveDebouncesAndLastWriteWins() async throws {
        let env = try makeEnv(); defer { env.cleanup() }
        let s = await open(env)
        for i in 1...20 { s.edit("edit \(i)") }
        #expect(s.isDirty)
        await waitUntil { !s.isDirty }
        #expect(s.writeCount <= 2)
        #expect(try env.disk() == "edit 20")
    }

    @Test func ownWriteDoesNotTriggerReload() async throws {
        let env = try makeEnv(); defer { env.cleanup() }
        let s = await open(env)
        s.edit("mine")
        try await s.saveNow()
        s.edit("mine plus")          // newer unsaved typing
        await s.handleDiskChange()   // event for our own earlier write
        #expect(s.text == "mine plus")
        #expect(s.conflict == nil)
    }

    @Test func externalChangeReloadsCleanSession() async throws {
        let env = try makeEnv(); defer { env.cleanup() }
        let s = await open(env)
        try Data("external!".utf8).write(to: env.file)
        await s.handleDiskChange()
        #expect(s.text == "external!")
        #expect(!s.isDirty)
    }

    @Test func externalChangeOnDirtySessionCreatesConflictAndCheckpoint() async throws {
        let env = try makeEnv(); defer { env.cleanup() }
        let s = await open(env)
        s.edit("typing")
        try Data("external!".utf8).write(to: env.file)
        await s.handleDiskChange()
        #expect(s.text == "typing")
        #expect(s.conflict != nil)
        await waitForCheckpoint(env, "conflict_disk")
        let list = try await env.checkpoints.list(sourceID: env.sourceID)
        let disk = try #require(list.first { $0.source == "conflict_disk" })
        #expect(String(decoding: try await env.checkpoints.payload(of: disk.id), as: UTF8.self) == "external!")
    }

    @Test func resolveConflictKeepMineWritesBufferAfterCheckpoint() async throws {
        let env = try makeEnv(); defer { env.cleanup() }
        let s = await open(env)
        s.edit("typing")
        try Data("external!".utf8).write(to: env.file)
        await s.handleDiskChange()
        try await s.resolveConflict(keepMine: true)
        #expect(try env.disk() == "typing")
        #expect(s.conflict == nil && !s.isDirty)
        try await Task.sleep(for: .milliseconds(100))
        #expect(try await env.checkpoints.list(sourceID: env.sourceID).contains { $0.source == "before_overwrite" })
    }

    @Test func resolveConflictUseDiskLoadsDiskAfterCheckpoint() async throws {
        let env = try makeEnv(); defer { env.cleanup() }
        let s = await open(env)
        s.edit("typing")
        try Data("external!".utf8).write(to: env.file)
        await s.handleDiskChange()
        try await s.resolveConflict(keepMine: false)
        #expect(s.text == "external!" && !s.isDirty && s.conflict == nil)
        await waitForCheckpoint(env, "conflict_mine")
        let mine = try #require(try await env.checkpoints.list(sourceID: env.sourceID).first { $0.source == "conflict_mine" })
        #expect(String(decoding: try await env.checkpoints.payload(of: mine.id), as: UTF8.self) == "typing")
    }

    @Test func restoreCheckpointSnapshotsCurrentFirst() async throws {
        let env = try makeEnv(); defer { env.cleanup() }
        let s = await open(env)
        let old = try #require(try await env.checkpoints.create(sourceID: env.sourceID, source: "user", payload: Data("old".utf8)))
        s.edit("current")
        try await env.store.restore(checkpointID: old.id, sourceID: env.sourceID)
        #expect(s.text == "old")
        #expect(try env.disk() == "old")
        let before = try #require(try await env.checkpoints.list(sourceID: env.sourceID).first { $0.source == "before_restore" })
        #expect(String(decoding: try await env.checkpoints.payload(of: before.id), as: UTF8.self) == "current")
    }

    @Test func pruneKeepsNewest50AndRecentAI() async throws {
        let env = try makeEnv(); defer { env.cleanup() }
        for i in 0..<55 {
            _ = try await env.checkpoints.create(sourceID: env.sourceID, source: i == 0 ? "ai_pre" : "user", payload: Data("v\(i)".utf8))
        }
        try await env.checkpoints.prune(sourceID: env.sourceID)
        let list = try await env.checkpoints.list(sourceID: env.sourceID)
        #expect(list.count == 51)                       // 50 newest + the recent ai_pre
        #expect(list.contains { $0.source == "ai_pre" })
        // 31 days later the AI checkpoint is no longer protected.
        try await env.checkpoints.prune(sourceID: env.sourceID, now: Date().addingTimeInterval(31 * 24 * 3600))
        #expect(try await env.checkpoints.list(sourceID: env.sourceID).count == 50)
    }

    @Test func refcountReleaseFlushesPendingSave() async throws {
        let env = try makeEnv(); defer { env.cleanup() }
        let t1 = UUID(), t2 = UUID()
        let s = await open(env, tab: t1)
        _ = env.store.retain(sourceID: env.sourceID, tabID: t2, kind: .markdown, fileURL: env.file)
        s.edit("pending")
        env.store.release(tabID: t1)
        #expect(env.store.session(for: env.sourceID) === s)     // still held by the second tab
        env.store.release(tabID: t2)
        #expect(env.store.session(for: env.sourceID) == nil)
        await waitUntil { (try? env.disk()) == "pending" }
        #expect(try env.disk() == "pending")
    }

    @Test func releasedSessionIsDeallocated() async throws {
        let env = try makeEnv(); defer { env.cleanup() }
        let tab = UUID()
        weak var weakSession: DocumentSession?
        do {
            let s = await open(env, tab: tab)
            weakSession = s
        }
        env.store.release(tabID: tab)
        await waitUntil { weakSession == nil }
        #expect(weakSession == nil)           // closing the last tab ends the session and its tasks
    }

    @Test func oversizedTextFileIsNotReadForEditing() async throws {
        struct Huge: DocumentIO {
            func read() async throws -> Data { Issue.record("must not read"); return Data() }
            func write(_ data: Data) async throws {}
            func stamp() async -> DiskStamp? { DiskStamp(size: 21 * 1024 * 1024, mtime: Date()) }
        }
        let session = DocumentSession(sourceID: UUID(), kind: .plainText, fileURL: nil, checkpoints: nil)
        await session.start(io: Huge())
        #expect(session.state == .failed("File is too large to edit."))
    }

    @Test func tabModelHasNoDocumentText() {
        let id = UUID()
        let tab = TabModel(title: "t", documentKind: .markdown, sourceID: id)
        #expect(tab.sourceID == id)
    }
}

/// md-surface: which surface a kind gets.
@MainActor
struct BindMarkdownSurfaceTests {
    @Test func registryPicksMarkdownSurfaceOnlyForMarkdown() {
        let registry = SurfaceRegistry()
        func surface(_ kind: DocumentKind) -> DocumentSurface {
            let s = DocumentSession(sourceID: UUID(), kind: kind)
            s.startEphemeral(text: "# Hi")
            return registry.make(for: s)
        }
        #expect(surface(.markdown) is MarkdownSurface)
        #expect(surface(.code) is PlainTextSurface)
        #expect(surface(.plainText) is PlainTextSurface)
    }

    @Test func selectionAnchorCarriesQuotePositionAndHeadingPath() throws {
        let text = "# Top\n\n## Inner\n\nthe quick brown fox jumps over the lazy dog\n"
        let range = (text as NSString).range(of: "brown fox")
        var anchor = try #require(PlainTextSurface.makeAnchor(sourceID: UUID(), text: text, range: range))
        let path = MarkdownHeadings.path(at: range.location, in: text)
        anchor = Anchor(sourceID: anchor.sourceID, selectors: anchor.selectors + [.headingPath(path)])
        #expect(anchor.selectors.contains { if case .textQuote = $0 { true } else { false } })
        #expect(anchor.selectors.contains { if case .textPosition = $0 { true } else { false } })
        #expect(anchor.selectors.contains(.headingPath(["Top", "Inner"])))
    }

    /// ⌥⌘W flips `bind.markdown.fullWidth`; the open editor must follow without being rebuilt.
    @Test func fullWidthToggleAppliesLive() throws {
        let key = MarkdownEditorHost.fullWidthKey
        let saved = UserDefaults.standard.object(forKey: key)
        defer { if let saved { UserDefaults.standard.set(saved, forKey: key) } else { UserDefaults.standard.removeObject(forKey: key) } }
        UserDefaults.standard.set(false, forKey: key)

        let session = DocumentSession(sourceID: UUID(), kind: .markdown)
        session.startEphemeral(text: "# Title\n\nSome body text that is long enough to wrap in a narrow column.\n")
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1400, height: 900), styleMask: [.titled], backing: .buffered, defer: false)
        let surface = MarkdownSurface(session: session)
        window.contentView = surface.view
        func textView() -> NSTextView? {
            func find(_ v: NSView) -> NSTextView? { (v as? NSTextView) ?? v.subviews.lazy.compactMap(find).first }
            return find(surface.view)
        }
        func pump(until cond: () -> Bool) {
            let end = Date().addingTimeInterval(10)
            while !cond(), Date() < end { RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.01)) }
        }
        pump { textView() != nil }
        let tv = try #require(textView())
        #expect(tv.textContainer?.widthTracksTextView == false)
        let columnWidth = try #require(tv.textContainer?.size.width)
        #expect(columnWidth == MarkdownConfiguration.readingWidth)

        UserDefaults.standard.set(true, forKey: key)
        pump { tv.textContainer?.widthTracksTextView == true }
        #expect(tv.textContainer?.widthTracksTextView == true)
        #expect(tv.textContainerInset.width >= 40)
        pump { (tv.textContainer?.size.width ?? 0) > columnWidth }
        #expect((tv.textContainer?.size.width ?? 0) > columnWidth)
    }
}
