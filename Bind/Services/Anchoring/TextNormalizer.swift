import Foundation

/// Normalized text plus the maps back to raw UTF-16 offsets. All anchor math is UTF-16.
nonisolated public struct NormalizedText: @unchecked Sendable {
    public enum Profile: Sendable { case prose, pdf }

    public let text: String
    public let utf16: NSString
    /// `toRaw[i]`: raw UTF-16 start of the source run of normalized unit `i`.
    public let toRaw: [Int]
    /// `rawEnd[i]`: raw UTF-16 end of that run (for mapping the end of a match).
    public let rawEnd: [Int]

    /// Raw range covering normalized range `r`.
    public func rawRange(_ r: NSRange) -> NSRange {
        guard r.length > 0, NSMaxRange(r) <= toRaw.count else { return NSRange(location: NSNotFound, length: 0) }
        let start = toRaw[r.location]
        return NSRange(location: start, length: rawEnd[NSMaxRange(r) - 1] - start)
    }
}

nonisolated public enum TextNormalizer {
    /// `.prose`: NFC, whitespace runs → one space, soft hyphens removed.
    /// `.pdf`: also joins a hyphen at a line end when a lowercase letter follows.
    public static func normalize(_ raw: String, profile: NormalizedText.Profile) -> NormalizedText {
        let scalars = Array(raw.unicodeScalars)
        var out: [UInt16] = []
        var toRaw: [Int] = [], rawEnd: [Int] = []
        out.reserveCapacity(raw.utf16.count)
        toRaw.reserveCapacity(raw.utf16.count)
        rawEnd.reserveCapacity(raw.utf16.count)

        // Raw UTF-16 offset of each scalar boundary.
        var offsets = [Int](repeating: 0, count: scalars.count + 1)
        var o = 0
        for (i, s) in scalars.enumerated() { offsets[i] = o; o += s.value > 0xFFFF ? 2 : 1 }
        offsets[scalars.count] = o

        func emit(_ units: some Sequence<UInt16>, _ start: Int, _ end: Int) {
            for u in units { out.append(u); toRaw.append(start); rawEnd.append(end) }
        }

        var i = 0
        while i < scalars.count {
            let s = scalars[i]
            if s.value == 0xAD { i += 1; continue }                      // soft hyphen
            if s.properties.isWhitespace {
                var j = i
                while j < scalars.count, scalars[j].properties.isWhitespace || scalars[j].value == 0xAD { j += 1 }
                emit([0x20], offsets[i], offsets[j])
                i = j
                continue
            }
            if profile == .pdf, s.value == 0x2D {                         // "-"
                var j = i + 1, sawNewline = false
                while j < scalars.count, scalars[j].properties.isWhitespace {
                    if scalars[j].value == 0x0A || scalars[j].value == 0x0D { sawNewline = true }
                    j += 1
                }
                if sawNewline, j < scalars.count, scalars[j].properties.isLowercase, scalars[j].properties.isAlphabetic {
                    i = j                                                  // drop hyphen + line break
                    continue
                }
            }
            if s.value < 0x80 {
                emit([UInt16(s.value)], offsets[i], offsets[i + 1])
                i += 1
                continue
            }
            // Base scalar plus any combining marks → NFC as one unit.
            var j = i + 1
            while j < scalars.count, scalars[j].properties.canonicalCombiningClass.rawValue != 0 { j += 1 }
            var segment = String.UnicodeScalarView()
            segment.append(contentsOf: scalars[i..<j])
            emit(String(segment).precomposedStringWithCanonicalMapping.utf16, offsets[i], offsets[j])
            i = j
        }
        let text = String(decoding: out, as: UTF16.self)
        return NormalizedText(text: text, utf16: text as NSString, toRaw: toRaw, rawEnd: rawEnd)
    }
}
