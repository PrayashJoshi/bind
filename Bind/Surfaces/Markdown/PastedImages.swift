import AppKit
import MarkdownEngine

/// An image pasted into a note: named at once, because the editor wants the embed text synchronously, and stored
/// afterwards through the normal import, in an `attachments` folder beside the note. The embed shows as missing
/// until the file lands, then the note redraws (`SourceNameIndex.liveLinks`).
struct PastedImage: Sendable {
    enum Payload: Sendable { case file(URL), data(Data) }

    let name: String            // "Pasted image 20261107-120000123.png"
    let payload: Payload

    var embed: String { "![[\(name)]]" }

    static let maxBytes = 20 * 1024 * 1024

    /// What this paste carries, or nil when it isn't an image for the note:
    /// - a file copied in Finder is imported as itself (the pasteboard also holds its icon, which must not be used),
    /// - text wins over a picture of that text (Word, Numbers and slides add one), so any text means no image.
    static func read(_ pasteboard: NSPasteboard, at date: Date = Date()) -> PastedImage? {
        let stamp = stamp(date)
        if let url = PasteboardImageReader.imageFileURL(from: pasteboard) {
            let size = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0
            guard size > 0, size <= maxBytes else { return nil }
            let ext = url.pathExtension.lowercased()
            return PastedImage(name: "Pasted image \(stamp).\(ext)", payload: .file(url))
        }
        guard pasteboard.string(forType: .string)?.isEmpty != false,
              let data = PasteboardImageReader.imageData(from: pasteboard),
              data.count <= maxBytes else { return nil }
        return PastedImage(name: "Pasted image \(stamp).png", payload: .data(data))
    }

    /// Milliseconds, so two pastes can't collide: a collision would make the import rename the file and leave the
    /// embed that was already written pointing at nothing.
    static func stamp(_ date: Date) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyyMMdd-HHmmssSSS"
        return f.string(from: date)
    }

    /// Writes the image under its exact name in a temp folder and imports it into the note's `attachments`.
    @discardableResult
    func store(besides note: UUID, draftLocation: ActiveStorageLocation?, using provider: BindStorageProvider = .shared) async throws -> BindStorageItem? {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("BindPaste-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let temp = dir.appendingPathComponent(name)
        switch payload {
        case .file(let url): try FileManager.default.copyItem(at: url, to: temp)
        case .data(let data): try data.write(to: temp)
        }
        let location = try await provider.attachmentsLocation(besides: note, draftLocation: draftLocation)
        return try await provider.importFiles([temp], into: location).first
    }
}
