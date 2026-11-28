import Foundation
import Observation
import os

/// One open source's marks, shared by its surface, the pill and the Marks tab. Changes show at once (optimistic)
/// and are written after; the store's live list is the truth once each write is done.
///
/// MVP: no undo for mark changes (Remove has Restore in the tab instead); no merging of two books for one source.
@MainActor @Observable
public final class MarkBook {
    let sourceID: UUID
    /// Active, proposed and orphaned marks in reading order. Removed (archived) ones are not here.
    private(set) var marks: [MarkRecord] = []
    /// False until the store's first list arrives.
    private(set) var isLoaded = false
    /// Set when a mark is clicked or chosen in the tab.
    var selectedMarkID: UUID?

    @ObservationIgnored let store: BindMetadataStore
    @ObservationIgnored private var confirmed: [MarkRecord] = []
    /// Local changes not yet confirmed: a record replaces or adds, nil hides.
    @ObservationIgnored private var overrides: [UUID: MarkRecord?] = [:]
    @ObservationIgnored private var inFlight: [UUID: Int] = [:]
    @ObservationIgnored private var observing: Task<Void, Never>?
    @ObservationIgnored private static let log = Logger(subsystem: "com.bind.app", category: "MarkBook")
    /// Called after each change to `marks`, for surfaces to redraw. Observation would also do, but surfaces are AppKit.
    /// More than one: a source can be live in a tab and in Peek at once.
    @ObservationIgnored private var listeners: [ObjectIdentifier: (owner: Weak, action: () -> Void)] = [:]
    private struct Weak { weak var object: AnyObject? }

    init(sourceID: UUID, store: BindMetadataStore) {
        self.sourceID = sourceID
        self.store = store
        let stream = store.markChanges(sourceID: sourceID)
        observing = Task { [weak self] in
            for await list in stream {
                guard let self else { return }
                self.confirmed = list
                let first = !self.isLoaded
                self.isLoaded = true
                self.recompute(notifying: first)     // the first list is news even when it's empty
            }
        }
    }

    func stop() { observing?.cancel() }

    /// `action` runs after each change to `marks` while `owner` lives. One per owner; a second call replaces it.
    func onChange(_ owner: AnyObject, _ action: @escaping () -> Void) {
        listeners[ObjectIdentifier(owner)] = (Weak(object: owner), action)
    }

    /// A closed surface stops listening at once, without waiting to be freed.
    func removeListener(_ owner: AnyObject) { listeners[ObjectIdentifier(owner)] = nil }

    func mark(_ id: UUID) -> MarkRecord? { marks.first { $0.id == id } }

    // MARK: Changes

    /// Makes a mark from a selection, drawn at once.
    @discardableResult
    func add(intent: MarkIntent, snapshot: SelectionSnapshot, section: String? = nil) -> MarkRecord {
        let quote = Self.quote(of: snapshot.anchor) ?? snapshot.text
        let mark = MarkRecord(sourceID: sourceID, anchor: snapshot.anchor, quote: quote, intent: intent, section: section)
        change(mark.id, to: mark) { store in try await store.addMark(mark) }
        return mark
    }

    func setIntent(_ id: UUID, _ intent: MarkIntent) {
        guard var mark = mark(id), mark.intent != intent else { return }
        mark.intent = intent
        change(id, to: mark) { try await $0.setMarkIntent(id: id, intent) }
    }

    func setNote(_ id: UUID, _ note: String?) {
        guard var mark = mark(id) else { return }
        let note = note.flatMap { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : $0 }
        guard mark.noteText != note else { return }
        mark.noteText = note
        change(id, to: mark) { try await $0.setMarkNote(id: id, note) }
    }

    func remove(_ id: UUID) {
        guard mark(id) != nil else { return }
        if selectedMarkID == id { selectedMarkID = nil }
        change(id, to: nil) { try await $0.archiveMark(id: id) }
    }

    /// Brings a removed mark back. The tab holds the record, since removed marks aren't in this book.
    func restore(_ record: MarkRecord) {
        var mark = record
        mark.status = .active
        let id = mark.id
        change(id, to: mark) { try await $0.restoreMark(id: id) }
    }

    // MARK: Resolution (surfaces call these after resolving)

    func orphan(ids: [UUID]) {
        let ids = ids.filter { mark($0)?.status == .active }
        guard !ids.isEmpty else { return }
        batch(ids, update: { $0.status = .orphaned }) { try await $0.orphanMarks(ids: ids) }
    }

    func activate(ids: [UUID]) {
        let ids = ids.filter { mark($0)?.status == .orphaned }
        guard !ids.isEmpty else { return }
        batch(ids, update: { $0.status = .active }) { try await $0.activateMarks(ids: ids) }
    }

    /// New places for marks that moved. One transaction.
    func reanchor(_ updates: [(id: UUID, anchor: Anchor, quote: String?)]) {
        let updates = updates.filter { mark($0.id) != nil }
        guard !updates.isEmpty else { return }
        let byID = Dictionary(updates.map { ($0.id, $0) }, uniquingKeysWith: { _, last in last })
        batch(Array(byID.keys), update: { mark in
            guard let update = byID[mark.id] else { return }
            mark.anchor = update.anchor
            if let quote = update.quote { mark.quote = quote }
        }) { try await $0.reanchorMarks(updates) }
    }

    // MARK: Bookkeeping

    private func change(_ id: UUID, to value: MarkRecord?, write: @escaping @Sendable (BindMetadataStore) async throws -> Void) {
        overrides[id] = .some(value)
        inFlight[id, default: 0] += 1
        recompute()
        let store = store
        Task {
            do {
                try await write(store)
            } catch {
                Self.log.error("Mark write failed, rolled back: \(error.localizedDescription, privacy: .public)")
            }
            await self.settle([id])
        }
    }

    private func batch(_ ids: [UUID], update: (inout MarkRecord) -> Void, write: @escaping @Sendable (BindMetadataStore) async throws -> Void) {
        for id in ids {
            guard var mark = mark(id) else { continue }
            update(&mark)
            overrides[id] = .some(mark)
            inFlight[id, default: 0] += 1
        }
        recompute()
        let store = store
        Task {
            do { try await write(store) } catch {
                Self.log.error("Mark batch write failed, rolled back: \(error.localizedDescription, privacy: .public)")
            }
            await self.settle(ids)
        }
    }

    /// A write is done (or failed): read those marks back, so the list shows the truth whether or not the live
    /// list has caught up, then drop the local versions.
    private func settle(_ ids: [UUID]) async {
        let fresh = (try? await store.marks(ids: ids)) ?? []
        for id in ids {
            inFlight[id, default: 1] -= 1
            guard inFlight[id] == 0 else { continue }
            inFlight[id] = nil
            overrides[id] = nil
            confirmed.removeAll { $0.id == id }
            if let record = fresh.first(where: { $0.id == id }), record.status != .archived { confirmed.append(record) }
        }
        recompute()
    }

    private func recompute(notifying force: Bool = false) {
        var byID = Dictionary(confirmed.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        for (id, value) in overrides {
            if let value { byID[id] = value } else { byID[id] = nil }
        }
        let next = byID.values.sorted(by: Self.readingOrder)
        guard force || !next.elementsEqual(marks, by: Self.same) else { return }
        marks = next
        listeners = listeners.filter { $0.value.owner.object != nil }
        for listener in listeners.values { listener.action() }
    }

    /// Equal for drawing and listing. Times count to the millisecond, which is all the store keeps.
    nonisolated static func same(_ a: MarkRecord, _ b: MarkRecord) -> Bool {
        a.id == b.id && a.anchor == b.anchor && a.quote == b.quote && a.intent == b.intent && a.author == b.author
            && a.noteText == b.noteText && a.status == b.status && a.section == b.section && (a.resolvedAt == nil) == (b.resolvedAt == nil)
            && a.replyCount == b.replyCount && a.attachmentCount == b.attachmentCount && abs(a.createdAt.timeIntervalSince(b.createdAt)) < 0.002
    }

    /// The store's order: page, then position, then creation; a missing value sorts first, as SQLite's NULL does.
    nonisolated static func readingOrder(_ a: MarkRecord, _ b: MarkRecord) -> Bool {
        func key(_ value: Int?) -> Int { value ?? Int.min }
        if key(a.pageIndex) != key(b.pageIndex) { return key(a.pageIndex) < key(b.pageIndex) }
        if key(a.positionStart) != key(b.positionStart) { return key(a.positionStart) < key(b.positionStart) }
        if a.createdAt != b.createdAt { return a.createdAt < b.createdAt }
        return a.id.uuidString < b.id.uuidString
    }

    nonisolated static func quote(of anchor: Anchor) -> String? {
        for case let .textQuote(exact, _, _) in anchor.selectors { return exact }
        return nil
    }
}
