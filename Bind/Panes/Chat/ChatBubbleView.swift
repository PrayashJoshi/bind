import AppKit
import SwiftUI
import BindMarkdownUI

/// Equatable chat message bubble for user and assistant messages.
public struct ChatBubbleView: View, Equatable {
    public let turn: Turn
    public var resolveCitation: ((URL) -> (itemId: String, anchor: CitationAnchor)?)?
    public var onOpenCitation: ((String, CitationAnchor) -> Void)?
    public var markdownTheme: MarkdownTheme = .bind()
    public var sourceTitle: ((String) -> String?)?
    /// For a small card: the footer rows go, and Copy floats over the corner on hover instead of holding a row.
    public var compact = false

    public static func == (lhs: ChatBubbleView, rhs: ChatBubbleView) -> Bool {
        lhs.turn == rhs.turn
    }

    @State private var isHovered = false
    @State private var isCopyHovered = false
    @State private var showCopied = false

    public init(
        turn: Turn,
        resolveCitation: ((URL) -> (itemId: String, anchor: CitationAnchor)?)? = nil,
        onOpenCitation: ((String, CitationAnchor) -> Void)? = nil,
        markdownTheme: MarkdownTheme = .bind(),
        sourceTitle: ((String) -> String?)? = nil,
        compact: Bool = false
    ) {
        self.compact = compact
        self.turn = turn
        self.resolveCitation = resolveCitation
        self.onOpenCitation = onOpenCitation
        self.markdownTheme = markdownTheme
        self.sourceTitle = sourceTitle
    }

    public var body: some View {
        if turn.role != .system {
            if turn.role == .user {
                userBubbleRow
            } else {
                assistantTurnRow
            }
        }
    }

    // MARK: - User Bubble Row (Right-aligned, Copy button to the left)

    private var userBubbleRow: some View {
        HStack(alignment: .bottom, spacing: 6) {
            Spacer(minLength: 40)

            // Action button (Copy) placed to the left of the user bubble so height never changes
            if !turn.content.isEmpty && !turn.isStreaming {
                copyButton
                    .opacity(isHovered || showCopied ? 1 : 0)
                    .allowsHitTesting(isHovered || showCopied)
                    .animation(BindStyle.Motion.fast, value: isHovered)
            }

            VStack(alignment: .trailing, spacing: 4) {
                if !turn.attachments.isEmpty {
                    userAttachmentsView
                }
                messageContent
            }
            .contentShape(Rectangle())
            .onHover { isHovered = $0 }
        }
    }

    // MARK: - Assistant Turn Row (Left-aligned, Copy button at bottom with fixed height)

    private var assistantTurnRow: some View {
        HStack(alignment: .top) {
            VStack(alignment: .leading, spacing: 4) {
                messageContent

                // Cited sources footer for assistant turn
                if compact {
                    EmptyView()
                } else if let sources = citedSources {
                    ChatSourcesPill(sources: sources) { itemId, anchor in
                        onOpenCitation?(itemId, anchor)
                    }
                    .padding(.top, 2)
                } else if isSubstantialReply {
                    modelKnowledgeNote
                        .padding(.top, 2)
                }

                // Error indicator
                if let error = turn.error {
                    HStack(spacing: 4) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.caption2)
                            .foregroundStyle(.red)
                        Text(error)
                            .font(.caption2)
                            .foregroundStyle(.red)
                    }
                }

                // Action buttons (Copy) — constant reserved frame so no layout shift occurs
                if !compact && !turn.content.isEmpty && !turn.isStreaming {
                    HStack(spacing: 4) {
                        copyButton
                            .opacity(isHovered || showCopied ? 1 : 0)
                            .allowsHitTesting(isHovered || showCopied)
                            .animation(BindStyle.Motion.fast, value: isHovered)
                    }
                    .frame(height: 20)
                }
            }
            .overlay(alignment: .bottomTrailing) {
                if compact && !turn.content.isEmpty && !turn.isStreaming {
                    copyButton
                        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 4))
                        .opacity(isHovered || showCopied ? 1 : 0)
                        .allowsHitTesting(isHovered || showCopied)
                        .animation(BindStyle.Motion.fast, value: isHovered)
                }
            }
            .contentShape(Rectangle())
            .onHover { isHovered = $0 }

            Spacer(minLength: 4)
        }
    }

    // MARK: - Copy Button

    private var copyButton: some View {
        Button {
            copyContent()
        } label: {
            HStack(spacing: 3) {
                Image(systemName: showCopied ? "checkmark" : "square.on.square")
                    .font(.system(size: 11))
                Text(showCopied ? "Copied" : "Copy")
                    .font(.system(size: 10.5))
            }
            .foregroundStyle(showCopied ? .green : .secondary)
            .padding(.horizontal, 6)
            .padding(.vertical, 3)
            .background(
                RoundedRectangle(cornerRadius: 4)
                    .fill(isCopyHovered ? BindStyle.Color.hover : Color.clear)
            )
        }
        .buttonStyle(.plain)
        .onHover { isCopyHovered = $0 }
    }

    // MARK: - Message Content

    @ViewBuilder
    private var messageContent: some View {
        if turn.role == .assistant {
            // Assistant Turn: Full width, left-aligned, no bubble background
            StreamingMarkdownView(
                markdown: groupedCitations(linkifyBareCitations(citableMarkdown)),
                theme: citationAware(markdownTheme),
                isStreaming: turn.isStreaming,
                showsTypingDot: turn.isStreaming,
                onOpenURL: { url in
                    guard let (itemId, anchor) = resolveCitation?(url) else { return false }
                    onOpenCitation?(itemId, anchor)
                    return true
                },
                linkPreview: { url, label in
                    let anchors = citationAnchors(url)
                    guard let first = anchors.first else { return nil }
                    guard anchors.count > 1 else { return AnyView(CitationHoverCard(anchor: first)) }
                    // A grouped chip lists each passage it stands for.
                    return AnyView(VStack(alignment: .leading, spacing: 0) {
                        ForEach(Array(anchors.enumerated()), id: \.offset) { index, anchor in
                            if index > 0 { Divider() }
                            CitationHoverCard(anchor: anchor)
                        }
                    })
                }
            )
            .padding(.vertical, 2)
        } else {
            // User Bubble: Right-aligned, background BindStyle.Color.pressed, radius 12pt
            if !turn.content.isEmpty {
                Text(turn.content)
                    .font(.system(size: markdownTheme.bodyFont.pointSize))
                    .textSelection(.enabled)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .background(
                        RoundedRectangle(cornerRadius: 12)
                            .fill(BindStyle.Color.pressed)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 12)
                            .stroke(BindStyle.Color.hairline, lineWidth: 1)
                    )
                    .foregroundStyle(.primary)
            }
        }
    }

    // MARK: - User Attachments

    private var userAttachmentsView: some View {
        HStack(spacing: 6) {
            ForEach(turn.attachments) { att in
                if att.type == .imageCapture, let data = att.imageData, let img = NSImage(data: data) {
                    Image(nsImage: img)
                        .resizable()
                        .scaledToFit()
                        .frame(maxWidth: 160, maxHeight: 120)
                        .clipShape(RoundedRectangle(cornerRadius: 8))
                        .overlay(
                            RoundedRectangle(cornerRadius: 8)
                                .stroke(BindStyle.Color.hairline, lineWidth: 1)
                        )
                } else {
                    HStack(spacing: 4) {
                        Image(systemName: att.type == .textSelection ? "text.quote" : "photo")
                            .font(.system(size: 10))
                        Text(att.label)
                            .font(.system(size: 11, weight: .medium))
                            .lineLimit(1)
                    }
                    .padding(.horizontal, 6)
                    .padding(.vertical, 3)
                    .background(
                        RoundedRectangle(cornerRadius: 6)
                            .fill(BindStyle.Color.hover)
                    )
                    .foregroundStyle(.secondary)
                }
            }
        }
    }

    // MARK: - Citations

    /// The reply with every citation form the model bends made into a well-formed link.
    private var citableMarkdown: String {
        let repaired = StreamingMarkdownSanitizer.repairCitations(turn.content)
        guard let resolveCitation else { return repaired }
        return StreamingMarkdownSanitizer.linkBareCitations(repaired) { number in
            URL(string: "bind:\(number)").flatMap(resolveCitation) != nil
        }
    }

    /// Short replies and tool confirmations make no claims worth labelling.
    private var isSubstantialReply: Bool {
        turn.role == .assistant && !turn.isStreaming && turn.error == nil
            && turn.content.trimmingCharacters(in: .whitespacesAndNewlines).count >= Self.substantialReplyLength
    }

    private static let substantialReplyLength = 280

    /// Decided by the app from whether any citation resolved, so the model can't talk its way out of it.
    private var modelKnowledgeNote: some View {
        Text("Model knowledge")
            .font(.system(size: 10.5))
            .foregroundStyle(.tertiary)
            .help("From model knowledge, not checked against a source")
    }

    private var citedSources: ChatCitedSources? {
        guard turn.role == .assistant, !turn.isStreaming, let resolveCitation else { return nil }
        let markdown = citableMarkdown
        guard markdown.contains("bind:") || markdown.contains("oak:") else { return nil }
        let sources = ChatCitedSources(
            markdown: markdown,
            resolve: resolveCitation,
            title: { sourceTitle?($0) }
        )
        return sources.passageCount > 0 ? sources : nil
    }

    private func citationAware(_ theme: MarkdownTheme) -> MarkdownTheme {
        guard let resolveCitation else { return theme }
        var t = theme
        t.citationLabel = { destination in
            guard let url = URL(string: destination) else { return "" }
            let ids = CitationAnchor.sourceIDs(in: url)
            if ids.count > 1 {
                let anchors = ids.compactMap { URL(string: "bind:\($0)").flatMap(resolveCitation)?.anchor }
                if let label = CitationGrouping.label(anchors) { return label }
            }
            guard let (_, anchor) = resolveCitation(url) else { return "" }
            return CitationHoverCard.locationLabel(for: anchor)
        }
        return t
    }

    /// Every passage a citation link stands for: one, or each of a grouped run.
    private func citationAnchors(_ url: URL) -> [CitationAnchor] {
        guard let resolveCitation else { return [] }
        let ids = CitationAnchor.sourceIDs(in: url)
        guard ids.count > 1 else { return resolveCitation(url).map { [$0.anchor] } ?? [] }
        return ids.compactMap { URL(string: "bind:\($0)").flatMap(resolveCitation)?.anchor }
    }

    /// Runs of citations to neighbouring pages of one document become one chip.
    private func groupedCitations(_ md: String) -> String {
        guard let resolveCitation else { return md }
        return CitationGrouping.group(md) { number in
            URL(string: "bind:\(number)").flatMap(resolveCitation).map { ($0.itemId, $0.anchor.page) }
        }
    }

    private func linkifyBareCitations(_ md: String) -> String {
        guard let resolveCitation, (md.contains("bind:") || md.contains("oak:")) else { return md }
        let ns = md as NSString
        guard let re = try? NSRegularExpression(pattern: "(?<!\\()(bind|oak):[0-9]+\\b") else { return md }
        let matches = re.matches(in: md, range: NSRange(location: 0, length: ns.length))
        guard !matches.isEmpty else { return md }

        let out = NSMutableString(string: md)
        for m in matches.reversed() {
            if turn.isStreaming && m.range.location + m.range.length == ns.length { continue }
            let raw = ns.substring(with: m.range)
            guard let url = URL(string: raw), let (_, anchor) = resolveCitation(url) else { continue }
            out.replaceCharacters(in: m.range, with: "[\(CitationHoverCard.locationLabel(for: anchor))](\(raw))")
        }
        return out as String
    }

    private func copyContent() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(turn.content, forType: .string)
        showCopied = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
            showCopied = false
        }
    }
}
