import Foundation

// MARK: - Bind Document Record

/// Immutable, thread-safe value snapshot representing a Bind document's metadata.
///
/// Designed to safely cross Swift concurrency boundaries (actors, background tasks, AI tools)
/// without retaining managed object graph references.
nonisolated public struct BindDocumentRecord: Identifiable, Sendable, Hashable, Codable {
    public var id: UUID
    public var name: String
    public var documentKind: DocumentKind
    public var createdAt: Date
    public var updatedAt: Date
    public var visitedAt: Date
    public var rank: Int64
    public var inTrash: Bool
    public var filePath: String?
    public var folderID: UUID?
    /// Payload file extension (`files/<UUID>.<ext>`); nil falls back to the kind's default.
    public var fileExtension: String?

    public var payloadExtension: String { fileExtension ?? documentKind.managedPayloadExtension }

    public init(
        id: UUID = UUID(),
        name: String,
        documentKind: DocumentKind = .markdown,
        createdAt: Date = Date(),
        updatedAt: Date = Date(),
        visitedAt: Date = Date(),
        rank: Int64 = 0,
        inTrash: Bool = false,
        filePath: String? = nil,
        folderID: UUID? = nil,
        fileExtension: String? = nil
    ) {
        self.fileExtension = fileExtension
        self.id = id
        self.name = name
        self.documentKind = documentKind
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.visitedAt = visitedAt
        self.rank = rank
        self.inTrash = inTrash
        self.filePath = filePath
        self.folderID = folderID
    }
}

// MARK: - Bind Folder Record

/// Immutable, thread-safe value snapshot representing an internal Bind folder.
nonisolated public struct BindFolderRecord: Identifiable, Sendable, Hashable, Codable {
    /// The reserved Inbox folder (created by the `v3_inbox` migration).
    public static let inboxID = UUID(uuidString: "00000000-0000-4000-8000-000000000001")!

    public var id: UUID
    public var name: String
    public var parentFolderID: UUID?
    public var rank: Int64
    public var isDefault: Bool
    public var createdAt: Date
    public var updatedAt: Date

    public init(
        id: UUID = UUID(),
        name: String,
        parentFolderID: UUID? = nil,
        rank: Int64 = 0,
        isDefault: Bool = false,
        createdAt: Date = Date(),
        updatedAt: Date = Date()
    ) {
        self.id = id
        self.name = name
        self.parentFolderID = parentFolderID
        self.rank = rank
        self.isDefault = isDefault
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }
}

// MARK: - Bind Linked Folder Record

/// Immutable, thread-safe value snapshot representing an external linked folder.
nonisolated public struct BindLinkedFolderRecord: Identifiable, Sendable, Hashable, Codable {
    public var id: UUID
    public var name: String
    public var url: URL?
    public var bookmarkData: Data
    public var rank: Int64
    public var createdAt: Date
    public var updatedAt: Date

    public init(
        id: UUID = UUID(),
        name: String,
        url: URL? = nil,
        bookmarkData: Data = Data(),
        rank: Int64 = 0,
        createdAt: Date = Date(),
        updatedAt: Date = Date()
    ) {
        self.id = id
        self.name = name
        self.url = url
        self.bookmarkData = bookmarkData
        self.rank = rank
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }
}

// MARK: - Bind Checkpoint Record

/// Immutable, thread-safe value snapshot representing a document version checkpoint anchor.
nonisolated public struct BindCheckpointRecord: Identifiable, Sendable, Hashable, Codable {
    public var id: UUID
    public var documentID: UUID
    public var source: String
    public var createdAt: Date
    public var descriptionText: String?

    public init(
        id: UUID = UUID(),
        documentID: UUID,
        source: String = "user",
        createdAt: Date = Date(),
        descriptionText: String? = nil
    ) {
        self.id = id
        self.documentID = documentID
        self.source = source
        self.createdAt = createdAt
        self.descriptionText = descriptionText
    }
}
