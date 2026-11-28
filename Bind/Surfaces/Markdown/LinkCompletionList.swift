import SwiftUI

/// The `[[` picker: up to 8 names, the highlighted one chosen with ↩ or ⇥. The engine reports where and what;
/// this only draws (the pattern of the engine demo's directive picker).
struct LinkCompletionList: View {
    let sources: [NamedSource]
    let highlighted: Int
    let onPick: (NamedSource) -> Void

    static let width: CGFloat = 340

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(sources.enumerated()), id: \.element.id) { index, source in
                HStack(spacing: 6) {
                    Text(source.name).lineLimit(1).layoutPriority(1)
                    if let ext = source.ext, !ext.isEmpty { Text(ext).foregroundStyle(.secondary) }
                    Spacer(minLength: 8)
                    if !source.path.isEmpty {
                        Text(source.path).foregroundStyle(.secondary).lineLimit(1).truncationMode(.head)
                    }
                }
                .font(.callout)
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(index == highlighted ? Color.accentColor.opacity(0.18) : .clear, in: RoundedRectangle(cornerRadius: 5))
                .contentShape(Rectangle())
                .onTapGesture { onPick(source) }
            }
        }
        .padding(4)
        .frame(width: Self.width, alignment: .leading)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(.separator))
        .shadow(radius: 12, y: 4)
    }
}
