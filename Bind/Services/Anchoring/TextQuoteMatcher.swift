import Foundation

/// Literal quote matching with context scoring.
/// Adapted from PageFlow `MarkdownCommentAnchoring.swift` (Apache-2.0): every exact match, scored by how
/// much of the prefix's end and the suffix's start agree.
nonisolated enum TextQuoteMatcher {
    struct Match { let range: NSRange; let score: Int }

    /// All literal occurrences of `needle` in `text`, in order.
    static func occurrences(of needle: NSString, in text: NSString, limit: Int = Int.max) -> [NSRange] {
        guard needle.length > 0 else { return [] }
        var result: [NSRange] = []
        var start = 0
        while start < text.length, result.count < limit {
            let found = text.range(of: needle as String, options: .literal, range: NSRange(location: start, length: text.length - start))
            guard found.location != NSNotFound else { break }
            result.append(found)
            start = found.location + 1
        }
        return result
    }

    /// Characters of context agreeing around `range`: prefix read backwards, suffix forwards.
    static func contextScore(prefix: NSString, suffix: NSString, at range: NSRange, in text: NSString) -> Int {
        var score = 0
        var i = 1
        while i <= prefix.length, range.location - i >= 0,
              prefix.character(at: prefix.length - i) == text.character(at: range.location - i) { score += 1; i += 1 }
        i = 0
        while i < suffix.length, NSMaxRange(range) + i < text.length,
              suffix.character(at: i) == text.character(at: NSMaxRange(range) + i) { score += 1; i += 1 }
        return score
    }

    /// Best occurrence: highest context score; ties go to the one nearest `oldStart` (via `position`, which maps
    /// a match location into the old coordinate space), otherwise the first. Scans forward from the old start, then
    /// the part before it, and stops at a perfect context match, so a moved anchor costs little on a large text.
    static func best(exact: NSString, prefix: NSString, suffix: NSString, in text: NSString,
                     oldStart: Int?, position: (Int) -> Int = { $0 }) -> Match? {
        guard exact.length > 0 else { return nil }
        var best: Match?
        var bestDistance = Int.max
        let perfect = prefix.length + suffix.length
        let pivot = min(max(0, oldStart ?? 0), text.length)
        let windows = [NSRange(location: pivot, length: text.length - pivot),
                       NSRange(location: 0, length: min(text.length, pivot + exact.length - 1))]
        for window in windows {
            var from = window.location
            while from < NSMaxRange(window) {
                let found = text.range(of: exact as String, options: .literal, range: NSRange(location: from, length: NSMaxRange(window) - from))
                guard found.location != NSNotFound else { break }
                from = found.location + 1
                let score = contextScore(prefix: prefix, suffix: suffix, at: found, in: text)
                let distance = oldStart.map { abs(position(found.location) - $0) } ?? 0
                if best == nil || score > best!.score || (score == best!.score && distance < bestDistance) {
                    best = Match(range: found, score: score)
                    bestDistance = distance
                }
                if score == perfect { return best }
            }
        }
        return best
    }
}
