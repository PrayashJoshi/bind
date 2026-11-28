import SwiftUI

/// Group of passages cited by an assistant message.
public struct ChatCitedSources: Sendable {
    public struct Passage: Identifiable, Sendable {
        public let id: Int
        public let anchor: CitationAnchor
    }

    public struct Document: Identifiable, Sendable {
        public let id: String
        public let title: String
        public var passages: [Passage]
    }

    public let documents: [Document]

    public var passageCount: Int {
        documents.reduce(0) { $0 + $1.passages.count }
    }

    public init(
        markdown: String,
        resolve: (URL) -> (itemId: String, anchor: CitationAnchor)?,
        title: (String) -> String?
    ) {
        var seen = Set<Int>()
        var docs: [Document] = []
        let ns = markdown as NSString
        let patterns = ["bind:([0-9]+)\\b", "oak:([0-9]+)\\b"]
        for pat in patterns {
            guard let re = try? NSRegularExpression(pattern: pat) else { continue }
            for m in re.matches(in: markdown, range: NSRange(location: 0, length: ns.length)) {
                guard let n = Int(ns.substring(with: m.range(at: 1))), seen.insert(n).inserted,
                      let url = URL(string: "bind:\(n)"), let (itemId, anchor) = resolve(url) else { continue }
                let passage = Passage(id: n, anchor: anchor)
                if let index = docs.firstIndex(where: { $0.id == itemId }) {
                    docs[index].passages.append(passage)
                } else {
                    docs.append(Document(id: itemId, title: title(itemId) ?? "Untitled", passages: [passage]))
                }
            }
        }
        self.documents = docs
    }
}

/// Expandable cited-passages footer pill below assistant prose.
public struct ChatSourcesPill: View {
    public let sources: ChatCitedSources
    public var onOpen: (String, CitationAnchor) -> Void

    @State private var isPresented = false
    @State private var isHovered = false

    public init(sources: ChatCitedSources, onOpen: @escaping (String, CitationAnchor) -> Void) {
        self.sources = sources
        self.onOpen = onOpen
    }

    public var body: some View {
        Button {
            isPresented.toggle()
        } label: {
            HStack(spacing: 5) {
                Image(systemName: "doc.text")
                    .font(.system(size: 11))
                Text("Sources")
                    .font(.system(size: 11.5, weight: .medium))
                Text("\(sources.passageCount)")
                    .font(.system(size: 11))
                    .foregroundStyle(.tertiary)
            }
            .foregroundStyle(.secondary)
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(
                Capsule().fill(isHovered ? BindStyle.Color.hover : BindStyle.Color.pressed)
            )
            .overlay(
                Capsule().stroke(BindStyle.Color.hairline, lineWidth: 1)
            )
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .popover(isPresented: $isPresented, arrowEdge: .bottom) {
            popoverList
        }
    }

    private var popoverList: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                ForEach(sources.documents) { doc in
                    VStack(alignment: .leading, spacing: 6) {
                        Text(doc.title)
                            .font(.system(size: 12, weight: .semibold))
                            .lineLimit(2)
                        ForEach(doc.passages) { passage in
                            Button {
                                isPresented = false
                                onOpen(doc.id, passage.anchor)
                            } label: {
                                PassageRow(anchor: passage.anchor)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            }
            .padding(12)
        }
        .frame(width: 300)
        .frame(maxHeight: 380)
    }
}

private struct PassageRow: View {
    let anchor: CitationAnchor
    @State private var isHovered = false

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(CitationHoverCard.locationLabel(for: anchor))
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(.secondary)
            if let text = anchor.text, !text.isEmpty {
                Text(text)
                    .font(.system(size: 12))
                    .foregroundStyle(.primary)
                    .lineLimit(2)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(6)
        .background(
            RoundedRectangle(cornerRadius: 6)
                .fill(isHovered ? BindStyle.Color.hover : Color.clear)
        )
        .contentShape(Rectangle())
        .onHover { isHovered = $0 }
    }
}
