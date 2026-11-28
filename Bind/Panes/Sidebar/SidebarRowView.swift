//
//  SidebarRowView.swift
//  Bind
//
//  Outline row view representing a folder or document in the workspace sidebar.
//

import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct SidebarRowView: View {
    let node: SidebarTreeNode
    @Bindable var viewModel: SidebarViewModel
    @Bindable var layout: LayoutState

    @State private var isHovered: Bool = false
    @State private var isDropTargeted: Bool = false

    /// Highlight only targets that would accept the current drag.
    private var showsDropTarget: Bool {
        if node.isLinkedGroup { return isDropTargeted && viewModel.draggedNodeID == nil }
        guard isDropTargeted, let destination = viewModel.dropDestination(for: node) else { return false }
        guard let dragID = viewModel.draggedNodeID, let dragged = viewModel.findNode(id: dragID) else { return true }
        return viewModel.moveCheck(of: dragged, to: destination) == .allowed
    }

    private func handleDrop(_ providers: [NSItemProvider]) -> Bool {
        let isFileDrop = providers.contains { $0.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) }
        // Dropping here says what's wanted, so folders link without asking. Loose files go to the Inbox as usual.
        if node.isLinkedGroup, isFileDrop {
            return LibraryImporter.handleDrop(
                providers,
                onImported: { layout.revealItemID = $0.first?.id },
                link: { try await viewModel.addLinkedFolder(url: $0) }
            )
        }
        guard let location = viewModel.dropDestination(for: node) else { return false }
        if isFileDrop {
            if node.isDirectory { viewModel.expand(node.id) }
            return LibraryImporter.handleDrop(providers, into: location) { layout.revealItemID = $0.first?.id }
        }
        // Our own drag carries the node id as text; ignore any other text.
        guard let dragID = viewModel.draggedNodeID,
              let provider = providers.first(where: { $0.hasItemConformingToTypeIdentifier(UTType.plainText.identifier) })
        else { return false }
        let target = node
        _ = provider.loadObject(ofClass: NSString.self) { text, _ in
            let dropped = text as? String
            Task { @MainActor in
                guard dropped == dragID else { return }
                if viewModel.moveDraggedNode(onto: target, layout: layout), target.isDirectory { viewModel.expand(target.id) }
            }
        }
        return true
    }

    private var isSelected: Bool {
        viewModel.selectedNodeID == node.id
    }

    private var isExpanded: Bool {
        viewModel.isExpanded(node.id)
    }

    var body: some View {
        HStack(spacing: 4) {
            // Indentation
            if node.depth > 0 {
                Color.clear
                    .frame(width: CGFloat(node.depth) * 14, height: 1)
            }

            // Disclosure Chevron (Folders & Root only)
            if node.isDirectory {
                Button {
                    withAnimation(BindStyle.Motion.fast) {
                        viewModel.toggleExpand(node.id)
                    }
                } label: {
                    Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                        .font(.system(size: 9, weight: .bold))
                        .foregroundStyle(isSelected ? .primary : .secondary)
                        .frame(width: 16, height: 16)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            } else {
                // Invisible spacer matching chevron width so document icons align
                Color.clear
                    .frame(width: 16, height: 1)
            }

            // Node Icon
            Image(systemName: node.iconName)
                .font(.system(size: 12, weight: node.isRoot ? .semibold : .regular))
                .foregroundStyle(node.iconColor)
                .frame(width: 16, height: 16)

            // Node Title
            Text(node.name)
                .font(node.isRoot ? BindStyle.Font.sectionHeader : (isSelected ? BindStyle.Font.rowSelected : BindStyle.Font.row))
                .foregroundStyle(.primary)
                .lineLimit(1)
                .truncationMode(.tail)

            Spacer(minLength: 4)
            if node.documentKind == .pdf { RecognizedBadge(sourceID: node.storageItem?.sourceID) }
        }
        .padding(.vertical, 3)
        .padding(.horizontal, 6)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: BindStyle.Radius.control)
                .fill(isSelected || showsDropTarget ? BindStyle.Color.rowSelected : (isHovered ? BindStyle.Color.hover : Color.clear))
        )
        .contentShape(Rectangle())
        .onHover { isHovered = $0 }
        .modifier(SidebarDragSource(node: node, viewModel: viewModel))
        .onDrop(of: [.fileURL, .plainText], isTargeted: $isDropTargeted) { providers in
            handleDrop(providers)
        }
        // Spring-loaded folders: hovering a collapsed folder with a drag opens it (cancelled when the drag leaves).
        .task(id: showsDropTarget) {
            guard showsDropTarget, node.isDirectory, !isExpanded else { return }
            try? await Task.sleep(for: .milliseconds(700))
            guard !Task.isCancelled else { return }
            withAnimation(BindStyle.Motion.fast) { viewModel.expand(node.id) }
        }
        .onTapGesture {
            handleTap()
        }
        .simultaneousGesture(
            TapGesture(count: 2).onEnded {
                if node.isDirectory, !node.isLinkedGroup {
                    withAnimation(BindStyle.Motion.fast) {
                        viewModel.toggleExpand(node.id)
                    }
                } else if viewModel.looksOnClick(node, layout: layout) {
                    viewModel.activateNode(node.id, layout: layout)
                }
            }
        )
        .contextMenu {
            rowContextMenu
        }
        .help(node.name)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(node.name)
        .accessibilityValue(node.isDirectory ? (isExpanded ? "Expanded folder" : "Collapsed folder") : "Document")
    }

    private func handleTap() {
        if node.isLinkedGroup {
            // A header with no page of its own: selecting it would leave the main column showing something else.
            withAnimation(BindStyle.Motion.fast) { viewModel.toggleExpand(node.id) }
        } else if node.isDirectory {
            // Folder selection: sets Project View folder in main column without opening tabs
            viewModel.selectNode(node.id, layout: layout)
        } else if viewModel.looksOnClick(node, layout: layout) {
            viewModel.click(node, layout: layout)
        } else {
            // Document selection: opens editor tab via layout.openTab(...)
            viewModel.activateNode(node.id, layout: layout)
        }
    }

    // MARK: - Context Menu

    @ViewBuilder
    private var rowContextMenu: some View {
        if node.isGallery {
            // A view, not a folder: nothing to make, rename, move or trash.
            EmptyView()
        } else if node.isLinkedGroup {
            Button {
                viewModel.promptAddLinkedFolder()
            } label: {
                Label("Add Linked Folder...", systemImage: "folder.badge.gearshape")
            }
        } else if node.isRoot {
            Button {
                viewModel.newNote(in: .rootLibrary, layout: layout)
            } label: {
                Label("New Note", systemImage: "doc.badge.plus")
            }

            Button {
                Task {
                    try? await viewModel.createFolder(name: "New Folder", in: .rootLibrary)
                }
            } label: {
                Label("New Folder", systemImage: "folder.badge.plus")
            }
        } else if node.isDirectory {
            Button {
                viewModel.newNote(in: node.storageLocation ?? .rootLibrary, layout: layout)
            } label: {
                Label("New Note", systemImage: "doc.badge.plus")
            }

            Button {
                Task {
                    let target = node.storageLocation ?? .rootLibrary
                    try? await viewModel.createFolder(name: "New Folder", in: target)
                }
            } label: {
                Label("New Folder", systemImage: "folder.badge.plus")
            }

            Divider()

            // Linked roots mirror the folder on disk (never renamed here); the Inbox is fixed.
            if !node.isInbox, !node.isLinkedRoot {
                Button {
                    viewModel.nodePendingRename = node
                    viewModel.renameText = node.name
                } label: {
                    Label("Rename...", systemImage: "pencil")
                }
            }

            if node.isInbox {
                // No destructive actions on the Inbox.
            } else if case .linkedFolder = node.kind {
                Button(role: .destructive) {
                    Task {
                        try? await viewModel.moveToTrash(node: node)
                    }
                } label: {
                    Label("Remove Linked Folder", systemImage: "xmark.circle")
                }
            } else {
                Button(role: .destructive) {
                    Task {
                        try? await viewModel.moveToTrash(node: node)
                    }
                } label: {
                    Label("Move to Trash", systemImage: "trash")
                }
            }

            if let fileURL = node.fileURL {
                Divider()
                Button {
                    NSWorkspace.shared.activateFileViewerSelecting([fileURL])
                } label: {
                    Label("Reveal in Finder", systemImage: "arrow.up.right")
                }
            }
        } else if viewModel.mode == .trash {
            if let docUUID = UUID(uuidString: node.id.replacingOccurrences(of: "trash-", with: "")) {
                Button {
                    Task {
                        try? await viewModel.restoreFromTrash(documentID: docUUID)
                    }
                } label: {
                    Label("Restore", systemImage: "arrow.uturn.backward")
                }

                Button(role: .destructive) {
                    Task {
                        try? await viewModel.permanentlyDelete(documentID: docUUID)
                    }
                } label: {
                    Label("Delete Permanently", systemImage: "trash.slash")
                }
            }
        } else {
            // Standard Document
            Button {
                viewModel.activateNode(node.id, layout: layout)
            } label: {
                Label("Open in New Tab", systemImage: "arrow.up.right.square")
            }
            if node.documentKind == .pdf { RecognizeTextMenuItem(sourceID: node.storageItem?.sourceID) }

            Divider()

            Button {
                viewModel.nodePendingRename = node
                viewModel.renameText = node.name
            } label: {
                Label("Rename...", systemImage: "pencil")
            }

            Button(role: .destructive) {
                Task {
                    try? await viewModel.moveToTrash(node: node)
                }
            } label: {
                Label("Move to Trash", systemImage: "trash")
            }

            if let fileURL = node.fileURL {
                Divider()
                Button {
                    NSWorkspace.shared.activateFileViewerSelecting([fileURL])
                } label: {
                    Label("Reveal in Finder", systemImage: "arrow.up.right")
                }
            }
        }
    }
}

/// Makes library rows draggable inside the sidebar (move). Linked-folder roots and the library root stay put.
private struct SidebarDragSource: ViewModifier {
    let node: SidebarTreeNode
    let viewModel: SidebarViewModel

    private var isDraggable: Bool {
        if node.isLinkedRoot || node.isInbox || node.isGallery { return false }
        return viewModel.mode == .library && !node.isRoot
    }

    @ViewBuilder
    func body(content: Content) -> some View {
        if isDraggable {
            content.onDrag {
                viewModel.draggedNodeID = node.id
                return NSItemProvider(object: node.id as NSString)
            }
        } else {
            content
        }
    }
}
