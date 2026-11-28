import Foundation
import Testing
@testable import Bind

/// 4.6: the Marks tab's rows (scope, filter, text) and its actions, without a view.
@MainActor
struct MarksTabTests {
    typealias Model = MarksTabModel

    static func mark(_ quote: String, source: UUID, intent: MarkIntent = .revisit, status: MarkStatus = .active,
                     author: MarkAuthor = .user, note: String? = nil, at time: Date = Date()) -> MarkRecord {
        var mark = MarkRecord(sourceID: source, anchor: Anchor(sourceID: source, selectors: [.textQuote(exact: quote, prefix: "", suffix: "")]),
                              quote: quote, intent: intent, author: author, noteText: note, status: status, createdAt: time)
        mark.status = status
        return mark
    }

    @Test func filtersByIntentStatusAuthorAndText() {
        let a = UUID(), b = UUID()
        let marks = [
            Self.mark("base case", source: a, intent: .revisit),
            Self.mark("stack frame", source: a, intent: .explain, note: "why a frame"),
            Self.mark("lost text", source: a, intent: .note, status: .orphaned),
            Self.mark("gone", source: a, status: .archived),
            Self.mark("agent's pick", source: b, intent: .explain, author: .agent),
        ]
        func ids(_ scope: Model.Scope, _ filter: Model.Filter, _ text: String = "") -> [[String]] {
            Model.sections(marks, scope: scope, filter: filter, text: text) { $0 == a ? "Recursion.pdf" : "Notes" }.map { $0.marks.map(\.quote) }
        }
        #expect(ids(.thisFile, .all) == [["base case", "stack frame", "agent's pick"], ["lost text"]], "orphaned in its own section, removed hidden")
        #expect(ids(.thisFile, .intent(.explain)) == [["stack frame", "agent's pick"]])
        #expect(ids(.thisFile, .agent) == [["agent's pick"]])
        #expect(ids(.thisFile, .orphaned) == [["lost text"]])
        #expect(ids(.thisFile, .removed) == [["gone"]])
        #expect(ids(.thisFile, .all, "FRAME") == [["stack frame"]], "the note matches too, any case")
        #expect(ids(.thisFile, .all, "recursion") == [["base case", "stack frame"], ["lost text"]], "and the file's name")
        let files = Model.sections(marks, scope: .allFiles, filter: .all, text: "") { $0 == a ? "Recursion.pdf" : "Notes" }
        #expect(files.compactMap(\.title).sorted() == ["Notes · 1", "Recursion.pdf · 3"])
    }

    @Test func allFilesPutsTheMostRecentlyMarkedFileFirst() {
        let old = UUID(), new = UUID(), t0 = Date()
        let marks = [Self.mark("one", source: old, at: t0), Self.mark("two", source: new, at: t0.addingTimeInterval(60)),
                     Self.mark("three", source: old, at: t0.addingTimeInterval(1))]
        let sections = Model.sections(marks, scope: .allFiles, filter: .all, text: "") { $0 == old ? "Old" : "New" }
        #expect(sections.map(\.title) == ["New · 1", "Old · 2"])
        #expect(sections[1].marks.map(\.quote) == ["one", "three"], "reading order inside a file")
    }

    @Test func arrowsWalkEveryRowAcrossSections() {
        let a = UUID()
        let marks = [Self.mark("one", source: a), Self.mark("two", source: a, status: .orphaned)]
        let sections = Model.sections(marks, scope: .thisFile, filter: .all, text: "") { _ in "" }
        let model = Model()
        model.moveSelection(by: 1, in: sections)
        #expect(model.selected == marks[0].id)
        model.moveSelection(by: 1, in: sections)
        #expect(model.selected == marks[1].id)
        model.moveSelection(by: 1, in: sections)
        #expect(model.selected == marks[1].id, "stops at the end")
    }

    /// Remove then Restore from the tab, for a file that isn't open: through the store, and the live list follows.
    @Test func removeThenRestoreFromTheTab() async throws {
        let store = BindMetadataStore(inMemory: true), source = UUID()
        try await store.insertTestSource(id: source)
        let saved = try await store.addMark(Self.mark("base case", source: source))
        let model = Model()
        model.store = store
        let follow = Task { await model.follow(.init(sourceID: source, scope: .thisFile, removed: false)) }
        try await waitUntil { model.marks.map(\.id) == [saved.id] }
        model.remove(saved)
        try await waitUntil { model.marks.isEmpty }
        follow.cancel()
        let removed = Task { await model.follow(.init(sourceID: source, scope: .thisFile, removed: true)) }
        try await waitUntil { model.marks.first?.status == .archived }
        model.restore(model.marks[0])
        try await waitUntil { model.marks.first?.status == .active }
        removed.cancel()
    }
}
