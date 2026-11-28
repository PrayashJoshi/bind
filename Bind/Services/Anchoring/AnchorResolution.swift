import Foundation

/// Where an anchor ended up after its source changed. All ranges are UTF-16 offsets into the raw text.
nonisolated public enum AnchorResolution: Sendable, Equatable {
    /// Same place as captured.
    case exact(NSRange)
    /// The quote was found again somewhere else.
    case moved(NSRange)
    /// Only the head and tail of a long quote were found; `score` is 1 − |Δlength| / length.
    case fuzzy(NSRange, score: Double)
    case orphaned

    public var range: NSRange? {
        switch self {
        case let .exact(r), let .moved(r), let .fuzzy(r, _): r
        case .orphaned: nil
        }
    }
}
