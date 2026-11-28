import AppKit
import UniformTypeIdentifiers

/// A mark as text for a note: its quote as a block quote, ending with a link back to its place.
///
///     > A recursive method must have a base case
///     > — [[Algorithms.pdf#page=41]]
///
/// Copy as Quote and dragging a Marks tab row carry the same text, plus the mark's id under Bind's own type. When that
/// text lands in a note, the note's paragraph is attached to the mark (`mark_attachment`).
///
/// MVP: the link names the page or the heading, not the exact mark; a crop carries its words, not its picture.
nonisolated enum MarkClip {
    static let type = NSPasteboard.PasteboardType("com.bind.mark-quote")

    struct Payload: Codable, Equatable {
        let markID: UUID
        let text: String
    }

    /// `name`: the source as a link names it (`SourceNameIndex.linkTarget`): `Algorithms.pdf`, `Recursion notes`.
    static func text(quote: String, anchor: Anchor, name: String) -> String {
        var link = name
        if let page = anchor.pageIndex {
            link += "#page=\(page + 1)"                      // LinkParser's page is the 1-based position, not the label
        } else if let heading = heading(anchor).map(clean), !heading.isEmpty {
            link += "#\(heading)"
        }
        let lines = quote.trimmingCharacters(in: .whitespacesAndNewlines)
            .components(separatedBy: .newlines)
            .map { "> " + $0.replacingOccurrences(of: "[[", with: "\\[\\[") }    // a quoted `[[` must not start a link
        return (lines + ["> — [[\(clean(link))]]"]).joined(separator: "\n")
    }

    private static func heading(_ anchor: Anchor) -> String? {
        for case let .headingPath(path) in anchor.selectors { return path.last }
        return nil
    }

    /// What would end the link early or split it: brackets and pipes.
    private static func clean(_ text: String) -> String {
        text.replacingOccurrences(of: "[", with: "").replacingOccurrences(of: "]", with: "").replacingOccurrences(of: "|", with: "-")
    }

    @MainActor static func text(for mark: MarkRecord) -> String {
        let name = SourceNameIndex.shared.source(id: mark.sourceID).map(SourceNameIndex.shared.linkTarget(for:)) ?? "Untitled"
        return text(quote: mark.quote, anchor: mark.anchor, name: name)
    }

    @MainActor static func copy(_ mark: MarkRecord, to pasteboard: NSPasteboard = .general) {
        let text = text(for: mark)
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
        if let data = try? JSONEncoder().encode(Payload(markID: mark.id, text: text)) { pasteboard.setData(data, forType: type) }
    }

    /// For a Marks tab row's drag.
    @MainActor static func itemProvider(for mark: MarkRecord) -> NSItemProvider {
        let text = text(for: mark)
        let provider = NSItemProvider(object: text as NSString)
        if let data = try? JSONEncoder().encode(Payload(markID: mark.id, text: text)) {
            provider.registerDataRepresentation(forTypeIdentifier: type.rawValue, visibility: .ownProcess) { done in
                done(data, nil)
                return nil
            }
        }
        return provider
    }

    /// The mark whose text was just put in at `inserted`, if a pasteboard (the last paste or drop) carries it.
    static func payload(matching inserted: String, on pasteboards: [NSPasteboard]) -> Payload? {
        let landed = inserted.trimmingCharacters(in: .whitespacesAndNewlines)
        guard landed.hasPrefix(">"), landed.contains("— [[") else { return nil }
        for pasteboard in pasteboards {
            guard let data = pasteboard.data(forType: type), let payload = try? JSONDecoder().decode(Payload.self, from: data) else { continue }
            if landed.contains(payload.text.trimmingCharacters(in: .whitespacesAndNewlines)) { return payload }
        }
        return nil
    }
}
