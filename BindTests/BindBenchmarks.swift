import Foundation
import GRDB
import PDFKit
import Testing
import os
@testable import Bind

/// Opt-in: `BIND_RUN_BENCHMARKS=1`. Measure in Release.
@Suite("Bind benchmarks", .serialized)
struct BindBenchmarks {
    static let enabled = ProcessInfo.processInfo.environment["BIND_RUN_BENCHMARKS"] == "1"

    private func measure(_ label: String, runs: Int = 20, _ body: () async throws -> Void) async rethrows {
        var samples: [Double] = []
        let clock = ContinuousClock()
        for _ in 0..<runs {
            let d = try await clock.measure { try await body() }
            samples.append(Double(d.components.seconds) * 1000 + Double(d.components.attoseconds) / 1e15)
        }
        report(label, samples)
    }

    private func report(_ label: String, _ unsorted: [Double]) {
        let samples = unsorted.sorted(), runs = samples.count
        let line = "BENCH \(label): p50=\(String(format: "%.2f", samples[runs / 2])) ms p95=\(String(format: "%.2f", samples[Int(Double(runs) * 0.95) - 1])) ms\n"
        print(line, terminator: "")
        // xcodebuild swallows test stdout; also append to a temp file for easy reading.
        let out = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("bind-bench.txt")
        if let h = try? FileHandle(forWritingTo: out) { h.seekToEndOfFile(); h.write(Data(line.utf8)); try? h.close() }
        else { try? Data(line.utf8).write(to: out) }
    }

    private func seed(_ store: BindMetadataStore) async throws -> [UUID] {
        var folders: [UUID] = []
        for i in 0..<200 { folders.append(try await store.createFolder(BindFolderRecord(name: "f\(i)")).id) }
        let docs = (0..<10_000).map { BindDocumentRecord(name: "d\($0)", folderID: folders[$0 % 200]) }
        try await store.dbWriter.write { db in for d in docs { try DocumentRow(d).insert(db) } }
        return folders
    }

    /// A keystroke's results at 20k names. The worst query matches nothing, so every name and path is scanned.
    @Test(.enabled(if: BindBenchmarks.enabled)) func paletteKeystrokeOn20kNames() async throws {
        let names = SourceNameIndex()
        names.replace(with: (0..<20_000).map {
            NamedSource(id: UUID(), name: "Note \($0) about topic \($0 % 97)", ext: "md", kind: .markdown, folderKey: "f\($0 % 200)", rootKey: "managed",
                        lastOpenedAt: nil, path: "Area \($0 % 20)/Folder \($0 % 200)")
        })
        await measure("palette keystroke, 20k names, nothing matches", runs: 50) { _ = names.complete("zzqx", limit: CommandPaletteModel.fileLimit) }
        await measure("palette keystroke, 20k names, common word", runs: 50) { _ = names.complete("topic 5", limit: CommandPaletteModel.fileLimit) }
    }

    @Test(.enabled(if: BindBenchmarks.enabled)) func folderFetchAndFetchAll() async throws {
        let store = BindMetadataStore(inMemory: true)
        let folders = try await seed(store)
        try await measure("fetchDocuments(in:)") { _ = try await store.fetchDocuments(in: folders[7]) }
        try await measure("fetchAllDocuments(10k)") { _ = try await store.fetchAllDocuments() }
    }

    @Test(.enabled(if: BindBenchmarks.enabled)) func insert1kAndDeleteSubtree() async throws {
        let store = BindMetadataStore(inMemory: true)
        _ = try await seed(store)
        try await measure("insert 1k docs") {
            let docs = (0..<1000).map { BindDocumentRecord(name: "n\($0)") }
            try await store.dbWriter.write { db in for d in docs { try DocumentRow(d).insert(db) } }
        }
        try await measure("deleteFolder(500 descendants)", runs: 5) {
            let root = try await store.createFolder(BindFolderRecord(name: "r"))
            var parent = root.id
            for i in 0..<500 { parent = try await store.createFolder(BindFolderRecord(name: "c\(i)", parentFolderID: parent)).id }
            try await store.deleteFolder(id: root.id, deleteContents: true)
        }
    }

    private func log(_ line: String) {
        print(line, terminator: "")
        let out = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("bind-bench.txt")
        if let h = try? FileHandle(forWritingTo: out) { h.seekToEndOfFile(); h.write(Data(line.utf8)); try? h.close() }
        else { try? Data(line.utf8).write(to: out) }
    }

    /// 20,000 files in 1,000 directories.
    @Test(.enabled(if: BindBenchmarks.enabled)) func linkedFolderReconcile20k() async throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("BindBench-\(UUID().uuidString)", isDirectory: true)
        let root = base.appendingPathComponent("linked", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: base) }
        let fm = FileManager.default
        for d in 0..<1000 {
            let dir = root.appendingPathComponent("dir\(d)", isDirectory: true)
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            for f in 0..<20 { fm.createFile(atPath: dir.appendingPathComponent("f\(f).md").path, contents: Data("x\(d)-\(f)".utf8)) }
        }
        let store = BindMetadataStore(inMemory: true)
        let folder = try await store.createLinkedFolder(BindLinkedFolderRecord(
            name: "bench", url: root, bookmarkData: try BindSecurityScopedBookmark.createBookmark(for: root)))
        let reconciler = SourceReconciler(store: store)
        let clock = ContinuousClock()
        func ms(_ d: Duration) -> Double { Double(d.components.seconds) * 1000 + Double(d.components.attoseconds) / 1e15 }

        let first = ms(try await clock.measure { try await reconciler.fullReconcile(folder: folder) })
        let second = ms(try await clock.measure { try await reconciler.fullReconcile(folder: folder) })

        // Phase breakdown of a no-change pass (diagnostic).
        var scanned: [ScannedEntry] = []
        let scanMs = ms(clock.measure { scanned = LinkedFolderScanner.scan(root: root) ?? [] })
        var existing: [SourceRecord] = []
        let fetchMs = ms(try await clock.measure { existing = try await store.fetchAllSources(linkedFolderID: folder.id) })
        let planMs = ms(clock.measure {
            _ = SourceReconciler.plan(folderID: folder.id, existing: existing, scanned: scanned, scope: { _ in true }, hash: { _ in nil })
        })
        log("BENCH reconcile20k phases: scan=\(String(format: "%.0f", scanMs)) fetch=\(String(format: "%.0f", fetchMs)) plan=\(String(format: "%.0f", planMs)) ms\n")

        var urls: [URL] = []
        for i in 0..<100 {
            let old = root.appendingPathComponent("dir\(i)/f0.md"), new = root.appendingPathComponent("dir\(i)/renamed0.md")
            try fm.moveItem(at: old, to: new)
            urls += [old, new]
        }
        let renames = ms(try await clock.measure { try await reconciler.apply(folder: folder, urls: urls) })
        log("BENCH reconcile20k: first=\(String(format: "%.0f", first)) ms noChange=\(String(format: "%.0f", second)) ms renames100=\(String(format: "%.1f", renames)) ms\n")
        #expect(first < 4000)
        #expect(second < 1000)
        #expect(renames < 100)
    }
}

extension BindBenchmarks {
    /// Resolves 1,000 anchors against a 1 MB string, after normalizing once.
    @Test(.enabled(if: BindBenchmarks.enabled)) func resolve1kAnchorsOn1MB() async throws {
        var rng = BindAnchoringTests.Rng(s: 7)
        var parts: [String] = []
        var count = 0
        while parts.joined(separator: "\n\n").utf16.count < 1_000_000 {
            parts.append((0..<4).map { BindAnchoringTests.sentence(count * 4 + $0, &rng) }.joined(separator: " "))
            count += 1
            if count > 6000 { break }
        }
        let original = parts.joined(separator: "\n\n")
        let anchors = (0..<1000).map { BindAnchoringTests.anchor(original, containing: "Entry \($0 * 8 + 1) says") }
        parts.insert("Inserted so everything moves.", at: 1)
        let text = parts.joined(separator: "\n\n")
        let resolver = TextAnchorResolver(text: text)
        _ = resolver.resolve(anchors[0])                      // normalizes once
        let clock = ContinuousClock()
        let d = clock.measure { for a in anchors { _ = resolver.resolve(a) } }
        let ms = Double(d.components.seconds) * 1000 + Double(d.components.attoseconds) / 1e15
        let line = "BENCH resolve 1k anchors on \(text.utf16.count) units: \(String(format: "%.1f", ms)) ms\n"
        print(line, terminator: "")
        let out = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("bind-bench.txt")
        if let h = try? FileHandle(forWritingTo: out) { h.seekToEndOfFile(); h.write(Data(line.utf8)); try? h.close() } else { try? Data(line.utf8).write(to: out) }
        #expect(ms < 100)
    }
}

extension BindBenchmarks {
    static func report(_ line: String) {
        print(line, terminator: "")
        let out = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("bind-bench.txt")
        if let h = try? FileHandle(forWritingTo: out) { h.seekToEndOfFile(); h.write(Data(line.utf8)); try? h.close() } else { try? Data(line.utf8).write(to: out) }
    }

    /// Backlinks with 20k link rows (bare, path-form and same-name), and mentions when the name is a common word.
    @Test(.enabled(if: BindBenchmarks.enabled)) func backlinksOn20kRows() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("bind-links-bench-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let database = try IndexDatabase(path: dir.appendingPathComponent("Index.sqlite"))
        let names = SourceNameIndex()
        var sources = (0..<2_000).map { NamedSource(id: UUID(), name: "Note \($0)", ext: "md", kind: .markdown, folderKey: "f\($0 % 20)", rootKey: "managed", lastOpenedAt: nil) }
        let hub = NamedSource(id: UUID(), name: "lantern", ext: "pdf", kind: .pdf, folderKey: "f0", rootKey: "managed", lastOpenedAt: nil, path: "refs")
        let twin = NamedSource(id: UUID(), name: "lantern", ext: "pdf", kind: .pdf, folderKey: "f1", rootKey: "managed", lastOpenedAt: nil, path: "other")
        sources += [hub, twin]
        names.replace(with: sources)
        let notes = Array(sources.prefix(2_000))
        for (n, note) in notes.enumerated() {
            var text = ""
            var links: [ParsedLink] = []
            for i in 0..<10 {
                // 2% of rows reach the hub or its twin, half of those in path form. The rest go elsewhere.
                let hit = (n * 10 + i) % 50 == 0
                let target = hit ? (i % 2 == 0 ? "refs/lantern" : "lantern") : "Note \((n + i + 1) % 2_000)"
                let token = "[[\(target)]]"
                links.append(ParsedLink(range: NSRange(location: (text as NSString).length, length: (token as NSString).length), target: target, isEmbed: false))
                text += "\(token) lantern words river stone amber quiet\n"
            }
            let passage = ExtractedPassage(pageIndex: nil, heading: nil, start: 0, end: (text as NSString).length, text: text)
            try await database.writer.write { [links] db in
                try IndexWriter.insert(db, sourceID: note.id, isCode: false, passages: [passage], firstOrdinal: 0)
                try IndexWriter.replaceLinks(db, sourceID: note.id, links: links)
            }
        }
        let service = BacklinkService(database: database, names: names)
        func ms(_ d: Duration) -> Double { Double(d.components.seconds) * 1000 + Double(d.components.attoseconds) / 1e15 }
        let clock = ContinuousClock()
        var samples: [Double] = []
        var found = 0
        for _ in 0..<60 { samples.append(ms(try await clock.measure { found = try await service.links(to: hub.id).count })) }
        samples.sort()
        Self.report("BENCH backlinks 20k rows: \(found) notes, p50=\(String(format: "%.2f", samples[30])) ms p95=\(String(format: "%.2f", samples[56])) ms\n")
        var mentions = UnlinkedMentions()
        let elapsed = await clock.measure { mentions = await service.mentions(of: hub.id, excluding: []) }
        Self.report("BENCH mentions, every note matches: \(mentions.notes.count) notes in \(String(format: "%.1f", ms(elapsed))) ms, partial \(mentions.isPartial)\n")
        #expect(samples[56] < 50)
    }

    /// A centre with 400 linkers among 20k rows, half of them in path form, which is the part that scans.
    @Test(.enabled(if: BindBenchmarks.enabled)) func neighbourhoodOn20kRows() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("bind-neighbours-bench-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let database = try IndexDatabase(path: dir.appendingPathComponent("Index.sqlite"))
        let names = SourceNameIndex()
        var sources = (0..<2_000).map { NamedSource(id: UUID(), name: "Note \($0)", ext: "md", kind: .markdown, folderKey: "f\($0 % 20)", rootKey: "managed", lastOpenedAt: nil) }
        let hub = NamedSource(id: UUID(), name: "lantern", ext: "md", kind: .markdown, folderKey: "f0", rootKey: "managed", lastOpenedAt: nil, path: "refs")
        sources.append(hub)
        names.replace(with: sources)
        for (n, note) in sources.prefix(2_000).enumerated() {
            var text = ""
            var links: [ParsedLink] = []
            for i in 0..<10 {
                let target = i == 0 && n < 400 ? (n % 2 == 0 ? "refs/lantern" : "lantern") : "Note \((n + i + 1) % 2_000)"
                let token = "[[\(target)]]"
                links.append(ParsedLink(range: NSRange(location: (text as NSString).length, length: (token as NSString).length), target: target, isEmbed: false))
                text += "\(token)\n"
            }
            try await database.writer.write { [links] db in try IndexWriter.replaceLinks(db, sourceID: note.id, links: links) }
        }
        let service = BacklinkService(database: database, names: names)
        var found = 0
        await measure("neighbourhood, 400 linkers, 20k rows", runs: 60) { found = (try? await service.neighbourhood(of: hub.id).linkedFrom.count) ?? 0 }
        #expect(found == 400)
    }

    /// One step down a column of the worst case, 400 linkers. No layout: positions are SwiftUI's now.
    @MainActor @Test(.enabled(if: BindBenchmarks.enabled)) func cardFocusStep() async {
        let (browser, _) = walkableBrowser(perSide: 400)
        browser.move(.down)
        for _ in 0..<399 { browser.move(.down) }            // the end of the column is the slowest place to look up
        var forward = false
        #expect(sample("card focus step, end of a 400-row column", runs: 200) {
            browser.move(forward ? .down : .up)
            forward.toggle()
        } < 1)
    }

    /// Back and Forward put stored values on screen, so this is their whole cost before SwiftUI draws.
    @MainActor @Test(.enabled(if: BindBenchmarks.enabled)) func trailBackAndForward() async {
        let (browser, area) = walkableBrowser(perSide: 8)
        for _ in 0..<40 {
            browser.move(.down)
            await browser.recentre(on: UUID())
            if let id = browser.centreID { browser.show(area, for: id) }
        }
        #expect(browser.trail.count == 41)
        var back = true
        #expect(sample("trail back or forward, 41 stops, 16 cards", runs: 200) {
            if back { browser.goBack() } else { browser.goForward() }
            back.toggle()
        } < 1)
    }

    @MainActor private func walkableBrowser(perSide: Int) -> (LibraryBrowser, Neighbourhood) {
        let browser = LibraryBrowser()
        browser.resolveItem = { id in BindStorageItem(id: id.uuidString, name: "Stop", kind: .markdown, locationType: .managed(documentID: id, folderID: nil)) }
        browser.isPresent = { _ in true }
        let id = UUID()
        browser.look(at: BindStorageItem(id: id.uuidString, name: "File", kind: .markdown, locationType: .managed(documentID: id, folderID: nil)), in: .rootLibrary)
        browser.enterPage()
        let area = Neighbourhood(linkedFrom: (0..<perSide).map { Neighbour(target: .file(UUID()), name: "A\($0)") },
                                 linksTo: (0..<perSide).map { Neighbour(target: .file(UUID()), name: "B\($0)") })
        browser.show(area, for: id)
        return (browser, area)
    }

    /// From a saved file to `follow` handing over the new link. A real edit adds `DocumentSession.autosaveDelay`.
    @Test(.enabled(if: BindBenchmarks.enabled)) func savedLinkToVisible() async throws {
        let env = try BindIndexTests.Env(onDisk: true)
        let names = SourceNameIndex()
        let target = NamedSource(id: UUID(), name: "Topic", ext: "md", kind: .markdown, folderKey: "", rootKey: "managed", lastOpenedAt: nil)
        let note = NamedSource(id: UUID(), name: "Note", ext: "md", kind: .markdown, folderKey: "", rootKey: "managed", lastOpenedAt: nil)
        names.replace(with: [target, note])
        let body = BindIndexTests.lorem(40)
        try await env.add(.markdown, "note.md", Data(body.utf8), id: note.id)
        await env.index(note.id)
        let url = try #require(env.urls.withLock { $0[note.id] })
        var updates = env.service.backlinkService(names: names).follow(target.id).makeAsyncIterator()
        _ = await updates.next()
        var samples: [Double] = []
        let clock = ContinuousClock()
        for run in 0..<20 {
            let text = body + (run % 2 == 0 ? "\n\n[[Topic]] \(run)\n" : "\n\nnone \(run)\n")
            try Data(text.utf8).write(to: url)
            var record = try #require(try await env.store.fetchSource(id: note.id))
            record.size = Int64(text.utf8.count); record.mtime = Date(timeIntervalSince1970: 3_000 + Double(run))
            try await env.store.apply(SourceChangeSet(updates: [record]))
            let start = clock.now
            await env.service.enqueue(note.id, .open)
            _ = await updates.next()
            let d = start.duration(to: clock.now)
            samples.append(Double(d.components.seconds) * 1000 + Double(d.components.attoseconds) / 1e15)
        }
        samples.sort()
        Self.report("BENCH saved link to visible, without the autosave delay: p50=\(String(format: "%.1f", samples[10])) ms max=\(String(format: "%.1f", samples[19])) ms\n")
    }

    /// Rename repair: the preview over 200 linking notes among 20k link rows, then applying it to closed notes.
    @MainActor
    @Test(.enabled(if: BindBenchmarks.enabled)) func repairPreviewAndApply200Notes() async throws {
        let env = try BindLinkRepairTests.Env()
        let paper = try await env.note("Paper")
        for n in 0..<2_000 {
            let linking = n < 200
            let text = (0..<10).map { i in linking && i < 3 ? "[[Paper]] line \(i)" : "[[Other \(i)]] line \(i)" }.joined(separator: "\n")
            let id = UUID()
            let links = LinkParser.links(in: text)
            if linking {
                _ = try await env.provider.createManagedDocument(id: id, name: "Note \(n)", kind: .markdown, initialContent: Data(text.utf8), folderID: nil)
            }
            try await env.index.writer.write { try IndexWriter.replaceLinks($0, sourceID: id, links: links) }
        }
        try await env.rename(paper, to: "Essay")
        let pending = try await env.store.fetchPendingRenames()
        let service = BacklinkService(database: env.index, names: env.names)
        func ms(_ d: Duration) -> Double { Double(d.components.seconds) * 1000 + Double(d.components.attoseconds) / 1e15 }
        let clock = ContinuousClock()
        var samples: [Double] = []
        var plan: RepairPlan?
        for _ in 0..<40 {
            let start = clock.now
            plan = try await service.repairPlan(pending)
            samples.append(ms(start.duration(to: clock.now)))
        }
        samples.sort()
        let found = try #require(plan)
        Self.report("BENCH repair preview: \(found.notes.count) notes, p50=\(String(format: "%.2f", samples[20])) ms p95=\(String(format: "%.2f", samples[37])) ms\n")
        let start = clock.now
        let skips = await env.repair.update(found, notes: Set(found.notes.map(\.id)))
        Self.report("BENCH repair apply, \(found.notes.count) closed notes: \(String(format: "%.0f", ms(start.duration(to: clock.now)))) ms, \(skips.count) skipped\n")
        #expect(samples[37] < 200)
    }

    /// Search on 300k passages, and indexing a 500-page text PDF.
    @Test(.enabled(if: BindBenchmarks.enabled)) func searchOn300kPassages() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("bind-idx-bench-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let database = try IndexDatabase(path: dir.appendingPathComponent("Index.sqlite"))
        let store = BindMetadataStore(inMemory: true)
        // Deterministic pseudo-English: 50k distinct syllable words, Zipf-distributed like natural text.
        var s: UInt64 = 99
        func next(_ n: Int) -> Int { s = s &* 6364136223846793005 &+ 1442695040888963407; return Int((s >> 33) % UInt64(n)) }
        let syll = ["ka", "to", "mi", "ra", "ne", "so", "lu", "pe", "da", "vi", "ho", "ge", "bu", "fa", "ri", "no"]
        let vocab = (0..<50_000).map { syll[$0 % 16] + syll[($0 / 16) % 16] + String($0, radix: 36) }
        func rank(from low: Int = 0) -> Int {                          // log-uniform over low..<V ≈ Zipf
            let lo = Foundation.log(Double(low + 1)), hi = Foundation.log(Double(vocab.count))
            return min(vocab.count - 1, Int(Foundation.exp(lo + (hi - lo) * Double(next(1_000_000)) / 1_000_000)) - 1)
        }
        func word() -> String { vocab[rank()] }
        /// Queries use content words: the 100 most frequent terms behave like stopwords and are measured apart.
        func queryWord() -> String { vocab[rank(from: 100)] }
        let sources = (0..<1500).map { _ in UUID() }
        for chunk in 0..<30 {
            let batch = (0..<10_000).map { _ in
                ExtractedPassage(pageIndex: nil, heading: "h\(word())", start: 0, end: 400, text: (0..<60).map { _ in word() }.joined(separator: " "))
            }
            try await database.writer.write { db in
                for (k, p) in batch.enumerated() {
                    try IndexWriter.insert(db, sourceID: sources[(chunk * 10_000 + k) % sources.count], isCode: false, passages: [p], firstOrdinal: chunk * 10_000 + k)
                }
            }
        }
        let search = SearchService(database: database, store: store)
        var samples: [Double] = []
        let clock = ContinuousClock()
        for i in 0..<60 {
            let q = (0..<(1 + i % 3)).map { _ in queryWord() }.joined(separator: " ")
            let d = try await clock.measure { _ = try await search.search(q) }
            let ms = Double(d.components.seconds) * 1000 + Double(d.components.attoseconds) / 1e15
            samples.append(ms)
            if ms > 30 { Self.report("SLOW \(q): \(String(format: "%.1f", ms)) ms\n") }
        }
        samples.sort()
        let p95 = samples[Int(Double(samples.count) * 0.95) - 1]
        let stopDuration = try await clock.measure { _ = try await search.search(vocab[3]) }
        Self.report("BENCH search stopword-like term (rank 3): \(Double(stopDuration.components.attoseconds) / 1e15) ms\n")
        let size = ["", "-wal"].compactMap { try? FileManager.default.attributesOfItem(atPath: dir.appendingPathComponent("Index.sqlite" + $0).path)[.size] as? Int }.reduce(0, +)
        Self.report("BENCH search 300k passages: p50=\(String(format: "%.2f", samples[30])) ms p95=\(String(format: "%.2f", p95)) ms; Index.sqlite=\(size / 1_000_000) MB\n")
        #expect(p95 < 40)
    }

    @Test(.enabled(if: BindBenchmarks.enabled)) func index500PagePDF() async throws {
        let env = try BindIndexTests.Env()
        let url = env.dir.appendingPathComponent("big.pdf")
        let pages = (0..<500).map { p in BindIndexTests.lorem(1, seed: p, words: 150).replacingOccurrences(of: ". ", with: ".\n") as String? }
        let lined = pages.map { $0.map { text in text.split(separator: " ").enumerated().reduce(into: [String]()) { acc, w in
            if acc.isEmpty || acc[acc.count - 1].count > 80 { acc.append(String(w.element)) } else { acc[acc.count - 1] += " " + w.element } }.joined(separator: "\n") } }
        BindIndexTests.makePDF(pages: lined, at: url)
        let id = UUID()
        env.urls.withLock { $0[id] = url }
        let size = Int64((try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
        try await env.store.apply(SourceChangeSet(inserts: [SourceRecord(id: id, storage: .managed, kind: .pdf, name: "big.pdf", size: size, mtime: Date())]))
        let clock = ContinuousClock()
        let d = await clock.measure { await env.index(id) }
        let seconds = Double(d.components.seconds) + Double(d.components.attoseconds) / 1e18
        Self.report("BENCH index 500-page PDF: \(String(format: "%.2f", seconds)) s, \(try await env.passageCount(id)) passages\n")
        #expect(seconds < 10)
    }
}

// MARK: - Indexer on a real sample folder

extension BindBenchmarks {
    static func residentBytes() -> UInt64 {
        var info = mach_task_basic_info()
        var count = mach_msg_type_number_t(MemoryLayout<mach_task_basic_info>.size / MemoryLayout<natural_t>.size)
        let kr = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), $0, &count) }
        }
        return kr == KERN_SUCCESS ? UInt64(info.resident_size) : 0
    }

    /// What Activity Monitor shows. Unlike resident size it leaves out clean mapped pages the system can drop.
    static func footprintBytes() -> UInt64 {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let kr = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) }
        }
        return kr == KERN_SUCCESS ? UInt64(info.phys_footprint) : 0
    }

    /// Opt-in and path comes from `BIND_SAMPLE_DIR`; files are copied to a temp dir first, so the sample is never modified.
    @Test(.enabled(if: BindBenchmarks.enabled && ProcessInfo.processInfo.environment["BIND_SAMPLE_DIR"] != nil))
    func indexSampleFolder() async throws {
        let fm = FileManager.default
        let sample = URL(fileURLWithPath: ProcessInfo.processInfo.environment["BIND_SAMPLE_DIR"]!, isDirectory: true)
        let dir = fm.temporaryDirectory.appendingPathComponent("bind-sample-bench-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: dir) }
        let names = try fm.contentsOfDirectory(atPath: sample.path).filter { !$0.hasPrefix(".") }.sorted()
        var urls: [UUID: URL] = [:]
        var records: [SourceRecord] = []
        var byName: [String: SourceRecord] = [:]
        for name in names {
            let url = dir.appendingPathComponent(name)
            try fm.copyItem(at: sample.appendingPathComponent(name), to: url)
            let v = try url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey, .isRegularFileKey])
            guard v.isRegularFile == true else { continue }
            let r = SourceRecord(storage: .managed, kind: DocumentKind.infer(from: url), name: name, ext: url.pathExtension,
                                 size: Int64(v.fileSize ?? 0), mtime: v.contentModificationDate)
            urls[r.id] = url; records.append(r); byName[name] = r
        }
        let table = urls
        let lock = OSAllocatedUnfairLock(initialState: table)
        let store = BindMetadataStore(inMemory: true)
        let dbDir = dir.appendingPathComponent("db", isDirectory: true)
        let dbURL = dbDir.appendingPathComponent("Index.sqlite")
        try fm.createDirectory(at: dbDir, withIntermediateDirectories: true)
        let database = try IndexDatabase(path: dbURL)
        let service = IndexingService(database: database, store: store, locate: { s in lock.withLock { $0[s.id] } })
        try await store.apply(SourceChangeSet(inserts: records))
        Self.report("BENCH sample: \(records.count) files, \(records.map { $0.size ?? 0 }.reduce(0, +) / 1_000_000) MB\n")

        func ms(_ d: Duration) -> Double { Double(d.components.seconds) * 1000 + Double(d.components.attoseconds) / 1e15 }
        func fileBytes() -> Int { ["", "-wal", "-shm"].compactMap { try? fm.attributesOfItem(atPath: dbURL.path + $0)[.size] as? Int }.reduce(0, +) }
        func marker(_ id: UUID) async throws -> String {
            try await database.writer.read { db in
                let s = try String.fetchOne(db, sql: "SELECT updated_at || '|' || fingerprint || '|' || passage_count FROM index_state WHERE source_id = ?", arguments: [id.uuidString]) ?? "none"
                let maxID = try Int64.fetchOne(db, sql: "SELECT COALESCE(MAX(id),0) FROM passage WHERE source_id = ?", arguments: [id.uuidString]) ?? 0
                return s + "|maxid=\(maxID)"
            }
        }
        func total() async throws -> Int { try await database.writer.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM passage") ?? 0 } }
        func status() async throws -> [String: String] {
            try await database.writer.read { db in
                var m: [String: String] = [:]
                for row in try Row.fetchAll(db, sql: "SELECT source_id, status, passage_count FROM index_state") { m[row["source_id"]] = "\(row["status"] as String)/\(row["passage_count"] as Int)" }
                return m
            }
        }
        func idle(timeout: Double = 900) async -> Bool {
            await withTaskGroup(of: Bool.self) { g in
                g.addTask { await service.waitUntilIdle(); return true }
                g.addTask { try? await Task.sleep(for: .seconds(timeout)); return false }
                let first = await g.next() ?? false
                g.cancelAll()
                return first
            }
        }

        // Memory sampler
        let peak = OSAllocatedUnfairLock(initialState: Self.residentBytes())
        let footprintPeak = OSAllocatedUnfairLock(initialState: Self.footprintBytes())
        let sampler = Task.detached {
            while !Task.isCancelled {
                let r = Self.residentBytes(), f = Self.footprintBytes()
                peak.withLock { $0 = max($0, r) }
                footprintPeak.withLock { $0 = max($0, f) }
                try? await Task.sleep(for: .milliseconds(25))
            }
        }
        let rssBefore = Self.residentBytes()
        let footprintBefore = Self.footprintBytes()
        let clock = ContinuousClock()

        // First searchable moment per source: a passage and its FTS row commit together.
        let startedAt = clock.now
        let firstHit = OSAllocatedUnfairLock<[String: Double]>(initialState: [:])
        let hitWatcher = Task.detached {
            while !Task.isCancelled {
                let seen = (try? await database.writer.read { try String.fetchAll($0, sql: "SELECT DISTINCT source_id FROM passage") }) ?? []
                let at = ms(startedAt.duration(to: clock.now)) / 1000
                firstHit.withLock { hits in for id in seen where hits[id] == nil { hits[id] = at } }
                try? await Task.sleep(for: .milliseconds(25))
            }
        }

        // 1. Initial catch-up
        var finished = false
        let initial = await clock.measure {
            await service.catchUp()
            finished = await idle()
        }
        hitWatcher.cancel()
        let rssAfter = Self.residentBytes()
        let footprintAfter = Self.footprintBytes()
        let st = try await status()
        let nameOf = Dictionary(uniqueKeysWithValues: records.map { ($0.id.uuidString, $0.name) })
        let passages = try await total()
        Self.report("BENCH index sample: wall=\(String(format: "%.2f", ms(initial) / 1000)) s finished=\(finished) passages=\(passages) Index.sqlite=\(String(format: "%.1f", Double(fileBytes()) / 1e6)) MB\n")
        for (k, v) in st.sorted(by: { nameOf[$0.key]! < nameOf[$1.key]! }) { Self.report("BENCH   \(nameOf[k]!): \(v)\n") }
        Self.report("BENCH rss: before=\(rssBefore / 1_000_000) MB peak=\(peak.withLock { $0 } / 1_000_000) MB after=\(rssAfter / 1_000_000) MB\n")
        Self.report("BENCH footprint: before=\(footprintBefore / 1_000_000) MB peak=\(footprintPeak.withLock { $0 } / 1_000_000) MB after=\(footprintAfter / 1_000_000) MB\n")
        for r in records where r.kind == .pdf {
            Self.report("BENCH first hit \(r.name): \(firstHit.withLock { $0[r.id.uuidString] }.map { String(format: "%.2f s", $0) } ?? "none")\n")
        }

        // 2. Re-run catchUp: nothing re-extracted (partial/OCR sources are expected to be revisited and are reported separately)
        var before: [UUID: String] = [:]
        for r in records { before[r.id] = try await marker(r.id) }
        try await Task.sleep(for: .seconds(1.2))                       // updated_at has 1 s resolution
        let again = await clock.measure { await service.catchUp(); _ = await idle() }
        var changed: [String] = []
        for r in records where try await marker(r.id) != before[r.id] { changed.append(r.name) }
        Self.report("BENCH re-catchUp: \(String(format: "%.1f", ms(again))) ms, re-extracted=\(changed)\n")

        // 3. Modify one markdown file
        if let md = records.first(where: { $0.kind == .markdown }), let url = lock.withLock({ $0[md.id] }) {
            var snap: [UUID: String] = [:]
            for r in records { snap[r.id] = try await marker(r.id) }
            try await Task.sleep(for: .seconds(1.2))
            let h = try FileHandle(forWritingTo: url); h.seekToEndOfFile(); h.write(Data("\n\nbenchmarkappendedtoken marker line.\n".utf8)); try h.close()
            let v = try URL(fileURLWithPath: url.path).resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])   // fresh URL: resource values are cached per URL
            var updated = md; updated.size = Int64(v.fileSize ?? 0); updated.mtime = v.contentModificationDate
            try await store.apply(SourceChangeSet(updates: [updated]))
            let d = await clock.measure { await service.catchUp(); _ = await idle() }
            var re: [String] = []
            for r in records where try await marker(r.id) != snap[r.id] { re.append(r.name) }
            let hits = try await service.searchService(store: store).search("benchmarkappendedtoken")
            Self.report("BENCH modify \(md.name): \(String(format: "%.1f", ms(d))) ms, re-indexed=\(re), new-token hits=\(hits.count)\n")
        }

        // 4. Rebuild
        let rebuild = await clock.measure { await service.rebuild(); _ = await idle() }
        let after = try await total()
        Self.report("BENCH rebuild: \(String(format: "%.2f", ms(rebuild) / 1000)) s, passages \(passages)(+1 appended line effects) -> \(after), Index.sqlite=\(String(format: "%.1f", Double(fileBytes()) / 1e6)) MB\n")

        // 5. Searches
        let words: [String] = try await database.writer.read { db in
            let texts = try String.fetchAll(db, sql: "SELECT text FROM passage ORDER BY RANDOM() LIMIT 200")
            var out: [String] = []
            for t in texts {
                let candidates = t.split(whereSeparator: { !$0.isLetter }).map(String.init).filter { $0.count >= 6 && $0.count <= 14 }
                if let w = candidates.randomElement(), !out.contains(w) { out.append(w) }
                if out.count == 20 { break }
            }
            return out
        }
        let search = service.searchService(store: store)
        var samples: [Double] = []
        for w in words {
            let d = try await clock.measure { _ = try await search.search(w) }
            samples.append(ms(d))
        }
        samples.sort()
        if !samples.isEmpty {
            Self.report("BENCH search x\(samples.count) on \(after) passages: p50=\(String(format: "%.2f", samples[samples.count / 2])) ms p95=\(String(format: "%.2f", samples[max(0, Int(Double(samples.count) * 0.95) - 1)])) ms max=\(String(format: "%.2f", samples.last!)) ms\n")
        }
        sampler.cancel()
        Self.report("BENCH rss final peak=\(peak.withLock { $0 } / 1_000_000) MB now=\(Self.residentBytes() / 1_000_000) MB\n")
        Self.report("BENCH footprint final peak=\(footprintPeak.withLock { $0 } / 1_000_000) MB now=\(Self.footprintBytes() / 1_000_000) MB\n")
        #expect(finished)
    }
}

// MARK: Keyboard and settling

@MainActor
extension BindBenchmarks {
    /// Main-thread work, so it is timed on main.
    private func sample(_ label: String, runs: Int = 60, _ body: () -> Void) -> Double {
        let clock = ContinuousClock()
        var samples = (0..<runs).map { _ -> Double in
            let d = clock.measure(body)
            return Double(d.components.seconds) * 1000 + Double(d.components.attoseconds) / 1e15
        }
        samples.sort()
        let p95 = samples[Int(Double(runs) * 0.95) - 1]
        Self.report("BENCH \(label): p50=\(String(format: "%.3f", samples[runs / 2])) ms p95=\(String(format: "%.3f", p95)) ms\n")
        return p95
    }

    private func treeModel(folders: Int, documents: Int) -> SidebarViewModel {
        let model = SidebarViewModel(metadataStore: BindMetadataStore(inMemory: true))
        model.managedFolders = (0..<folders).map { BindFolderRecord(name: "Folder \($0)") }
        model.managedDocuments = (0..<documents).map { BindDocumentRecord(name: "Note \($0)", folderID: model.managedFolders[$0 % folders].id) }
        return model
    }

    @Test(.enabled(if: BindBenchmarks.enabled)) func arrowStepInTheTree() throws {
        let layout = LayoutState()
        layout.selectedTabID = try #require(layout.tabs.first { $0.documentKind == .library }).id
        for (documents, expanded) in [(5_000, false), (5_000, true), (20_000, false)] {
            let model = treeModel(folders: 200, documents: documents)
            if expanded { model.expandedFolderIDs.formUnion(model.managedFolders.map { "folder-\($0.id.uuidString)" }) }
            model.selectedNodeID = "root-library"
            var down = true
            #expect(sample("arrow step, 200 folders, \(documents) notes, \(expanded ? "all open" : "folders closed")", runs: 20) {
                if down { model.moveSelectionDown(layout: layout) } else { model.moveSelectionUp(layout: layout) }
                down.toggle()
            } < 0.05)
            _ = sample("tree rebuild after a library change, \(documents) notes", runs: 20) {
                model.managedFolders = model.managedFolders
                _ = model.visibleNodes
            }
        }
    }

    /// An arrow step over file rows. The page follows after the rest, so its work isn't in this number.
    @Test(.enabled(if: BindBenchmarks.enabled)) func arrowStepOverFiles() throws {
        let layout = LayoutState()
        layout.selectedTabID = try #require(layout.tabs.first { $0.documentKind == .library }).id
        let model = treeModel(folders: 200, documents: 20_000)
        model.expandedFolderIDs.formUnion(model.managedFolders.map { "folder-\($0.id.uuidString)" })
        model.selectedNodeID = "folder-\(model.managedFolders[0].id.uuidString)"
        model.moveSelectionDown(layout: layout)
        var down = true
        #expect(sample("arrow step over files, 200 folders, 20k notes", runs: 60) {
            if down { model.moveSelectionDown(layout: layout) } else { model.moveSelectionUp(layout: layout) }
            down.toggle()
        } < 1)
    }

    @Test(.enabled(if: BindBenchmarks.enabled)) func paletteOpening() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("bind-bench-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let names = SourceNameIndex()
        names.replace(with: (0..<20_000).map {
            NamedSource(id: UUID(), name: "Note \($0)", ext: "md", kind: .markdown, folderKey: "f", rootKey: "managed",
                        lastOpenedAt: Date(timeIntervalSince1970: Double($0)), path: "")
        })
        let layout = LayoutState()
        let palette = CommandPaletteModel(layout: layout, names: names, keymap: KeymapStore(fileURL: dir.appendingPathComponent("keymap.json")))
        #expect(sample("palette model, open on files, 20k names") { palette.toggle(actions: false); palette.close() } < 0.1)
        #expect(sample("palette model, open on actions") { palette.toggle(actions: true); palette.close() } < 0.1)
        palette.toggle(actions: true)
        #expect(sample("palette keystroke, actions") { palette.setQuery(">new") } < 0.2)
    }

    @Test(.enabled(if: BindBenchmarks.enabled)) func nameIndexRebuildAndRecency() {
        let sources = (0..<20_000).map {
            NamedSource(id: UUID(), name: "Note \($0) about topic \($0 % 97)", ext: "md", kind: .markdown, folderKey: "f\($0 % 200)", rootKey: "managed",
                        lastOpenedAt: nil, path: "Area \($0 % 20)/Folder \($0 % 200)")
        }
        let names = SourceNameIndex()
        var flip = false
        _ = sample("name index rebuild, 20k", runs: 20) {                // budget 50 ms, not met: see PERFORMANCE §8
            flip.toggle()
            names.replace(with: flip ? sources : Array(sources.dropFirst()))
        }
        let opened = sources.prefix(50).enumerated().map { (id: $1.id, at: Date(timeIntervalSince1970: Double($0))) }
        #expect(sample("recency update in place, 50 rows, 20k names") { names.noteRecency(opened) } < 0.1)
    }

    @Test(.enabled(if: BindBenchmarks.enabled)) func infoRowsForAHugeNote() {
        let anchor = Anchor(sourceID: UUID(), selectors: [])
        let links = (0..<1_292).map { InboundLink(range: NSRange(location: $0 * 40, length: 12), snippet: "a passage that mentions the thing \($0)", anchor: anchor) }
        let notes = (0..<400).map { LinkingNote(id: UUID(), name: "Note \($0)", links: $0 == 0 ? links : Array(links.prefix(4))) }
        let expanded: Set<UUID> = [notes[0].id]
        #expect(sample("info rows, 400 notes, 1,292 links open") { _ = LinkRow.rows(for: notes, expanded: expanded) } < 1)
        #expect(sample("info filter keystroke, 400 notes") { _ = LinkRow.rows(for: DocumentInfoModel.matching(notes, "thing 77"), expanded: expanded) } < 5)
    }

    // MARK: Agent foundations

    @Test(.enabled(if: BindBenchmarks.enabled)) func eventLog() async throws {
        let store = BindMetadataStore(inMemory: true)
        let sources = (0..<500).map { _ in UUID() }
        for id in sources { try await store.insertTestSource(id: id) }
        let now = Date()
        let rows = (0..<100_000).map { i in
            ActivityEventRecord(time: now.addingTimeInterval(Double(-i) * 30), kind: i % 2 == 0 ? .opened : .edited, sourceID: sources[i % 500])
        }
        try await store.appendEvents(rows)
        let batch = (0..<50).map { i in ActivityEventRecord(kind: .asked, sourceID: sources[i]) }
        await measure("event batch of 50") { try? await store.appendEvents(batch) }
        await measure("sourcesTouched, last day, 100k rows") { _ = try? await store.sourcesTouched(since: now.addingTimeInterval(-86_400)) }
    }

    @Test(.enabled(if: BindBenchmarks.enabled)) func memoryRender() async throws {
        let store = BindMetadataStore(inMemory: true)
        for i in 0..<200 { try await store.addMemory(MemoryItemRecord(kind: i % 3 == 0 ? .instruction : .fact, text: "A remembered preference number \(i)", author: .user)) }
        await measure("memory render, 200 items") { _ = try? await store.renderedMemory() }
    }

    @Test(.enabled(if: BindBenchmarks.enabled)) func goalMembership() async throws {
        let store = BindMetadataStore(inMemory: true)
        let folder = try await store.createFolder(BindFolderRecord(name: "root")).id
        let docs = (0..<5_000).map { BindDocumentRecord(name: "d\($0)", folderID: folder) }
        try await store.dbWriter.write { db in for d in docs { try DocumentRow(d).insert(db) } }
        let goal = try await store.createGoal(GoalRecord(title: "Goal"))
        try await store.addGoalMember(goalID: goal.id, kind: .folder, memberID: folder)
        await measure("goal sourceIDs, 5,000 under a member folder") { _ = try? await store.goalSourceIDs(goal.id) }
        for i in 0..<50 { try await store.addMemory(MemoryItemRecord(kind: .fact, text: "fact \(i)", author: .user)) }
        let chat = UUID()
        try await store.setChatGoal(chatID: chat, goalID: goal.id)
        await measure("memory plus goal block for a prompt") { _ = try? await store.promptContext(chatID: chat).promptSections }
    }

    @Test(.enabled(if: BindBenchmarks.enabled)) func marks() async throws {
        let store = BindMetadataStore(inMemory: true)
        let sources = (0..<1_000).map { _ in UUID() }
        for id in sources { try await store.insertTestSource(id: id) }
        let anchor = try String(decoding: JSONEncoder().encode(Anchor(sourceID: sources[0], selectors: [.textPosition(start: 1, end: 2)])), as: UTF8.self)
        let now = Date()
        try await store.dbWriter.write { db in
            for i in 0..<100_000 {
                try db.execute(sql: "INSERT INTO mark(id, source_id, anchor_json, quote, intent, author, status, pos_start, created_at, updated_at) VALUES (?, ?, ?, 'a quote', 'note', 'user', 'active', ?, ?, ?)",
                               arguments: [UUID().uuidString, sources[i % 1_000].uuidString, anchor, i, now.addingTimeInterval(Double(-i)), now])
            }
        }
        await measure("marks for one source, 100k in table") { _ = try? await store.marks(sourceID: sources[7]) }
        await measure("marks by date range across library, 100k in table") { _ = try? await store.marks(from: now.addingTimeInterval(-3_600)) }
    }

    /// `search_document`'s matching over a 1,000-page book. The worst query matches nothing, so every page is scanned.
    @Test(.enabled(if: BindBenchmarks.enabled)) func documentSearchMatching() async throws {
        let page = String(repeating: "The esthetician reviews the client's intake form & notes.\n", count: 55)
        let pages = Array(repeating: page, count: 1_000)
        let pattern = try #require(TextSearchPattern("Q & Z"))
        await measure("search_document matching, 1,000 pages, nothing matches") {
            for text in pages { _ = SnippetExtractor.extractSnippets(from: text, pattern: pattern, maxSnippets: 2) }
        }
    }

    @Test(.enabled(if: BindBenchmarks.enabled)) func chatContextSummary() async throws {
        let sources = CitationSourceRegistry(sessionId: UUID(), directory: FileManager.default.temporaryDirectory)
        for i in 0..<5_000 { sources.register(.init(itemId: "doc\(i % 20)", title: "Doc", page: i % 700, text: "passage \(i)")) }
        let input = ToolInput(values: ["pages": .string("1-5")])
        let turns = (0..<1_000).map { i in
            Turn(role: .assistant, content: "reply", toolUses: i % 2 == 0 ? [ToolUseRecord(streamingId: "\(i)", name: "read", input: input)] : [],
                 usage: TurnUsage(input: 1_000 + i, output: 100))
        }
        await measure("composer lip summary, 1,000 turns, 5,000 passages") {
            _ = ChatContextSummary(turns: turns, documents: sources.documents(), contextWindow: 1_000_000)
        }
    }

    /// `search_document` on a big book, with the same query shape the agent sends.
    @Test(.enabled(if: BindBenchmarks.enabled)) func searchOneBookInTheIndex() async throws {
        let database = try IndexDatabase(path: nil)
        let store = BindMetadataStore(inMemory: true)
        let book = UUID()
        try await database.writer.write { db in
            let text = String(repeating: "The dictionary lookup handles missing keys with a default value. ", count: 12)
            for page in 0..<1_139 {
                for ordinal in 0..<4 {
                    try db.execute(sql: "INSERT INTO passage(source_id, ordinal, page_index, start, \"end\", text) VALUES (?, ?, ?, 0, ?, ?)",
                                   arguments: [book.uuidString, page * 4 + ordinal, page, text.utf16.count, text])
                    let id = db.lastInsertedRowID
                    try db.execute(sql: "INSERT INTO passage_fts(rowid, text, heading) VALUES (?, ?, NULL)", arguments: [id, text])
                }
            }
        }
        let service = SearchService(database: database, store: store)
        await measure("search_document via index, 1,139 pages, common word") {
            _ = try? await service.search("dictionary default", filters: SearchFilters(sourceIDs: [book]), limit: 10, snippetTokens: SearchHit.agentSnippetTokens)
        }
    }

    /// ⌘F's query on an indexed 1,000-page book (budget: < 100 ms to the first highlighted hit, which adds one
    /// page's highlight on main). A word on every line is the worst case: it fills the 2,000-hit cap.
    @Test(.enabled(if: BindBenchmarks.enabled)) func findInOneBook() async throws {
        let database = try IndexDatabase(path: nil)
        let book = UUID()
        let text = String(repeating: "The dictionary lookup handles missing keys with a default value. ", count: 12)
        try await database.writer.write { db in
            for page in 0..<1_000 {
                for ordinal in 0..<4 {
                    try db.execute(sql: "INSERT INTO passage(source_id, ordinal, page_index, start, \"end\", text) VALUES (?, ?, ?, ?, ?, ?)",
                                   arguments: [book.uuidString, page * 4 + ordinal, page, ordinal * text.utf16.count, (ordinal + 1) * text.utf16.count, text])
                    try db.execute(sql: "INSERT INTO passage_fts(rowid, text, heading) VALUES (?, ?, NULL)", arguments: [db.lastInsertedRowID, text])
                }
            }
            try IndexWriter.setState(db, sourceID: book, fingerprint: "f", version: PDFPassageExtractor().version, status: "done")
        }
        let service = SearchService(database: database, store: BindMetadataStore(inMemory: true))
        await measure("find in one book, 1,000 pages, word on every line (2,000 cap)") {
            _ = await PDFFinder.hits("dictionary", sourceID: book, url: nil, search: service)
        }
        await measure("find in one book, 1,000 pages, word not there") {
            _ = await PDFFinder.hits("zeppelin", sourceID: book, url: nil, search: service)
        }
    }

    /// Part E budgets on an indexed 1,000-page book with a 400-entry outline: `search_document` near-first with
    /// widening (< 50 ms), the `outline` tool (< 5 ms), and loading the label map and outline once (< 5 ms).
    @Test(.enabled(if: BindBenchmarks.enabled)) func pdfAgentTools() async throws {
        let database = try IndexDatabase(path: nil)
        let book = UUID()
        let text = String(repeating: "The dictionary lookup handles missing keys with a default value. ", count: 12)
        let entries = BookOutline.ranged((0..<400).map { ($0 % 4 == 0 ? 0 : 1, "Entry \($0)", $0 * 5 / 2) }, pageCount: 1_000)
        try await database.writer.write { db in
            for page in 0..<1_000 {
                for ordinal in 0..<4 {
                    try db.execute(sql: "INSERT INTO passage(source_id, ordinal, page_index, start, \"end\", text) VALUES (?, ?, ?, ?, ?, ?)",
                                   arguments: [book.uuidString, page * 4 + ordinal, page, ordinal * text.utf16.count, (ordinal + 1) * text.utf16.count, text])
                    try db.execute(sql: "INSERT INTO passage_fts(rowid, text, heading) VALUES (?, ?, NULL)", arguments: [db.lastInsertedRowID, text])
                }
            }
            try IndexWriter.insertPages(db, sourceID: book, pages: (0..<1_000).map {
                PageText(pageIndex: $0, label: $0 < 20 ? "p\($0)" : String($0 - 19), origin: .layer, quality: 0, failing: false, text: "")
            })
            try IndexWriter.replaceOutline(db, sourceID: book, entries: entries)
            try IndexWriter.setState(db, sourceID: book, fingerprint: "f", version: PDFPassageExtractor().version, status: "done")
        }
        await measure("label map and outline load, 1,000 pages, 400 entries (fresh cache)") {
            _ = await BookInfoCache(database: database).info(book)
        }
        let cache = BookInfoCache(database: database)
        let service = SearchService(database: database, store: BindMetadataStore(inMemory: true))
        var target = DocumentToolTarget(itemId: "tab", title: "Book", kind: .pdf, filePath: "/nonexistent.pdf", sourceID: book, totalPages: 1_000)
        target.readerPage = 500
        let targets = WorkspaceTargets(fixed: .init(active: target, all: [target]))
        let search = SearchDocumentTool(targets: targets, sources: CitationSourceRegistry(sessionId: UUID(), directory: FileManager.default.temporaryDirectory),
                                        indexSearch: { id, query, limit, pages in
                                            try await service.search(query, filters: SearchFilters(sourceIDs: [id], pages: pages), limit: limit, snippetTokens: SearchHit.agentSnippetTokens)
                                        }, bookInfo: { await cache.info($0) })
        await measure("search_document near with widening, 1,000 pages, rare word") {
            _ = try? await search.run(input: ["query": "zeppelin"], context: ToolExecutionContext())
        }
        await measure("search_document near, 1,000 pages, common word") {
            _ = try? await search.run(input: ["query": "dictionary default"], context: ToolExecutionContext())
        }
        let outline = OutlineTool(targets: targets, bookInfo: { await cache.info($0) })
        await measure("outline tool, 400 entries, depth 2") {
            _ = try? await outline.run(input: [:], context: ToolExecutionContext())
        }
    }

    /// Part D budgets: reading and storing a 400-entry outline (< 10 ms, off main), and the current chapter for a
    /// page (< 0.1 ms).
    @Test(.enabled(if: BindBenchmarks.enabled)) func bookOutline() async throws {
        let env = try BindIndexTests.Env()
        let url = env.dir.appendingPathComponent("outline.pdf")
        BindIndexTests.makePDF(pages: [String?](repeating: nil, count: 800), at: url)
        BindPDFOutlineTests.addOutline((0..<400).map { ($0 % 4 == 0 ? 0 : ($0 % 4 == 3 ? 2 : 1), "Entry \($0)", $0 * 2) }, to: url)
        let id = UUID()
        await measure("outline read, ranges, chapter paths and store, 400 entries") {
            guard let document = PDFDocument(url: url) else { return }
            let entries = BookOutline.read(document)
            _ = BookOutline.chapterPaths(entries, pageCount: document.pageCount)
            try? await env.database.writer.write { db in try IndexWriter.replaceOutline(db, sourceID: id, entries: entries) }
        }
        // A fresh document each run: labels only, then with each destination's page resolved.
        await measure("  fresh: walk labels only") {
            guard let fresh = PDFDocument(url: url), let root = fresh.outlineRoot else { return }
            var stack = [root]; var count = 0
            while let node = stack.popLast() { for i in 0..<node.numberOfChildren { if let c = node.child(at: i) { count += c.label?.count ?? 0; stack.append(c) } } }
        }
        await measure("  fresh: walk with destination pages") {
            guard let fresh = PDFDocument(url: url), let root = fresh.outlineRoot else { return }
            var stack = [root]; var count = 0
            while let node = stack.popLast() { for i in 0..<node.numberOfChildren { if let c = node.child(at: i) { count += c.destination?.page == nil ? 0 : 1; stack.append(c) } } }
        }
        // Real books, when the sample folder is there.
        let sample = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Desktop/BindSample")
        for name in ["Fluent Python.pdf", "Milady-Standard-Esthetics-Fundamentals-12th-Edition-Original-PDF-1701389070.pdf"] {
            let book = sample.appendingPathComponent(name)
            guard FileManager.default.fileExists(atPath: book.path) else { continue }
            var count = 0
            await measure("  real: \(name.prefix(14)) open + BookOutline.read + paths", runs: 10) {
                guard let fresh = PDFDocument(url: book) else { return }
                let entries = BookOutline.read(fresh)
                count = entries.count
                _ = BookOutline.chapterPaths(entries, pageCount: fresh.pageCount)
            }
            Self.report("BENCH   real: \(name.prefix(14)) entries: \(count)\n")
        }
        // The parts, to see where the time goes.
        let document = try #require(PDFDocument(url: url))
        await measure("  part: open document") { _ = PDFDocument(url: url) }
        await measure("  part: BookOutline.read") { _ = BookOutline.read(document) }
        let read = BookOutline.read(document)
        await measure("  part: chapter paths") { _ = BookOutline.chapterPaths(read, pageCount: 800) }
        await measure("  part: store") { try? await env.database.writer.write { db in try IndexWriter.replaceOutline(db, sourceID: id, entries: read) } }
        let entries = try await env.database.outline(sourceID: id)
        #expect(entries.count == 400)
        await measure("current chapter for a page, 400 entries (100 lookups)", runs: 50) {
            for page in stride(from: 0, to: 800, by: 8) { _ = BookOutline.current(entries, page: page) }
        }
    }

    /// The whole index path on the sample books, from nothing: text, quality check, labels, outline and chapter
    /// headings, written to the index. Then the outline-only job an older index gets. One run each; not a budget
    /// row, but it says how long "Indexing" stays on screen for a long book.
    @Test(.enabled(if: BindBenchmarks.enabled)) func indexRealBooks() async throws {
        let sample = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Desktop/BindSample")
        let clock = ContinuousClock()
        for name in ["Fluent Python.pdf", "Milady-Standard-Esthetics-Fundamentals-12th-Edition-Original-PDF-1701389070.pdf", "28149-AAAI26.DasS-GT.pdf"] {
            let book = sample.appendingPathComponent(name)
            guard FileManager.default.fileExists(atPath: book.path) else { continue }
            let env = try BindIndexTests.Env()
            let record = try await BindPDFTextTests.add(env, "book.pdf") { try? FileManager.default.copyItem(at: book, to: $0) }
            let service = BindPDFTextTests.service(env, brokenText: false)
            let full = await clock.measure {
                await service.enqueue(record.id, .open)
                await service.waitUntilIdle()
            }
            try await env.database.writer.write { db in
                try IndexWriter.applyOutline(db, sourceID: record.id, entries: [], chapters: [])
                try db.execute(sql: "UPDATE index_state SET outline_version = NULL")
            }
            let outline = await clock.measure {
                await service.catchUp()
                await service.waitUntilIdle()
            }
            let counts = try await env.database.writer.read { db in
                (try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM page_text") ?? 0, try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM outline") ?? 0)
            }
            Self.report("BENCH index from nothing: \(name.prefix(14)) \(counts.0) pages, \(counts.1) outline entries: \(full); outline-only job: \(outline)\n")
        }
    }

    @Test(.enabled(if: BindBenchmarks.enabled)) func understanding() async throws {
        let store = BindMetadataStore(inMemory: true)
        var topics: [TopicRecord] = []
        for i in 0..<500 { topics.append(try await store.resolveOrCreateTopic(name: "Topic \(i)")) }
        let ids = topics.map(\.id.uuidString)
        let now = Date()
        try await store.dbWriter.write { db in
            for i in 0..<50_000 {
                try db.execute(sql: "INSERT INTO evidence(time, topic_id, kind, outcome, grader, confidence) VALUES (?, ?, 'practice', ?, 'rule', 0.7)",
                               arguments: [now.addingTimeInterval(Double(-i)), ids[i % 500], Double(i % 2)])
            }
        }
        await measure("state(topic:), 50k evidence rows") { _ = try? await store.state(topicID: topics[3].id) }
    }

    // MARK: Marks (Group 4)

    /// 10k marks over 50 sources (200 each), with words drawn from a small vocabulary so search has real work.
    private func seedMarks(_ store: BindMetadataStore, total: Int) async throws -> [UUID] {
        let sources = (0..<50).map { _ in UUID() }
        for (i, id) in sources.enumerated() { try await store.insertTestSource(id: id, name: "Book \(i)") }
        let words = ["recursion", "stack", "frame", "graph", "vertex", "edge", "matrix", "vector", "thread", "lock", "leader", "quorum",
                     "clock", "commit", "cache", "page", "index", "tree", "heap", "sort"]
        try await store.dbWriter.write { db in
            for i in 0..<total {
                let source = sources[i % sources.count]
                let quote = (0..<12).map { words[($0 * 7 + i) % words.count] }.joined(separator: " ")
                let anchor = "{\"version\":1,\"sourceID\":\"\(source.uuidString)\",\"selectors\":[{\"type\":\"textQuote\",\"exact\":\"x\",\"prefix\":\"before \(i)\",\"suffix\":\"after\"},{\"type\":\"pdfPage\",\"index\":\(i / 50),\"quads\":[]}]}"
                try db.execute(sql: """
                    INSERT INTO mark(id, source_id, anchor_json, quote, intent, author, status, section, page_index, created_at, updated_at)
                    VALUES (?, ?, ?, ?, 'revisit', 'user', 'active', ?, ?, ?, ?)
                    """, arguments: [UUID().uuidString, source.uuidString, anchor, quote, "Chapter \(i % 12)", i / 50, Date(), Date()])
            }
        }
        return sources
    }

    @Test(.enabled(if: BindBenchmarks.enabled)) func marksStoreBudgets() async throws {
        let store = BindMetadataStore(inMemory: true)
        let sources = try await seedMarks(store, total: 10_000)
        try await measure("marks for one source (200 of 10k)") { _ = try await store.marks(sourceID: sources[7]) }

        let searchStore = BindMetadataStore(inMemory: true)
        _ = try await seedMarks(searchStore, total: 5_000)
        try await measure("searchMarks over 5k, all words") { _ = try await searchStore.searchMarks("recursion stack fra") }
        try await measure("searchMarks over 5k, any word") { _ = try await searchStore.searchMarks("how does the leader commit with a quorum", matching: .anyWord) }

        // Observation: from a write to the new list, for a source with 200 marks.
        var iterator = store.markChanges(sourceID: sources[7]).makeAsyncIterator()
        _ = await iterator.next()
        let target = try await store.marks(sourceID: sources[7])[0].id
        var samples: [Double] = []
        for run in 0..<20 {
            let start = ContinuousClock.now
            try await store.setMarkNote(id: target, run.isMultiple(of: 2) ? "a" : "b")
            _ = await iterator.next()
            let d = ContinuousClock.now - start
            samples.append(Double(d.components.seconds) * 1000 + Double(d.components.attoseconds) / 1e15)
        }
        report("observation, write to new list (200 marks)", samples)
    }

    /// 4.3: a 5,000-line code file with 200 marks. Open = resolve every mark and draw; a new mark = optimistic insert
    /// and redraw (the pill's click to colour on screen, without SwiftUI).
    @MainActor @Test(.enabled(if: BindBenchmarks.enabled)) func marksOnACodeFile() async throws {
        let store = BindMetadataStore(inMemory: true), source = UUID()
        try await store.insertTestSource(id: source, name: "big.swift")
        let lines = (0..<5_000).map { "    let value\($0) = compute(\($0), factor: \($0 % 17)) // step \($0)" }
        let text = lines.joined(separator: "\n")
        let ns = text as NSString
        for i in stride(from: 0, to: 5_000, by: 25) {
            let range = ns.range(of: "compute(\(i), factor")
            let anchor = PlainTextSurface.makeAnchor(sourceID: source, text: text, range: range)!
            try await store.addMark(MarkRecord(sourceID: source, anchor: anchor, quote: ns.substring(with: range), intent: .revisit))
        }
        let book = MarkBook(sourceID: source, store: store)
        while !book.isLoaded { try await Task.sleep(for: .milliseconds(5)) }

        var openSamples: [Double] = []
        for _ in 0..<20 {
            let session = DocumentSession(sourceID: source, kind: .code)
            session.startEphemeral(text: text)
            let surface = PlainTextSurface(session: session)
            _ = surface.view
            let start = ContinuousClock.now
            surface.attach(book)
            let d = ContinuousClock.now - start
            openSamples.append(Double(d.components.seconds) * 1000 + Double(d.components.attoseconds) / 1e15)
            await surface.prepareForClose()       // as a closed tab: it stops listening to the book
        }
        report("code file 5k lines, 200 marks: resolve and draw on open", openSamples)

        let session = DocumentSession(sourceID: source, kind: .code)
        session.startEphemeral(text: text)
        let surface = PlainTextSurface(session: session)
        _ = surface.view
        surface.attach(book)
        var addSamples: [Double] = []
        for i in 0..<20 {
            let range = ns.range(of: "step \(i * 7 + 3)\n")
            let snapshot = SelectionSnapshot(text: "x", anchor: PlainTextSurface.makeAnchor(sourceID: source, text: text, range: range)!, rectInWindow: .zero)
            let start = ContinuousClock.now
            book.add(intent: .note, snapshot: snapshot)        // the book redraws the surface synchronously
            let d = ContinuousClock.now - start
            addSamples.append(Double(d.components.seconds) * 1000 + Double(d.components.attoseconds) / 1e15)
        }
        report("optimistic mark insert to drawn, 200+ marks", addSamples)

        let tv = (surface.view as! NSScrollView).documentView as! NSTextView
        var keySamples: [Double] = []
        for i in 0..<50 {
            let start = ContinuousClock.now
            tv.insertText("x", replacementRange: NSRange(location: 2_000 + i, length: 0))
            let d = ContinuousClock.now - start
            keySamples.append(Double(d.components.seconds) * 1000 + Double(d.components.attoseconds) / 1e15)
        }
        report("keystroke in a 5k-line code file with 220 marks (whole edit)", keySamples)

        let plainSession = DocumentSession(sourceID: UUID(), kind: .code)
        plainSession.startEphemeral(text: text)
        let plain = PlainTextSurface(session: plainSession)
        let plainView = (plain.view as! NSScrollView).documentView as! NSTextView
        var baseSamples: [Double] = []
        for i in 0..<50 {
            let start = ContinuousClock.now
            plainView.insertText("x", replacementRange: NSRange(location: 2_000 + i, length: 0))
            let d = ContinuousClock.now - start
            baseSamples.append(Double(d.components.seconds) * 1000 + Double(d.components.attoseconds) / 1e15)
        }
        report("keystroke in the same file with no marks (baseline)", baseSamples)
        book.stop()
    }

    /// 4.4: a 40-page book with 200 marks. Open = resolve every mark off main and hand the pages their shapes; a page
    /// draw with 200 marks on it against none (the frame cost); a new mark = optimistic insert to the page's shapes.
    /// 4.7: a crop to searchable text, off main: render and write the PNG, then the page's text or OCR of the picture.
    @Test(.enabled(if: BindBenchmarks.enabled)) func cropToText() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let text = dir.appendingPathComponent("text.pdf"), figure = dir.appendingPathComponent("figure.pdf")
        BindIndexTests.makePDF(pages: [(0..<40).map { "Line \($0) of a page of ordinary words about lanterns." }.joined(separator: "\n")], at: text)
        await MarkCropTests.makeFigurePDF("CALL TREE", at: figure)
        func samples(_ url: URL, _ rect: CGRect) async -> [Double] {
            var out: [Double] = []
            for _ in 0..<8 {
                let start = ContinuousClock.now
                _ = await Task.detached { await CropImage.make(pdf: url, pageIndex: 0, rect: rect, assetID: UUID(), directory: dir) }.value
                let d = ContinuousClock.now - start
                out.append(Double(d.components.seconds) * 1000 + Double(d.components.attoseconds) / 1e15)
            }
            return out
        }
        report("Crop to searchable text, text layer (300 x 200 pt)", await samples(text, CGRect(x: 30, y: 500, width: 300, height: 200)))
        report("Crop to searchable text, OCR of a figure (612 x 140 pt)", await samples(figure, CGRect(x: 0, y: 490, width: 612, height: 140)))
    }

    /// 4.6: the Marks tab over 5k marks in 50 files. The rows are rebuilt on every filter keystroke and list change.
    @MainActor @Test(.enabled(if: BindBenchmarks.enabled)) func marksTab() async throws {
        let sources = (0..<50).map { _ in UUID() }, t0 = Date()
        let words = ["recursion", "base", "case", "stack", "frame", "lantern", "harbor", "amber", "signal", "tree"]
        let marks = (0..<5000).map { i in
            MarksTabTests.mark("\(words[i % 10]) \(words[(i / 10) % 10]) line \(i) of the passage",
                               source: sources[i % 50], intent: MarkIntent.allCases[i % 3], status: i % 40 == 0 ? .orphaned : .active,
                               note: i % 7 == 0 ? "note \(i)" : nil, at: t0.addingTimeInterval(Double(i)))
        }
        let names = Dictionary(uniqueKeysWithValues: sources.enumerated().map { ($1, "File \($0).pdf") })
        let folded = MarksTabModel.fold(marks) { names[$0] ?? "" }
        func samples(_ scope: MarksTabModel.Scope, _ text: String) -> [Double] {
            (0..<30).map { _ in
                let start = ContinuousClock.now
                _ = MarksTabModel.sections(marks, scope: scope, filter: .all, text: text, folded: folded) { names[$0] ?? "" }
                let d = ContinuousClock.now - start
                return Double(d.components.seconds) * 1000 + Double(d.components.attoseconds) / 1e15
            }
        }
        let foldSamples = (0..<30).map { _ in
            let start = ContinuousClock.now
            _ = MarksTabModel.fold(marks) { names[$0] ?? "" }
            let d = ContinuousClock.now - start
            return Double(d.components.seconds) * 1000 + Double(d.components.attoseconds) / 1e15
        }
        report("Marks tab, 5k marks, fold the search text (once per list change)", foldSamples)
        report("Marks tab, 5k marks, All Files rows (open)", samples(.allFiles, ""))
        report("Marks tab, 5k marks, All Files, one filter keystroke", samples(.allFiles, "harb"))
    }

    @MainActor @Test(.enabled(if: BindBenchmarks.enabled)) func marksOnAPDF() async throws {
        let env = try BindIndexTests.Env()
        let lines = (0..<40).map { p in (0..<45).map { "Page \(p) line \($0): the lantern keeper counted every amber signal" }.joined(separator: "\n") }
        let record = try await BindPDFTextTests.add(env, "big.pdf") { BindIndexTests.makePDF(pages: lines, at: $0) }
        let url = env.urls.withLock { $0[record.id] }!
        await env.index(record.id)
        let doc = PDFDocument(url: url)!
        for i in 0..<200 {
            let index = i % 40, page = doc.page(at: index)!
            let text = (page.string ?? "") as NSString
            let range = text.range(of: "line \(i / 40 * 9 + 1): the lantern")
            let quads = page.selection(for: range)!.selectionsByLine().map { $0.bounds(for: page) }
            let anchor = PDFSelectionAnchor.make(sourceID: record.id, pageIndex: index, label: nil, quads: quads, text: text, range: range)!
            try await env.store.addMark(MarkRecord(sourceID: record.id, anchor: anchor, quote: text.substring(with: range), intent: .explain))
        }

        var openSamples: [Double] = []
        for _ in 0..<10 {
            let (surface, _) = await BindPDFReaderTests.open(url, env: env, sourceID: record.id)
            let book = MarkBook(sourceID: record.id, store: env.store)
            while !book.isLoaded { try await Task.sleep(for: .milliseconds(1)) }
            let start = ContinuousClock.now
            surface.attach(book)
            while !surface.marksAreReady { try await Task.sleep(for: .microseconds(200)) }
            let d = ContinuousClock.now - start
            openSamples.append(Double(d.components.seconds) * 1000 + Double(d.components.attoseconds) / 1e15)
            book.stop()
        }
        report("PDF 40 pages, 200 marks: resolve off main and give pages their shapes", openSamples)

        // Every mark on one page: the worst frame. Drawn at 2x, as on a Retina screen.
        let page = try MarkPDFTests.croppedPage()
        let shapes = (0..<200).map { i in PDFMarkOverlay.Shape(rects: [CGRect(x: 120, y: 110 + Double(i) * 2.4, width: 300, height: 9)], intent: .explain, author: .user) }
        func drawSamples(_ shapes: [PDFMarkOverlay.Shape]) -> [Double] {
            (0..<30).map { _ in
                let start = ContinuousClock.now
                _ = MarkPDFTests.render(page, scale: 2, shapes: shapes)
                let d = ContinuousClock.now - start
                return Double(d.components.seconds) * 1000 + Double(d.components.attoseconds) / 1e15
            }
        }
        report("PDF page draw at 2x, no marks (baseline)", drawSamples([]))
        report("PDF page draw at 2x, then 200 marks drawn as the overlay draws them", drawSamples(shapes))

        let (surface, _) = await BindPDFReaderTests.open(url, env: env, sourceID: record.id)
        let book = MarkBook(sourceID: record.id, store: env.store)
        surface.attach(book)
        while !surface.marksAreReady { try await Task.sleep(for: .milliseconds(1)) }
        var addSamples: [Double] = []
        for i in 0..<20 {
            let index = i % 40, page = surface.document!.page(at: index)!
            let text = (page.string ?? "") as NSString
            let range = text.range(of: "line \(30 + i % 10): the lantern")
            let selection = page.selection(for: range)!
            let quads = selection.selectionsByLine().map { $0.bounds(for: page) }
            let built = surface.anchor(for: selection, on: page, index: index, quads: quads, pdfKitText: selection.string ?? "")
            let snapshot = SelectionSnapshot(text: built.text, anchor: built.anchor, rectInWindow: .zero)
            let start = ContinuousClock.now
            book.add(intent: .revisit, snapshot: snapshot)
            let d = ContinuousClock.now - start
            addSamples.append(Double(d.components.seconds) * 1000 + Double(d.components.attoseconds) / 1e15)
        }
        report("PDF optimistic mark insert to page shapes, 200+ marks", addSamples)
        book.stop()
    }

    /// Agent Pet budgets: 1536×1872 atlas generation + 57-frame (192×208) slicing (< 10 ms), pure 57-frame
    /// `CGImage.cropping` slice (< 0.5 ms), 60 `CALayer.contents` frame ticks (< 1 ms total), reading the
    /// chat's activity out of a 200-turn conversation (< 1 ms, which is what each streamed update costs the pet),
    /// and 1,000 window-clamped bubble placements (< 1 ms).
    @MainActor
    @Test(.enabled(if: BindBenchmarks.enabled)) func agentPetAtlasAndActivity() throws {
        #expect(sample("agent pet: generate 1536x1872 atlas + slice 57 frames", runs: 20) {
            let img = PetAtlas.makeBuiltInAtlasImage()
            _ = try? PetAtlas.slice(img)
        } < 10)

        let rawAtlas = PetAtlas.makeBuiltInAtlasImage()
        #expect(sample("agent pet: slice 57 frames (192x208) from CGImage", runs: 60) {
            _ = try? PetAtlas.slice(rawAtlas)
        } < 0.5)

        let suiteName = "BindPetBench-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        defaults.set(true, forKey: AgentPetController.enabledKey)
        let controller = AgentPetController(defaults: defaults)
        controller.reloadActiveAtlas()
        let spriteView = PetSpriteView(frame: NSRect(x: 0, y: 0, width: 96, height: 104))

        #expect(sample("agent pet: 60 sprite frame ticks + CALayer.contents swap", runs: 60) {
            for _ in 0..<60 {
                controller.stepFrame()
                if let image = controller.currentFrameImage { spriteView.displayFrame(image) }
            }
        } < 1.0)

        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("pet-bench-\(UUID().uuidString)", isDirectory: true)
        let chat = ChatViewModel(chatsDirectory: dir, store: SessionStore(baseDirectory: dir))
        var turns: [Turn] = []
        for i in 0..<100 {
            turns.append(Turn(role: .user, content: "Question \(i)"))
            turns.append(Turn(role: .assistant, content: String(repeating: "An answer. ", count: 40)))
        }
        chat.turns = turns
        chat.isStreaming = true
        #expect(sample("agent pet: read activity from a 200-turn chat", runs: 60) {
            _ = AgentActivity.read(from: chat)
        } < 1.0)

        let parentFrame = NSRect(x: 0, y: 0, width: 1280, height: 800)
        let petSize = NSSize(width: 96, height: 104)
        let bubbleSize = NSSize(width: 336, height: 220)
        #expect(sample("agent pet: 1,000 column-clamped bubble layout resolutions", runs: 60) {
            for i in 0..<1_000 {
                let x = CGFloat((i * 17) % 1500) - 100
                let y = CGFloat((i * 13) % 1000) - 100
                _ = PetBubbleLayout.resolve(
                    parentFrame: parentFrame,
                    proposedPetOrigin: NSPoint(x: x, y: y),
                    petSize: petSize,
                    bubbleSize: bubbleSize
                )
            }
        } < 1.0)
    }
}
