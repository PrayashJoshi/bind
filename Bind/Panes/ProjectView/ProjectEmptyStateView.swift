//
//  ProjectEmptyStateView.swift
//  Bind
//
//  Editorial empty state for project folder and library views.
//  Follows Bind's visual rules: restrained, quiet chrome, content-first.
//

import SwiftUI

public struct ProjectEmptyStateView: View {
    public let isTrash: Bool
    public var isGallery = false
    public let onCreateNote: (() -> Void)?
    public let onCreateFolder: (() -> Void)?

    public init(
        isTrash: Bool = false,
        isGallery: Bool = false,
        onCreateNote: (() -> Void)? = nil,
        onCreateFolder: (() -> Void)? = nil
    ) {
        self.isTrash = isTrash
        self.isGallery = isGallery
        self.onCreateNote = onCreateNote
        self.onCreateFolder = onCreateFolder
    }

    public var body: some View {
        VStack(spacing: 14) {
            Image(systemName: isTrash ? "trash" : (isGallery ? "photo.on.rectangle" : "folder"))
                .font(.system(size: 32, weight: .light))
                .foregroundStyle(.tertiary)

            VStack(spacing: 4) {
                Text(isTrash ? "Trash is Empty" : (isGallery ? "No images yet" : "No Documents Yet"))
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(.secondary)

                Text(isTrash ? "Deleted items will appear here." : (isGallery ? "Paste an image into a note, or drop one here." : "Create a note or folder to start organizing."))
                    .font(.system(size: 12))
                    .foregroundStyle(.tertiary)
            }

            if !isTrash && !isGallery && (onCreateNote != nil || onCreateFolder != nil) {
                HStack(spacing: 10) {
                    if let onCreateNote {
                        Button(action: onCreateNote) {
                            HStack(spacing: 5) {
                                Image(systemName: "plus")
                                Text("New Note")
                            }
                            .font(.system(size: 12, weight: .medium))
                            .padding(.horizontal, 10)
                            .padding(.vertical, 5)
                            .background(BindStyle.Color.hover, in: RoundedRectangle(cornerRadius: BindStyle.Radius.control))
                            .overlay(
                                RoundedRectangle(cornerRadius: BindStyle.Radius.control)
                                    .strokeBorder(BindStyle.Color.hairline, lineWidth: 1)
                            )
                        }
                        .buttonStyle(.plain)
                    }

                    if let onCreateFolder {
                        Button(action: onCreateFolder) {
                            HStack(spacing: 5) {
                                Image(systemName: "folder.badge.plus")
                                Text("New Folder")
                            }
                            .font(.system(size: 12, weight: .medium))
                            .padding(.horizontal, 10)
                            .padding(.vertical, 5)
                            .background(BindStyle.Color.hover, in: RoundedRectangle(cornerRadius: BindStyle.Radius.control))
                            .overlay(
                                RoundedRectangle(cornerRadius: BindStyle.Radius.control)
                                    .strokeBorder(BindStyle.Color.hairline, lineWidth: 1)
                            )
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.top, 4)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(40)
    }
}
