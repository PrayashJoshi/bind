//
//  ProjectSubfolderStripView.swift
//  Bind
//
//  Horizontal scrolling strip of child folders presented as compact pill cards.
//  Follows Bind's visual rules: quiet chrome, content-first, accessible.
//

import SwiftUI

public struct ProjectSubfolderStripView: View {
    public let folders: [BindStorageItem]
    public let itemCounts: [String: Int]
    public let onSelectFolder: (BindStorageItem) -> Void

    public init(
        folders: [BindStorageItem],
        itemCounts: [String: Int] = [:],
        onSelectFolder: @escaping (BindStorageItem) -> Void
    ) {
        self.folders = folders
        self.itemCounts = itemCounts
        self.onSelectFolder = onSelectFolder
    }

    public var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(folders) { folder in
                    SubfolderPillCard(
                        folder: folder,
                        count: itemCounts[folder.id] ?? 0,
                        action: { onSelectFolder(folder) }
                    )
                }
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 6)
        }
    }
}

private struct SubfolderPillCard: View {
    let folder: BindStorageItem
    let count: Int
    let action: () -> Void

    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                Image(systemName: "folder.fill")
                    .font(.system(size: 11))
                    .foregroundStyle(.blue.opacity(0.85))

                Text(folder.name)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.primary)
                    .lineLimit(1)

                Text("\(count)")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 1.5)
                    .background(BindStyle.Color.hairline, in: Capsule())
            }
            .padding(.leading, 8)
            .padding(.trailing, 6)
            .padding(.vertical, 5)
            .background(isHovered ? BindStyle.Color.hover : BindStyle.Color.pane, in: Capsule())
            .overlay(
                Capsule()
                    .strokeBorder(isHovered ? BindStyle.Color.hairlineActive : BindStyle.Color.hairline, lineWidth: 1)
            )
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .help("Open '\(folder.name)' (\(count) items)")
        .accessibilityLabel("\(folder.name), \(count) items")
    }
}
