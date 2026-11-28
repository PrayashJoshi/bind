import Foundation

/// Whether a PDF page's own text layer can be trusted as its readable text.
///
/// MVP: one cheap signal (letters that came out one to a word) plus replacement characters. No language
/// model and no dictionary; the score is stored so the threshold can be retuned with a re-extract.
nonisolated enum PageTextQuality {
    /// Pages with less text than this are treated as scans.
    static let minimumTextCharacters = 20
    static let minimumLetterTokens = 20
    static let maxSingleLetterShare = 0.08
    static let maxReplacementShare = 0.01

    struct Verdict: Sendable, Equatable {
        /// Share of all-letter words that are one letter long (other than a, A, I). Nil when the page is near-empty
        /// or has too few words to judge.
        var score: Double?
        var isEmpty: Bool
        var isBroken: Bool
        var failing: Bool { isEmpty || isBroken }
    }

    static func check(_ text: String) -> Verdict {
        var solid = 0, replacements = 0
        var tokens = 0, singles = 0
        // The word being read: its length, whether it is all letters, and its first scalar.
        var length = 0, letters = true, first: Unicode.Scalar = " "
        func endToken() {
            guard length > 0 else { return }
            if letters {
                tokens += 1
                if length == 1, first != "a", first != "A", first != "I" { singles += 1 }
            }
            length = 0; letters = true
        }
        for scalar in text.unicodeScalars {
            let v = scalar.value
            let isSpace = v == 0x20 || (v >= 0x09 && v <= 0x0D) || v == 0xA0 || (v > 0x7F && scalar.properties.isWhitespace)
            if isSpace { endToken(); continue }
            solid += 1
            if v == 0xFFFD { replacements += 1 }
            if length == 0 { first = scalar }
            length += 1
            if letters {
                let isLetter = v < 0x80 ? ((v | 0x20) >= 0x61 && (v | 0x20) <= 0x7A) : scalar.properties.isAlphabetic
                if !isLetter { letters = false }
            }
        }
        endToken()
        if solid < minimumTextCharacters { return Verdict(score: nil, isEmpty: true, isBroken: false) }
        let score = tokens >= minimumLetterTokens ? Double(singles) / Double(tokens) : nil
        let broken = (score ?? 0) > maxSingleLetterShare || Double(replacements) / Double(solid) > maxReplacementShare
        return Verdict(score: score, isEmpty: false, isBroken: broken)
    }
}
