import SwiftUI

/// The active PDF's outline. Owned by the sidebar; it loads whenever a PDF is the active tab, because the
/// navigator bar shows the Outline tab only for a book that has one.
/// MVP: no contents-page parsing for books without an outline (the tab is simply absent).
@MainActor
@Observable
final class PDFOutlineModel {
    /// One row and the rows under it. Rows are values, so a row still on screen while another book loads keeps
    /// drawing its own entry instead of looking one up in a list that has changed.
    struct Node: Identifiable, Equatable {
        let entry: BookOutline.Entry
        let children: [Node]?
        var id: Int { entry.ordinal }
    }

    private(set) var sourceID: UUID?
    private(set) var entries: [BookOutline.Entry] = []
    private(set) var labels = PageLabels([])
    private(set) var tree: [Node] = []
    /// The book whose outline has been read, so a book still loading isn't taken for one without an outline.
    private(set) var loadedID: UUID?
    var expanded: Set<Int> = []
    var selected: Int?
    /// An entry the reader picked, kept selected while the view stays on its page (a chapter that starts on the
    /// same page as its first section stays the chapter).
    @ObservationIgnored private var picked: (ordinal: Int, page: Int)?

    var hasOutline: Bool { !entries.isEmpty }
    /// True once the active book is known to have no outline.
    var lacksOutline: Bool { sourceID == nil || (loadedID == sourceID && entries.isEmpty) }

    func follow(_ id: UUID?) async {
        sourceID = id
        loadedID = nil
        apply([], labels: [])
        expanded = []
        selected = nil
        picked = nil
        guard let id else { return }
        let database = IndexingService.shared.database
        let changes = database.pageTextChanges()        // before the first read, so a book finishing indexing is seen
        await load(id, from: database)
        for await changed in changes where changed == id { await load(id, from: database) }
    }

    private func load(_ id: UUID, from database: IndexDatabase) async {
        async let outline = try? database.outline(sourceID: id)
        async let pageLabels = try? database.pageLabels(sourceID: id)
        let (latest, labels) = await (outline ?? [], pageLabels ?? [])
        guard !Task.isCancelled, id == sourceID else { return }
        apply(latest, labels: labels)
        loadedID = id
    }

    func apply(_ latest: [BookOutline.Entry], labels: [String?]) {
        let pageLabels = PageLabels(labels)
        if pageLabels != self.labels { self.labels = pageLabels }
        guard latest != entries else { return }
        entries = latest
        tree = Self.tree(latest)
        if let selected, !latest.indices.contains(selected) { self.selected = nil }
        expanded = expanded.filter { latest.indices.contains($0) }
    }

    /// Entries are in reading order with levels, so each one's children are the deeper entries that follow it.
    static func tree(_ entries: [BookOutline.Entry]) -> [Node] {
        var index = 0
        func nodes(level: Int) -> [Node] {
            var out: [Node] = []
            while index < entries.count, entries[index].level >= level {
                let entry = entries[index]
                index += 1
                let children = nodes(level: entry.level + 1)
                out.append(Node(entry: entry, children: children.isEmpty ? nil : children))
            }
            return out
        }
        var roots: [Node] = []
        while index < entries.count { roots += nodes(level: entries[index].level) }
        return roots
    }

    /// The reader's page moved: the deepest entry containing it is selected and its path opened, unless the reader
    /// picked an entry and is still on its page.
    func follow(page: Int?) {
        guard let page else { return }
        if let picked, picked.page == page { return }
        picked = nil
        guard let current = BookOutline.current(entries, page: page) else { selected = nil; return }
        for ancestor in BookOutline.ancestors(of: current, in: entries) { expanded.insert(ancestor.ordinal) }
        selected = current.ordinal
    }

    /// Rows on screen, in order: every entry whose ancestors are all open, or the matches for a filter.
    func visible(filter: String) -> [BookOutline.Entry] {
        let query = filter.trimmingCharacters(in: .whitespacesAndNewlines)
        if !query.isEmpty { return entries.filter { $0.title.localizedCaseInsensitiveContains(query) } }
        var rows: [BookOutline.Entry] = []
        func walk(_ nodes: [Node]) {
            for node in nodes {
                rows.append(node.entry)
                if let children = node.children, expanded.contains(node.id) { walk(children) }
            }
        }
        walk(tree)
        return rows
    }

    func moveSelection(by delta: Int, filter: String) {
        let rows = visible(filter: filter).map(\.ordinal)
        guard !rows.isEmpty else { return }
        let next = selected.flatMap(rows.firstIndex).map { min(max($0 + delta, 0), rows.count - 1) } ?? (delta > 0 ? 0 : rows.count - 1)
        selected = rows[next]
    }

    /// → opens the selected entry, ← closes it or moves to its parent.
    func disclose(_ open: Bool) {
        guard let selected, entries.indices.contains(selected) else { return }
        let entry = entries[selected]
        let hasChildren = entries.indices.contains(selected + 1) && entries[selected + 1].level > entry.level
        if open {
            if hasChildren { expanded.insert(selected) }
        } else if expanded.contains(selected) {
            expanded.remove(selected)
        } else if let parent = BookOutline.ancestors(of: entry, in: entries).last {
            self.selected = parent.ordinal
        }
    }

    /// Goes to an entry's page, recording Back.
    func open(_ ordinal: Int, in surface: PDFSurface?) {
        guard entries.indices.contains(ordinal), let surface else { return }
        let page = entries[ordinal].pageIndex
        selected = ordinal
        picked = (ordinal, page)
        surface.goToPage(index: page)
    }

    func isExpanded(_ ordinal: Int) -> Binding<Bool> {
        Binding(get: { self.expanded.contains(ordinal) },
                set: { if $0 { self.expanded.insert(ordinal) } else { self.expanded.remove(ordinal) } })
    }
}

/// The Outline tab: a native sidebar list of the book's own contents, printed page labels on the right, the
/// current chapter selected as you read. A click goes there; ⌘[ comes back.
struct OutlineView: View {
    @Bindable var model: PDFOutlineModel
    let surface: PDFSurface?
    let filter: String

    var body: some View {
        // Read here so the list follows the page; it changes once per page, not per scroll step.
        let page = surface?.reading.index
        let filtering = !filter.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        ScrollViewReader { proxy in
            List(selection: Binding(get: { model.selected }, set: { if let ordinal = $0 { model.open(ordinal, in: surface) } })) {
                if filtering {
                    ForEach(model.visible(filter: filter)) { OutlineRow(entry: $0, labels: model.labels).tag($0.ordinal) }
                } else {
                    OutlineRows(nodes: model.tree, model: model)
                }
            }
            .listStyle(.sidebar)
            .id(model.sourceID)                         // a new book is a new list, never a diff against the last one
            .onChange(of: page, initial: true) { _, page in model.follow(page: page) }
            .onChange(of: model.selected) { _, ordinal in
                guard let ordinal else { return }
                withAnimation(BindStyle.Motion.fast) { proxy.scrollTo(ordinal) }
            }
        }
    }
}

private struct OutlineRows: View {
    let nodes: [PDFOutlineModel.Node]
    let model: PDFOutlineModel

    var body: some View {
        ForEach(nodes) { node in
            if let children = node.children {
                DisclosureGroup(isExpanded: model.isExpanded(node.id)) {
                    OutlineRows(nodes: children, model: model)
                } label: {
                    OutlineRow(entry: node.entry, labels: model.labels)
                }
                .tag(node.id)
                .id(node.id)
            } else {
                OutlineRow(entry: node.entry, labels: model.labels).tag(node.id).id(node.id)
            }
        }
    }
}

private struct OutlineRow: View {
    let entry: BookOutline.Entry
    let labels: PageLabels

    var body: some View {
        HStack(spacing: 6) {
            Text(entry.title)
                .lineLimit(1)
                .truncationMode(.tail)
            Spacer(minLength: 4)
            Text(labels.display(entry.pageIndex))
                .font(.system(size: 11).monospacedDigit())
                .foregroundStyle(.secondary)
        }
        .help(entry.title)
    }
}
