import Foundation

/// Finds an anchor's range again in the current text of its source (markdown, plain, code, HTML source).
/// Normalizes the text once, lazily; create one resolver per source text and resolve many anchors against it.
nonisolated public final class TextAnchorResolver {
    public let raw: NSString
    private let profile: NormalizedText.Profile
    private lazy var normalized: NormalizedText = TextNormalizer.normalize(raw as String, profile: profile)

    public init(text: String, profile: NormalizedText.Profile = .prose) {
        raw = text as NSString
        self.profile = profile
    }

    public func resolve(_ anchor: Anchor) -> AnchorResolution {
        let found = resolveText(anchor)
        if case .orphaned = found, let path = anchor.selectors.lazy.compactMap({ if case let .headingPath(p) = $0 { p } else { nil } }).first,
           let range = MarkdownHeadings.range(of: path, in: raw as String) {
            return .moved(range)        // a heading link, or a mark whose quote is gone
        }
        return found
    }

    private func resolveText(_ anchor: Anchor) -> AnchorResolution {
        var quote: (exact: String, prefix: String, suffix: String)?
        var position: NSRange?
        for selector in anchor.selectors {
            switch selector {
            case let .textQuote(exact, prefix, suffix): if quote == nil { quote = (exact, prefix, suffix) }
            case let .textPosition(start, end): if position == nil, end >= start { position = NSRange(location: start, length: end - start) }
            default: break
            }
        }
        guard let quote, !quote.exact.isEmpty else {
            // Position-only anchors can only be checked for bounds.
            if let position, position.length > 0, NSMaxRange(position) <= raw.length { return .exact(position) }
            return .orphaned
        }
        let exact = quote.exact as NSString

        // 1. Verify position.
        if let position, position.location >= 0, position.location + exact.length <= raw.length {
            let there = NSRange(location: position.location, length: exact.length)
            if raw.substring(with: there) == quote.exact { return .exact(there) }
        }

        // 2. Literal quote on raw text.
        if let m = TextQuoteMatcher.best(exact: exact, prefix: quote.prefix as NSString, suffix: quote.suffix as NSString,
                                         in: raw, oldStart: position?.location) {
            return m.range.location == position?.location ? .exact(m.range) : .moved(m.range)
        }

        // 3. Literal quote on normalized text.
        let n = normalized
        let nq = TextNormalizer.normalize(quote.exact, profile: profile).utf16
        guard nq.length > 0 else { return .orphaned }
        let np = TextNormalizer.normalize(quote.prefix, profile: profile).utf16
        let ns = TextNormalizer.normalize(quote.suffix, profile: profile).utf16
        if let m = TextQuoteMatcher.best(exact: nq, prefix: np, suffix: ns, in: n.utf16, oldStart: position?.location,
                                         position: { n.toRaw[$0] }) {
            return .moved(n.rawRange(m.range))
        }

        // 4. Split anchor: head and tail of a long quote found independently.
        guard nq.length >= 64 else { return .orphaned }
        let head = nq.substring(to: 32) as NSString, tail = nq.substring(from: nq.length - 32) as NSString
        let heads = TextQuoteMatcher.occurrences(of: head, in: n.utf16)
        let tails = TextQuoteMatcher.occurrences(of: tail, in: n.utf16)
        guard !heads.isEmpty, !tails.isEmpty else { return .orphaned }
        let length = nq.length, maxSpan = Int(Double(length) * 1.3), minSpan = Int(Double(length) * 0.7)
        var best: (range: NSRange, delta: Int, distance: Int)?
        var firstTail = 0
        for h in heads {
            while firstTail < tails.count, tails[firstTail].location <= h.location { firstTail += 1 }
            var t = firstTail
            while t < tails.count {
                let span = NSMaxRange(tails[t]) - h.location
                if span > maxSpan { break }
                if span >= minSpan {
                    let delta = abs(span - length)
                    let distance = position.map { abs(n.toRaw[h.location] - $0.location) } ?? 0
                    if best == nil || delta < best!.delta || (delta == best!.delta && distance < best!.distance) {
                        best = (NSRange(location: h.location, length: span), delta, distance)
                    }
                }
                t += 1
            }
        }
        guard let best else { return .orphaned }
        return .fuzzy(n.rawRange(best.range), score: 1 - Double(best.delta) / Double(length))
    }
}
