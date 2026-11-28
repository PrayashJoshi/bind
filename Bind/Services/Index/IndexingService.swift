import Foundation
import GRDB
import PDFKit
import os

/// Keeps `Index.sqlite` in step with the library: a small prioritised job queue, three workers, and one
/// OCR worker. Background OCR only runs when nothing else is waiting; a "Recognize Text" run goes ahead of it.
/// Everything here is derived data, except recognized text, which is kept in `OCR.sqlite` across a rebuild.
actor IndexingService {
    enum Priority: Int, Comparable, Sendable {
        case open, changed, catchUp
        static func < (a: Self, b: Self) -> Bool { a.rawValue < b.rawValue }
    }

    static let shared: IndexingService = {
        let db = (try? IndexDatabase(path: BindStoragePaths.indexDatabaseFile)) ?? (try! IndexDatabase())
        return IndexingService(database: db, store: .shared)
    }()

    private static let logger = Logger(subsystem: "com.bind.app", category: "Index")
    static let workerCount = 3
    /// Sources above this size may fill every worker but one, so huge PDFs can't starve the small notes.
    static let bigFileBytes: Int64 = 8 * 1024 * 1024

    private struct Job { var priority: Priority; var seq: Int; var big: Bool }
    /// A source's row in `index_state`. `outline` is the `BookOutline.version` that read a PDF's outline, nil if none has.
    private struct StoredState { var fingerprint: String; var version: Int; var status: String; var pending: [PendingPage]; var outline: Int? }
    /// `requested` is a "Recognize Text" run (utility QoS); `background` is the automatic trickle.
    private enum OCRTier: Int { case requested, background }
    private struct OCRJob { var source: UUID; var page: Int; var broken: Bool; var tier: OCRTier }

    /// Settings › General: also recognize pages whose text layer is broken, without being asked. Off by default.
    static let brokenTextKey = "bind.ocr.brokenText"

    let database: IndexDatabase
    private let store: BindMetadataStore
    private let locate: @Sendable (SourceRecord) async -> URL?
    private let extractorFor: @Sendable (DocumentKind) -> (any PassageExtractor)?
    private let ocr = OCRService()
    private let recognizesBrokenText: @Sendable () -> Bool

    private var queue: [UUID: Job] = [:]
    private var seq = 0
    private var active = Set<UUID>()
    private var activeBig = Set<UUID>()
    /// Per running job: passages written so far, pages needing OCR, and whether old passages were cleared yet.
    private var progress: [UUID: (written: Int, ocr: [PendingPage], replaced: Bool)] = [:]
    private var running = 0
    private var ocrQueue: [OCRJob] = []
    /// Where each source with queued OCR lives, and the fingerprint its recognized text is saved under.
    private var ocrSources: [UUID: (url: URL, fingerprint: String)] = [:]
    /// "Recognize Text" runs in progress, for the Info tab's count.
    private var recognizing: [UUID: (done: Int, total: Int)] = [:]
    private var ocrRunning = false
    private var paused = false
    private var generation = 0
    private var idleWaiters: [CheckedContinuation<Void, Never>] = []
    private var sweepTask: Task<Void, Never>?
    private var listening = false
    private var hasCaughtUp = false
    /// `(done, total)` of jobs since the queue was last idle; `(0, 0)` when it goes idle. Newest wins.
    nonisolated let activity: AsyncStream<(done: Int, total: Int)>
    private let progressOut: AsyncStream<(done: Int, total: Int)>.Continuation
    private var jobsDone = 0, jobsTotal = 0

    init(database: IndexDatabase, store: BindMetadataStore,
         locate: (@Sendable (SourceRecord) async -> URL?)? = nil,
         extractorFor: (@Sendable (DocumentKind) -> (any PassageExtractor)?)? = nil,
         recognizesBrokenText: (@Sendable () -> Bool)? = nil) {
        (activity, progressOut) = AsyncStream.makeStream(of: (done: Int, total: Int).self, bufferingPolicy: .bufferingNewest(1))
        self.database = database
        self.store = store
        self.extractorFor = extractorFor ?? { Extractors.extractor(for: $0) }
        self.recognizesBrokenText = recognizesBrokenText ?? { UserDefaults.standard.bool(forKey: Self.brokenTextKey) }
        self.locate = locate ?? { source in await BindStorageProvider.shared.item(forSourceID: source.id)?.fileURL }
    }

    nonisolated func searchService(store: BindMetadataStore = .shared) -> SearchService {
        SearchService(database: database, store: store)
    }

    nonisolated func backlinkService(names: SourceNameIndex = .shared) -> BacklinkService {
        BacklinkService(database: database, names: names)
    }

    // MARK: Scheduling

    func enqueue(_ sourceID: UUID, _ priority: Priority, size: Int64? = nil) {
        if let existing = queue[sourceID], existing.priority <= priority { return }
        if queue[sourceID] == nil { jobsTotal += 1; progressOut.yield((jobsDone, jobsTotal)) }
        seq += 1
        queue[sourceID] = Job(priority: priority, seq: queue[sourceID]?.seq ?? seq, big: queue[sourceID]?.big == true || (size ?? 0) > Self.bigFileBytes)
        pump()
    }

    func handle(_ event: LibraryEvent) {
        switch event {
        case .contentChanged(let id), .added(let id), .missing(let id): enqueue(id, .changed)
        case .settled(let id): enqueue(id, .open)
        case .moved: break
        }
    }

    /// Launch-time scan, also re-run (debounced) when sources appear, go or change kind, which covers trash and
    /// restore: queues sources whose fingerprint or extractor version differs from `index_state`. Edits arrive as
    /// `LibraryEvent`s, and one made just before a quit differs here at the next launch.
    func catchUp() async {
        guard let sources = try? await store.fetchIndexableSources() else { return }
        let states: [String: StoredState] = (try? await database.writer.read { db in
            dispatchPrecondition(condition: .notOnQueue(.main))
            var map: [String: StoredState] = [:]
            for row in try Row.fetchAll(db, sql: "SELECT source_id, \(Self.stateColumns) FROM index_state") { map[row["source_id"]] = Self.storedState(row) }
            return map
        }) ?? [:]
        var known = Set<String>()
        for source in sources.sorted(by: { ($0.size ?? 0) < ($1.size ?? 0) }) {       // small notes first, stable order
            known.insert(source.id.uuidString)
            let state = states[source.id.uuidString]
            guard source.state == .present else {
                if state != nil { enqueue(source.id, .catchUp) }          // job removes its passages
                continue
            }
            guard let extractor = extractorFor(source.kind) else {
                if state != nil { enqueue(source.id, .catchUp) }          // kind changed to unsupported: job removes its passages
                continue
            }
            if let state, state.version == extractor.version,
               let fp = Self.fingerprint(source, url: nil), Self.matches(stored: state.fingerprint, current: fp) {
                if Self.needsOutline(source.kind, state) {                      // a quick job: the outline, not the text
                    enqueue(source.id, .catchUp)
                    continue
                }
                if state.status == "partial" {                                  // text is current: only the OCR pages are left
                    if state.pending.isEmpty { enqueue(source.id, .catchUp, size: source.size) }
                    else { await resumeOCR(source, pages: state.pending) }
                }
                continue
            }
            enqueue(source.id, .catchUp, size: source.size)
        }
        for orphan in states.keys where !known.contains(orphan) {
            if let id = UUID(uuidString: orphan) { try? await removePassages(id, isCode: false) }
        }
        try? await database.pruneOCR(keeping: known)
        if !hasCaughtUp {
            hasCaughtUp = true
            database.linksDidChange()        // whoever was waiting for `linksAreCurrent`, when nothing needed a job
        }
    }

    /// Whether `link` can be trusted to say nothing links somewhere: not before a first catch-up, during a rebuild, or with notes waiting.
    var linksAreCurrent: Bool { hasCaughtUp && queue.isEmpty && running == 0 }

    /// Subscribes to library changes for the lifetime of the app.
    func start() async {
        guard !listening else { return }
        listening = true
        let changes = store.indexableChanges()
        Task { [weak self] in
            for await _ in changes { await self?.scheduleSweep() }
        }
        await catchUp()
    }

    private func scheduleSweep() {
        sweepTask?.cancel()
        sweepTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled else { return }
            await self?.catchUp()
        }
    }

    /// Workers wait while the app has been in the background for more than 60 s.
    func setPaused(_ value: Bool) {
        paused = value
        if !value { pump() }
    }

    /// Debug: stops workers, deletes `Index.sqlite` with its `-wal`/`-shm`, recreates it and queues a catch-up.
    func rebuild() async {
        generation += 1
        hasCaughtUp = false
        queue.removeAll(); ocrQueue.removeAll(); ocrSources.removeAll()
        let stopped = Array(recognizing.keys)
        recognizing.removeAll()
        sweepTask?.cancel()
        while running > 0 || ocrRunning { try? await Task.sleep(for: .milliseconds(20)) }
        do { try database.reset() } catch { Self.logger.error("Index reset failed: \(error.localizedDescription, privacy: .public)") }
        stopped.forEach(database.pageTextDidChange)
        await catchUp()
    }

    /// Returns once no job is queued or running (tests, benchmarks).
    func waitUntilIdle() async {
        if isIdle { return }
        await withCheckedContinuation { idleWaiters.append($0) }
    }

    private var isIdle: Bool { queue.isEmpty && running == 0 && ocrQueue.isEmpty && !ocrRunning }

    private func pump() {
        while !paused, running < Self.workerCount, let next = nextJob() {
            queue[next.id] = nil
            running += 1
            active.insert(next.id)
            if next.job.big { activeBig.insert(next.id) }
            let gen = generation
            Task.detached(priority: .utility) { [self] in
                await self.run(next.id, generation: gen)
                await self.workerFinished(next.id)
            }
        }
        if !paused, !ocrRunning, let next = nextOCRJob() {
            let job = ocrQueue.remove(at: next)
            ocrRunning = true
            let gen = generation
            Task.detached(priority: job.tier == .requested ? .utility : .background) { [self] in
                await self.runOCR(job, generation: gen)
                await self.ocrFinished(job)
            }
        }
        if queue.isEmpty, running == 0, jobsTotal > 0 {
            jobsDone = 0; jobsTotal = 0; progressOut.yield((0, 0))      // OCR trickles on quietly
            database.linksDidChange()                                    // the last job may not have been a note's
        }
        if isIdle {
            let waiters = idleWaiters
            idleWaiters = []
            waiters.forEach { $0.resume() }
        }
    }

    /// Lowest `(priority, seq)` that isn't already running. Big files stay off the last free worker while a small
    /// file is waiting, unless the user opened them; with nothing small waiting, every worker may take one.
    private func nextJob() -> (id: UUID, job: Job)? {
        let running = active
        let waiting = queue.lazy.filter { !running.contains($0.key) }
        let bigAllowed = activeBig.count < Self.workerCount - 1 || !waiting.contains(where: { !$0.value.big })
        return waiting.filter { $0.value.priority == .open || !$0.value.big || bigAllowed }
            .min { ($0.value.priority, $0.value.seq) < ($1.value.priority, $1.value.seq) }
            .map { ($0.key, $0.value) }
    }

    private func workerFinished(_ id: UUID) {
        running -= 1; active.remove(id); activeBig.remove(id)
        jobsDone += 1
        progressOut.yield((jobsDone, jobsTotal))
        pump()
    }
    /// A requested page goes first. Background pages wait until no index job is queued or running.
    private func nextOCRJob() -> Int? {
        if let requested = ocrQueue.firstIndex(where: { $0.tier == .requested }) { return requested }
        return running == 0 && queue.isEmpty && !ocrQueue.isEmpty ? 0 : nil
    }

    private func ocrFinished(_ job: OCRJob) {
        ocrRunning = false
        if !ocrQueue.contains(where: { $0.source == job.source }) { ocrSources[job.source] = nil }
        if job.tier == .requested, let run = recognizing[job.source] {
            let finished = !ocrQueue.contains { $0.source == job.source && $0.tier == .requested }
            recognizing[job.source] = finished ? nil : (run.done + 1, run.total)
            database.pageTextDidChange(job.source)
        }
        pump()
    }

    /// Adds pages to the OCR queue in the order given. A page already queued keeps its place unless this asks sooner.
    private func queueOCR(_ id: UUID, pages: [PendingPage], tier: OCRTier, url: URL, fingerprint: String) {
        guard !pages.isEmpty else { return }
        let wanted = Set(pages.map(\.page))
        if tier == .requested { ocrQueue.removeAll { $0.source == id && $0.tier == .background && wanted.contains($0.page) } }
        let queued = Set(ocrQueue.lazy.filter { $0.source == id }.map(\.page))
        let jobs = pages.filter { !queued.contains($0.page) }.map { OCRJob(source: id, page: $0.page, broken: $0.broken, tier: tier) }
        // Requested pages sit ahead of the background ones, behind earlier requests.
        let at = tier == .requested ? (ocrQueue.firstIndex { $0.tier == .background } ?? ocrQueue.count) : ocrQueue.count
        ocrQueue.insert(contentsOf: jobs, at: at)
        ocrSources[id] = (url, fingerprint)
        pump()
    }

    /// Scanned pages are always recognized. Broken-text pages only when the setting is on.
    private func automatic(_ pages: [PendingPage]) -> [PendingPage] {
        recognizesBrokenText() ? pages : pages.filter { !$0.broken }
    }

    // MARK: Recognize Text

    /// OCRs every failing page of one PDF now, whatever the setting, outward from `page` (the page last read).
    /// A second call while one runs does nothing.
    func recognizeText(_ id: UUID, around page: Int = 0) async {
        guard recognizing[id] == nil, let source = try? await store.fetchSource(id: id),
              let state = await indexState(id), !state.pending.isEmpty, let url = await locate(source) else { return }
        guard recognizing[id] == nil else { return }
        let pages = Self.outward(state.pending, from: page)
        recognizing[id] = (0, pages.count)
        queueOCR(id, pages: pages, tier: .requested, url: url, fingerprint: state.fingerprint)
        database.pageTextDidChange(id)
    }

    /// Nearest pages first, the earlier one on a tie.
    nonisolated static func outward(_ pages: [PendingPage], from page: Int) -> [PendingPage] {
        pages.sorted { (abs($0.page - page), $0.page) < (abs($1.page - page), $1.page) }
    }

    /// One page, now, ahead of everything: the reader marked a passage on it. Returns the saved text if it was
    /// already recognized.
    func recognizePage(_ id: UUID, page: Int) async -> OCRPage? {
        guard let source = try? await store.fetchSource(id: id), let url = await locate(source),
              let fingerprint = Self.fingerprint(source, url: url) else { return nil }
        if let saved = try? await database.ocrPages(sourceID: id, pages: [page], fingerprint: fingerprint)[page] { return saved }
        let (ocr, gen) = (self.ocr, generation)
        guard let result = try? await ocr.recognize(url: url, pageIndex: page, qos: .userInitiated), gen == generation else { return nil }
        ocrQueue.removeAll { $0.source == id && $0.page == page }
        await land(result, id: id, page: page, fingerprint: fingerprint)
        return result
    }

    /// A PDF's page counts and any run in progress. Nil before it is indexed.
    func textStatus(_ id: UUID) async -> PDFTextStatus? {
        guard var status = try? await database.textStatuses(sourceID: id)[id] else { return nil }
        status.run = recognizing[id]
        return status
    }

    /// The setting changed. Off drops queued broken-text pages (not scans, not a requested run); on picks them up.
    func brokenTextSettingChanged() async {
        if recognizesBrokenText() { await catchUp() }
        else { ocrQueue.removeAll { $0.tier == .background && $0.broken } }
    }

    // MARK: Jobs

    private func run(_ id: UUID, generation gen: Int) async {
        while paused { try? await Task.sleep(for: .seconds(2)) }
        guard let source = try? await store.fetchSource(id: id) else { return }
        let isCode = source.kind == .code
        guard source.state == .present, !source.isDirectory, let extractor = extractorFor(source.kind) else {
            try? await removePassages(id, isCode: isCode)
            return
        }
        guard let url = await locate(source), let stamp = Self.stamp(source, url: url) else { return }
        let fingerprint = Self.fingerprint(stamp)
        if stamp.size > Self.bigFileBytes { activeBig.insert(id) }   // `.open` and `.changed` enqueue without a size
        if source.size == nil || source.mtime == nil {               // rows from before saves stored these; without them every catch-up queues the source
            try? await store.fillFileStamp(size: stamp.size, mtime: stamp.mtime, for: id)
        }
        if let state = await indexState(id), Self.matches(stored: state.fingerprint, current: fingerprint), state.version == extractor.version {
            if Self.needsOutline(source.kind, state) { await refreshOutline(id, url: url, generation: gen) }
            if state.status == "partial" {
                if state.pending.isEmpty { /* nothing recorded: fall through and re-extract */ }
                else { await resumeOCR(source, pages: state.pending); return }
            } else { return }
        }

        let interval = BindSignposts.index.beginInterval("index.extract")
        defer { BindSignposts.index.endInterval("index.extract", interval) }
        ocrQueue.removeAll { $0.source == id }
        ocrSources[id] = nil
        progress[id] = (0, [], false)
        defer { progress[id] = nil }
        let isNote = source.kind == .markdown
        do {
            // One batch at a time: the first clears the old passages, later ones append; state is written only
            // after the last, so an interrupted job leaves no state row and the next catch-up redoes it cleanly.
            let links = try await Task.detached(priority: .utility) { [self] () throws -> [ParsedLink] in
                if let pdf = extractor as? PDFPassageExtractor {
                    // The outline first, so every passage is cut with its chapter.
                    let book = Self.readOutline(url)
                    try await pdf.extractPages(url: url) { pages in
                        try await self.ingest(pages: pages, id: id, fingerprint: fingerprint, book: book, generation: gen)
                    }
                    return []
                }
                try await extractor.extract(source, url: url) { batch in
                    try await self.ingest(batch, id: id, isCode: isCode, keepLinks: isNote, generation: gen)
                }
                // A second read of a small note keeps the extractors simple.
                return isNote ? LinkParser.links(in: try Extractors.readText(url)).filter { !LinkParser.isWeb($0.target) } : []
            }.value
            guard gen == generation, let done = progress[id] else { return }
            let status = done.ocr.isEmpty ? "done" : "partial"
            try await database.writer.write { db in
                dispatchPrecondition(condition: .notOnQueue(.main))
                if !done.replaced { try IndexWriter.deletePassages(db, sourceID: id, isCode: isCode) }
                if isNote { try IndexWriter.replaceLinks(db, sourceID: id, links: links) }
                try IndexWriter.setState(db, sourceID: id, fingerprint: fingerprint, version: extractor.version, status: status, ocrPending: done.ocr,
                                         outlineVersion: source.kind == .pdf ? BookOutline.version : nil)
            }
            if isNote { database.linksDidChange() }
            if source.kind == .pdf { database.pageTextDidChange(id) }
            queueOCR(id, pages: automatic(done.ocr), tier: .background, url: url, fingerprint: fingerprint)
        } catch is CancellationError {
        } catch {
            Self.logger.error("Index failed for \(source.name, privacy: .public): \(error.localizedDescription, privacy: .public)")
            guard gen == generation else { return }
            let message = error.localizedDescription
            try? await database.writer.write { db in
                dispatchPrecondition(condition: .notOnQueue(.main))
                try IndexWriter.deletePassages(db, sourceID: id, isCode: isCode)
                try IndexWriter.setState(db, sourceID: id, fingerprint: fingerprint, version: extractor.version, status: "failed", error: message)
            }
            if isNote { database.linksDidChange() }
        }
    }

    private func ingest(_ batch: [ExtractedPassage], id: UUID, isCode: Bool, keepLinks: Bool, generation gen: Int) async throws {
        guard gen == generation else { throw CancellationError() }
        var p = progress[id] ?? (0, [], false)
        let passages = batch.filter { !$0.needsOCR }
        let (first, start) = (!p.replaced, p.written)
        try await database.writer.write { db in
            dispatchPrecondition(condition: .notOnQueue(.main))
            if first { try IndexWriter.replace(db, sourceID: id, isCode: isCode, keepLinks: keepLinks, with: passages) }
            else { try IndexWriter.insert(db, sourceID: id, isCode: isCode, passages: passages, firstOrdinal: start) }
        }
        guard gen == generation else { throw CancellationError() }
        p.replaced = true
        p.written += passages.count
        progress[id] = p
    }

    /// One batch of PDF pages. A page with saved OCR for this version of the file uses it and is not failing;
    /// otherwise the text layer is its readable text, and a failing page is recorded for OCR. Each passage gets its
    /// page's chapter; the first batch also stores the outline, after clearing the source's old rows.
    private func ingest(pages: [ExtractedPage], id: UUID, fingerprint: String, book: BookOutline.Read, generation gen: Int) async throws {
        guard gen == generation else { throw CancellationError() }
        let saved = (try? await database.ocrPages(sourceID: id, pages: pages.map(\.index), fingerprint: fingerprint)) ?? [:]
        var p = progress[id] ?? (0, [], false)
        var rows: [PageText] = [], passages: [ExtractedPassage] = []
        for page in pages {
            let heading = book.chapters.indices.contains(page.index) ? book.chapters[page.index] : nil
            if let ocr = saved[page.index] {
                rows.append(PageText(pageIndex: page.index, label: page.label, origin: .ocr, quality: page.verdict.score, failing: false, text: ocr.text))
                passages += PDFPassageExtractor.passages(page: page.index, text: ocr.text, origin: .ocr, heading: heading)
                continue
            }
            rows.append(PageText(pageIndex: page.index, label: page.label, origin: .layer, quality: page.verdict.score,
                                 failing: page.verdict.failing, text: page.text))
            if !page.verdict.isEmpty { passages += PDFPassageExtractor.passages(page: page.index, text: page.text, origin: .text, heading: heading) }
            if page.verdict.failing { p.ocr.append(PendingPage(page: page.index, broken: !page.verdict.isEmpty)) }
        }
        let (first, start) = (!p.replaced, p.written)
        try await database.writer.write { [rows, passages] db in
            dispatchPrecondition(condition: .notOnQueue(.main))
            if first {
                try IndexWriter.replace(db, sourceID: id, isCode: false, with: passages)
                try IndexWriter.replaceOutline(db, sourceID: id, entries: book.entries)
            } else {
                try IndexWriter.insert(db, sourceID: id, isCode: false, passages: passages, firstOrdinal: start)
            }
            try IndexWriter.insertPages(db, sourceID: id, pages: rows)
        }
        guard gen == generation else { throw CancellationError() }
        p.replaced = true
        p.written += passages.count
        progress[id] = p
    }

    private func runOCR(_ job: OCRJob, generation gen: Int) async {
        guard gen == generation, let (url, fingerprint) = ocrSources[job.source] else { return }
        let ocr = self.ocr
        // A page that can't be rendered or read stays pending and is tried again after a relaunch.
        guard let result = try? await ocr.recognize(url: url, pageIndex: job.page, qos: job.tier == .requested ? .utility : .background),
              gen == generation else { return }
        await land(result, id: job.source, page: job.page, fingerprint: fingerprint)
    }

    /// OCR finished for a page: save it where a rebuild can't reach, then swap the page's readable text and
    /// passages and drop it from the pending list in one write. An empty list completes the source.
    private func land(_ result: OCRPage, id: UUID, page: Int, fingerprint: String) async {
        try? await database.saveOCR(result, sourceID: id, pageIndex: page, fingerprint: fingerprint)
        let blank = result.text.allSatisfy(\.isWhitespace)
        try? await database.writer.write { db in
            dispatchPrecondition(condition: .notOnQueue(.main))
            let key = id.uuidString
            let heading = BookOutline.chapterPath(try IndexWriter.outline(db, sourceID: id, maxLevel: 1), page: page)
            let passages = PDFPassageExtractor.passages(page: page, text: result.text, origin: .ocr, heading: heading)
            // Not extracted yet (a mark on a book still being indexed): the extractor picks the saved row up.
            guard let layer = try String.fetchOne(db, sql: "SELECT text FROM page_text WHERE source_id = ? AND page_index = ?", arguments: [key, page]) else { return }
            if blank, !PageTextQuality.check(layer).isEmpty {
                // Vision read nothing where the layer has text: keep the layer rather than lose the page.
                try db.execute(sql: "UPDATE page_text SET failing = 0 WHERE source_id = ? AND page_index = ?", arguments: [key, page])
            } else {
                try IndexWriter.replacePage(db, sourceID: id, pageIndex: page, text: result.text, passages: passages)
            }
            let pending = PendingPage.decode(try String.fetchOne(db, sql: "SELECT ocr_pending FROM index_state WHERE source_id = ?", arguments: [key]))
                .filter { $0.page != page }
            try db.execute(sql: """
                UPDATE index_state SET ocr_pending = ?2, status = ?3, passage_count = (SELECT COUNT(*) FROM passage WHERE source_id = ?1), updated_at = ?4
                WHERE source_id = ?1 AND status != 'failed'
                """, arguments: [key, PendingPage.encode(pending), pending.isEmpty ? "done" : "partial", ISO8601DateFormatter().string(from: Date())])
        }
        database.pageTextDidChange(id)
    }

    private func removePassages(_ id: UUID, isCode: Bool) async throws {
        ocrQueue.removeAll { $0.source == id }; ocrSources[id] = nil; recognizing[id] = nil
        try await database.writer.write { db in
            dispatchPrecondition(condition: .notOnQueue(.main))
            try IndexWriter.deletePassages(db, sourceID: id, isCode: isCode)
            try db.execute(sql: "DELETE FROM index_state WHERE source_id = ?", arguments: [id.uuidString])
        }
        database.linksDidChange()
        database.pageTextDidChange(id)
    }

    private func indexState(_ id: UUID) async -> StoredState? {
        try? await database.writer.read { db in
            dispatchPrecondition(condition: .notOnQueue(.main))
            return try Row.fetchOne(db, sql: "SELECT \(Self.stateColumns) FROM index_state WHERE source_id = ?", arguments: [id.uuidString]).map(Self.storedState)
        }
    }

    private static let stateColumns = "fingerprint, extractor_version, status, ocr_pending, outline_version"

    nonisolated private static func storedState(_ row: Row) -> StoredState {
        StoredState(fingerprint: row["fingerprint"], version: row["extractor_version"], status: row["status"],
                    pending: PendingPage.decode(row["ocr_pending"] as String?), outline: row["outline_version"])
    }

    // MARK: Outline

    /// An indexed PDF whose outline was never read, or was read by an older `BookOutline`.
    private static func needsOutline(_ kind: DocumentKind, _ state: StoredState) -> Bool {
        kind == .pdf && state.status != "failed" && state.outline != BookOutline.version
    }

    /// Reads a PDF's outline and each page's chapter on its own `PDFDocument`. 1 to 2 ms for the entries; resolving
    /// their pages is most of it (75 ms on a 1,100-page book with 389 entries). Off the actor and off main.
    nonisolated static func readOutline(_ url: URL) -> BookOutline.Read {
        autoreleasepool {
            guard let document = PDFDocument(url: url) else { return BookOutline.Read(entries: [], chapters: []) }
            let entries = BookOutline.read(document)
            return BookOutline.Read(entries: entries, chapters: entries.isEmpty ? [] : BookOutline.chapterPaths(entries, pageCount: document.pageCount))
        }
    }

    /// Gives an indexed PDF its outline and chapter headings without reading its text again.
    private func refreshOutline(_ id: UUID, url: URL, generation gen: Int) async {
        let book = await Task.detached(priority: .utility) { Self.readOutline(url) }.value
        guard gen == generation else { return }
        do {
            try await database.writer.write { db in
                dispatchPrecondition(condition: .notOnQueue(.main))
                try IndexWriter.applyOutline(db, sourceID: id, entries: book.entries, chapters: book.chapters)
            }
            database.pageTextDidChange(id)
        } catch {
            Self.logger.error("Outline failed for \(id, privacy: .public): \(error.localizedDescription, privacy: .public)")
        }
    }

    /// Queues OCR for the pages a previous run left pending; text extraction is not repeated. Broken-text pages
    /// stay recorded and unqueued while the setting is off.
    private func resumeOCR(_ source: SourceRecord, pages: [PendingPage]) async {
        let queued = Set(ocrQueue.lazy.filter { $0.source == source.id }.map(\.page))
        let wanted = automatic(pages).filter { !queued.contains($0.page) }
        guard !wanted.isEmpty, let url = await locate(source), let fingerprint = Self.fingerprint(source, url: url) else { return }
        queueOCR(source.id, pages: wanted, tier: .background, url: url, fingerprint: fingerprint)
    }

    /// `"\(size)-\(mtimeMillis)"`; falls back to `stat` when the row has no size/mtime. The lazily written
    /// quick hash is deliberately not part of it, so opening a file never changes what the index compares.
    nonisolated static func fingerprint(_ source: SourceRecord, url: URL?) -> String? {
        stamp(source, url: url).map(fingerprint)
    }

    nonisolated private static func fingerprint(_ stamp: (size: Int64, mtime: Date)) -> String {
        "\(stamp.size)-\(Int64(stamp.mtime.timeIntervalSince1970 * 1000))"
    }

    nonisolated private static func stamp(_ source: SourceRecord, url: URL?) -> (size: Int64, mtime: Date)? {
        var size = source.size, mtime = source.mtime
        if size == nil || mtime == nil, let url,
           let values = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey]) {
            size = values.fileSize.map(Int64.init)
            mtime = values.contentModificationDate
        }
        guard let size, let mtime else { return nil }
        return (size, mtime)
    }

    /// Stored fingerprints may carry a "-<hash>" suffix from older rows; size and mtime are what count. The mtime may
    /// differ by 1 ms: one taken from `stat` can land on the other side of a millisecond once stored in the database and read back.
    nonisolated static func matches(stored: String, current: String) -> Bool {
        if stored == current { return true }
        let a = stored.split(separator: "-"), b = current.split(separator: "-")
        guard a.count >= 2, b.count >= 2, a[0] == b[0], let x = Int64(a[1]), let y = Int64(b[1]) else { return false }
        return abs(x - y) <= 1
    }
}
