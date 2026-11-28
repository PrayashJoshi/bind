//
//  SidebarNavigatorBar.swift
//  Bind
//
//  Top icon navigator bar for the sidebar matching the Xcode Project Navigator layout.
//  Modes: Explorer/Library (folder.fill), Recents (clock), Trash (trash).
//

import SwiftUI
import UniformTypeIdentifiers

struct SidebarNavigatorBar: View {
    @Bindable var viewModel: SidebarViewModel
    @Bindable var layout: LayoutState
    /// The mode on screen: the tab's choice, or Info when it chose an Outline this document doesn't have.
    var shownMode: SidebarMode
    var hasOutline = false

    var body: some View {
        HStack(spacing: 4) {
            ForEach(SidebarMode.navigation) { button($0) }
            Spacer()
            if layout.activeTab?.hasInfo == true {
                ForEach(SidebarMode.viewNative.filter { $0 != .outline || hasOutline }) { button($0) }
            }
        }
        .padding(.horizontal, 8)
        .frame(height: BindStyle.Size.toolbar)
        .frame(maxWidth: .infinity)
        .background(BindStyle.Color.toolbar)
        .overlay(alignment: .bottom) {
            Rectangle()
                .fill(BindStyle.Color.hairline)
                .frame(height: BindStyle.Size.hairline)
        }
    }

    private func button(_ mode: SidebarMode) -> some View {
        NavigatorIconButton(
            icon: mode.icon,
            label: mode.label,
            isSelected: shownMode == mode,
            acceptsDrop: mode == .trash ? { viewModel.trashDraggedNode() } : nil
        ) {
            withAnimation(BindStyle.Motion.fast) {
                viewModel.setMode(mode, layout: layout)
                layout.setSidebarMode(mode)     // after: Trash moves to the Library tab, and it's that tab's choice
            }
        }
    }
}

private struct NavigatorIconButton: View {
    let icon: String
    let label: String
    let isSelected: Bool
    /// When set, dropping a sidebar item here runs it (used by the Trash icon).
    var acceptsDrop: (() -> Bool)?
    let action: () -> Void

    @State private var isHovered: Bool = false
    @State private var isDropTargeted: Bool = false

    private var showsDrop: Bool { isDropTargeted && acceptsDrop != nil }

    var body: some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: 11.5, weight: isSelected ? .semibold : .medium))
                .foregroundStyle(isSelected ? Color.accentColor : (isHovered || showsDrop ? .primary : .secondary))
                .frame(width: 26, height: 20)
                .background(
                    RoundedRectangle(cornerRadius: BindStyle.Radius.control)
                        .fill(isSelected || showsDrop ? BindStyle.Color.rowSelected : (isHovered ? BindStyle.Color.hover : Color.clear))
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .onDrop(of: [.plainText], isTargeted: $isDropTargeted) { _ in acceptsDrop?() ?? false }
        .help(label)
        .accessibilityLabel(label)
    }
}
