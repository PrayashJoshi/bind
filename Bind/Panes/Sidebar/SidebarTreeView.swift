//
//  SidebarTreeView.swift
//  Bind
//
//  Complete sidebar tree view uniting the top mode navigator, expandable outline hierarchy,
//  keyboard navigation, and bottom action bar.
//

import SwiftUI
import UniformTypeIdentifiers

public struct SidebarTreeView: View {
    @Bindable var layout: LayoutState
    @State var viewModel: SidebarViewModel

    @State private var info = DocumentInfoModel()
    @State private var outline = PDFOutlineModel()
    @State private var marks = MarksTabModel()
    @FocusState private var isTreeFocused: Bool

    /// Nil unless the Info tab is on screen, so every other state does no work.
    private var infoSourceID: UUID? { layout.showSidebar && mode == .info ? layout.activeTab?.sourceID : nil }
    /// The active PDF while the sidebar is open: the bar needs to know whether it has an outline.
    private var outlineSourceID: UUID? {
        guard layout.showSidebar, let tab = layout.activeTab, tab.documentKind == .pdf else { return nil }
        return tab.sourceID
    }
    /// What is on screen. A tab that chose Outline shows Info for a document without one (not while a book's
    /// outline is still loading, so switching between books doesn't flash Info).
    private var mode: SidebarMode { viewModel.mode == .outline && outline.lacksOutline ? .info : viewModel.mode }
    /// What the Marks tab follows, nil unless it is on screen.
    private var marksQuery: MarksTabModel.Query? {
        layout.showSidebar && mode == .marks ? marks.query(sourceID: layout.activeTab?.sourceID) : nil
    }
    private var markSections: [MarksTabModel.Section] {
        MarksTabModel.sections(marks.marks, scope: marks.scope, filter: marks.filter, text: viewModel.filterText, folded: marks.folded) {
            SourceNameIndex.shared.source(id: $0)?.fileName ?? ""
        }
    }
    private var activePDF: PDFSurface? { layout.activeTab.flatMap { layout.surfaces.pdfSurface(tabID: $0.id) } }

    public init(layout: LayoutState, viewModel: SidebarViewModel? = nil) {
        self.layout = layout
        self._viewModel = State(initialValue: viewModel ?? SidebarViewModel())
    }

    public var body: some View {
        VStack(spacing: 0) {
            // 1. Top Mode Navigator Bar
            SidebarNavigatorBar(viewModel: viewModel, layout: layout, shownMode: mode, hasOutline: !outline.lacksOutline)

            // Optional Trash Action Strip
            if viewModel.mode == .trash && !viewModel.trashedDocuments.isEmpty {
                trashHeaderBar
            }

            // 2. Expandable Outline Tree / Content Area
            modeContent
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .focusable()
                .focused($isTreeFocused)
                .focusEffectDisabled()
                .defaultFocus($isTreeFocused, layout.showSidebar)
                .onTapGesture {
                    isTreeFocused = true
                }
                .onKeyPress(.upArrow) {
                    switch mode {
                    case .info: info.moveSelection(by: -1, filter: viewModel.filterText)
                    case .marks: marks.moveSelection(by: -1, in: markSections)
                    case .outline: outline.moveSelection(by: -1, filter: viewModel.filterText)
                    default: viewModel.moveSelectionUp(layout: layout)
                    }
                    return .handled
                }
                .onKeyPress(.downArrow) {
                    switch mode {
                    case .info: info.moveSelection(by: 1, filter: viewModel.filterText)
                    case .marks: marks.moveSelection(by: 1, in: markSections)
                    case .outline: outline.moveSelection(by: 1, filter: viewModel.filterText)
                    default: viewModel.moveSelectionDown(layout: layout)
                    }
                    return .handled
                }
                .onKeyPress(.leftArrow) {
                    if mode == .outline { outline.disclose(false); return .handled }
                    guard mode != .info, mode != .marks else { return .ignored }
                    viewModel.handleLeftArrow(layout: layout)
                    return .handled
                }
                .onKeyPress(.rightArrow) {
                    if mode == .outline { outline.disclose(true); return .handled }
                    guard mode != .info, mode != .marks else { return .ignored }
                    viewModel.handleRightArrow(layout: layout)
                    return .handled
                }
                .onKeyPress(.space) {
                    guard !SidebarMode.viewNative.contains(mode) else { return .ignored }
                    return viewModel.handleSpace(layout: layout) ? .handled : .ignored
                }
                .onKeyPress(.escape) { layout.browser.closeQuickLook() ? .handled : .ignored }
                .onKeyPress(.return) {
                    switch mode {
                    case .info: info.activateSelected(filter: viewModel.filterText)
                    case .marks: if let id = marks.selected, let mark = marks.marks.first(where: { $0.id == id }) { marks.open(mark) }
                    case .outline: if let selected = outline.selected { outline.open(selected, in: activePDF) }
                    default: viewModel.handleReturn(layout: layout)
                    }
                    return .handled
                }

            SidebarActivityLine(tracker: .shared)

            // 3. Bottom Action Bar (+) & Live Filter
            SidebarBottomBar(viewModel: viewModel, layout: layout)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(BindStyle.Color.pane)
        .onAppear {
            isTreeFocused = layout.showSidebar
        }
        .onChange(of: isTreeFocused) { _, focused in
            layout.sidebarTreeHasFocus = focused
            if focused { layout.browser.leavePage() }
        }
        // The panel stays mounted when closed. Arrows must not walk rows nobody can see.
        .onChange(of: layout.showSidebar) { _, shown in
            if !shown && isTreeFocused { layout.focusMain() }
        }
        .onChange(of: layout.sidebarFocusRequest) { _, request in
            guard let request else { return }
            layout.sidebarFocusRequest = nil
            isTreeFocused = request
        }
        .task {
            viewModel.libraryWatcher = .shared
            viewModel.browser = layout.browser
            await viewModel.observeLibraryChanges()
        }
        .task(id: infoSourceID) { await info.follow(infoSourceID) }
        .task(id: outlineSourceID) { await outline.follow(outlineSourceID) }
        .task(id: marksQuery) { if let marksQuery { await marks.follow(marksQuery) } }
        // Each tab keeps its own sidebar. Only the mode follows: going through `setMode` would move to the Library tab.
        .onChange(of: layout.activeSidebarMode, initial: true) { _, mode in viewModel.mode = mode }
        .onChange(of: layout.revealItemID) { _, id in
            guard let id else { return }
            layout.revealItemID = nil
            Task { await viewModel.reveal(itemID: id) }
        }
        // Fallback for the blank area; rows handle their own drops.
        .onDrop(of: [.fileURL], isTargeted: nil) { providers in
            guard let location = viewModel.dropDestination(for: nil) else { return false }
            return LibraryImporter.handleDrop(providers, into: location) { layout.revealItemID = $0.first?.id }
        }
        .alert(
            "Rename Item",
            isPresented: Binding(
                get: { viewModel.nodePendingRename != nil },
                set: { if !$0 { viewModel.nodePendingRename = nil } }
            )
        ) {
            TextField("Name", text: $viewModel.renameText)
            Button("Cancel", role: .cancel) {
                viewModel.nodePendingRename = nil
            }
            Button("Rename") {
                if let node = viewModel.nodePendingRename {
                    Task {
                        try? await viewModel.rename(node: node, to: viewModel.renameText, layout: layout)
                        viewModel.nodePendingRename = nil
                    }
                }
            }
        } message: {
            if let node = viewModel.nodePendingRename {
                Text("Enter a new name for \"\(node.name)\".")
            }
        }
    }

    // MARK: - Tree Content Area

    @ViewBuilder
    private var modeContent: some View {
        switch mode {
        case .info:
            InfoView(model: info, filter: viewModel.filterText)
        case .marks:
            MarksView(model: marks, filter: viewModel.filterText, pill: layout.markPill)
        case .outline:
            OutlineView(model: outline, surface: activePDF, filter: viewModel.filterText)
        default:
            treeContent
        }
    }

    @ViewBuilder
    private var treeContent: some View {
        let nodes = viewModel.visibleNodes

        if nodes.isEmpty {
            emptyStateView
        } else {
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 1) {
                        ForEach(nodes) { node in
                            SidebarRowView(
                                node: node,
                                viewModel: viewModel,
                                layout: layout
                            )
                            .id(node.id)
                        }
                    }
                    .padding(.vertical, 4)
                    .padding(.horizontal, 4)
                }
                .onChange(of: viewModel.selectedNodeID) { _, newID in
                    if let newID {
                        withAnimation(BindStyle.Motion.fast) {
                            proxy.scrollTo(newID, anchor: .center)
                        }
                    }
                }
            }
        }
    }

    // MARK: - Empty State View

    @ViewBuilder
    private var emptyStateView: some View {
        VStack(spacing: 8) {
            Spacer()
            if !viewModel.filterText.isEmpty {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 24))
                    .foregroundStyle(.tertiary)
                Text("No Matches Found")
                    .font(BindStyle.Font.rowSelected)
                    .foregroundStyle(.secondary)
                Text("No items match \"\(viewModel.filterText)\"")
                    .font(.system(size: 11))
                    .foregroundStyle(.tertiary)
            } else if viewModel.mode == .trash {
                Image(systemName: "trash")
                    .font(.system(size: 24))
                    .foregroundStyle(.tertiary)
                Text("Trash is Empty")
                    .font(BindStyle.Font.rowSelected)
                    .foregroundStyle(.secondary)
            } else if viewModel.mode == .recents {
                Image(systemName: "clock")
                    .font(.system(size: 24))
                    .foregroundStyle(.tertiary)
                Text("No Recent Documents")
                    .font(BindStyle.Font.rowSelected)
                    .foregroundStyle(.secondary)
            } else {
                Image(systemName: "folder")
                    .font(.system(size: 24))
                    .foregroundStyle(.tertiary)
                Text("No Documents")
                    .font(BindStyle.Font.rowSelected)
                    .foregroundStyle(.secondary)
            }
            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: - Trash Header Bar

    private var trashHeaderBar: some View {
        HStack {
            Text("\(viewModel.trashedDocuments.count) item\(viewModel.trashedDocuments.count == 1 ? "" : "s") in Trash")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
            Spacer()
            Button("Empty Trash") {
                Task {
                    try? await viewModel.emptyTrash()
                }
            }
            .buttonStyle(.plain)
            .font(.system(size: 11, weight: .medium))
            .foregroundStyle(.red)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 4)
        .background(BindStyle.Color.toolbar.opacity(0.6))
        .overlay(alignment: .bottom) {
            Rectangle()
                .fill(BindStyle.Color.hairline)
                .frame(height: BindStyle.Size.hairline)
        }
    }
}
