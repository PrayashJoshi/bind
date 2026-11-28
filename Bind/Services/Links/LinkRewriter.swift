import Foundation

/// A file whose name changed and whose links haven't followed yet. Written by a trigger with the name change.
nonisolated struct PendingRenameRecord: Sendable, Hashable, Identifiable {
    let sourceID: UUID
    let oldName: String
    let oldExt: String?
    let newName: String
    let newExt: String?
    var isDeferred = false

    var id: UUID { sourceID }
    private func fileName(_ name: String, _ ext: String?) -> String { ext.flatMap { $0.isEmpty ? nil : "\(name).\($0)" } ?? name }
    var oldFileName: String { fileName(oldName, oldExt) }
    var newFileName: String { fileName(newName, newExt) }
    var oldKeys: [String] { [LinkKey.make(oldName), LinkKey.make(oldFileName)] }
}

/// One replacement as it ended up in a note: `written` starts at `location` in the new text. Enough to reverse it.
nonisolated struct RepairSpan: Codable, Sendable, Hashable {
    let location: Int
    let written: String
    let original: String
}

/// Rewrites links in text, with no I/O. Links are found by `LinkParser` in the text it is handed, never from stored
/// offsets, so code and fences are skipped and a note edited since indexing is still right.
nonisolated enum LinkRewriter {
    /// `decide` gets the link, its rename and the target that keeps its form, and returns what to write, or nil.
    static func edits(in text: String, applying renames: [PendingRenameRecord],
                      decide: (ParsedLink, PendingRenameRecord, String) -> String?) -> [QuickNote.TextEdit] {
        let ns = text as NSString
        return LinkParser.links(in: text).compactMap { link in
            guard let match = match(link.target, in: renames),
                  let replacement = decide(link, match.rename, match.natural), replacement != link.target else { return nil }
            let open = link.range.location + (link.isEmbed ? 3 : 2)
            let found = ns.range(of: link.target, options: .literal, range: NSRange(location: open, length: NSMaxRange(link.range) - open))
            return found.location == NSNotFound ? nil : QuickNote.TextEdit(range: found, text: replacement)
        }
    }

    /// The rename a typed target's last part names, and the target with only that part changed.
    /// `Old` stays bare, `Old.pdf` keeps an extension, `Folder/Old` keeps its folders.
    static func match(_ target: String, in renames: [PendingRenameRecord]) -> (rename: PendingRenameRecord, natural: String)? {
        let slash = target.lastIndex(of: "/")
        let last = LinkKey.make(slash.map { String(target[target.index(after: $0)...]) } ?? target)
        let folders = slash.map { String(target[...$0]) } ?? ""
        let matches: [(rename: PendingRenameRecord, natural: String)] = renames.compactMap { rename in
            if last == LinkKey.make(rename.oldName) { return (rename, folders + rename.newName) }
            if last == LinkKey.make(rename.oldFileName) { return (rename, folders + rename.newFileName) }
            return nil
        }
        return matches.count == 1 ? matches[0] : nil        // two files that had this name: no telling which it meant
    }

    static func rewrite(_ text: String, applying renames: [PendingRenameRecord],
                        decide: (ParsedLink, PendingRenameRecord, String) -> String? = { _, _, natural in natural }) -> (text: String, replaced: Int) {
        let found = edits(in: text, applying: renames, decide: decide)
        return (applied(found, to: text), found.count)
    }

    /// The edit that turns a plain mention into a link, or nil if the words at `range` are no longer the mention, or
    /// sit where a link can't be written (code). `[[Name]]` when the words match the target, `[[Name|words]]` otherwise.
    static func linkEdit(mentioning name: String, at range: NSRange, target: String, in text: String) -> QuickNote.TextEdit? {
        let ns = text as NSString
        guard NSMaxRange(range) <= ns.length,
              ns.substring(with: range).compare(name, options: [.caseInsensitive, .diacriticInsensitive]) == .orderedSame else { return nil }
        let words = ns.substring(with: range)
        let edit = QuickNote.TextEdit(range: range, text: words == target ? "[[\(target)]]" : "[[\(target)|\(words)]]")
        return LinkParser.links(in: applied([edit], to: text)).contains { $0.range.location == range.location } ? edit : nil
    }

    static func applied(_ edits: [QuickNote.TextEdit], to text: String) -> String {
        let result = NSMutableString(string: text)
        for edit in edits.sorted(by: { $0.range.location > $1.range.location }) { result.replaceCharacters(in: edit.range, with: edit.text) }
        return result as String
    }

    /// `edits` as they will sit in the new text. Reversing a span needs its place after every earlier edit.
    static func spans(of edits: [QuickNote.TextEdit], in text: String) -> [RepairSpan] {
        let ns = text as NSString
        var shift = 0
        return edits.sorted { $0.range.location < $1.range.location }.map { edit in
            defer { shift += (edit.text as NSString).length - edit.range.length }
            return RepairSpan(location: edit.range.location + shift, written: edit.text, original: ns.substring(with: edit.range))
        }
    }

    /// The edits reversing `spans`, skipping any whose text is no longer what was written, in a link.
    static func reversal(of spans: [RepairSpan], in text: String) -> [QuickNote.TextEdit] {
        let ns = text as NSString
        let links = LinkParser.links(in: text)
        return spans.compactMap { span in
            let range = NSRange(location: span.location, length: (span.written as NSString).length)
            guard NSMaxRange(range) <= ns.length, ns.substring(with: range) == span.written,
                  links.contains(where: { $0.range.location <= range.location && NSMaxRange(range) <= NSMaxRange($0.range) }) else { return nil }
            return QuickNote.TextEdit(range: range, text: span.original)
        }
    }
}

/// What a closed file's rewrite did.
nonisolated enum TextRewrite: Sendable {
    case written([RepairSpan])
    case unchanged
    case changedOnDisk
}
