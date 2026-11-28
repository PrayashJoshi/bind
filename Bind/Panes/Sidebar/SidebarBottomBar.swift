//
//  SidebarBottomBar.swift
//  Bind
//
//  Bottom utility bar hosting the `+` action menu (New Note / New Folder) and live text Filter field.
//

import SwiftUI

struct SidebarBottomBar: View {
    @Bindable var viewModel: SidebarViewModel
    @Bindable var layout: LayoutState

    var body: some View {
        HStack(spacing: 8) {
            // Action Menu (+) Button
            Menu {
                Button {
                    viewModel.newNote(layout: layout)
                } label: {
                    Label("New Note", systemImage: "doc.badge.plus")
                }

                Button {
                    Task {
                        try? await viewModel.createDocument(name: "Diagram", kind: .excalidraw, layout: layout)
                    }
                } label: {
                    Label("New Diagram", systemImage: "pencil.and.outline")
                }

                Button {
                    Task {
                        try? await viewModel.createDocument(name: "Document", kind: .plainText, layout: layout)
                    }
                } label: {
                    Label("New Text File", systemImage: "text.alignleft")
                }

                Button {
                    Task {
                        try? await viewModel.createDocument(name: "Page", kind: .html, layout: layout)
                    }
                } label: {
                    Label("New HTML File", systemImage: "globe")
                }

                Divider()

                Button {
                    Task {
                        try? await viewModel.createFolder(name: "New Folder")
                    }
                } label: {
                    Label("New Folder", systemImage: "folder.badge.plus")
                }

                Button {
                    viewModel.promptAddLinkedFolder()
                } label: {
                    Label("Add Linked Folder...", systemImage: "folder.badge.gearshape")
                }
            } label: {
                Image(systemName: "plus")
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: BindStyle.Size.toolbarButton, height: BindStyle.Size.toolbarButton)
                    .contentShape(Rectangle())
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .frame(width: BindStyle.Size.toolbarButton, height: BindStyle.Size.toolbarButton)
            .help("New item...")
            .accessibilityLabel("New item")

            // Live Text Filter Field
            FilterField(text: $viewModel.filterText, prompt: "Filter")
        }
        .padding(.horizontal, 8)
        .frame(height: BindStyle.Size.toolbar)
        .frame(maxWidth: .infinity)
        .background(BindStyle.Color.toolbar)
        .overlay(alignment: .top) {
            Rectangle()
                .fill(BindStyle.Color.hairline)
                .frame(height: BindStyle.Size.hairline)
        }
    }
}
