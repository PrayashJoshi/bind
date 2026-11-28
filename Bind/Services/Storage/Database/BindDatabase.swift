import Foundation
import GRDB

/// Opens Bind's SQLite library database (WAL `DatabasePool` on disk, `DatabaseQueue` in memory).
nonisolated enum BindDatabase {
    static var configuration: Configuration {
        var config = Configuration()
        config.foreignKeysEnabled = true
        config.prepareDatabase { db in
            try db.execute(sql: "PRAGMA synchronous = NORMAL")  // safe with WAL
        }
        return config
    }

    static func open(at url: URL) throws -> any DatabaseWriter {
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let pool = try DatabasePool(path: url.path, configuration: configuration)
        try BindMigrations.migrator.migrate(pool)
        return pool
    }

    static func inMemory() throws -> any DatabaseWriter {
        let queue = try DatabaseQueue(configuration: configuration)
        try BindMigrations.migrator.migrate(queue)
        return queue
    }
}
