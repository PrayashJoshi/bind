import AppKit
import Observation
import SwiftUI

/// The one place these words live until the terminology is settled.
enum LinkSectionTitle {
    static let linkedFrom = "Linked from"
    static let linksTo = "Links to"
    static let unlinkedMentions = "Unlinked mentions"
}

/// What the top of the Info tab says about any document. A name appears only where Bind knows it.
nonisolated struct DocumentFacts: Sendable, Hashable {
    let title: String
    let createdBy: String?
    let created: Date
    let modifiedBy: String?
    let modified: Date

    private static let writtenInBind: Set<DocumentKind> = [.markdown, .plainText, .html, .excalidraw, .code, .untitled]

    init(_ source: SourceRecord, userName: String) {
        title = source.name
        created = source.createdAt
        modified = source.mtime ?? source.updatedAt
        switch source.origin {
        case .agent:        // locked until adopted, so the agent wrote the current text too
            createdBy = "Agent"
            modifiedBy = "Agent"
        case .adopted:
            createdBy = "Agent"
            modifiedBy = nil
        case .user where source.storage == .managed && Self.writtenInBind.contains(source.kind):
            createdBy = userName
            modifiedBy = nil
        default:            // a PDF or a linked file: Bind didn't see who made it
            createdBy = nil
            modifiedBy = nil
        }
    }

    /// For a file with no `source` row to ask.
    init(_ item: BindStorageItem) {
        title = item.name
        created = item.createdAt
        modified = item.updatedAt
        createdBy = nil
        modifiedBy = nil
    }

    /// The macOS account's first name.
    static var userName: String { NSFullUserName().split(separator: " ").first.map(String.init) ?? NSUserName() }
}

/// One line of the links list. Flat, so the native list only builds what's on screen however many links a note has.
nonisolated struct LinkRow: Identifiable, Hashable, Sendable {
    struct ID: Hashable, Sendable {
        let noteID: UUID
        let location: Int
    }

    enum Kind: Hashable, Sendable {
        /// A note's name and its first passage: one target, since both open the first link.
        case note(name: String, linkCount: Int)
        case passage
        case more(hidden: Int)
    }

    let noteID: UUID
    let kind: Kind
    let link: InboundLink?
    let isMention: Bool

    var id: ID { ID(noteID: noteID, location: link?.id ?? -1) }

    static let passagesPerNote = 3

    static func rows(for notes: [LinkingNote], expanded: Set<UUID>, isMention: Bool = false) -> [LinkRow] {
        var rows: [LinkRow] = []
        for note in notes {
            guard let first = note.links.first else { continue }
            rows.append(LinkRow(noteID: note.id, kind: .note(name: note.name, linkCount: note.links.count), link: first, isMention: isMention))
            let rest = note.links.dropFirst()
            let shown = expanded.contains(note.id) ? rest : rest.prefix(passagesPerNote - 1)
            rows += shown.map { LinkRow(noteID: note.id, kind: .passage, link: $0, isMention: isMention) }
            if shown.count < rest.count {
                rows.append(LinkRow(noteID: note.id, kind: .more(hidden: note.links.count), link: nil, isMention: isMention))
            }
        }
        return rows
    }
}

/// The active document's facts and links. Owned by the sidebar, and only follows while the Info tab is showing.
@MainActor
@Observable
final class DocumentInfoModel {
    private(set) var sourceID: UUID?
    private(set) var facts: DocumentFacts?
    private(set) var notes: [LinkingNote]?
    private(set) var mentions: UnlinkedMentions?
    private(set) var expanded: Set<UUID> = []
    var showsMentions = false
    var selectedID: LinkRow.ID?

    @ObservationIgnored private var service: BacklinkService { IndexingService.shared.backlinkService() }

    init(sourceID: UUID? = nil, notes: [LinkingNote]? = nil, mentions: UnlinkedMentions? = nil) {
        self.sourceID = sourceID
        self.notes = notes
        self.mentions = mentions
    }

    func follow(_ id: UUID?) async {
        sourceID = id
        selectedID = nil
        mentions = nil
        expanded = []
        guard let id else {
            notes = nil
            facts = nil
            return
        }
        async let links: Void = followLinks(id)
        async let source: Void = followFacts(id)
        _ = await (links, source)
    }

    private func followLinks(_ id: UUID) async {
        for await latest in service.follow(id) { notes = latest }
    }

    /// Re-reads on a rename or once writing settles, not per autosave. Another row waking this costs one primary-key read.
    private func followFacts(_ id: UUID) async {
        let store = BindMetadataStore.shared
        let wakes = store.linkIndexChanges().merged(with: LibraryEventHub.shared.contentChanges())
        await loadFacts(id, from: store)
        for await _ in wakes { await loadFacts(id, from: store) }
    }

    private func loadFacts(_ id: UUID, from store: BindMetadataStore) async {
        guard let record = try? await store.fetchSource(id: id), !Task.isCancelled, id == sourceID else { return }
        let latest = DocumentFacts(record, userName: DocumentFacts.userName)
        if latest != facts { facts = latest }
    }

    func loadMentions(of id: UUID, excluding linking: Set<UUID>) async {
        let found = await service.mentions(of: id, excluding: linking)
        if !Task.isCancelled, id == sourceID { mentions = found }
    }

    func linkedRows(matching filter: String) -> [LinkRow] {
        LinkRow.rows(for: Self.matching(notes ?? [], filter), expanded: expanded)
    }

    func mentionRows(matching filter: String) -> [LinkRow] {
        LinkRow.rows(for: Self.matching(mentions?.notes ?? [], filter), expanded: expanded, isMention: true)
    }

    /// The rows ↑ and ↓ walk: what's on screen, in order.
    func rows(matching filter: String) -> [LinkRow] {
        linkedRows(matching: filter) + (showsMentions ? mentionRows(matching: filter) : [])
    }

    static func matching(_ notes: [LinkingNote], _ filter: String) -> [LinkingNote] {
        let query = filter.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return notes }
        return notes.filter { note in
            note.name.localizedCaseInsensitiveContains(query) || note.links.contains { $0.snippet.localizedCaseInsensitiveContains(query) }
        }
    }

    func moveSelection(by delta: Int, filter: String) {
        let ids = rows(matching: filter).map(\.id)
        guard !ids.isEmpty else { return }
        let next = selectedID.flatMap(ids.firstIndex).map { min(max($0 + delta, 0), ids.count - 1) } ?? (delta > 0 ? 0 : ids.count - 1)
        selectedID = ids[next]
    }

    func activateSelected(filter: String) {
        if let row = rows(matching: filter).first(where: { $0.id == selectedID }) { activate(row) }
    }

    /// Opens a row's link, with the same gestures as a link in a note: click here, ⌘-click Peek, ⌘⇧-click a new tab.
    func activate(_ row: LinkRow) {
        guard let link = row.link else {
            expanded.insert(row.noteID)
            selectedID = nil
            return
        }
        guard let sourceID else { return }
        selectedID = row.id
        let target = LinkTarget(modifiers: NSApp.currentEvent?.modifierFlags ?? [])
        Task { await LinkNavigator.shared.open(row.noteID, at: link.anchor, from: sourceID, target: target) }
    }

    func link(_ row: LinkRow) {
        guard let sourceID, let note = mentions?.notes.first(where: { $0.id == row.noteID }), let mention = row.link else { return }
        Task { await LinkRepair.shared.link(mention, in: note, to: sourceID) }
    }
}

/// The sidebar's Info tab, the same for every document kind. A native sidebar list: it fills the column, reuses its
/// rows, and brings selection, section disclosure and scrolling with it.
struct InfoView: View {
    @Bindable var model: DocumentInfoModel
    let filter: String

    var body: some View {
        ScrollViewReader { proxy in
            List(selection: $model.selectedID) {
                if let facts = model.facts { FactsHeader(facts: facts) }
                if let sourceID = model.sourceID, let status = PDFTextStates.shared.statuses[sourceID] {
                    PDFTextStatusRow(sourceID: sourceID, status: status)
                }
                if let sourceID = model.sourceID, let owed = LinkRepair.shared.waiting[sourceID] { repairLine(owed, sourceID: sourceID) }
                Section {
                    linkedRows
                } header: {
                    HStack {
                        Text(LinkSectionTitle.linkedFrom)
                        Spacer(minLength: 0)
                        if let count = model.notes?.count, count > 0 { Text("\(count)").monospacedDigit() }
                    }
                }
                Section(LinkSectionTitle.unlinkedMentions, isExpanded: $model.showsMentions) {
                    mentionRows
                }
            }
            .listStyle(.sidebar)
            .scrollContentBackground(.hidden)
            .onChange(of: model.selectedID) { _, id in
                if let id { proxy.scrollTo(id) }
            }
            .task(id: mentionQuery) {
                if let mentionQuery { await model.loadMentions(of: mentionQuery.sourceID, excluding: mentionQuery.linking) }
            }
        }
    }

    @ViewBuilder private var linkedRows: some View {
        if let notes = model.notes {
            let rows = model.linkedRows(matching: filter)
            if notes.isEmpty { muted("Nothing links here yet") } else if rows.isEmpty { muted("No matches") }
            ForEach(rows) { row in LinkRowView(row: row, model: model).tag(row.id).id(row.id) }
        }
    }

    @ViewBuilder private var mentionRows: some View {
        if let mentions = model.mentions {
            if mentions.notes.isEmpty, !mentions.isPartial { muted("No mentions found") }
            ForEach(model.mentionRows(matching: filter)) { row in LinkRowView(row: row, model: model).tag(row.id).id(row.id) }
            if mentions.isPartial, !mentions.notes.isEmpty { muted("Many mentions, showing the first \(mentions.notes.count)") }
        }
    }

    private struct MentionQuery: Hashable {
        let sourceID: UUID
        let linking: Set<UUID>
    }

    /// Nil while collapsed, so mentions cost nothing until they're opened.
    private var mentionQuery: MentionQuery? {
        guard model.showsMentions, let sourceID = model.sourceID else { return nil }
        return MentionQuery(sourceID: sourceID, linking: Set(model.notes?.map(\.id) ?? []))
    }

    private func repairLine(_ owed: (plan: RepairPlan, oldName: String), sourceID: UUID) -> some View {
        let count = owed.plan.notes.count
        return HStack(spacing: 6) {
            Text("\(count) \(count == 1 ? "note still links" : "notes still link") to \(owed.oldName)")
                .font(.callout).foregroundStyle(.secondary).lineLimit(2)
            Spacer(minLength: 0)
            Button("Review") { LinkRepair.shared.review(sourceID) }.controlSize(.small)
        }
    }

    private func muted(_ text: String) -> some View {
        Text(text).font(.callout).foregroundStyle(.secondary)
    }
}

/// The title and who made the document.
struct FactsHeader: View {
    let facts: DocumentFacts

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(facts.title)
                .font(.title2.weight(.semibold))
                .lineLimit(3)
            // Agent milestone (roadmap Group 5), Apple Intelligence on device, both between the title and the dates:
            // - Summary: regenerated at every intentional save. Agents read it too, for more understanding from less context.
            // - Tags: generated at the same moment.
            fact(facts.createdBy.map { "Created by \($0)" } ?? "Created", facts.created)
            // Who last edited a document isn't recorded yet. It needs a column when agents can edit (Group 5), with a
            // third answer for edits made outside Bind. A link repair counts as no one's edit.
            fact(facts.modifiedBy.map { "Modified by \($0)" } ?? "Modified", facts.modified)
        }
        .padding(.vertical, 6)
        .accessibilityElement(children: .combine)
    }

    private func fact(_ label: String, _ date: Date) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(label).font(.callout).foregroundStyle(.secondary)
            Text(date.formatted(date: .abbreviated, time: .shortened)).font(.callout)
        }
    }
}

private struct LinkRowView: View {
    let row: LinkRow
    let model: DocumentInfoModel

    @Environment(\.backgroundProminence) private var prominence

    var body: some View {
        content
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
            .onTapGesture { model.activate(row) }
    }

    @ViewBuilder private var content: some View {
        switch row.kind {
        case .note(let name, let linkCount):
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 4) {
                    Image(systemName: "doc.text").foregroundStyle(.secondary).frame(width: 16)
                    Text(name).font(BindStyle.Font.rowSelected).lineLimit(1)
                    Spacer(minLength: 4)
                    if linkCount > 1 { Text(linkCount.formatted()).font(.caption).monospacedDigit().foregroundStyle(.secondary) }
                    if row.isMention {
                        Button("Link") { model.link(row) }
                            .controlSize(.mini)
                            .disabled(SourceNameIndex.shared.source(id: row.noteID)?.isLocked != false)
                    }
                }
                passage
            }
            .help(name)
        case .passage:
            passage
        case .more(let hidden):
            Text("Show all \(hidden.formatted())")
                .font(BindStyle.Font.row)
                .foregroundStyle(.secondary)
                .padding(.leading, 20)
        }
    }

    @ViewBuilder private var passage: some View {
        if let link = row.link {
            HStack(alignment: .firstTextBaseline, spacing: 4) {
                if link.isEmbed { Image(systemName: "rectangle.on.rectangle").font(.caption).accessibilityLabel("Embed") }
                Text(styled(link)).font(BindStyle.Font.row).lineLimit(4).multilineTextAlignment(.leading)
            }
            .foregroundStyle(.secondary)
            .padding(.leading, 20)      // under the name, past the icon
        }
    }

    /// The passage with the link to this document picked out. Accent on a selected row wouldn't read, so weight alone carries it.
    private func styled(_ link: InboundLink) -> AttributedString {
        var text = AttributedString(link.snippet)
        guard let match = link.match, let found = Range(match, in: link.snippet), let range = Range(found, in: text) else { return text }
        text[range].font = BindStyle.Font.rowSelected
        if prominence != .increased { text[range].foregroundColor = .accentColor }
        return text
    }
}
