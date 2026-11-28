//
//  ProjectFolderHomeView.swift
//  Bind
//
//  Main project folder home view displaying breadcrumb toolbar, child folder pill strip,
//  and adaptive document preview card grid.
//  Follows Bind's visual rules: restrained, quiet chrome, content-first.
//

import SwiftUI
import UniformTypeIdentifiers

public struct ProjectFolderHomeView: View {
    @Bindable var layout: LayoutState
    public let location: ActiveStorageLocation

    @State private var viewModel: ProjectFolderViewModel
    @State private var isCreateFolderSheetPresented = false
    @State private var newFolderName: String = ""
    @State private var isScrolling = false
    /// Gallery: an image the user asked to delete that notes still embed, waiting on a yes.
    @State private var pendingDelete: (doc: BindStorageItem, notes: [String])?

    public init(
        layout: LayoutState,
        location: ActiveStorageLocation,
        storageProvider: BindFileProviderProtocol? = nil,
        metadataStore: BindMetadataStore? = nil
    ) {
        self.layout = layout
        self.location = location
        self._viewModel = State(initialValue: ProjectFolderViewModel(
            location: location,
            storageProvider: storageProvider,
            metadataStore: metadataStore
        ))
    }

    public var body: some View {
        VStack(spacing: 0) {
            // 1. Top breadcrumb toolbar
            breadcrumbToolbar

            // 2. Main content area, with the looked-at file over it. The folder stays mounted so coming back costs no reload.
            ZStack {
                folderContent
                    .accessibilityHidden(layout.browser.looked != nil)
                BrowsePreviewView(layout: layout, onOpen: location.isTrash ? nil : { layout.openTab(for: $0, panelsClosed: true) })
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(BindStyle.Color.pane)
        .sheet(isPresented: $isCreateFolderSheetPresented) {
            createFolderSheet
        }
        .alert("Delete this image?", isPresented: Binding(get: { pendingDelete != nil }, set: { if !$0 { pendingDelete = nil } })) {
            Button("Delete", role: .destructive) {
                if let doc = pendingDelete?.doc { Task { await viewModel.deleteDocument(doc) } }
                pendingDelete = nil
            }
            Button("Cancel", role: .cancel) { pendingDelete = nil }
        } message: {
            let names = pendingDelete?.notes ?? []
            Text("It is embedded in \(names.prefix(5).joined(separator: ", "))\(names.count > 5 ? " and \(names.count - 5) more" : ""). Those notes will show it as missing.")
        }
        .task(id: location) {
            viewModel.location = location
            await viewModel.loadData()
            await viewModel.selfHeal()
        }
        .task {
            await viewModel.observeLibraryChanges()
        }
    }

    @ViewBuilder
    private var folderContent: some View {
        if viewModel.isLoading && viewModel.items.isEmpty {
            ProgressView()
                .controlSize(.small)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if let errorMessage = viewModel.errorMessage {
            errorBanner(errorMessage)
        } else {
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    // Subfolder strip if subfolders exist
                    if !viewModel.subfolders.isEmpty {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("FOLDERS")
                                .font(BindStyle.Font.sectionHeader)
                                .tracking(BindStyle.Font.sectionHeaderTracking)
                                .foregroundStyle(.tertiary)
                                .padding(.horizontal, 20)
                                .padding(.top, 14)

                            ProjectSubfolderStripView(
                                folders: viewModel.subfolders,
                                itemCounts: viewModel.folderCounts,
                                onSelectFolder: { folder in
                                    viewModel.drillDown(into: folder, layout: layout)
                                }
                            )
                        }
                    }

                    if location == .gallery, !viewModel.documents.isEmpty { galleryChips }

                    // Documents section or empty state
                    if !viewModel.sortedDocuments.isEmpty {
                        VStack(alignment: .leading, spacing: 4) {
                            if !viewModel.subfolders.isEmpty {
                                Text("DOCUMENTS")
                                    .font(BindStyle.Font.sectionHeader)
                                    .tracking(BindStyle.Font.sectionHeaderTracking)
                                    .foregroundStyle(.tertiary)
                                    .padding(.horizontal, 20)
                                    .padding(.top, 10)
                            }

                            ProjectDocumentGridView(
                                documents: viewModel.sortedDocuments,
                                selectedDocID: viewModel.selectedDocID,
                                onSelectDocument: { doc in
                                    viewModel.selectedDocID = doc.id
                                },
                                onOpenDocument: { doc in
                                    Task {
                                        await viewModel.openDocument(doc, layout: layout)
                                    }
                                },
                                onDeleteDocument: { doc in
                                    Task { await requestDelete(doc) }
                                },
                                onRestoreDocument: location.isTrash ? { doc in
                                    Task {
                                        await viewModel.restoreDocument(doc)
                                    }
                                } : nil,
                                usedIn: location == .gallery ? { viewModel.usedIn($0) } : nil,
                                dragText: location == .gallery ? { viewModel.embedText(for: $0) } : nil,
                                onReveal: location == .gallery ? { layout.revealItemID = $0.id } : nil
                            )
                        }
                    } else if location == .gallery, !viewModel.documents.isEmpty {
                        Text("No images match this filter")
                            .font(.system(size: 12))
                            .foregroundStyle(.tertiary)
                            .padding(.horizontal, 20)
                            .padding(.vertical, 16)
                    } else if !viewModel.subfolders.isEmpty {
                        Text("No documents in this folder")
                            .font(.system(size: 12))
                            .foregroundStyle(.tertiary)
                            .padding(.horizontal, 20)
                            .padding(.vertical, 16)
                    } else {
                        ProjectEmptyStateView(
                            isTrash: location.isTrash,
                            isGallery: location == .gallery,
                            onCreateNote: {
                                Task {
                                    await viewModel.createNewNote(kind: .markdown, layout: layout)
                                }
                            },
                            onCreateFolder: { isCreateFolderSheetPresented = true }
                        )
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .onScrollPhaseChange { _, phase in
                isScrolling = phase != .idle
            }
            .environment(\.isScrollHoverSuppressed, isScrolling)
        }
    }

    // MARK: - Gallery

    /// Deletes at once, unless notes embed the image: then the user is asked first, with their names.
    private func requestDelete(_ doc: BindStorageItem) async {
        guard location == .gallery else { await viewModel.deleteDocument(doc); return }
        let notes = await viewModel.embeddingNoteNames(of: doc)
        if notes.isEmpty { await viewModel.deleteDocument(doc) } else { pendingDelete = (doc, notes) }
    }

    private var galleryChips: some View {
        HStack(spacing: 6) {
            ForEach(GalleryFilter.allCases) { filter in
                let selected = viewModel.galleryFilter == filter
                Button {
                    viewModel.galleryFilter = filter
                } label: {
                    Text("\(filter.rawValue) \(viewModel.galleryCount(filter))")
                        .font(.system(size: 11.5, weight: selected ? .semibold : .regular))
                        .foregroundStyle(selected ? .primary : .secondary)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(selected ? BindStyle.Color.hover : .clear, in: RoundedRectangle(cornerRadius: BindStyle.Radius.control))
                }
                .buttonStyle(.plain)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 20)
        .padding(.top, 14)
    }

    // MARK: - Breadcrumb Toolbar

    @ViewBuilder
    private var breadcrumbToolbar: some View {
        BindToolbar {
            // '<' Back button pops up to parent, resolving to Library root
            Button {
                if let parent = viewModel.parentLocation {
                    layout.selectedStorageLocation = parent
                }
            } label: {
                Image(systemName: "chevron.left")
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(viewModel.parentLocation != nil ? .primary : .tertiary)
                    .frame(width: BindStyle.Size.toolbarButton, height: BindStyle.Size.toolbarButton)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(viewModel.parentLocation == nil)
            .help(viewModel.parentLocation != nil ? "Back to parent folder" : "At library root")
            .accessibilityLabel("Back to parent folder")
            .layoutPriority(1)

            if layout.browser.hasTrail {
                TrailLine(browser: layout.browser).layoutPriority(0)
            } else {
                // Interactive breadcrumb trail in horizontal scroll view
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 4) {
                        let crumbs = viewModel.breadcrumbs
                        ForEach(Array(crumbs.enumerated()), id: \.element.id) { index, crumb in
                            let isLast = index == crumbs.count - 1
                            Button {
                                if !isLast {
                                    layout.selectedStorageLocation = crumb.location
                                }
                            } label: {
                                Text(crumb.title)
                                    .font(.system(size: 12, weight: isLast ? .semibold : .regular))
                                    .foregroundStyle(isLast ? .primary : .secondary)
                                    .lineLimit(1)
                            }
                            .buttonStyle(.plain)

                            if !isLast {
                                Image(systemName: "chevron.right")
                                    .font(.system(size: 9, weight: .semibold))
                                    .foregroundStyle(.tertiary)
                            }
                        }
                    }
                }
                .layoutPriority(0)
            }

            Spacer(minLength: 8)

            // Trailing action controls
            HStack(spacing: 6) {
                sortMenu

                if location.holdsFiles {
                    newNoteMenu
                    newFolderButton
                }
            }
            .layoutPriority(1)
        }
    }

    // MARK: - Sort Menu

    @ViewBuilder
    private var sortMenu: some View {
        Menu {
            ForEach(ProjectSortField.allCases) { field in
                Button {
                    if viewModel.sortField == field {
                        viewModel.sortAscending.toggle()
                    } else {
                        viewModel.sortField = field
                        viewModel.sortAscending = field == .name
                    }
                } label: {
                    HStack {
                        Text(field.rawValue)
                        if viewModel.sortField == field {
                            Image(systemName: viewModel.sortAscending ? "arrow.up" : "arrow.down")
                        }
                    }
                }
            }
            Divider()
            Button {
                viewModel.sortAscending.toggle()
            } label: {
                Label(viewModel.sortAscending ? "Ascending" : "Descending", systemImage: viewModel.sortAscending ? "arrow.up" : "arrow.down")
            }
        } label: {
            HStack(spacing: 4) {
                Image(systemName: "arrow.up.arrow.down")
                    .font(.system(size: 10))
                Text(viewModel.sortField.rawValue)
                    .font(.system(size: 11.5))
            }
            .foregroundStyle(.secondary)
            .padding(.horizontal, 6)
            .padding(.vertical, 3)
            .background(BindStyle.Color.hover, in: RoundedRectangle(cornerRadius: BindStyle.Radius.control))
        }
        .menuStyle(.borderlessButton)
        .accessibilityLabel("Sort documents by \(viewModel.sortField.rawValue)")
    }

    // MARK: - New Note Menu

    @ViewBuilder
    private var newNoteMenu: some View {
        Menu {
            Button {
                Task {
                    await viewModel.createNewNote(kind: .markdown, layout: layout)
                }
            } label: {
                Label("Markdown Note", systemImage: "doc.text")
            }

            Button {
                Task {
                    await viewModel.createNewNote(kind: .plainText, layout: layout)
                }
            } label: {
                Label("Plain Text", systemImage: "text.alignleft")
            }

            Button {
                Task {
                    await viewModel.createNewNote(kind: .excalidraw, layout: layout)
                }
            } label: {
                Label("Diagram Canvas", systemImage: "pencil.and.scribble")
            }

            Button {
                Task {
                    await viewModel.createNewNote(kind: .html, layout: layout)
                }
            } label: {
                Label("HTML Document", systemImage: "chevron.left.forwardslash.chevron.right")
            }
        } label: {
            HStack(spacing: 3) {
                Image(systemName: "plus")
                    .font(.system(size: 10, weight: .bold))
                Text("New Note")
                    .font(.system(size: 11.5, weight: .medium))
                Image(systemName: "chevron.down")
                    .font(.system(size: 8, weight: .semibold))
            }
            .foregroundStyle(.primary)
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(BindStyle.Color.hover, in: RoundedRectangle(cornerRadius: BindStyle.Radius.control))
            .overlay(
                RoundedRectangle(cornerRadius: BindStyle.Radius.control)
                    .strokeBorder(BindStyle.Color.hairline, lineWidth: 1)
            )
        }
        .menuStyle(.borderlessButton)
        .accessibilityLabel("Create new note")
    }

    // MARK: - New Folder Button

    @ViewBuilder
    private var newFolderButton: some View {
        Button {
            isCreateFolderSheetPresented = true
        } label: {
            HStack(spacing: 4) {
                Image(systemName: "folder.badge.plus")
                    .font(.system(size: 10))
                Text("New Folder")
                    .font(.system(size: 11.5, weight: .medium))
            }
            .foregroundStyle(.primary)
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(BindStyle.Color.hover, in: RoundedRectangle(cornerRadius: BindStyle.Radius.control))
            .overlay(
                RoundedRectangle(cornerRadius: BindStyle.Radius.control)
                    .strokeBorder(BindStyle.Color.hairline, lineWidth: 1)
            )
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Create new folder")
    }

    // MARK: - Create Folder Sheet

    @ViewBuilder
    private var createFolderSheet: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("New Folder")
                .font(.headline)

            TextField("Folder Name", text: $newFolderName)
                .textFieldStyle(.roundedBorder)
                .onSubmit {
                    Task {
                        await handleCreateFolder()
                    }
                }

            HStack {
                Spacer()
                Button("Cancel") {
                    isCreateFolderSheetPresented = false
                    newFolderName = ""
                }
                .keyboardShortcut(.cancelAction)

                Button("Create") {
                    Task {
                        await handleCreateFolder()
                    }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(newFolderName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(20)
        .frame(width: 280)
    }

    // MARK: - Error Banner

    @ViewBuilder
    private func errorBanner(_ message: String) -> some View {
        HStack {
            Image(systemName: "exclamationmark.triangle")
                .foregroundStyle(.yellow)
            Text(message)
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
            Spacer()
            Button("Dismiss") {
                viewModel.errorMessage = nil
            }
            .buttonStyle(.plain)
            .font(.system(size: 11))
        }
        .padding(10)
        .background(BindStyle.Color.hover)
    }

    private func handleCreateFolder() async {
        let name = newFolderName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return }
        let result = await viewModel.createFolder(name: name)
        if result != nil {
            newFolderName = ""
            isCreateFolderSheetPresented = false
        }
    }
}

/// While walking linked files the toolbar shows the walk, not the folder. A view of its own, so a hop redraws only this.
private struct TrailLine: View {
    let browser: LibraryBrowser

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 4) {
                    ForEach(Array(browser.trail.enumerated()), id: \.offset) { index, entry in
                        let isCurrent = index == browser.trailIndex
                        Button { browser.jump(to: index) } label: {
                            Text(entry.item.name)
                                .font(.system(size: 12, weight: isCurrent ? .semibold : .regular))
                                .foregroundStyle(isCurrent ? .primary : .secondary)
                                .lineLimit(1)
                        }
                        .buttonStyle(.plain)
                        .id(index)
                        if index < browser.trail.count - 1 {
                            Image(systemName: "chevron.right")
                                .font(.system(size: 9, weight: .semibold))
                                .foregroundStyle(.tertiary)
                        }
                    }
                }
            }
            .onChange(of: browser.trailIndex) { _, index in proxy.scrollTo(index) }
        }
    }
}
