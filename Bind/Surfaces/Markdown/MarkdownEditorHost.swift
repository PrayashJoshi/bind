import Combine
import MarkdownEngine
import SwiftUI

/// SwiftUI wrapper around the engine's editor. Edits leave only through `session.edit`; external changes arrive
/// through `session.text` and the engine rebuilds. There is no second sync path.
struct MarkdownEditorHost: View {
    let session: DocumentSession
    let onReady: (NSTextView) -> Void
    /// Bind's items for the right-click menu (marks), given the engine's menu.
    var onContextMenu: ((NSMenu) -> NSMenu)?
    /// Each completed edit, exactly (the engine leaves out multi-step smart input), for marks to follow.
    var onEdit: ((TextEdit) -> Void)?
    @AppStorage(MarkdownEditorHost.fullWidthKey) private var fullWidth = false
    /// Bumped when one of this note's links changes answer, so the engine re-reads the resolver and restyles.
    @State private var linkGeneration = 0
    @State private var liveLinks: Set<String>?
    // `[[` autocomplete
    @State private var inline: WikiLinkSelection?
    @State private var embedMode = false                    // `![[` offers images and writes an embed
    @State private var pickerIsOpen = false                 // the engine routes ↑↓ ↩ ⇥ Esc here only while this is on
    @State private var caret = CGRect.zero
    @State private var highlighted = 0
    @State private var replacement: InlineReplacementRequest?

    static let fullWidthKey = "bind.markdown.fullWidth"

    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .topLeading) {
                NativeTextViewWrapper(
                    text: Binding(get: { session.text }, set: { session.edit($0) }),
                    isWikiLinkActive: $pickerIsOpen,
                    pendingInlineReplacement: $replacement,
                    configuration: MarkdownConfiguration.make(fullWidth: fullWidth, width: geo.size.width, sourceID: session.sourceID, linkGeneration: linkGeneration),
                    fontSize: 15,
                    documentId: session.sourceID.uuidString,
                    isEditable: !session.isLocked,
                    onPasteImage: pasteImage,
                    onLinkClick: { name, modifiers in
                        Task { await LinkNavigator.shared.open(name, from: session.sourceID, target: LinkTarget(modifiers: modifiers)) }
                    },
                    onCaretRectChange: { caret = $0 },
                    onTextMutation: onEdit.map { report in { mutation in
                        report(TextEdit(location: mutation.range.location, removedLength: mutation.range.length,
                                        insertedLength: (mutation.replacement as NSString).length))
                    } },
                    onBuildContextMenu: onContextMenu.map { build in { menu, _ in build(menu) } },
                    onInlineSelectionChange: inlineSelectionChanged,
                    onInlinePreviewKey: handleKey,
                    onTextViewReady: onReady
                )
                let list = candidates
                if !list.isEmpty {
                    LinkCompletionList(sources: list, highlighted: min(highlighted, list.count - 1), onPick: commit)
                        .offset(x: min(caret.minX, max(0, geo.size.width - LinkCompletionList.width - 8)), y: caret.maxY + 4)
                }
            }
        }
        .task {
            let changes = SourceNameIndex.shared.changes()   // subscribed first, so nothing slips past the first check
            await checkLinks()
            for await _ in changes { await checkLinks() }
        }
        .onReceive(picturesArrived) { _ in linkGeneration += 1 }
    }

    /// Pictures of this note that finished decoding, at most one restyle per 100 ms however many land together.
    private var picturesArrived: AnyPublisher<Notification, Never> {
        let id = session.sourceID
        return NotificationCenter.default.publisher(for: BindImageProvider.decoded)
            .filter { $0.userInfo?[BindImageProvider.noteKey] as? UUID == id }
            .throttle(for: .milliseconds(100), scheduler: DispatchQueue.main, latest: true)
            .eraseToAnyPublisher()
    }

    /// Also runs when a hidden note comes back. A restyle costs far more than this check, so it is only paid
    /// for when the note would look different.
    private func checkLinks() async {
        let text = session.text, id = session.sourceID
        let live = await Task.detached(priority: .utility) { SourceNameIndex.shared.liveLinks(in: text, from: id) }.value
        if let liveLinks, liveLinks != live { linkGeneration += 1 }
        liveLinks = live
    }

    /// A pasted picture becomes `![[Pasted image ….png]]` now, and the file is stored beside the note a moment later.
    private func pasteImage(_ pasteboard: NSPasteboard) -> String? {
        guard let image = PastedImage.read(pasteboard) else { return nil }
        let id = session.sourceID, location = session.draftLocation
        Task {
            do { try await image.store(besides: id, draftLocation: location) } catch { LibraryImporter.present(error: error) }
        }
        return image.embed
    }

    // MARK: Autocomplete

    /// What is typed between the brackets, before any `|label`. Nil while the caret is outside a link or after a `#`.
    private var typed: String? {
        guard let inline else { return nil }
        var content = Substring(inline.placeholder)
        if content.hasPrefix("![[") { content = content.dropFirst(3) }
        else if content.hasPrefix("[[") { content = content.dropFirst(2) }
        if content.hasSuffix("]]") { content = content.dropLast(2) }
        let target = content.split(separator: "|", maxSplits: 1, omittingEmptySubsequences: false).first ?? ""
        return target.contains("#") ? nil : String(target)
    }

    private var candidates: [NamedSource] {
        typed.map { SourceNameIndex.shared.complete($0, limit: 8, from: session.sourceID, kind: embedMode ? .image : nil) } ?? []
    }

    private func inlineSelectionChanged(_ state: InlineSelectionState?) {
        guard let state, state.kind == .wikiLink || state.kind == .imageEmbed else { inline = nil; return }
        embedMode = state.kind == .imageEmbed
        if inline?.placeholder != state.selection.placeholder { highlighted = 0 }
        inline = state.selection
    }

    private func handleKey(_ key: InlinePreviewKey) -> Bool {
        guard inline != nil else { return false }
        let list = candidates
        switch key {
        case .moveUp, .moveDown:
            guard !list.isEmpty else { return false }
            highlighted = (highlighted + (key == .moveDown ? 1 : list.count - 1)) % list.count
            return true
        case .confirm, .confirmAndOpen:
            if list.indices.contains(highlighted) { commit(list[highlighted]); return true }
            // Nothing matches: keep what was typed (a link to a note that doesn't exist yet is valid) and step past `]]`.
            guard let name = typed?.trimmingCharacters(in: .whitespaces), !name.isEmpty else { return false }
            commit(name: name)
            return true
        case .cancel:
            inline = nil
            return true
        }
    }

    private func commit(_ source: NamedSource) {
        commit(name: SourceNameIndex.shared.linkTarget(for: source))
    }

    private func commit(name: String) {
        guard let selection = inline else { return }
        // Keep a `|label` the user already typed.
        let token = selection.placeholder
        let label = token.firstIndex(of: "|").map { String(token[$0...].dropLast(token.hasSuffix("]]") ? 2 : 0)) } ?? ""
        replacement = InlineReplacementRequest(documentId: session.sourceID.uuidString, selection: selection,
                                               storageFragment: "\(embedMode ? "!" : "")[[\(name)\(label)]]", isImageEmbedMode: embedMode)
        inline = nil
    }
}
