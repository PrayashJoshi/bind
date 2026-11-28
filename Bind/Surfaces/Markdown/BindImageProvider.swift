import AppKit
import ImageIO
import MarkdownEngine
import os

/// Answers the engine's "what does `![[Name.png]]` look like?" from the name index and the file on disk. The
/// engine asks synchronously on main while styling, so this never touches the database: the index already holds
/// each image's file. `generation` moves when a note's links or embeds change answer, which restyles the note.
/// A picture not decoded yet answers with a blank of its exact size, so the note opens at once at its final height;
/// `decoded` then tells the note to restyle and pick up the real picture.
struct BindImageProvider: EmbeddedImageProvider {
    let from: UUID
    let generation: Int

    /// Longest side decoded. A 20 MB photo becomes a 2000 px thumbnail, never a full bitmap in a text view.
    static let maxPixelSize = 2000
    /// Decoded images by source id and modification time, so an edited file shows its new pixels.
    /// NSCache is thread-safe, which the compiler can't see.
    private nonisolated(unsafe) static let cache: NSCache<NSString, NSImage> = {
        let cache = NSCache<NSString, NSImage>()
        cache.totalCostLimit = 128 * 1024 * 1024
        return cache
    }()

    /// Posted on main with `noteKey` set to the note whose picture just arrived.
    static let decoded = Notification.Name("BindImageProvider.decoded")
    static let noteKey = "note"

    private struct Decodes {
        /// Decodes running now and the notes waiting on each, by cache key.
        var waiting: [String: Set<UUID>] = [:]
        /// Files that passed the size read and then failed to decode. Asking again would restyle forever.
        var undecodable: Set<String> = []
        /// Arrivals per note. It sits in the fingerprint because the engine caches blanks by fingerprint, and a
        /// host remounted mid-decode would otherwise keep its blank for good.
        var arrivals: [UUID: Int] = [:]
    }
    private static let decodes = OSAllocatedUnfairLock(initialState: Decodes())

    static var isDecoding: Bool { decodes.withLock { !$0.waiting.isEmpty } }

    func image(for reference: EmbeddedImageRequest) -> NSImage? {
        guard let name = Self.target(of: reference.name),
              case .found(let source) = SourceNameIndex.shared.resolve(name, from: from),
              source.kind == .image, let url = source.fileURL else { return nil }
        return Self.picture(of: url, key: source.id.uuidString, for: from)
    }

    /// The decoded picture if it is ready, otherwise a blank of its size while it decodes off main.
    static func picture(of url: URL, key: String, for note: UUID) -> NSImage? {
        let cacheKey = cacheKey(for: url, key: key)
        if let hit = cache.object(forKey: cacheKey as NSString) { return hit }
        guard !decodes.withLock({ $0.undecodable.contains(cacheKey) }), let size = displaySize(of: url) else { return nil }
        let isFirstAsker = decodes.withLock { state in
            defer { state.waiting[cacheKey, default: []].insert(note) }
            return state.waiting[cacheKey] == nil
        }
        if isFirstAsker {
            let scale = backingScale
            Task.detached(priority: .userInitiated) {
                let ok = decode(url, cacheKey: cacheKey, scale: scale)
                await MainActor.run { finishDecode(cacheKey, ok: ok) }
            }
        }
        return NSImage(size: size, flipped: false) { rect in
            NSColor.quaternaryLabelColor.setFill()
            rect.fill()
            return true
        }
    }

    @MainActor private static func finishDecode(_ cacheKey: String, ok: Bool) {
        let notes = decodes.withLock { state in
            if !ok { state.undecodable.insert(cacheKey) }
            let notes = state.waiting.removeValue(forKey: cacheKey) ?? []
            for note in notes { state.arrivals[note, default: 0] += 1 }
            return notes
        }
        for note in notes {
            NotificationCenter.default.post(name: decoded, object: nil, userInfo: [noteKey: note])
        }
    }

    private static var backingScale: CGFloat { NSScreen.main?.backingScaleFactor ?? 2 }

    /// The size the decoded picture will have, read from the file's header without decoding it.
    private static func displaySize(of url: URL) -> NSSize? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              var width = props[kCGImagePropertyPixelWidth] as? CGFloat,
              var height = props[kCGImagePropertyPixelHeight] as? CGFloat, width > 0, height > 0 else { return nil }
        // Orientations 5 to 8 are quarter turns, and the thumbnail applies them.
        if (props[kCGImagePropertyOrientation] as? Int ?? 1) >= 5 { swap(&width, &height) }
        let shrink = min(1, CGFloat(maxPixelSize) / max(width, height))
        return NSSize(width: (width * shrink / backingScale).rounded(), height: (height * shrink / backingScale).rounded())
    }

    /// `![alt](path)` hands over its path as the name. Resolve it as a name: decode `%20`, drop leading `./` and `../`,
    /// and leave web addresses alone.
    static func target(of raw: String) -> String? {
        guard !raw.contains("://") else { return nil }
        var parts = (raw.removingPercentEncoding ?? raw).split(separator: "/", omittingEmptySubsequences: true)
        while let first = parts.first, first == "." || first == ".." { parts.removeFirst() }
        return parts.isEmpty ? nil : parts.joined(separator: "/")
    }

    /// Two notes can name different images alike, and the engine's own cache is keyed by name, so the fingerprint
    /// carries the note as well as its generation.
    func fingerprint() -> AnyHashable { Fingerprint(from: from, generation: generation, arrivals: Self.decodes.withLock { $0.arrivals[from, default: 0] }) }

    private struct Fingerprint: Hashable { let from: UUID; let generation: Int; let arrivals: Int }

    private nonisolated static func cacheKey(for url: URL, key: String) -> String {
        let mtime = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
        return "\(key)-\(mtime?.timeIntervalSince1970 ?? 0)"
    }

    /// Decodes on the calling thread.
    static func thumbnail(of url: URL, key: String) -> NSImage? {
        let cacheKey = cacheKey(for: url, key: key)
        if let hit = cache.object(forKey: cacheKey as NSString) { return hit }
        guard decode(url, cacheKey: cacheKey, scale: backingScale) else { return nil }
        return cache.object(forKey: cacheKey as NSString)
    }

    /// Decodes into the cache. The result stays in there, because `NSImage` can't cross back to main.
    private nonisolated static func decode(_ url: URL, cacheKey: String, scale: CGFloat) -> Bool {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return false }
        // ImageIO would scale a small image up to the limit, so ask for no more than the image has.
        let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
        let longest = max(props?[kCGImagePropertyPixelWidth] as? Int ?? 0, props?[kCGImagePropertyPixelHeight] as? Int ?? 0)
        let limit = longest > 0 ? min(longest, maxPixelSize) : maxPixelSize
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: limit,
        ]
        guard let cg = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return false }
        // Point size is half the pixels on a 2x display, so the image isn't drawn twice as big as it should be.
        let image = NSImage(cgImage: cg, size: NSSize(width: CGFloat(cg.width) / scale, height: CGFloat(cg.height) / scale))
        cache.setObject(image, forKey: cacheKey as NSString, cost: cg.width * cg.height * 4)
        return true
    }
}
