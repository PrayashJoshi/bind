import Foundation

/// Safe conversion of user text to FTS5 `MATCH` expressions. Raw user text never reaches `MATCH`.
nonisolated enum FTSQuery {
    /// Word tokens (letters and digits), each double-quoted, joined by spaces (implicit AND); the last token
    /// gets `*` (prefix search) when it is at least 3 characters. Nil when the query has no tokens.
    static func match(_ query: String) -> String? {
        let tokens = query.split(whereSeparator: { !($0.isLetter || $0.isNumber) }).map(String.init)
        guard !tokens.isEmpty else { return nil }
        var parts = tokens.map { "\"" + $0.replacingOccurrences(of: "\"", with: "\"\"") + "\"" }
        if let last = tokens.last, last.count >= 3 { parts[parts.count - 1] += "*" }
        return parts.joined(separator: " ")
    }

    /// The words of `text` as one exact phrase in the passage body, not its heading. Nil when it has no words.
    static func phrase(_ text: String) -> String? {
        let tokens = text.split(whereSeparator: { !($0.isLetter || $0.isNumber) })
        guard !tokens.isEmpty else { return nil }
        return "text : \"" + tokens.joined(separator: " ") + "\""
    }

    /// For symbol-heavy words such as `foo_bar` or `a.b()`: the raw word as one quoted trigram phrase (≥ 3 characters).
    static func codeSubstring(_ query: String) -> String? {
        let symbols = Set("_.(){}[]<>:;=/\\#$@->+*&|!?,'\"")
        guard let word = query.split(whereSeparator: \.isWhitespace).first(where: { w in w.count >= 3 && w.contains(where: symbols.contains) })
        else { return nil }
        return "\"" + String(word).replacingOccurrences(of: "\"", with: "\"\"") + "\""
    }
}
