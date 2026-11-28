import Foundation
import os

/// One-time rename of managed payloads from `files/<UUID>.binddoc` to `files/<UUID>.<ext>`.
///
/// Idempotent and resumable: it never overwrites an existing target and only records completion
/// after every document has been visited.
nonisolated enum ManagedPayloadMigration {
    static let doneKey = "managed_payload_ext_v2"
    private static let logger = Logger(subsystem: "com.bind.app", category: "PayloadMigration")

    static func runIfNeeded(store: BindMetadataStore, filesDirectory: URL) async throws {
        guard try await store.meta(doneKey) == nil else { return }
        let fm = FileManager.default
        for doc in try await store.fetchAllDocuments(includeTrash: true) {
            let ext = doc.payloadExtension
            guard ext != "binddoc" else { continue }
            let old = filesDirectory.appendingPathComponent("\(doc.id.uuidString).binddoc")
            let new = filesDirectory.appendingPathComponent("\(doc.id.uuidString).\(ext)")
            guard fm.fileExists(atPath: old.path), !fm.fileExists(atPath: new.path) else { continue }
            do {
                try fm.moveItem(at: old, to: new)
            } catch {
                logger.error("Could not rename payload \(doc.id.uuidString, privacy: .public): \(error.localizedDescription, privacy: .public)")
                throw error
            }
        }
        try await store.setMeta(doneKey, Date().ISO8601Format())
    }
}
