//
//  TabItemView.swift
//  Bind
//
//  Individual tab element in the tab bar.
//

import SwiftUI

struct TabItemView: View {
    let title: String
    let icon: String?
    let isActive: Bool
    let namespace: Namespace.ID
    let onSelect: () -> Void
    let onClose: () -> Void
    var onHoverChanged: ((Bool) -> Void)? = nil

    @State private var isHovered: Bool = false
    @State private var isCloseHovered: Bool = false

    var body: some View {
        Button(action: onSelect) {
            HStack(spacing: BindStyle.Size.pillIconSpacing) {
                if let icon {
                    Image(systemName: icon)
                        .font(BindStyle.Font.tab)
                        .foregroundStyle(isActive ? .primary : .secondary)
                }

                Text(title)
                    .font(BindStyle.Font.tab)
                    .foregroundStyle(isActive ? .primary : .secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .frame(maxWidth: .infinity, alignment: .leading)

                // Reserved space for ✕ close button, only visible and interactive on hover
                Button(action: onClose) {
                    Image(systemName: "xmark")
                        .font(BindStyle.Font.closeButton)
                        .foregroundStyle(isCloseHovered ? .primary : .secondary)
                        .frame(
                            width: BindStyle.Size.tabCloseButtonSize,
                            height: BindStyle.Size.tabCloseButtonSize
                        )
                        .background(
                            isCloseHovered ? BindStyle.Color.hover : Color.clear,
                            in: RoundedRectangle(cornerRadius: BindStyle.Radius.control)
                        )
                }
                .buttonStyle(.plain)
                .onHover { isCloseHovered = $0 }
                .opacity(isHovered ? 1 : 0)
                .allowsHitTesting(isHovered)
            }
            .padding(
                .horizontal,
                BindStyle.Radius.tabConcave + BindStyle.Size.tabInnerHorizontalPadding
            )
            .padding(.top, BindStyle.Size.tabTopPadding)
            .padding(.bottom, BindStyle.Size.tabHoverBottomInset)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .background {
            if isActive {
                TabShape()
                    .fill(BindStyle.Color.pane)
                    .padding(.top, BindStyle.Size.tabTopPadding)
                    .matchedGeometryEffect(id: "activeTabShape", in: namespace)
            } else if isHovered {
                RoundedRectangle(cornerRadius: BindStyle.Radius.control)
                    .fill(BindStyle.Color.hover)
                    .padding(.horizontal, BindStyle.Radius.tabConcave)
                    .padding(.top, BindStyle.Size.tabTopPadding)
                    .padding(.bottom, BindStyle.Size.tabHoverBottomInset)
            }
        }
        .onHover { hovering in
            isHovered = hovering
            onHoverChanged?(hovering)
        }
        .zIndex(isActive ? 2 : (isHovered ? 1 : 0))
    }
}
