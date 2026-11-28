import Foundation

/// Paragraph-aligned splitter shared by every extractor. Works on UTF-16 ranges of the source text so a
/// passage is always exactly `source[range]`.
nonisolated enum PassageSplitter {
    static let target = 1_200, minimum = 400, maximum = 2_000

    /// Splits `range` of `text` into passage ranges of ~1,200 units (400…2,000, last one may be shorter).
    static func split(_ text: NSString, in range: NSRange) -> [NSRange] {
        var pieces: [NSRange] = []
        for paragraph in paragraphs(text, in: range) {
            pieces.append(contentsOf: cut(text, paragraph))
        }
        var result: [NSRange] = []
        var current: NSRange?
        for piece in pieces {
            if let c = current {
                let joined = NSRange(location: c.location, length: NSMaxRange(piece) - c.location)
                if joined.length <= maximum || c.length < minimum {
                    current = joined
                } else {
                    result.append(c); current = piece
                }
            } else {
                current = piece
            }
            if let c = current, c.length >= target { result.append(c); current = nil }
        }
        if let c = current { result.append(c) }
        return result
    }

    /// Maximal runs of non-blank lines.
    private static func paragraphs(_ text: NSString, in range: NSRange) -> [NSRange] {
        var result: [NSRange] = []
        var start: Int?
        var end = range.location
        var location = range.location
        while location < NSMaxRange(range) {
            let line = text.lineRange(for: NSRange(location: location, length: 0))
            let clipped = NSIntersectionRange(line, range)
            let content = text.substring(with: clipped)
            if content.allSatisfy(\.isWhitespace) {
                if let s = start { result.append(NSRange(location: s, length: end - s)); start = nil }
            } else {
                if start == nil { start = clipped.location }
                // Trim the trailing line break so passages end on text.
                var e = NSMaxRange(clipped)
                while e > clipped.location, [0x0A, 0x0D].contains(text.character(at: e - 1)) { e -= 1 }
                end = e
            }
            location = NSMaxRange(line)
        }
        if let s = start { result.append(NSRange(location: s, length: end - s)) }
        return result
    }

    /// A paragraph over the target is cut at a line break or space near 1,200 units, never mid-character.
    private static func cut(_ text: NSString, _ range: NSRange) -> [NSRange] {
        guard range.length > target else { return [range] }
        var result: [NSRange] = []
        var start = range.location
        while NSMaxRange(range) - start > target {
            var cutAt = start + target
            let floor = start + target - 400
            var i = cutAt
            while i > floor, ![0x0A, 0x20].contains(text.character(at: i - 1)) { i -= 1 }
            if i > floor { cutAt = i }
            let composed = text.rangeOfComposedCharacterSequence(at: min(cutAt, NSMaxRange(range) - 1))
            if composed.location < cutAt, composed.location > start { cutAt = composed.location }
            result.append(NSRange(location: start, length: cutAt - start))
            start = cutAt
            while start < NSMaxRange(range), [0x0A, 0x20].contains(text.character(at: start)) { start += 1 }
        }
        if start < NSMaxRange(range) { result.append(NSRange(location: start, length: NSMaxRange(range) - start)) }
        return result
    }
}
