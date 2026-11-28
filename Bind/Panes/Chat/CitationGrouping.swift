import Foundation

/// Consecutive citations to the same document on the same or adjacent pages read as one chip: "pp. 216–218"
/// instead of "p. 216 p. 217 p. 218". A run is citations with nothing but spaces or punctuation between them, in
/// one line; it becomes one link, `bind:14+15+16`, which goes to the first and whose hover lists each.
/// Only placeholder labels are grouped: a label the model wrote itself is left as it is.
nonisolated enum CitationGrouping {
    /// A passage's document and 0-based page, or nil when it doesn't resolve.
    typealias Resolve = (Int) -> (itemId: String, page: Int?)?

    private static let link = try! NSRegularExpression(pattern: #"\[\$\{(?:BIND|OAK)-SOURCE\}\]\((?:bind|oak):(\d+)\)"#)
    private static let gap = CharacterSet.whitespaces.union(.punctuationCharacters)

    static func group(_ markdown: String, resolve: Resolve) -> String {
        guard markdown.contains("-SOURCE}](") else { return markdown }
        let text = markdown as NSString
        let matches = link.matches(in: markdown, range: NSRange(location: 0, length: text.length))
        guard matches.count > 1 else { return markdown }

        struct Run { var range: NSRange; var ids: [Int]; var itemId: String; var pages: ClosedRange<Int> }
        var runs: [Run] = []
        for match in matches {
            guard let id = Int(text.substring(with: match.range(at: 1))),
                  let found = resolve(id), let page = found.page else { runs.append(Run(range: match.range, ids: [], itemId: "", pages: 0...0)); continue }
            if var last = runs.last, !last.ids.isEmpty, last.itemId == found.itemId,
               page >= last.pages.lowerBound - 1, page <= last.pages.upperBound + 1,
               Self.onlyGap(text.substring(with: NSRange(location: NSMaxRange(last.range), length: match.range.location - NSMaxRange(last.range)))) {
                last.range = NSRange(location: last.range.location, length: NSMaxRange(match.range) - last.range.location)
                if !last.ids.contains(id) { last.ids.append(id) }
                last.pages = min(last.pages.lowerBound, page)...max(last.pages.upperBound, page)
                runs[runs.count - 1] = last
            } else {
                runs.append(Run(range: match.range, ids: [id], itemId: found.itemId, pages: page...page))
            }
        }
        let out = NSMutableString(string: markdown)
        for run in runs.reversed() where run.ids.count > 1 {
            out.replaceCharacters(in: run.range, with: "[${BIND-SOURCE}](bind:\(run.ids.map(String.init).joined(separator: "+")))")
        }
        return out as String
    }

    private static func onlyGap(_ between: String) -> Bool {
        between.unicodeScalars.allSatisfy { gap.contains($0) }
    }

    /// A grouped chip's label from its passages' anchors: "pp. 216–218", or "p. 216" when they share a page.
    static func label(_ anchors: [CitationAnchor]) -> String? {
        let paged = anchors.filter { $0.page != nil }
        guard let first = paged.min(by: { $0.page! < $1.page! }), let last = paged.max(by: { $0.page! < $1.page! }),
              let from = first.printedPage, let to = last.printedPage else { return nil }
        return from == to ? "p. \(from)" : "pp. \(from)\u{2013}\(to)"
    }
}
