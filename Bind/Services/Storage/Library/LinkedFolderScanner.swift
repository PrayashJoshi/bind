import CryptoKit
import Foundation

/// One file or directory found on disk under a linked folder root.
nonisolated struct ScannedEntry: Sendable {
    var relPath: String
    var parentRelPath: String
    /// File name as on disk (with extension).
    var fileName: String
    var isDirectory: Bool
    var size: Int64
    var mtime: Date?
    var created: Date?
    var fileID: Int64?
    var documentID: Int64?
    var url: URL

    var ext: String? {
        isDirectory ? nil : { let e = (fileName as NSString).pathExtension.lowercased(); return e.isEmpty ? nil : e }()
    }

    /// Display name: without extension for files (matches the UI), full name for directories.
    var displayName: String {
        isDirectory ? fileName : (fileName as NSString).deletingPathExtension
    }

    var kind: DocumentKind { isDirectory ? .plainText : DocumentKind.infer(from: url) }
}

nonisolated enum LinkedFolderScanner {
    static let resourceKeys: [URLResourceKey] = [
        .isDirectoryKey, .fileSizeKey, .contentModificationDateKey, .creationDateKey,
        .fileIdentifierKey, .documentIdentifierKey, .isHiddenKey,
    ]
    private static let resourceKeySet = Set(resourceKeys)

    /// NFC-normalizes a relative path (macOS filenames can be decomposed).
    static func normalize(_ relPath: String) -> String {
        // ASCII is already in NFC; skip the Foundation round-trip on the common path.
        relPath.utf8.allSatisfy { $0 < 0x80 } ? relPath : relPath.precomposedStringWithCanonicalMapping
    }

    /// `realpath(3)`: unlike `resolvingSymlinksInPath`, it also resolves `/tmp` and `/var`.
    static func realPath(_ path: String) -> String {
        var buffer = [CChar](repeating: 0, count: Int(PATH_MAX))
        return realpath(path, &buffer) != nil ? String(cString: buffer) : path
    }

    /// Relative path of `url` under `root`, or nil when it is outside. Handles `/var` ↔ `/private/var`.
    static func relPath(of url: URL, under root: URL) -> String? {
        for (u, r) in [
            (url.standardizedFileURL.path, root.standardizedFileURL.path),
            (url.resolvingSymlinksInPath().path, root.resolvingSymlinksInPath().path),
        ] {
            if u == r { return "" }
            let prefix = r.hasSuffix("/") ? r : r + "/"
            if u.hasPrefix(prefix) { return normalize(String(u.dropFirst(prefix.count))) }
        }
        return nil
    }

    /// Reads resource values for one URL. Returns nil when the item does not exist.
    static func entry(at url: URL, relPath: String) -> ScannedEntry? {
        guard let v = try? url.resourceValues(forKeys: resourceKeySet) else { return nil }
        return make(url: url, relPath: relPath, values: v)
    }

    private static func make(url: URL, relPath: String, values v: URLResourceValues) -> ScannedEntry {
        // Pure-Swift string ops: NSString bridging is measurably slow at 20k+ entries.
        let parent: String, name: String
        if let slash = relPath.lastIndex(of: "/") {
            parent = String(relPath[..<slash]); name = String(relPath[relPath.index(after: slash)...])
        } else {
            parent = ""; name = relPath
        }
        let isDir = v.isDirectory == true
        return ScannedEntry(
            relPath: relPath, parentRelPath: parent,
            fileName: name, isDirectory: isDir,
            size: isDir ? 0 : Int64(v.fileSize ?? 0),
            mtime: v.contentModificationDate, created: v.creationDate,
            fileID: v.fileIdentifier.map { Int64(bitPattern: UInt64($0)) },
            documentID: v.documentIdentifier.map { Int64($0) }, url: url)
    }

    /// Whether `root` can be listed right now. False for a renamed, unmounted or permission-denied root.
    static func isReadable(root: URL) -> Bool {
        (try? FileManager.default.contentsOfDirectory(atPath: root.path)) != nil
    }

    /// Recursively scans `root`, honouring the ignore rules. The caller provides security-scoped access.
    /// Returns nil when the root itself is unreachable, so callers never mistake that for "folder is empty".
    static func scan(root: URL) -> [ScannedEntry]? {
        let fm = FileManager.default
        guard isReadable(root: root), let enumerator = fm.enumerator(
            at: root, includingPropertiesForKeys: resourceKeys,
            options: [.skipsPackageDescendants, .skipsHiddenFiles]) else { return nil }
        var out: [ScannedEntry] = []
        // The enumerator may hand back symlink-resolved paths (/tmp -> /private/tmp), so try both spellings.
        let prefixes = Array(Set([root.path, root.standardizedFileURL.path, realPath(root.path)]))
            .map { $0.hasSuffix("/") ? $0 : $0 + "/" }
        for case let url as URL in enumerator {
            let name = url.lastPathComponent
            guard let v = try? url.resourceValues(forKeys: resourceKeySet) else { continue }
            if IgnoreRules.isIgnored(name: name) {
                if v.isDirectory == true { enumerator.skipDescendants() }
                continue
            }
            // Enumerated URLs are built from `root`, so a plain prefix strip is enough on the hot path.
            let path = url.path
            let rel: String
            if let prefix = prefixes.first(where: { path.hasPrefix($0) }) { rel = normalize(String(path.dropFirst(prefix.count))) }
            else if let slow = relPath(of: url, under: root) { rel = slow }
            else { continue }
            if rel.isEmpty { continue }
            out.append(make(url: url, relPath: rel, values: v))
        }
        return out
    }

    /// Shallow listing of one directory (used by self-heal). Nil when the listing cannot be trusted
    /// (root unreachable, or the directory exists but is unreadable); `[]` when the directory is gone or empty.
    static func scanDirectory(root: URL, relDir: String) -> [ScannedEntry]? {
        guard isReadable(root: root) else { return nil }
        let dir = relDir.isEmpty ? root : root.appendingPathComponent(relDir, isDirectory: true)
        let urls: [URL]
        do {
            urls = try FileManager.default.contentsOfDirectory(
                at: dir, includingPropertiesForKeys: resourceKeys, options: [.skipsHiddenFiles])
        } catch {
            return (error as? CocoaError)?.code == .fileReadNoSuchFile ? [] : nil
        }
        return urls.compactMap { url in
            guard !IgnoreRules.isIgnored(name: url.lastPathComponent),
                  let rel = relPath(of: url, under: root), !rel.isEmpty else { return nil }
            return entry(at: url, relPath: rel)
        }
    }

    /// Hex SHA-256 of (size ‖ first 64 KiB ‖ last 64 KiB). Used only to disambiguate same-size candidates.
    static func quickHash(of url: URL) -> String? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        guard let end = try? handle.seekToEnd() else { return nil }
        let chunk = 64 * 1024
        var hasher = SHA256()
        withUnsafeBytes(of: UInt64(end).littleEndian) { hasher.update(bufferPointer: $0) }
        try? handle.seek(toOffset: 0)
        if let head = try? handle.read(upToCount: chunk) { hasher.update(data: head) }
        if end > UInt64(chunk) {
            try? handle.seek(toOffset: max(UInt64(chunk), end - UInt64(chunk)))
            if let tail = try? handle.read(upToCount: chunk) { hasher.update(data: tail) }
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    static func quickHash(of data: Data) -> String {
        let chunk = 64 * 1024
        var hasher = SHA256()
        withUnsafeBytes(of: UInt64(data.count).littleEndian) { hasher.update(bufferPointer: $0) }
        hasher.update(data: data.prefix(chunk))
        if data.count > chunk { hasher.update(data: data.suffix(min(chunk, data.count - chunk))) }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }
}
