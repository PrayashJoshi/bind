import AppKit
import Observation
import SwiftUI

/// The Marks tab's list: the active file's marks or the library's, filtered by intent or status and by the sidebar's
/// filter text. It reads the store's live list, so it shows what is saved; actions go through the open source's
/// `MarkBook` when there is one, so the page redraws at once.
///
/// MVP: text matches quote, note, section and file name in memory (replies join with Group 5's answers); the tab is
/// on document tabs only, not on Library or Home.
@MainActor
@Observable
final class MarksTabModel {
    nonisolated enum Scope: String, CaseIterable, Identifiable, Sendable {
        case thisFile = "This File", allFiles = "All Files"
        var id: Self { self }
    }

    nonisolated enum Filter: Hashable, Identifiable, Sendable {
        case all, intent(MarkIntent), agent, orphaned, removed
        var id: Self { self }
        static let menu: [[Filter]] = [[.all], MarkIntent.allCases.map(Filter.intent), [.agent, .orphaned, .removed]]

        var title: String {
            switch self {
            case .all: "All Intents"
            case .intent(let intent): intent.title
            case .agent: "From the Agent"
            case .orphaned: "Orphaned"
            case .removed: "Removed"
            }
        }
    }

    /// A file's marks under its name (All Files), or the active file's main list and its orphaned ones.
    nonisolated struct Section: Identifiable {
        let id: String
        let title: String?
        let marks: [MarkRecord]
    }

    var scope = Scope.thisFile
    var filter = Filter.all
    var selected: UUID?
    private(set) var marks: [MarkRecord] = []
    /// Each mark's searchable text, lowercased once per list rather than per keystroke.
    @ObservationIgnored private(set) var folded: [UUID: String] = [:]
    private(set) var sourceID: UUID?
    @ObservationIgnored var store: BindMetadataStore = .shared

    /// What the store is asked for: one file or all, with removed marks only when they're shown.
    nonisolated struct Query: Equatable, Sendable { let sourceID: UUID?; let scope: Scope; let removed: Bool }
    func query(sourceID: UUID?) -> Query { Query(sourceID: sourceID, scope: scope, removed: filter == .removed) }

    func follow(_ query: Query) async {
        sourceID = query.sourceID
        guard query.scope == .allFiles || query.sourceID != nil else { marks = []; return }
        for await list in store.markChanges(sourceID: query.scope == .thisFile ? query.sourceID : nil, includeArchived: query.removed) {
            guard !Task.isCancelled else { return }
            folded = Self.fold(list) { SourceNameIndex.shared.source(id: $0)?.fileName ?? "" }
            marks = list
        }
    }

    /// Quote, note, section and file name in one lowercased string per mark, for the filter field.
    nonisolated static func fold(_ marks: [MarkRecord], name: (UUID) -> String) -> [UUID: String] {
        var names: [UUID: String] = [:]
        var folded: [UUID: String] = [:]
        folded.reserveCapacity(marks.count)
        for mark in marks {
            let file = names[mark.sourceID] ?? name(mark.sourceID)
            names[mark.sourceID] = file
            folded[mark.id] = [mark.quote, mark.noteText ?? "", mark.section ?? "", file].joined(separator: "\n").lowercased()
        }
        return folded
    }

    /// The rows on screen. Pure, so it is tested and measured without a view.
    /// `folded`: from `fold`, so a keystroke is a plain substring test (matching each field with Foundation's
    /// case-insensitive search cost 14.7 to 18.4 ms a keystroke over 5k marks, Release).
    nonisolated static func sections(_ marks: [MarkRecord], scope: Scope, filter: Filter, text: String,
                                     folded: [UUID: String] = [:], name: (UUID) -> String) -> [Section] {
        let query = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        var names: [UUID: String] = [:]
        func named(_ id: UUID) -> String {
            if let known = names[id] { return known }
            let found = name(id)
            names[id] = found
            return found
        }
        let missing = folded.isEmpty ? fold(marks.filter { _ in !query.isEmpty }, name: name) : [:]
        let kept = marks.filter { mark in
            switch filter {
            case .all, .intent: guard mark.status != .archived else { return false }
            case .agent: guard mark.author == .agent, mark.status != .archived else { return false }
            case .orphaned: guard mark.status == .orphaned else { return false }
            case .removed: guard mark.status == .archived else { return false }
            }
            if case .intent(let intent) = filter, mark.intent != intent { return false }
            guard !query.isEmpty else { return true }
            return (folded[mark.id] ?? missing[mark.id])?.contains(query) == true
        }
        switch scope {
        case .thisFile:
            // Orphaned marks in their own section at the end, never in the main list (unless that's the filter).
            guard filter != .orphaned, filter != .removed else { return [Section(id: "main", title: nil, marks: kept)] }
            let orphaned = kept.filter { $0.status == .orphaned }
            let main = kept.filter { $0.status != .orphaned }
            return [Section(id: "main", title: nil, marks: main)] + (orphaned.isEmpty ? [] : [Section(id: "orphaned", title: "Orphaned", marks: orphaned)])
        case .allFiles:
            // By file, the most recently marked file first; reading order inside (the store's order).
            var groups: [UUID: [MarkRecord]] = [:]
            for mark in kept { groups[mark.sourceID, default: []].append(mark) }
            return groups.map { id, marks in (id, marks, marks.map(\.createdAt).max() ?? .distantPast) }
                .sorted { $0.2 > $1.2 }
                .map { Section(id: $0.0.uuidString, title: "\(named($0.0)) · \($0.1.count)", marks: $0.1) }
        }
    }

    /// Every row in order, for the arrow keys.
    nonisolated static func ids(_ sections: [Section]) -> [UUID] { sections.flatMap { $0.marks.map(\.id) } }

    func moveSelection(by delta: Int, in sections: [Section]) {
        let rows = Self.ids(sections)
        guard !rows.isEmpty else { return }
        let next = selected.flatMap(rows.firstIndex).map { min(max($0 + delta, 0), rows.count - 1) } ?? (delta > 0 ? 0 : rows.count - 1)
        selected = rows[next]
    }

    // MARK: Actions

    /// Opens the file if needed, then goes to the mark and flashes it. An orphaned mark opens at its last page or heading.
    func open(_ mark: MarkRecord) {
        selected = mark.id
        let origin = sourceID ?? mark.sourceID
        Task { await LinkNavigator.shared.open(mark.sourceID, at: mark.anchor, from: origin) }
    }

    /// Through the open source's book when there is one, so its page redraws at once; else straight to the store.
    func setIntent(_ mark: MarkRecord, _ intent: MarkIntent) {
        if let book = SurfaceStore.shared.markBook(sourceID: mark.sourceID), book.mark(mark.id) != nil { return book.setIntent(mark.id, intent) }
        Task { [store] in try? await store.setMarkIntent(id: mark.id, intent) }
    }

    func remove(_ mark: MarkRecord) {
        if let book = SurfaceStore.shared.markBook(sourceID: mark.sourceID), book.mark(mark.id) != nil { return book.remove(mark.id) }
        Task { [store] in try? await store.archiveMark(id: mark.id) }
    }

    func restore(_ mark: MarkRecord) {
        if let book = SurfaceStore.shared.markBook(sourceID: mark.sourceID) { return book.restore(mark) }
        Task { [store] in try? await store.restoreMark(id: mark.id) }
    }

    /// Goes to the mark, then opens its pill with the note field. There is one note editor.
    func editNote(_ mark: MarkRecord, pill: MarkPill) {
        open(mark)
        Task {
            try? await Task.sleep(for: .milliseconds(150))         // the reveal scrolls first
            guard let surface = SurfaceStore.shared.surface(showing: mark.sourceID),
                  let rect = surface.rectInWindow(ofMark: mark.id) else { return }
            pill.openMark(mark.id, rectInWindow: rect, sourceID: mark.sourceID, byMouse: false, editingNote: true)
        }
    }
}

/// The Marks tab: two menus, then the rows. A click goes to the mark; ⌘[ comes back.
struct MarksView: View {
    @Bindable var model: MarksTabModel
    let filter: String
    let pill: MarkPill

    private func name(_ id: UUID) -> String { SourceNameIndex.shared.source(id: id)?.fileName ?? "Untitled" }

    var body: some View {
        let sections = MarksTabModel.sections(model.marks, scope: model.scope, filter: model.filter, text: filter, folded: model.folded, name: name)
        VStack(spacing: 0) {
            HStack(spacing: 4) {
                Picker("Scope", selection: $model.scope) {
                    ForEach(MarksTabModel.Scope.allCases) { Text($0.rawValue).tag($0) }
                }
                Picker("Filter", selection: $model.filter) {
                    ForEach(Array(MarksTabModel.Filter.menu.enumerated()), id: \.offset) { index, group in
                        if index > 0 { Divider() }
                        ForEach(group) { Text($0.title).tag($0) }
                    }
                }
            }
            .pickerStyle(.menu)
            .labelsHidden()
            .controlSize(.small)
            .fixedSize()
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 10).padding(.vertical, 6)

            if sections.allSatisfy({ $0.marks.isEmpty }) {
                Text(model.filter == .all && filter.isEmpty ? "No marks yet. Select text and choose Revisit, Explain or Note." : "No marks match.")
                    .font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.center)
                    .padding(20).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            } else {
                List(selection: Binding(get: { model.selected }, set: { id in
                    guard let id, let mark = model.marks.first(where: { $0.id == id }) else { return }
                    model.open(mark)
                })) {
                    ForEach(sections) { section in
                        if let title = section.title {
                            Section(title) { rows(section.marks) }
                        } else {
                            rows(section.marks)
                        }
                    }
                }
                .listStyle(.sidebar)
            }
        }
    }

    private func rows(_ marks: [MarkRecord]) -> some View {
        ForEach(marks) { mark in
            MarkRow(mark: mark).tag(mark.id).contextMenu { menu(mark) }
                .onDrag { MarkClip.itemProvider(for: mark) }
        }
    }

    @ViewBuilder
    private func menu(_ mark: MarkRecord) -> some View {
        Button("Copy Quote") {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(mark.quote, forType: .string)
        }
        Button("Copy as Quote") { MarkClip.copy(mark) }
        if mark.status != .archived {
            Menu("Change Intent") {
                ForEach(MarkIntent.allCases, id: \.self) { intent in
                    Toggle(intent.title, isOn: Binding(get: { mark.intent == intent }, set: { _ in model.setIntent(mark, intent) }))
                }
            }
            if mark.status != .orphaned { Button("Edit Note…") { model.editNote(mark, pill: pill) } }
            Divider()
            Button("Remove Mark") { model.remove(mark) }
        } else {
            Button("Restore Mark") { model.restore(mark) }
        }
    }
}

/// A coloured bar, the quote on two lines, "Intent · p. 41" (or the heading), and the note.
private struct MarkRow: View {
    let mark: MarkRecord

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            bar.frame(width: 3)
            VStack(alignment: .leading, spacing: 2) {
                if let assetID = mark.cropAssetID {
                    CropThumbnail(url: CropImage.url(assetID, in: BindStoragePaths.mediaDirectory))
                }
                Text(title)
                    .lineLimit(2)
                    .truncationMode(.tail)
                Text(place)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                if let note = mark.noteText, mark.cropAssetID == nil {
                    Text(note).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                }
            }
        }
        .padding(.vertical, 2)
        .help(mark.quote)
    }

    @ViewBuilder
    private var bar: some View {
        let color = mark.status == .orphaned ? Color.secondary : BindStyle.Color.mark(mark.intent)
        if mark.author == .agent {
            Rectangle().stroke(color, style: StrokeStyle(lineWidth: 1.5, dash: [3, 2]))
        } else {
            RoundedRectangle(cornerRadius: 1.5).fill(color)
        }
    }

    /// The quote; for a crop, its note, else its text's first line, else "Crop".
    private var title: String {
        guard mark.cropAssetID != nil else { return mark.quote.isEmpty ? "(no text)" : mark.quote }
        let firstLine = mark.quote.split(separator: "\n").first.map(String.init)
        return mark.noteText ?? firstLine ?? "Crop"
    }

    /// "Revisit · p. 41", "Explain · Base cases", "From the agent · Note", "Orphaned · place not found".
    private var place: String {
        if mark.status == .orphaned { return "Orphaned · place not found" }
        var parts = [mark.author == .agent ? "From the agent · \(mark.intent.title)" : mark.intent.title]
        if mark.cropAssetID != nil { parts.insert("Crop", at: 0) }
        if let page = Self.page(mark.anchor) { parts.append("p. \(page)") }
        else if let heading = mark.section ?? Self.heading(mark.anchor) { parts.append(heading) }
        if mark.replyCount > 0 { parts.append(mark.replyCount == 1 ? "1 reply" : "\(mark.replyCount) replies") }
        return parts.joined(separator: " · ")
    }

    private static func page(_ anchor: Anchor) -> String? {
        for case let .pdfPage(index, label, _) in anchor.selectors { return label ?? "\(index + 1)" }
        return nil
    }

    private static func heading(_ anchor: Anchor) -> String? {
        for case let .headingPath(path) in anchor.selectors { return path.last }
        return nil
    }
}

/// A crop's picture, read off main once the row shows.
private struct CropThumbnail: View {
    let url: URL
    @State private var image: NSImage?

    var body: some View {
        Group {
            if let image {
                Image(nsImage: image).resizable().aspectRatio(contentMode: .fit)
            } else {
                Image(systemName: "crop").foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: 64, alignment: .leading)
        .task(id: url) {
            let url = url
            image = await Task.detached(priority: .utility) { NSImage(contentsOf: url) }.value
        }
    }
}
