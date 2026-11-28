import AppKit
import SwiftUI

/// Stand-in for kinds without a reader yet: shows the kind and the file name.
@MainActor
final class PlaceholderSurface: DocumentSurface {
    let sourceID: UUID
    let viewController: NSViewController
    let selection = AsyncStream<SelectionSnapshot?> { $0.finish() }

    init(sourceID: UUID, kind: DocumentKind, name: String) {
        self.sourceID = sourceID
        viewController = NSHostingController(rootView:
            VStack(spacing: 4) {
                Text(name).font(BindStyle.Font.tab)
                Text(kind.rawValue).font(.caption)
            }
            .foregroundStyle(.tertiary)
            .frame(maxWidth: .infinity, maxHeight: .infinity))
    }

    func reveal(_ anchor: Anchor, flash: Bool) {}
    func setDecorations(_ decorations: [Decoration]) {}
    func readingPosition() -> ReadingPosition { .text(utf16Offset: 0) }
    func restore(_ position: ReadingPosition) {}
    func focus() {}
    func prepareForClose() async {}
}
