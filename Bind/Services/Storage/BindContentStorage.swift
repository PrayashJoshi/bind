import Foundation
import os

// MARK: - Storage Error

/// Storage-specific errors conforming to `LocalizedError`.
nonisolated public enum BindStorageError: LocalizedError, Sendable, Equatable {
    case storageUnavailable
    case fileNotFound(String)
    case invalidPath(String)
    case invalidOperation(String)
    case readFailed(String)
    case writeFailed(String)
    case deleteFailed(String)

    public var errorDescription: String? {
        switch self {
        case .storageUnavailable:
            return "Bind storage directory is unavailable."
        case .fileNotFound(let path):
            return "File not found at path: \(path)"
        case .invalidPath(let path):
            return "Invalid or unauthorized storage path: \(path)"
        case .invalidOperation(let reason):
            return "Invalid storage operation: \(reason)"
        case .readFailed(let reason):
            return "Failed to read file: \(reason)"
        case .writeFailed(let reason):
            return "Failed to write file: \(reason)"
        case .deleteFailed(let reason):
            return "Failed to delete file: \(reason)"
        }
    }
}

// MARK: - Save Result

/// Result of an atomic content write operation indicating modification status.
nonisolated public struct BindSaveResult: Sendable, Equatable {
    /// Relative path from the Bind storage root (e.g. `files/<UUID>.md`).
    public let relativePath: String
    /// True if content differed from disk content and an atomic disk write took place.
    public let wasModified: Bool
    /// Number of bytes written (0 if write was skipped due to identical content).
    public let byteCount: Int

    public init(relativePath: String, wasModified: Bool, byteCount: Int = 0) {
        self.relativePath = relativePath
        self.wasModified = wasModified
        self.byteCount = byteCount
    }
}

// MARK: - Bind Content Storage Actor

/// Dedicated actor isolating physical disk I/O for document payloads, media, and checkpoints.
///
/// Follows Apple macOS best practices for content isolation and security:
/// - Discrete file storage off the main thread;
/// - Atomic comparison writes to prevent redundant disk wear and unnecessary file watcher churn;
/// - Path traversal validation against unauthorized access;
/// - Configurable base directory allowing hermetic unit testing.
public actor BindContentStorage {
    public static let shared = BindContentStorage()

    private let logger = Logger(subsystem: "com.bind.app", category: "BindContentStorage")
    private let customBaseDirectory: URL?

    public init(baseDirectory: URL? = nil) {
        self.customBaseDirectory = baseDirectory
    }

    // MARK: - Directory Resolution (Nonisolated for Zero-Hop Access)

    nonisolated public var baseDirectory: URL {
        customBaseDirectory ?? BindStoragePaths.baseDirectory
    }

    nonisolated public var filesDirectory: URL {
        baseDirectory.appendingPathComponent("files", isDirectory: true)
    }

    nonisolated public var mediaDirectory: URL {
        baseDirectory.appendingPathComponent("media", isDirectory: true)
    }

    nonisolated public var checkpointsDirectory: URL {
        baseDirectory.appendingPathComponent("checkpoints", isDirectory: true)
    }

    private func ensureDirectoryExists(at directoryURL: URL) throws {
        let fm = FileManager.default
        if !fm.fileExists(atPath: directoryURL.path) {
            try fm.createDirectory(at: directoryURL, withIntermediateDirectories: true)
        }
    }

    // MARK: - URL Resolution & Security Boundary

    nonisolated public func documentURL(id: UUID, ext: String) -> URL {
        filesDirectory.appendingPathComponent("\(id.uuidString).\(ext)")
    }

    nonisolated public func checkpointURL(id: UUID) -> URL {
        checkpointsDirectory.appendingPathComponent("\(id.uuidString).checkpoint")
    }

    nonisolated public func mediaURL(id: UUID, fileExtension ext: String) -> URL {
        mediaDirectory.appendingPathComponent("\(id.uuidString).\(ext)")
    }

    /// Resolves and validates a relative path ensuring it cannot escape `baseDirectory`.
    nonisolated public func resolveURL(for relativePath: String) throws -> URL {
        guard !relativePath.isEmpty, !relativePath.hasPrefix("/") else {
            throw BindStorageError.invalidPath(relativePath)
        }

        let targetURL = baseDirectory.appendingPathComponent(relativePath).standardizedFileURL
        let rootPath = baseDirectory.standardizedFileURL.path
        let normalizedRoot = rootPath.hasSuffix("/") ? rootPath : rootPath + "/"

        guard targetURL.path.hasPrefix(normalizedRoot) else {
            throw BindStorageError.invalidPath(relativePath)
        }
        return targetURL
    }

    // MARK: - Generic Path Operations

    /// Saves content to an arbitrary relative path under `baseDirectory` with atomic comparison writing.
    @discardableResult
    public func saveContent(
        content: Data,
        relativePath: String,
        updatedAt: Date? = nil
    ) throws -> BindSaveResult {
        let fileURL = try resolveURL(for: relativePath)
        return try writeComparingContent(
            content: content,
            to: fileURL,
            relativePath: relativePath,
            updatedAt: updatedAt
        )
    }

    /// Loads raw data from a relative path under `baseDirectory`.
    public func loadContent(relativePath: String) throws -> Data {
        let fileURL = try resolveURL(for: relativePath)
        guard FileManager.default.fileExists(atPath: fileURL.path) else {
            throw BindStorageError.fileNotFound(relativePath)
        }

        do {
            return try Data(contentsOf: fileURL)
        } catch {
            logger.error("Failed to read file at \(relativePath): \(error.localizedDescription)")
            throw BindStorageError.readFailed(error.localizedDescription)
        }
    }

    /// Deletes a file at a relative path under `baseDirectory`. Idempotent if not present.
    public func deleteContent(relativePath: String) throws {
        let fileURL = try resolveURL(for: relativePath)
        guard FileManager.default.fileExists(atPath: fileURL.path) else { return }

        do {
            try FileManager.default.removeItem(at: fileURL)
        } catch {
            logger.error("Failed to delete file at \(relativePath): \(error.localizedDescription)")
            throw BindStorageError.deleteFailed(error.localizedDescription)
        }
    }

    /// Checks if a file exists at a relative path under `baseDirectory`.
    public func contentExists(relativePath: String) -> Bool {
        guard let fileURL = try? resolveURL(for: relativePath) else { return false }
        return FileManager.default.fileExists(atPath: fileURL.path)
    }

    // MARK: - Document Operations

    /// Saves document content data atomically.
    ///
    /// If an existing file contains byte-identical content, the disk write is skipped and only
    /// the modification date is touched if provided.
    ///
    /// - Parameters:
    ///   - content: Binary content payload of the document.
    ///   - id: Unique document identifier.
    ///   - updatedAt: Optional explicit timestamp to stamp on the file.
    /// - Returns: `BindSaveResult` detailing the relative path and whether bytes were written.
    @discardableResult
    public func saveDocument(
        content: Data,
        id: UUID,
        ext: String,
        updatedAt: Date? = nil
    ) throws -> BindSaveResult {
        let relativePath = "files/\(id.uuidString).\(ext)"
        return try saveContent(
            content: content,
            relativePath: relativePath,
            updatedAt: updatedAt
        )
    }

    /// Reads, changes and writes in one turn of this actor, so another save lands wholly before or after. A nil change writes nothing.
    public func rewriteDocument<Result: Sendable>(id: UUID, ext: String, change: @Sendable (Data) -> (data: Data, result: Result)?) throws -> Result? {
        guard let changed = change(try loadDocument(id: id, ext: ext)) else { return nil }
        try saveDocument(content: changed.data, id: id, ext: ext)
        return changed.result
    }

    /// Convenience helper returning the relative path directly.
    public func saveDocumentPath(
        content: Data,
        id: UUID,
        ext: String
    ) throws -> String {
        try saveDocument(content: content, id: id, ext: ext, updatedAt: nil).relativePath
    }

    /// Loads document content from disk.
    ///
    /// - Parameter id: Unique document identifier.
    /// - Returns: Raw `Data` contents.
    public func loadDocument(id: UUID, ext: String) throws -> Data {
        try loadContent(relativePath: "files/\(id.uuidString).\(ext)")
    }

    /// Deletes a document file from disk if present. Idempotent if not found.
    public func deleteDocument(id: UUID, ext: String) throws {
        try deleteContent(relativePath: "files/\(id.uuidString).\(ext)")
    }

    /// Checks if a document file exists on disk.
    public func documentExists(id: UUID, ext: String) -> Bool {
        contentExists(relativePath: "files/\(id.uuidString).\(ext)")
    }

    // MARK: - Checkpoint Operations

    /// Saves a version snapshot payload atomically.
    @discardableResult
    public func saveCheckpoint(
        content: Data,
        id: UUID,
        updatedAt: Date? = nil
    ) throws -> BindSaveResult {
        let relativePath = "checkpoints/\(id.uuidString).checkpoint"
        return try saveContent(
            content: content,
            relativePath: relativePath,
            updatedAt: updatedAt
        )
    }

    /// Loads a checkpoint payload from disk.
    public func loadCheckpoint(id: UUID) throws -> Data {
        try loadContent(relativePath: "checkpoints/\(id.uuidString).checkpoint")
    }

    /// Deletes a checkpoint payload from disk. Idempotent if not found.
    public func deleteCheckpoint(id: UUID) throws {
        try deleteContent(relativePath: "checkpoints/\(id.uuidString).checkpoint")
    }

    /// Checks if a checkpoint file exists on disk.
    public func checkpointExists(id: UUID) -> Bool {
        contentExists(relativePath: "checkpoints/\(id.uuidString).checkpoint")
    }

    // MARK: - Media Asset Operations

    /// Saves detached media asset bytes (images, attachments).
    @discardableResult
    public func saveMediaItem(
        data: Data,
        id: UUID,
        fileExtension ext: String,
        updatedAt: Date? = nil
    ) throws -> String {
        let relativePath = "media/\(id.uuidString).\(ext)"
        let result = try saveContent(
            content: data,
            relativePath: relativePath,
            updatedAt: updatedAt
        )
        return result.relativePath
    }

    /// Loads detached media asset bytes.
    public func loadMediaItem(id: UUID, fileExtension ext: String) throws -> Data {
        try loadContent(relativePath: "media/\(id.uuidString).\(ext)")
    }

    /// Deletes detached media asset. Idempotent if not found.
    public func deleteMediaItem(id: UUID, fileExtension ext: String) throws {
        try deleteContent(relativePath: "media/\(id.uuidString).\(ext)")
    }

    /// Checks if a media asset exists on disk.
    public func mediaItemExists(id: UUID, fileExtension ext: String) -> Bool {
        contentExists(relativePath: "media/\(id.uuidString).\(ext)")
    }

    // MARK: - Storage Statistics

    /// Computes total storage size in bytes across regular files under managed folders.
    public func totalStorageSize() throws -> Int64 {
        let fm = FileManager.default
        let directories = [filesDirectory, mediaDirectory, checkpointsDirectory]
        var totalBytes: Int64 = 0

        for dir in directories {
            guard fm.fileExists(atPath: dir.path) else { continue }
            guard let enumerator = fm.enumerator(
                at: dir,
                includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey],
                options: [.skipsHiddenFiles]
            ) else { continue }

            for case let fileURL as URL in enumerator {
                if let vals = try? fileURL.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey]),
                   vals.isRegularFile == true,
                   let size = vals.fileSize {
                    totalBytes += Int64(size)
                }
            }
        }

        return totalBytes
    }

    // MARK: - Internal Atomic Comparison Writer

    private func writeComparingContent(
        content: Data,
        to fileURL: URL,
        relativePath: String,
        updatedAt: Date?
    ) throws -> BindSaveResult {
        let fm = FileManager.default

        let parentDir = fileURL.deletingLastPathComponent()
        if !fm.fileExists(atPath: parentDir.path) {
            try fm.createDirectory(at: parentDir, withIntermediateDirectories: true)
        }

        var isDir: ObjCBool = false
        if fm.fileExists(atPath: fileURL.path, isDirectory: &isDir) {
            guard !isDir.boolValue else {
                throw BindStorageError.writeFailed("Target path is a directory: \(fileURL.path)")
            }
            do {
                let existing = try Data(contentsOf: fileURL)
                if existing == content {
                    if let date = updatedAt {
                        try? fm.setAttributes([.modificationDate: date], ofItemAtPath: fileURL.path)
                    }
                    return BindSaveResult(
                        relativePath: relativePath,
                        wasModified: false,
                        byteCount: 0
                    )
                }
            } catch {
                // If read fails, proceed with overwrite
            }
        }

        do {
            try content.write(to: fileURL, options: .atomic)
            if let date = updatedAt {
                try? fm.setAttributes([.modificationDate: date], ofItemAtPath: fileURL.path)
            }
            return BindSaveResult(
                relativePath: relativePath,
                wasModified: true,
                byteCount: content.count
            )
        } catch {
            logger.error("Atomic write failed to \(fileURL.path): \(error.localizedDescription)")
            throw BindStorageError.writeFailed(error.localizedDescription)
        }
    }
}
