import Foundation

/// Centralized storage hierarchy following Apple macOS Application Support conventions.
///
/// Under `#if DEBUG`, uses `~/Library/Application Support/Bind-Dev/` to guarantee
/// absolute isolation from user production data and zero collision with `~/.pi/`.
nonisolated public enum BindStoragePaths {
    /// Environment variable to override base directory (e.g. for deterministic unit test sandboxes).
    public static let overrideBaseDirectoryEnvVar = "BIND_APP_SUPPORT_DIR"

    /// True when the test runner launched this process. Tests must never touch the developer's data.
    public static var isUnderTestRunner: Bool {
        ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
    }

    /// Where all Bind data goes when it is redirected: the override variable, or a throwaway
    /// folder per test process. Nil means the real Application Support folders.
    private static var redirectedBase: URL? {
        if let custom = ProcessInfo.processInfo.environment[overrideBaseDirectoryEnvVar], !custom.isEmpty {
            return URL(fileURLWithPath: custom, isDirectory: true)
        }
        if isUnderTestRunner {
            return FileManager.default.temporaryDirectory
                .appendingPathComponent("Bind-Tests-\(ProcessInfo.processInfo.processIdentifier)", isDirectory: true)
        }
        return nil
    }

    /// The base directory: `~/Library/Application Support/Bind-Dev/` (Debug) or `Bind/` (Release).
    public static var baseDirectory: URL {
        if let redirected = redirectedBase { return redirected }
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
                .appendingPathComponent("Library", isDirectory: true)
                .appendingPathComponent("Application Support", isDirectory: true)

        #if DEBUG
        return appSupport.appendingPathComponent("Bind-Dev", isDirectory: true)
        #else
        return appSupport.appendingPathComponent("Bind", isDirectory: true)
        #endif
    }

    /// `agent/`: credentials, settings, models.json, and user-installed skills.
    public static var agentDirectory: URL {
        baseDirectory.appendingPathComponent("agent", isDirectory: true)
    }

    /// `chats/`: conversation JSONL transcripts, citation source tables, and index.json.
    public static var chatsDirectory: URL {
        baseDirectory.appendingPathComponent("chats", isDirectory: true)
    }

    /// `logs/`: bind-backend and diagnostic logs.
    public static var logsDirectory: URL {
        baseDirectory.appendingPathComponent("logs", isDirectory: true)
    }

    /// `agent/skills/`: Bind skills directory.
    public static var skillsDirectory: URL {
        agentDirectory.appendingPathComponent("skills", isDirectory: true)
    }

    /// `agent/pets/`: user-imported Codex-compatible pet packages.
    public static var petsDirectory: URL {
        agentDirectory.appendingPathComponent("pets", isDirectory: true)
    }

    /// `agent/harness/`: the sidecar's HOME and pi's agent folder, so pi has nothing else to find.
    public static var harnessDirectory: URL {
        agentDirectory.appendingPathComponent("harness", isDirectory: true)
    }

    /// `agent/credentials.json`: chmod 0600 provider API keys and OAuth tokens.
    public static var credentialsFile: URL {
        agentDirectory.appendingPathComponent("credentials.json")
    }

    /// `agent/settings.json`: baseUrlOverrides, localProviders.
    public static var settingsFile: URL {
        agentDirectory.appendingPathComponent("settings.json")
    }

    /// `agent/models.json`: user-defined model catalog overrides.
    public static var modelsFile: URL {
        agentDirectory.appendingPathComponent("models.json")
    }

    /// `keymap.json`: user-customizable keyboard shortcuts file.
    public static var keymapFile: URL {
        baseDirectory.appendingPathComponent("keymap.json")
    }

    /// `chats/index.json`: lightweight conversation metadata index.
    public static var chatsIndexFile: URL {
        chatsDirectory.appendingPathComponent("index.json")
    }

    /// `logs/bind-backend.log`: sidecar stderr log.
    public static var backendLogFile: URL {
        logsDirectory.appendingPathComponent("bind-backend.log")
    }

    /// `Bind.sqlite`: GRDB/SQLite library database (WAL).
    public static var libraryDatabaseFile: URL {
        baseDirectory.appendingPathComponent("Bind.sqlite")
    }

    /// `Index.sqlite`: derived passage index (FTS5). Rebuildable; safe to delete.
    public static var indexDatabaseFile: URL {
        baseDirectory.appendingPathComponent("Index.sqlite")
    }

    /// `Metadata.sqlite`: legacy SwiftData metadata database for documents, folders, and checkpoints.
    public static var metadataDatabaseFile: URL {
        baseDirectory.appendingPathComponent("Metadata.sqlite")
    }

    /// `files/`: Discrete stored payloads of managed Bind documents (<UUID>.<ext>, `binddoc` for kinds without a real extension).
    public static var filesDirectory: URL {
        baseDirectory.appendingPathComponent("files", isDirectory: true)
    }

    /// `media/`: Detached assets such as embedded images and attachments (<UUID>.<ext>).
    public static var mediaDirectory: URL {
        baseDirectory.appendingPathComponent("media", isDirectory: true)
    }

    /// `checkpoints/`: Version snapshots and AI session rollback anchors (<UUID>.checkpoint).
    public static var checkpointsDirectory: URL {
        baseDirectory.appendingPathComponent("checkpoints", isDirectory: true)
    }

    /// Ephemeral cache directory (`~/Library/Caches/Bind-Dev/` or sandboxed override).
    public static var cacheDirectory: URL {
        if let redirected = redirectedBase {
            return redirected.appendingPathComponent("caches", isDirectory: true)
        }
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
                .appendingPathComponent("Library", isDirectory: true)
                .appendingPathComponent("Caches", isDirectory: true)

        #if DEBUG
        return caches.appendingPathComponent("Bind-Dev", isDirectory: true)
        #else
        return caches.appendingPathComponent("Bind", isDirectory: true)
        #endif
    }

    /// `caches/previews/`: Pre-rendered downsampled thumbnail cache for folder grids.
    public static var previewsCacheDirectory: URL {
        cacheDirectory.appendingPathComponent("previews", isDirectory: true)
    }

    public static func chatFile(for sessionId: UUID) -> URL {
        chatsDirectory.appendingPathComponent("\(sessionId.uuidString).jsonl")
    }

    public static func sourcesFile(for sessionId: UUID) -> URL {
        chatsDirectory.appendingPathComponent("\(sessionId.uuidString).sources.json")
    }

    public static func documentFile(for documentId: UUID, ext: String) -> URL {
        filesDirectory.appendingPathComponent("\(documentId.uuidString).\(ext)")
    }

    public static func checkpointFile(for checkpointId: UUID) -> URL {
        checkpointsDirectory.appendingPathComponent("\(checkpointId.uuidString).checkpoint")
    }

    public static func mediaFile(for mediaId: UUID, extension ext: String) -> URL {
        mediaDirectory.appendingPathComponent("\(mediaId.uuidString).\(ext)")
    }

    /// Creates all required directories with proper POSIX permissions (0700 for agent directory).
    public static func ensureDirectoriesExist() throws {
        let fm = FileManager.default
        try fm.createDirectory(at: agentDirectory, withIntermediateDirectories: true, attributes: [
            .posixPermissions: 0o700
        ])
        try fm.createDirectory(at: chatsDirectory, withIntermediateDirectories: true)
        try fm.createDirectory(at: logsDirectory, withIntermediateDirectories: true)
        try fm.createDirectory(at: skillsDirectory, withIntermediateDirectories: true)
        try fm.createDirectory(at: petsDirectory, withIntermediateDirectories: true)
        try fm.createDirectory(at: harnessDirectory, withIntermediateDirectories: true, attributes: [
            .posixPermissions: 0o700
        ])
        try fm.createDirectory(at: filesDirectory, withIntermediateDirectories: true)
        try fm.createDirectory(at: mediaDirectory, withIntermediateDirectories: true)
        try fm.createDirectory(at: checkpointsDirectory, withIntermediateDirectories: true)
        try fm.createDirectory(at: cacheDirectory, withIntermediateDirectories: true)
        try fm.createDirectory(at: previewsCacheDirectory, withIntermediateDirectories: true)
    }
}
