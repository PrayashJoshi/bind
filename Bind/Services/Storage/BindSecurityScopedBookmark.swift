import Foundation
import os

// MARK: - Bookmark Errors

/// Errors encountered during security-scoped bookmark creation, resolution, or access.
nonisolated public enum BindBookmarkError: LocalizedError, Sendable, Equatable {
    case failedToCreateBookmark(URL, String)
    case failedToResolveBookmark(String)
    case accessDenied(URL)
    case targetNotFound(URL)

    public var errorDescription: String? {
        switch self {
        case .failedToCreateBookmark(let url, let reason):
            return "Failed to create security-scoped bookmark for \(url.path): \(reason)"
        case .failedToResolveBookmark(let reason):
            return "Failed to resolve security-scoped bookmark: \(reason)"
        case .accessDenied(let url):
            return "Permission denied accessing security-scoped resource at \(url.path)"
        case .targetNotFound(let url):
            return "The target folder at \(url.path) could not be found. It may have been moved or deleted."
        }
    }
}

// MARK: - Resolved Bookmark Snapshot

/// Result of resolving a persisted security-scoped bookmark.
nonisolated public struct BindResolvedBookmark: Sendable, Hashable {
    /// The resolved, standardized file URL.
    public let url: URL
    /// Whether the bookmark data is stale and should be renewed with fresh data.
    public let isStale: Bool

    public init(url: URL, isStale: Bool) {
        self.url = url
        self.isStale = isStale
    }
}

// MARK: - Security-Scoped Bookmark Helper

/// Namespace for managing security-scoped bookmarks and resource grants on macOS.
///
/// Follows Apple macOS sandbox guidelines:
/// - Persists bookmarks with `.withSecurityScope` across application launches;
/// - Safely pairs `startAccessingSecurityScopedResource()` with `stopAccessingSecurityScopedResource()`;
/// - Handles bookmark staleness when external directories are moved or renamed;
/// - Supports relative path rebasing when folders are moved within Finder.
nonisolated public enum BindSecurityScopedBookmark {
    private static let logger = Logger(subsystem: "com.bind.app", category: "BindSecurityScopedBookmark")

    // MARK: - Bookmark Creation

    /// Creates persistent bookmark data for the given URL.
    ///
    /// - Parameters:
    ///   - url: The target directory or file URL.
    ///   - isReadOnly: If true, requests read-only scope; otherwise read-write scope is granted.
    /// - Returns: The serialized bookmark data.
    public static func createBookmark(for url: URL, isReadOnly: Bool = false) throws -> Data {
        let standardized = url.standardizedFileURL
        do {
            #if os(macOS)
            let options: URL.BookmarkCreationOptions = isReadOnly
                ? [.withSecurityScope, .securityScopeAllowOnlyReadAccess]
                : [.withSecurityScope]
            #else
            let options: URL.BookmarkCreationOptions = []
            #endif

            return try standardized.bookmarkData(
                options: options,
                includingResourceValuesForKeys: [.nameKey, .isDirectoryKey],
                relativeTo: nil
            )
        } catch {
            // In unit tests or non-sandboxed builds, .withSecurityScope may not be supported by the kernel.
            // Fall back to standard bookmark data.
            do {
                return try standardized.bookmarkData(
                    options: [],
                    includingResourceValuesForKeys: [.nameKey, .isDirectoryKey],
                    relativeTo: nil
                )
            } catch let fallbackError {
                logger.error("Failed to create bookmark for \(url.path, privacy: .public): \(fallbackError.localizedDescription, privacy: .public)")
                throw BindBookmarkError.failedToCreateBookmark(url, fallbackError.localizedDescription)
            }
        }
    }

    // MARK: - Bookmark Resolution

    /// Resolves saved bookmark data back to an accessible file URL.
    ///
    /// - Parameter bookmarkData: The raw bookmark bytes previously saved.
    /// - Returns: A `BindResolvedBookmark` containing the standardized URL and staleness indicator.
    public static func resolveBookmark(from bookmarkData: Data) throws -> BindResolvedBookmark {
        guard !bookmarkData.isEmpty else {
            throw BindBookmarkError.failedToResolveBookmark("Bookmark data is empty.")
        }

        var isStale = false
        var resolved: URL?

        #if os(macOS)
        resolved = try? URL(
            resolvingBookmarkData: bookmarkData,
            options: [.withSecurityScope],
            relativeTo: nil,
            bookmarkDataIsStale: &isStale
        )
        #endif

        if resolved == nil {
            // Fallback for non-scoped bookmarks or test sandboxes
            do {
                resolved = try URL(
                    resolvingBookmarkData: bookmarkData,
                    options: [],
                    relativeTo: nil,
                    bookmarkDataIsStale: &isStale
                )
            } catch {
                logger.error("Failed to resolve bookmark: \(error.localizedDescription, privacy: .public)")
                throw BindBookmarkError.failedToResolveBookmark(error.localizedDescription)
            }
        }

        guard let targetURL = resolved else {
            throw BindBookmarkError.failedToResolveBookmark("Resolved URL was nil.")
        }

        return BindResolvedBookmark(url: targetURL.standardizedFileURL, isStale: isStale)
    }

    /// Renews stale bookmark data by resolving the existing data and generating a fresh bookmark.
    ///
    /// - Parameter currentData: The existing bookmark data.
    /// - Returns: A tuple of the refreshed bookmark data and the resolved URL.
    public static func renewBookmark(from currentData: Data) throws -> (bookmarkData: Data, url: URL) {
        let resolved = try resolveBookmark(from: currentData)
        let freshData = try createBookmark(for: resolved.url)
        return (freshData, resolved.url)
    }

    // MARK: - Scoped Access Execution

    /// Executes a synchronous closure while holding security-scoped access to the given URL.
    ///
    /// Access is safely balanced with `stopAccessingSecurityScopedResource()` upon closure return or throw.
    public static func withSecurityScopedAccess<T>(
        to url: URL,
        _ action: (URL) throws -> T
    ) throws -> T {
        let isAccessing = url.startAccessingSecurityScopedResource()
        defer {
            if isAccessing {
                url.stopAccessingSecurityScopedResource()
            }
        }

        // When startAccessing returns false (e.g. non-security-scoped URL, expired grant, or non-sandboxed build),
        // discriminate reachability so missing targets report targetNotFound rather than misleading accessDenied.
        if !isAccessing {
            var reachabilityError: NSError?
            let isReachable = (url as NSURL).checkResourceIsReachableAndReturnError(&reachabilityError)
            if !isReachable, let error = reachabilityError {
                if error.domain == NSCocoaErrorDomain && error.code == NSFileNoSuchFileError {
                    // Check if parent directory exists and is reachable (e.g. creating a new file in existing folder)
                    let parent = url.deletingLastPathComponent()
                    var parentError: NSError?
                    if !(parent as NSURL).checkResourceIsReachableAndReturnError(&parentError) {
                        if parentError?.domain == NSCocoaErrorDomain && parentError?.code == NSFileNoSuchFileError {
                            throw BindBookmarkError.targetNotFound(url)
                        } else if parentError?.domain == NSCocoaErrorDomain && parentError?.code == NSFileReadNoPermissionError {
                            throw BindBookmarkError.accessDenied(url)
                        }
                    }
                } else if error.domain == NSCocoaErrorDomain && error.code == NSFileReadNoPermissionError {
                    throw BindBookmarkError.accessDenied(url)
                }
            }
        }

        return try action(url)
    }

    /// Executes an asynchronous closure while holding security-scoped access to the given URL.
    public static func withSecurityScopedAccess<T>(
        to url: URL,
        _ action: (URL) async throws -> T
    ) async throws -> T {
        let isAccessing = url.startAccessingSecurityScopedResource()
        defer {
            if isAccessing {
                url.stopAccessingSecurityScopedResource()
            }
        }

        if !isAccessing {
            var reachabilityError: NSError?
            let isReachable = (url as NSURL).checkResourceIsReachableAndReturnError(&reachabilityError)
            if !isReachable, let error = reachabilityError {
                if error.domain == NSCocoaErrorDomain && error.code == NSFileNoSuchFileError {
                    let parent = url.deletingLastPathComponent()
                    var parentError: NSError?
                    if !(parent as NSURL).checkResourceIsReachableAndReturnError(&parentError) {
                        if parentError?.domain == NSCocoaErrorDomain && parentError?.code == NSFileNoSuchFileError {
                            throw BindBookmarkError.targetNotFound(url)
                        } else if parentError?.domain == NSCocoaErrorDomain && parentError?.code == NSFileReadNoPermissionError {
                            throw BindBookmarkError.accessDenied(url)
                        }
                    }
                } else if error.domain == NSCocoaErrorDomain && error.code == NSFileReadNoPermissionError {
                    throw BindBookmarkError.accessDenied(url)
                }
            }
        }

        return try await action(url)
    }

    /// Resolves the provided bookmark data and executes a closure within its active security scope.
    public static func withSecurityScopedBookmark<T>(
        _ bookmarkData: Data,
        _ action: (_ url: URL, _ isStale: Bool) throws -> T
    ) throws -> T {
        let resolved = try resolveBookmark(from: bookmarkData)
        return try withSecurityScopedAccess(to: resolved.url) { scopedURL in
            try action(scopedURL, resolved.isStale)
        }
    }

    /// Resolves the provided bookmark data and executes an asynchronous closure within its active security scope.
    public static func withSecurityScopedBookmark<T>(
        _ bookmarkData: Data,
        _ action: (_ url: URL, _ isStale: Bool) async throws -> T
    ) async throws -> T {
        let resolved = try resolveBookmark(from: bookmarkData)
        return try await withSecurityScopedAccess(to: resolved.url) { scopedURL in
            try await action(scopedURL, resolved.isStale)
        }
    }

    // MARK: - Path Rebasing & Verification

    /// Re-bases a file URL previously rooted in `oldRootURL` into `newRootURL`.
    ///
    /// Essential when a user renames or relocates a linked folder in Finder:
    /// the security-scoped bookmark continues resolving to the new location,
    /// and this helper maps cached relative child paths to the new root.
    public static func rebase(url: URL, from oldRootURL: URL, to newRootURL: URL) -> URL? {
        let sourcePath = url.standardizedFileURL.path
        let oldRootPath = oldRootURL.standardizedFileURL.path
        let normalizedOldRoot = oldRootPath == "/" ? "/" : (oldRootPath.hasSuffix("/") ? oldRootPath : oldRootPath + "/")

        guard sourcePath == oldRootPath || (oldRootPath == "/" ? sourcePath.hasPrefix("/") : sourcePath.hasPrefix(normalizedOldRoot)) else {
            return nil
        }

        let relativePath: String
        if oldRootPath == "/" {
            relativePath = String(sourcePath.dropFirst(1))
        } else {
            relativePath = String(sourcePath.dropFirst(oldRootPath.count))
        }
        let cleanedRelative = relativePath.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard !cleanedRelative.isEmpty else { return newRootURL.standardizedFileURL }
        return newRootURL.standardizedFileURL.appendingPathComponent(cleanedRelative)
    }

    /// Verifies that the folder at `url` exists and is a directory.
    public static func verifyDirectoryExists(at url: URL) -> Result<Void, BindBookmarkError> {
        do {
            return try withSecurityScopedAccess(to: url) { scopedURL in
                var isDir: ObjCBool = false
                if FileManager.default.fileExists(atPath: scopedURL.path, isDirectory: &isDir), isDir.boolValue {
                    return .success(())
                }
                return .failure(.targetNotFound(scopedURL))
            }
        } catch let bookmarkErr as BindBookmarkError {
            return .failure(bookmarkErr)
        } catch {
            return .failure(.accessDenied(url))
        }
    }
}

// MARK: - URL Extensions

nonisolated extension URL {
    /// Returns true if the resource at this URL is a directory.
    public var isDirectory: Bool {
        (try? resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true
    }

    /// Rebases this URL from an old root directory to a new root directory.
    public func rebased(from oldRootURL: URL, to newRootURL: URL) -> URL? {
        BindSecurityScopedBookmark.rebase(url: self, from: oldRootURL, to: newRootURL)
    }

    /// Checks if this URL is equal to or contained within the specified directory.
    public func isContained(in directoryURL: URL) -> Bool {
        let currentPath = standardizedFileURL.path
        let dirPath = directoryURL.standardizedFileURL.path
        if dirPath == "/" {
            return currentPath.hasPrefix("/")
        }
        let normalizedDir = dirPath.hasSuffix("/") ? dirPath : dirPath + "/"
        return currentPath == dirPath || currentPath.hasPrefix(normalizedDir)
    }
}

// MARK: - BindLinkedFolderRecord Convenience Extensions

nonisolated extension BindLinkedFolderRecord {
    /// Resolves this linked folder's bookmark into an accessible URL.
    public func resolveURL() throws -> BindResolvedBookmark {
        try BindSecurityScopedBookmark.resolveBookmark(from: bookmarkData)
    }

    /// Executes a synchronous closure within the security scope of this linked folder.
    public func withSecurityScopedAccess<T>(_ action: (URL) throws -> T) throws -> T {
        try BindSecurityScopedBookmark.withSecurityScopedBookmark(bookmarkData) { url, _ in
            try action(url)
        }
    }

    /// Executes an asynchronous closure within the security scope of this linked folder.
    public func withSecurityScopedAccess<T>(_ action: (URL) async throws -> T) async throws -> T {
        try await BindSecurityScopedBookmark.withSecurityScopedBookmark(bookmarkData) { url, _ in
            try await action(url)
        }
    }
}
