import AppKit
import SwiftUI

/// Removable chips for pending text or image attachments, displayed above the composer.
public struct AttachmentPreviewStrip: View {
    public let attachments: [TurnAttachment]
    public let onRemove: (UUID) -> Void

    public init(attachments: [TurnAttachment], onRemove: @escaping (UUID) -> Void) {
        self.attachments = attachments
        self.onRemove = onRemove
    }

    public var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                ForEach(attachments) { attachment in
                    AttachmentChip(attachment: attachment, onRemove: onRemove)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 4)
        }
    }
}

private struct AttachmentChip: View {
    let attachment: TurnAttachment
    let onRemove: (UUID) -> Void

    @State private var isHovered = false
    @State private var showPreview = false

    private var image: NSImage? {
        guard attachment.type == .imageCapture, let data = attachment.imageData else { return nil }
        return NSImage(data: data)
    }

    private var title: String {
        if let page = attachment.pageIndex { return "Page \(page + 1)" }
        if !attachment.label.isEmpty { return attachment.label }
        return attachment.type == .textSelection ? "Selection" : "Image"
    }

    var body: some View {
        HStack(spacing: 6) {
            if let image {
                Image(nsImage: image)
                    .resizable()
                    .scaledToFill()
                    .frame(width: 20, height: 20)
                    .clipShape(RoundedRectangle(cornerRadius: 3))
            } else {
                Image(systemName: attachment.type == .textSelection ? "text.quote" : "photo")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .frame(width: 20, height: 20)
            }

            Text(title)
                .font(.system(size: 11, weight: .medium))
                .lineLimit(1)

            Button {
                onRemove(attachment.id)
            } label: {
                Image(systemName: "xmark.circle.fill")
                    .font(.system(size: 11))
                    .foregroundStyle(.tertiary)
            }
            .buttonStyle(.plain)
            .help("Remove attachment")
        }
        .padding(.leading, 6)
        .padding(.trailing, 6)
        .padding(.vertical, 4)
        .background(
            RoundedRectangle(cornerRadius: 6)
                .fill(isHovered ? BindStyle.Color.hover : BindStyle.Color.pressed)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 6)
                .stroke(BindStyle.Color.hairline, lineWidth: 1)
        )
        .onHover { h in
            isHovered = h
            if h {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                    if isHovered { showPreview = true }
                }
            } else {
                showPreview = false
            }
        }
        .popover(isPresented: $showPreview, arrowEdge: .top) {
            popoverContent
        }
    }

    @ViewBuilder
    private var popoverContent: some View {
        if let image {
            let size = previewSize(for: image)
            Image(nsImage: image)
                .resizable()
                .frame(width: size.width, height: size.height)
                .padding(8)
        } else if attachment.type == .textSelection, let text = attachment.textContent, !text.isEmpty {
            ScrollView {
                Text(text)
                    .font(.system(size: 12))
                    .textSelection(.enabled)
                    .frame(width: 280, alignment: .leading)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(10)
            }
            .frame(maxHeight: 220)
        } else {
            Text(title)
                .font(.system(size: 12))
                .padding(8)
        }
    }

    private func previewSize(for image: NSImage) -> CGSize {
        let maxW: CGFloat = 360, maxH: CGFloat = 280
        let s = image.size
        guard s.width > 0, s.height > 0 else { return CGSize(width: 200, height: 150) }
        let scale = min(maxW / s.width, maxH / s.height)
        return CGSize(width: (s.width * scale).rounded(), height: (s.height * scale).rounded())
    }
}
