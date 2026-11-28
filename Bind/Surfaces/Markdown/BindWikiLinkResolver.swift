import Foundation
import MarkdownEngine

/// Answers the engine's "does `[[Name]]` exist?" from the in-memory name index (never the database; it runs on
/// main during styling). `generation` is the host's count of link answers changing: when it moves, SwiftUI hands
/// the engine a resolver with a new fingerprint and the note restyles. The `id` is the name; it is never written.
struct BindWikiLinkResolver: WikiLinkResolver {
    let from: UUID
    let generation: Int

    func resolve(displayName: String, range: NSRange) -> WikiLinkResolution? {
        let target = displayName.split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? displayName
        return WikiLinkResolution(id: displayName, exists: SourceNameIndex.shared.exists(target, from: from))
    }

    func fingerprint() -> AnyHashable { generation }
}
