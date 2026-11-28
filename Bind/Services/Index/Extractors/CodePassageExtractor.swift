import Foundation

/// Source files: 60-line windows with a 10-line overlap; the heading is the file's path.
nonisolated struct CodePassageExtractor: PassageExtractor {
    let version = 2
    static let window = 60, overlap = 10, maxBytes = 2_000_000, maxLine = 5_000

    func extract(_ source: SourceRecord, url: URL) async throws -> [ExtractedPassage] {
        let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        guard size <= Self.maxBytes else { return [] }
        let text = try Extractors.readText(url)
        return Self.windows(text, path: source.relPath ?? source.name)
    }

    static func windows(_ text: String, path: String) -> [ExtractedPassage] {
        let ns = text as NSString
        var lineStarts: [Int] = []
        var location = 0
        while location < ns.length {
            let line = ns.lineRange(for: NSRange(location: location, length: 0))
            if line.length > maxLine { return [] }                  // minified
            lineStarts.append(line.location)
            location = NSMaxRange(line)
        }
        var result: [ExtractedPassage] = []
        var first = 0
        while first < lineStarts.count {
            let last = min(first + window, lineStarts.count)
            let start = lineStarts[first]
            var end = last < lineStarts.count ? lineStarts[last] : ns.length
            while end > start, [0x0A, 0x0D].contains(ns.character(at: end - 1)) { end -= 1 }
            if end > start {
                let slice = ns.substring(with: NSRange(location: start, length: end - start))
                if !slice.allSatisfy(\.isWhitespace) {
                    result.append(ExtractedPassage(pageIndex: nil, heading: path, start: start, end: end, text: slice))
                }
            }
            if last == lineStarts.count { break }
            first += window - overlap
        }
        return result
    }
}
