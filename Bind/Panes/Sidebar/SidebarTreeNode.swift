//
//  SidebarTreeNode.swift
//  Bind
//
//  Data models and node structures for the Bind Workspace sidebar outline tree.
//

import Foundation
import SwiftUI

// MARK: - Sidebar Mode

/// Top navigator modes matching the Xcode navigator paradigm.
public enum SidebarMode: String, CaseIterable, Identifiable, Sendable {
    case library = "Library"
    case recents = "Recents"
    case trash = "Trash"
    case info = "Info"
    /// The marks of the file in view, or of the library.
    case marks = "Marks"
    /// A PDF's own contents. Shown only for a book that has an outline.
    case outline = "Outline"

    /// The library's own views, left of the bar.
    static let navigation: [SidebarMode] = [.library, .recents, .trash]
    /// Views of the document in the main area, right of the bar, shown only while one is open. A document
    /// opens on the first. Outline comes and goes with the book, so it is last and Marks keeps its place.
    static let viewNative: [SidebarMode] = [.info, .marks, .outline]

    public var id: String { rawValue }

    public var icon: String {
        switch self {
        case .library: return "folder.fill"
        case .recents: return "clock"
        case .trash: return "trash"
        case .info: return "info.circle"
        case .marks: return "bookmark"
        case .outline: return "list.bullet.indent"
        }
    }

    public var label: String {
        switch self {
        case .library: return "Library Explorer"
        case .recents: return "Recent Documents"
        case .trash: return "Trash"
        case .info: return "Info"
        case .marks: return "Marks"
        case .outline: return "Outline"
        }
    }
}

// MARK: - Sidebar Node Kind

/// Discriminator describing the backing entity of a tree node.
public enum SidebarNodeKind: Sendable, Hashable {
        case rootWorkspace
    /// The Linked Folders section header. It groups linked roots and is not a storage location.
        case linkedGroup
        case managedFolder(BindFolderRecord)
        case linkedFolder(BindLinkedFolderRecord)
        case linkedSubdirectory(rootFolder: BindLinkedFolderRecord, relativePath: String)
        case document(BindStorageItem)
    /// The Gallery row under Inbox: a view of every image, not a folder.
        case gallery
}

// MARK: - Sidebar Tree Node

/// Immutable node snapshot displayed in the sidebar outline tree.
public struct SidebarTreeNode: Identifiable, Sendable, Hashable {
    static let linkedGroupID = "linked-folders"
    static let galleryID = "gallery"

    public let id: String
    public let name: String
    public let kind: SidebarNodeKind
    public let documentKind: DocumentKind
    public let isDirectory: Bool
    public let depth: Int
    public let parentID: String?
    public let fileURL: URL?
    public let updatedAt: Date
    public let storageLocation: ActiveStorageLocation?
    public let storageItem: BindStorageItem?

    public init(
        id: String,
        name: String,
        kind: SidebarNodeKind,
        documentKind: DocumentKind = .plainText,
        isDirectory: Bool,
        depth: Int = 0,
        parentID: String? = nil,
        fileURL: URL? = nil,
        updatedAt: Date = Date(),
        storageLocation: ActiveStorageLocation? = nil,
        storageItem: BindStorageItem? = nil
    ) {
        self.id = id
        self.name = name
        self.kind = kind
        self.documentKind = documentKind
        self.isDirectory = isDirectory
        self.depth = depth
        self.parentID = parentID
        self.fileURL = fileURL
        self.updatedAt = updatedAt
        self.storageLocation = storageLocation
        self.storageItem = storageItem
    }

    /// A fixed top-level section (Bind Library, Linked Folders): never renamed, moved, or trashed.
    public var isRoot: Bool {
        switch kind {
        case .rootWorkspace, .linkedGroup: return true
        default: return false
        }
    }

    public var isLinkedGroup: Bool {
        if case .linkedGroup = kind { return true }
            return false
    }

    public var isFolder: Bool {
        isDirectory
    }

    public var isLinked: Bool {
        switch kind {
        case .linkedFolder, .linkedSubdirectory:
            return true
        case .document(let item):
            return item.isLinked
        case .rootWorkspace, .linkedGroup, .managedFolder, .gallery:
            return false
        }
    }

    public var isLinkedRoot: Bool {
        if case .linkedFolder = kind { return true }
            return false
    }

    /// The reserved Inbox folder: cannot be renamed, moved, or deleted.
    public var isInbox: Bool {
        if case .managedFolder(let record) = kind { return record.id == BindFolderRecord.inboxID }
            return false
    }

    /// The Gallery row: shows every image on the Library page. It has no children and can't be renamed, moved or trashed.
    public var isGallery: Bool {
        if case .gallery = kind { return true }
            return false
    }

    /// Primary SF Symbol icon to display for this node in the sidebar tree.
    public var iconName: String {
        if isGallery { return "photo.on.rectangle" }
        if isLinkedGroup { return "link" }
        if isRoot {
            return "building.columns.fill"
        }
        if isInbox { return "tray.fill" }
        if isDirectory {
            if isLinked {
            return "folder.badge.gearshape"
            }
            return "folder.fill"
        }
            return documentKind.sidebarIcon
    }

    /// Color tint for the node icon.
    public var iconColor: SwiftUI.Color {
        if isRoot {
            return .accentColor
        }
        if isDirectory {
            return .accentColor
        }
            return documentKind.iconTint
    }
}

extension DocumentKind {
    /// The kind's colour wherever a file is listed by name.
    var iconTint: SwiftUI.Color {
        switch self {
        case .markdown:
            return .secondary
        case .pdf:
            return .red.opacity(0.85)
        case .excalidraw:
            return .purple.opacity(0.85)
        case .html:
            return .orange.opacity(0.85)
        case .plainText, .untitled, .code, .web, .other:
            return .secondary
        case .image:
            return .teal.opacity(0.85)
        case .artifact:
            return .cyan.opacity(0.85)
        case .home, .library:
            return .accentColor
        case .settings:
            return .secondary
    }
    }
}
