import CoreGraphics
import Foundation

/// A durable reference to a place in a source. Selectors are ordered most precise first; FS-9a adds the
/// resolvers that find the place again after the source changes.
nonisolated public struct Anchor: Codable, Sendable, Hashable {
    public var version: Int = 1
    public var sourceID: UUID
    public var selectors: [AnchorSelector]

    public init(sourceID: UUID, selectors: [AnchorSelector]) {
        self.sourceID = sourceID
        self.selectors = selectors
    }

    /// The anchor without its heading path, for resolving a mark: when its text is gone it's orphaned, not moved to
    /// the heading above it.
    var withoutHeadingFallback: Anchor {
        Anchor(sourceID: sourceID, selectors: selectors.filter { if case .headingPath = $0 { false } else { true } })
    }
}

nonisolated public enum AnchorSelector: Codable, Sendable, Hashable {
    /// `prefix`/`suffix` ≤ 32 UTF-16 units, `exact` ≤ 4096.
    case textQuote(exact: String, prefix: String, suffix: String)
    /// UTF-16 offsets into the source's canonical text. For a PDF they are page-local: into the readable text
    /// (text layer or OCR) of the page named by `pdfPage`.
    case textPosition(start: Int, end: Int)
    /// Page space, origin bottom-left, one rect per line.
    case pdfPage(index: Int, label: String?, quads: [CGRect])
    case headingPath([String])
    case web(url: String, snapshotID: UUID?)
    case crop(rect: CGRect, assetID: UUID)

    private enum CodingKeys: String, CodingKey {
        case type, exact, prefix, suffix, start, end, index, label, quads, path, url, snapshotID, rect, assetID
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        switch try c.decode(String.self, forKey: .type) {
        case "textQuote":
            self = .textQuote(exact: try c.decode(String.self, forKey: .exact),
                              prefix: try c.decode(String.self, forKey: .prefix),
                              suffix: try c.decode(String.self, forKey: .suffix))
        case "textPosition":
            self = .textPosition(start: try c.decode(Int.self, forKey: .start), end: try c.decode(Int.self, forKey: .end))
        case "pdfPage":
            self = .pdfPage(index: try c.decode(Int.self, forKey: .index),
                            label: try c.decodeIfPresent(String.self, forKey: .label),
                            quads: try c.decode([CGRect].self, forKey: .quads))
        case "headingPath":
            self = .headingPath(try c.decode([String].self, forKey: .path))
        case "web":
            self = .web(url: try c.decode(String.self, forKey: .url), snapshotID: try c.decodeIfPresent(UUID.self, forKey: .snapshotID))
        case "crop":
            self = .crop(rect: try c.decode(CGRect.self, forKey: .rect), assetID: try c.decode(UUID.self, forKey: .assetID))
        case let other:
            throw DecodingError.dataCorruptedError(forKey: .type, in: c, debugDescription: "Unknown selector type \(other)")
        }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case let .textQuote(exact, prefix, suffix):
            try c.encode("textQuote", forKey: .type)
            try c.encode(exact, forKey: .exact); try c.encode(prefix, forKey: .prefix); try c.encode(suffix, forKey: .suffix)
        case let .textPosition(start, end):
            try c.encode("textPosition", forKey: .type)
            try c.encode(start, forKey: .start); try c.encode(end, forKey: .end)
        case let .pdfPage(index, label, quads):
            try c.encode("pdfPage", forKey: .type)
            try c.encode(index, forKey: .index); try c.encodeIfPresent(label, forKey: .label); try c.encode(quads, forKey: .quads)
        case let .headingPath(path):
            try c.encode("headingPath", forKey: .type)
            try c.encode(path, forKey: .path)
        case let .web(url, snapshotID):
            try c.encode("web", forKey: .type)
            try c.encode(url, forKey: .url); try c.encodeIfPresent(snapshotID, forKey: .snapshotID)
        case let .crop(rect, assetID):
            try c.encode("crop", forKey: .type)
            try c.encode(rect, forKey: .rect); try c.encode(assetID, forKey: .assetID)
        }
    }
}
