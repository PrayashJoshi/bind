import Foundation

/// Immutable snapshot of one library source: a managed document, a file or directory inside a
/// linked folder, or (later) a web page. The `id` is permanent; every other locator can change.
nonisolated public struct SourceRecord: Identifiable, Sendable, Hashable, Codable {
    public enum Storage: String, Sendable, Hashable, Codable {
        case managed, linked, web
    }

    public enum State: String, Sendable, Hashable, Codable {
        case present, missing, trashed
    }

    /// Who wrote it. `agent` starts locked, and unlocking makes it `adopted` for good. `imported` and `web` are reserved.
    public enum Origin: String, Sendable, Hashable, Codable {
        case user, agent, adopted, imported, web
    }

    public var id: UUID
    public var storage: Storage
    public var kind: DocumentKind
    public var isDirectory: Bool
    public var name: String
    public var ext: String?
    public var folderID: UUID?
    public var linkedFolderID: UUID?
    /// Linked only: '/'-separated, NFC-normalized, no leading slash.
    public var relPath: String?
    /// Linked only: '' for children of the linked root.
    public var parentRelPath: String?
    public var url: String?
    public var fileID: Int64?
    public var documentID: Int64?
    public var size: Int64?
    public var mtime: Date?
    public var quickHash: String?
    public var state: State
    public var rank: Int64
    public var createdAt: Date
    public var updatedAt: Date
    public var lastOpenedAt: Date?
    public var origin: Origin
    /// A locked document can't be changed through its session.
    public var locked: Bool
    public var generatedChatID: String?
    public var adoptedAt: Date?

    public init(
        id: UUID = UUID(),
        storage: Storage,
        kind: DocumentKind,
        isDirectory: Bool = false,
        name: String,
        ext: String? = nil,
        folderID: UUID? = nil,
        linkedFolderID: UUID? = nil,
        relPath: String? = nil,
        parentRelPath: String? = nil,
        url: String? = nil,
        fileID: Int64? = nil,
        documentID: Int64? = nil,
        size: Int64? = nil,
        mtime: Date? = nil,
        quickHash: String? = nil,
        state: State = .present,
        rank: Int64 = 0,
        createdAt: Date = Date(),
        updatedAt: Date = Date(),
        lastOpenedAt: Date? = nil,
        origin: Origin = .user,
        locked: Bool = false,
        generatedChatID: String? = nil,
        adoptedAt: Date? = nil
    ) {
        self.id = id; self.storage = storage; self.kind = kind; self.isDirectory = isDirectory
        self.name = name; self.ext = ext; self.folderID = folderID; self.linkedFolderID = linkedFolderID
        self.relPath = relPath; self.parentRelPath = parentRelPath; self.url = url
        self.fileID = fileID; self.documentID = documentID; self.size = size; self.mtime = mtime
        self.quickHash = quickHash; self.state = state; self.rank = rank
        self.createdAt = createdAt; self.updatedAt = updatedAt; self.lastOpenedAt = lastOpenedAt
        self.origin = origin; self.locked = locked; self.generatedChatID = generatedChatID; self.adoptedAt = adoptedAt
    }
}
