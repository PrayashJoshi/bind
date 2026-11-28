import Foundation
import Observation
import os

nonisolated struct RepairNote: Sendable, Hashable, Identifiable {
    let id: UUID
    let name: String
    var links: Int
    let isLocked: Bool
}

/// One sheet's worth of renames and what they touch.
nonisolated struct RepairPlan: Sendable, Hashable, Identifiable {
    let renames: [PendingRenameRecord]
    let notes: [RepairNote]
    /// Links to an old name that another file still answers to. They stay, and the sheet says so.
    let keptLinks: Int

    var id: [UUID] { renames.map(\.sourceID) }
}

/// A note the repair could not touch, and why, in the words the sheet shows.
nonisolated struct RepairSkip: Sendable, Hashable, Identifiable {
    let name: String
    let reason: String
    var id: String { name + reason }
}

/// The last repair, enough to reverse it span by span. Kept in `meta`, so it survives a relaunch.
nonisolated struct RepairJournal: Codable, Sendable, Hashable {
    struct Note: Codable, Sendable, Hashable {
        let id: UUID
        let spans: [RepairSpan]
    }
    var notes: [Note]
}

/// Offers link repair after a rename and carries it out. `rename_pending` holds what is owed, so a rename made while
/// Bind was closed is offered at launch. Every change to a file comes from `LinkRewriter`: no model is involved.
@MainActor
@Observable
final class LinkRepair {
    static let shared = LinkRepair()

    /// The sheet.
    var plan: RepairPlan?
    /// Renames the user put off, by file: "N notes still link to Old".
    private(set) var waiting: [UUID: (plan: RepairPlan, oldName: String)] = [:]
    private(set) var canUndo = false

    @ObservationIgnored private let store: BindMetadataStore
    @ObservationIgnored private let provider: BindStorageProvider
    @ObservationIgnored private let names: SourceNameIndex
    @ObservationIgnored private let backlinks: BacklinkService
    @ObservationIgnored private let sessions: DocumentSessionStore
    @ObservationIgnored private let indexIsCurrent: @Sendable () async -> Bool
    /// One repair at a time: two would interleave at their awaits and lose the journal.
    @ObservationIgnored private var isApplying = false
    private static let journalKey = "linkRepair.journal"
    private static let logger = Logger(subsystem: "com.bind.app", category: "LinkRepair")
    private static let burstGap: Duration = .milliseconds(500)

    init(store: BindMetadataStore = .shared, provider: BindStorageProvider = .shared, names: SourceNameIndex = .shared,
         backlinks: BacklinkService = IndexingService.shared.backlinkService(), sessions: DocumentSessionStore = .shared,
         indexIsCurrent: @escaping @Sendable () async -> Bool = { await IndexingService.shared.linksAreCurrent }) {
        self.store = store
        self.provider = provider
        self.names = names
        self.backlinks = backlinks
        self.sessions = sessions
        self.indexIsCurrent = indexIsCurrent
    }

    /// Follows the records for the app's lifetime. A wake waits a moment, so a Finder batch lands in one sheet.
    func run() async {
        canUndo = await loadJournal() != nil
        let wakes = store.pendingRenameChanges().merged(with: names.changes()).merged(with: backlinks.linkChanges())
        await refresh()
        for await _ in wakes {
            try? await Task.sleep(for: Self.burstGap)
            await refresh()
        }
    }

    /// Reads what is owed and offers it. Nothing is judged until the name index has caught up with a rename, because
    /// `resolve` is what tells a broken link from a live one, nor until the index has caught up with the notes, because
    /// an empty answer from a rebuilding index would drop what's owed. Records with nothing to repair are dropped.
    func refresh() async {
        guard plan == nil, await indexIsCurrent(), let pending = try? await store.fetchPendingRenames(), !pending.isEmpty else { return }
        let current = pending.filter { rename in
            names.source(id: rename.sourceID).map { $0.name == rename.newName && $0.ext == rename.newExt } ?? false
        }
        var nothingOwed: [UUID] = []
        var kept: [UUID: (plan: RepairPlan, oldName: String)] = [:]
        for rename in current where rename.isDeferred {
            guard let found = try? await backlinks.repairPlan([rename]) else { continue }
            if found.notes.isEmpty { nothingOwed.append(rename.sourceID) } else { kept[rename.sourceID] = (found, rename.oldName) }
        }
        waiting = kept
        let fresh = current.filter { !$0.isDeferred }
        if !fresh.isEmpty, let found = try? await backlinks.repairPlan(fresh) {
            let owed = Set(found.notes.isEmpty ? [] : fresh.map(\.sourceID))
            nothingOwed += fresh.map(\.sourceID).filter { !owed.contains($0) }
            if !owed.isEmpty { plan = found }
        }
        if !nothingOwed.isEmpty { try? await store.deletePendingRenames(nothingOwed) }
    }

    /// Shows a put-off repair again, on the user's request.
    func review(_ sourceID: UUID) { if plan == nil { plan = waiting[sourceID]?.plan } }

    func leave(_ plan: RepairPlan) async {
        try? await store.deletePendingRenames(plan.renames.map(\.sourceID))
        close()
    }

    func notNow(_ plan: RepairPlan) async {
        try? await store.deferPendingRenames(plan.renames.map(\.sourceID))
        close()
    }

    func close() {
        plan = nil
        Task { await refresh() }
    }

    /// Repairs the chosen notes, re-parsing each one's real text. Returns what it had to skip. Locked notes never change.
    func update(_ plan: RepairPlan, notes chosen: Set<UUID>) async -> [RepairSkip] {
        guard !isApplying else { return [] }
        isApplying = true
        defer { isApplying = false }
        var skips = plan.notes.filter(\.isLocked).map { RepairSkip(name: $0.name, reason: "locked") }
        var journal = RepairJournal(notes: [])
        let renames = plan.renames, names = names
        for note in plan.notes where chosen.contains(note.id) && !note.isLocked {
            let noteID = note.id
            let outcome = await edit(noteID) { text in
                LinkRewriter.edits(in: text, applying: renames) { link, rename, natural in
                    names.repairTarget(typed: link.target, natural: natural, sourceID: rename.sourceID, from: noteID)
                }
            }
            record(outcome, note: note.name, id: noteID, into: &journal, skips: &skips)
        }
        await save(journal)
        // Renamed again while the sheet was up: that's a new offer. A note that was skipped still has its broken links.
        let latest = (try? await store.fetchPendingRenames()) ?? []
        let finished = renames.filter { done in latest.contains { $0.sourceID == done.sourceID && $0.newName == done.newName && $0.newExt == done.newExt } }.map(\.sourceID)
        if skips.isEmpty { try? await store.deletePendingRenames(finished) } else { try? await store.deferPendingRenames(finished) }
        return skips
    }

    /// Turns a plain mention into a link to `targetID`, by the same path as a repair.
    func link(_ mention: InboundLink, in note: LinkingNote, to targetID: UUID) async {
        guard !isApplying, let target = names.source(id: targetID) else { return }
        isApplying = true
        defer { isApplying = false }
        let form = names.linkTarget(for: target), name = target.name
        var journal = RepairJournal(notes: [])
        var skips: [RepairSkip] = []
        let outcome = await edit(note.id) { text in
            LinkRewriter.linkEdit(mentioning: name, at: mention.range, target: form, in: text).map { [$0] } ?? []
        }
        record(outcome, note: note.name, id: note.id, into: &journal, skips: &skips)
        await save(journal)
    }

    /// Reverses the last repair wherever the text still says what was written.
    func undoLast() async {
        guard !isApplying, let journal = await loadJournal() else { return }
        isApplying = true
        defer { isApplying = false }
        var kept = RepairJournal(notes: [])
        for note in journal.notes {
            let spans = note.spans
            if case .skipped = await edit(note.id, edits: { LinkRewriter.reversal(of: spans, in: $0) }) { kept.notes.append(note) }
        }
        if kept.notes.isEmpty {
            try? await store.setMeta(Self.journalKey, "")
            canUndo = false
        } else {
            await save(kept)
            let count = kept.notes.count
            LibraryImporter.present(message: "\(count) \(count == 1 ? "note" : "notes") couldn't be undone. Unlock or close them and try again.")
        }
    }

    // MARK: One note

    private enum Outcome {
        case written([RepairSpan]), unchanged, skipped(String)
    }

    private func record(_ outcome: Outcome, note: String, id: UUID, into journal: inout RepairJournal, skips: inout [RepairSkip]) {
        switch outcome {
        case .written(let spans): journal.notes.append(.init(id: id, spans: spans))
        case .unchanged: break
        case .skipped(let reason): skips.append(RepairSkip(name: note, reason: reason))
        }
    }

    /// An open note goes through its editor, so one undo takes the whole change back. A closed one is read, changed
    /// and written in one step by the provider, off main.
    private func edit(_ noteID: UUID, edits: @escaping @Sendable (String) -> [QuickNote.TextEdit]) async -> Outcome {
        guard let source = try? await store.fetchSource(id: noteID), source.state == .present else { return .skipped("missing") }
        guard !source.locked else { return .skipped("locked") }
        if let session = sessions.session(for: noteID), session.state == .ready {
            guard session.conflict == nil, !session.isLocked else { return .skipped("changed") }
            let surface = SurfaceStore.shared.markdownSurface(sourceID: noteID)
            let text = surface?.liveText ?? session.text
            let wanted = edits(text)
            guard !wanted.isEmpty else { return .unchanged }
            let spans = LinkRewriter.spans(of: wanted, in: text)
            _ = surface?.apply(wanted, actionName: "Update Links")
            session.edit(LinkRewriter.applied(wanted, to: text))        // the editor tells the session a beat later; the save is now
            try? await session.saveNow()
            return .written(spans)
        }
        guard let item = await provider.item(forSourceID: noteID) else { return .skipped("missing") }
        do {
            switch try await provider.rewriteText(of: item, edits: edits) {
            case .written(let spans):
                LibraryEventHub.shared.publish([.settled(noteID)])
                return .written(spans)
            case .unchanged: return .unchanged
            case .changedOnDisk: return .skipped("changed")
            }
        } catch {
            Self.logger.error("Link repair failed: \(error.localizedDescription, privacy: .public)")
            return .skipped("couldn't be written")
        }
    }

    // MARK: Journal

    private func save(_ journal: RepairJournal) async {
        guard !journal.notes.isEmpty, let data = try? JSONEncoder().encode(journal) else { return }
        try? await store.setMeta(Self.journalKey, String(decoding: data, as: UTF8.self))
        canUndo = true
    }

    private func loadJournal() async -> RepairJournal? {
        guard let stored = try? await store.meta(Self.journalKey), !stored.isEmpty else { return nil }
        return try? JSONDecoder().decode(RepairJournal.self, from: Data(stored.utf8))
    }
}
