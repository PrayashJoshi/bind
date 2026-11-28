import Foundation

/// HTML → text off-main (`XMLDocument` tidy), then split like plain text. Positions are into the extracted text.
nonisolated struct HTMLPassageExtractor: PassageExtractor {
    let version = 2

    func extract(_ source: SourceRecord, url: URL) async throws -> [ExtractedPassage] {
        let data = try Data(contentsOf: url)
        let text = Self.text(fromHTML: data)
        return Extractors.passages(of: text as NSString, in: NSRange(location: 0, length: (text as NSString).length), heading: nil)
    }

    static func text(fromHTML data: Data) -> String {
        guard let doc = try? XMLDocument(data: data, options: [.documentTidyHTML, .nodeLoadExternalEntitiesNever]) else { return "" }
        for node in (try? doc.nodes(forXPath: "//script | //style")) ?? [] { node.detach() }
        return doc.rootElement()?.stringValue ?? ""
    }
}
