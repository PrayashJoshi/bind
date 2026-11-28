import Foundation

// MARK: - Active Storage Location

/// Defines the active storage location being navigated or viewed in Bind.
///
/// Supports the dual-mode storage architecture:
/// 1. Sandboxed managed library (`.managedFolder` or `.rootLibrary`)
/// 2. External local folders linked via security-scoped bookmarks (`.linkedFolder`)
/// 3. Soft-deleted items (`.trash`)
nonisolated public enum ActiveStorageLocation: Identifiable, Sendable, Hashable {
    case rootLibrary
    case managedFolder(BindFolderRecord)
    case linkedFolder(folder: BindLinkedFolderRecord, subpath: String? = nil)
    case trash
    /// Every image, as a view across all folders. Like Trash it is not a folder: nothing is made in or dropped on it.
    case gallery

    public var id: String {
        switch self {
        case .rootLibrary:
            return "root-library"
        case .managedFolder(let record):
            return "managed-\(record.id.uuidString)"
        case .linkedFolder(let folder, let subpath):
            if let subpath, !subpath.isEmpty {
                return "linked-\(folder.id.uuidString)/\(subpath)"
            }
            return "linked-\(folder.id.uuidString)"
        case .trash:
            return "trash"
        case .gallery:
            return "gallery"
        }
    }

    public var displayName: String {
        switch self {
        case .rootLibrary:
            return "All Notes"
        case .managedFolder(let record):
            return record.name
        case .linkedFolder(let folder, let subpath):
            if let subpath, !subpath.isEmpty {
                return (subpath as NSString).lastPathComponent
            }
            return folder.name
        case .trash:
            return "Trash"
        case .gallery:
            return "Gallery"
        }
    }

    /// False for a place that is a view, not a folder (Trash, Gallery): nothing is made in it, dropped on it or
    /// pasted into it.
    public var holdsFiles: Bool {
        switch self {
        case .trash, .gallery: return false
        default: return true
        }
    }

    public var isLinked: Bool {
        if case .linkedFolder = self { return true }
        return false
    }

    public var isTrash: Bool {
        if case .trash = self { return true }
        return false
    }

    public var folderID: UUID? {
        switch self {
        case .managedFolder(let record):
            return record.id
        case .linkedFolder(let folder, _):
            return folder.id
        case .rootLibrary, .trash, .gallery:
            return nil
        }
    }

    public var linkedSubpath: String? {
        if case .linkedFolder(_, let subpath) = self {
            return subpath
        }
        return nil
    }
}

// MARK: - Bind Storage Item

/// Unified item representation (document or subdirectory) across managed and linked storage.
///
/// Ensures sidebar trees, project folder cards, and search results interact with documents
/// and folders without leaking storage-engine-specific details.
nonisolated public struct BindStorageItem: Identifiable, Sendable, Hashable {
    public enum LocationType: Sendable, Hashable {
        case managed(documentID: UUID, folderID: UUID?)
        case linked(rootFolderID: UUID, relativePath: String)
    }

    public let id: String
    public let name: String
    public let kind: DocumentKind
    public let locationType: LocationType
    public let isDirectory: Bool
    public let fileSize: Int64
    public let createdAt: Date
    public let updatedAt: Date
    public let fileURL: URL?
    /// Permanent identity of the underlying `source` (nil for managed folders). Never derived from a path.
    public let sourceID: UUID?

    public init(
        id: String,
        name: String,
        kind: DocumentKind,
        locationType: LocationType,
        isDirectory: Bool = false,
        fileSize: Int64 = 0,
        createdAt: Date = Date(),
        updatedAt: Date = Date(),
        fileURL: URL? = nil,
        sourceID: UUID? = nil
    ) {
        self.sourceID = sourceID
        self.id = id
        self.name = name
        self.kind = kind
        self.locationType = locationType
        self.isDirectory = isDirectory
        self.fileSize = fileSize
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.fileURL = fileURL
    }

    public var isLinked: Bool {
        if case .linked = locationType { return true }
        return false
    }

    /// The `source` this file is. A managed document's id is its source id, even where a row was built without one.
    public var resolvedSourceID: UUID? {
        if let sourceID { return sourceID }
        if case .managed(let documentID, _) = locationType { return documentID }
        return nil
    }

    /// Path locator inside the linked root (empty for non-linked items). Identity is `sourceID`, never this.
    public var linkedRelativePath: String {
        if case .linked(_, let rel) = locationType { return rel }
        return ""
    }
}
