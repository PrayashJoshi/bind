//
//  BindPreviewCardView.swift
//  Bind
//
//  Editorial preview card view component representing documents in folder grids.
//  Follows Bind's visual rules: restrained, quiet chrome, content-first, sharp borders.
//

import SwiftUI
import AppKit

public struct ScrollHoverSuppressedKey: EnvironmentKey {
    public static let defaultValue = false
}

extension EnvironmentValues {
    public var isScrollHoverSuppressed: Bool {
        get { self[ScrollHoverSuppressedKey.self] }
        set { self[ScrollHoverSuppressedKey.self] = newValue }
    }
}

public struct BindPreviewCardView: View {
    public static let gridCardSize = CGSize(width: 200, height: 160)
    /// Anything shown at this size shares the grid's cached covers.
    public static var gridCoverSize: CGSize { CGSize(width: gridCardSize.width * 2, height: gridCardSize.height * 2) }

    @Environment(\.isScrollHoverSuppressed) private var isScrollHoverSuppressed
    public let item: BindStorageItem
    public let cardSize: CGSize
    public var isSelected: Bool
    /// Gallery: how many notes embed this image. Nil elsewhere, and no caption is shown.
    public var usedInCount: Int?
    public let onSelect: (() -> Void)?
    public let onOpen: (() -> Void)?

    @State private var previewImage: NSImage?
    @State private var isHovered = false

    public init(
        item: BindStorageItem,
        cardSize: CGSize = BindPreviewCardView.gridCardSize,
        isSelected: Bool = false,
        usedInCount: Int? = nil,
        onSelect: (() -> Void)? = nil,
        onOpen: (() -> Void)? = nil
    ) {
        self.item = item
        self.cardSize = cardSize
        self.isSelected = isSelected
        self.usedInCount = usedInCount
        self.onSelect = onSelect
        self.onOpen = onOpen
    }

    public var body: some View {
        Button {
            onSelect?()
        } label: {
            VStack(alignment: .leading, spacing: 0) {
                // Cover preview area
                ZStack {
                    BindStyle.Color.pane

                    if let previewImage {
                        Image(nsImage: previewImage)
                            .resizable()
                            .aspectRatio(contentMode: .fill)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                            .clipped()
                    } else {
                        fallbackCardContent
                    }
                }
                .frame(maxWidth: .infinity)
                .frame(height: cardSize.height * 0.72)
                .clipped()

                // Divider line
                Rectangle()
                    .fill(BindStyle.Color.hairline)
                    .frame(height: 1)

                // Bottom title & metadata bar
                HStack(spacing: 6) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(item.name)
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(.primary)
                            .lineLimit(1)

                        Text(usedInCount.map { $0 == 0 ? "Not used" : "Used in \($0) note\($0 == 1 ? "" : "s")" } ?? formattedDate)
                            .font(.system(size: 10, weight: .regular))
                            .foregroundStyle(.secondary)
                    }

                    Spacer(minLength: 0)

                    if item.kind == .pdf { RecognizedBadge(sourceID: item.sourceID) }
                    Text(item.kind.rawValue.uppercased())
                        .font(BindStyle.Font.sectionHeader)
                        .tracking(BindStyle.Font.sectionHeaderTracking)
                        .foregroundStyle(.tertiary)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .frame(maxWidth: .infinity, alignment: .leading)
                .frame(height: cardSize.height * 0.28)
                .background(isHovered ? BindStyle.Color.hover : BindStyle.Color.pane)
            }
            .frame(maxWidth: .infinity)
            .frame(height: cardSize.height)
            .background(BindStyle.Color.pane)
            .overlay(
                Rectangle()
                    .strokeBorder(
                        isSelected ? BindStyle.Color.hairlineActive : (isHovered ? BindStyle.Color.hairlineActive : BindStyle.Color.hairline),
                        lineWidth: isSelected ? 2 : 1
                    )
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .simultaneousGesture(TapGesture(count: 2).onEnded {
            onOpen?()
        })
        .onHover { hovering in
            guard !isScrollHoverSuppressed else {
                if isHovered { isHovered = false }
                return
            }
            withAnimation(BindStyle.Motion.fast) {
                isHovered = hovering
            }
        }
        .task(id: item.id) {
            await loadPreview()
        }
    }

    @ViewBuilder
    private var fallbackCardContent: some View {
        VStack(spacing: 6) {
            Image(systemName: iconName)
                .font(.system(size: 24))
                .foregroundStyle(.secondary)

            Text(item.name)
                .font(.system(size: 11, weight: .regular))
                .foregroundStyle(.tertiary)
                .lineLimit(2)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 8)
        }
    }

    private var iconName: String {
        switch item.kind {
        case .markdown: return "doc.text"
        case .plainText: return "text.alignleft"
        case .pdf: return "doc.richtext"
        case .html: return "chevron.left.forwardslash.chevron.right"
        case .excalidraw: return "pencil.and.scribble"
        case .home: return "house"
        case .library: return "folder"
        case .artifact: return "cube"
        case .settings: return "gearshape"
        case .untitled, .other: return "doc"
        case .image: return "photo"
        case .code: return "chevron.left.forwardslash.chevron.right"
        case .web: return "link"
        }
    }

    private static let dateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateStyle = .short
        formatter.timeStyle = .none
        return formatter
    }()

    private var formattedDate: String {
        Self.dateFormatter.string(from: item.updatedAt)
    }

    private func loadPreview() async {
        guard previewImage == nil else { return }
        let targetSize = CGSize(width: cardSize.width * 2, height: cardSize.height * 2)
        do {
            let image = try await BindCoverRenderer.shared.preview(for: item, targetSize: targetSize)
            self.previewImage = image
        } catch {
            // Silently fall back to icon card on read error
            self.previewImage = nil
        }
    }
}
