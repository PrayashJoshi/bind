import SwiftUI

/// Rich hover card shown when the cursor dwells on a citation chip in the chat.
public struct CitationHoverCard: View {
    public let anchor: CitationAnchor

    public init(anchor: CitationAnchor) {
        self.anchor = anchor
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            locationChip

            if let quote = anchor.text, !quote.isEmpty {
                HStack(alignment: .top, spacing: 6) {
                    RoundedRectangle(cornerRadius: 1)
                        .fill(Color.accentColor.opacity(0.6))
                        .frame(width: 2.5)
                    Text(quote)
                        .font(.system(size: 12))
                        .foregroundStyle(.primary)
                        .lineSpacing(2)
                        .lineLimit(8)
                        .fixedSize(horizontal: false, vertical: true)
                }
            } else if anchor.heading == nil {
                Text("Jump to source")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }
        }
        .padding(10)
        .frame(width: 280, alignment: .leading)
    }

    private var locationChip: some View {
        HStack(spacing: 5) {
            Image(systemName: locationIcon)
                .font(.system(size: 10, weight: .semibold))
            Text(locationLabel)
                .font(.system(size: 11, weight: .semibold))
                .lineLimit(1)
        }
        .foregroundStyle(.secondary)
    }

    private var locationLabel: String {
        Self.locationLabel(for: anchor)
    }

    public static func locationLabel(for anchor: CitationAnchor) -> String {
        if let page = anchor.printedPage { return "p. \(page)" }
        if let heading = anchor.heading, !heading.isEmpty { return heading }
        if let time = anchor.time { return timestamp(time) }
        return "Source"
    }

    private var locationIcon: String {
        if anchor.page != nil { return "doc.text" }
        if anchor.heading != nil { return "number" }
        if anchor.time != nil { return "clock" }
        return "quote.opening"
    }

    private static func timestamp(_ seconds: Double) -> String {
        let total = Int(seconds.rounded())
        let h = total / 3600, m = (total % 3600) / 60, s = total % 60
        return h > 0
            ? String(format: "%d:%02d:%02d", h, m, s)
            : String(format: "%d:%02d", m, s)
    }
}
