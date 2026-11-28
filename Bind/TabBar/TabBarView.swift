//
//  TabBarView.swift
//  Bind
//
//  Top 40pt tab bar strip: window buttons inset, sidebar toggle, Home | Library control,
//  equal-width document tabs, '+' button, and the Peek | Chat control.
//

import AppKit
import SwiftUI

struct TabBarView: View {
    @Bindable var layout: LayoutState
    let isFullScreen: Bool

    @Namespace private var tabNamespace
    @State private var isSidebarToggleHovered: Bool = false
    @State private var isPlusHovered: Bool = false
    @State private var isSettingsHovered: Bool = false
    @State private var hoveredTabID: UUID? = nil

    var body: some View {
        HStack(spacing: 0) {
            // Rigid traffic-light leading inset (80pt windowed, 8pt full screen)
            Color.clear
                .frame(
                    width: isFullScreen
                        ? BindStyle.Size.trafficLightFullscreenInset
                        : BindStyle.Size.trafficLightInset
                )

            // Sidebar toggle (§7.8: hover fill only, capsule)
            Button(action: { layout.toggleSidebar() }) {
                Image(systemName: "sidebar.left")
                    .font(BindStyle.Font.tab)
                    .foregroundStyle(
                        layout.showSidebar
                            ? Color(nsColor: .labelColor)
                            : Color(nsColor: .secondaryLabelColor)
                    )
                    .frame(
                        width: BindStyle.Size.tabButtonSize,
                        height: BindStyle.Size.tabButtonSize
                    )
                    .background(
                        isSidebarToggleHovered ? BindStyle.Color.hover : Color.clear,
                        in: Capsule()
                    )
            }
            .buttonStyle(.plain)
            .onHover { isSidebarToggleHovered = $0 }
            .padding(.trailing, BindStyle.Size.pillIconSpacing)


            // Unified tab strip (Home | Library + Document tabs + '+' button)
            tabStrip

            // Trailing panel control & settings
            HStack(spacing: BindStyle.Size.pillIconSpacing) {
                BindSegmentedControl(
                    items: RightPanelMode.allCases,
                    selection: layout.rightPanelMode,
                    icon: \.icon,
                    label: \.rawValue,
                    onSelect: { layout.setRightPanelMode($0) }
                )

                Button(action: { layout.openSettingsTab() }) {
                    Image(systemName: "gearshape")
                        .font(BindStyle.Font.tab)
                        .foregroundStyle(Color(nsColor: .secondaryLabelColor))
                        .frame(
                            width: BindStyle.Size.tabButtonSize,
                            height: BindStyle.Size.tabButtonSize
                        )
                        .background(
                            isSettingsHovered ? BindStyle.Color.hover : Color.clear,
                            in: Capsule()
                        )
                }
                .buttonStyle(.plain)
                .onHover { isSettingsHovered = $0 }
                .help("Settings (⌘,)")
            }
            .padding(.horizontal, BindStyle.Size.pillHorizontalPadding)
        }
        .frame(height: BindStyle.Size.tabBar)
        .frame(maxWidth: .infinity)
        .background(BindStyle.Color.base)
    }

    @ViewBuilder
    private var tabStrip: some View {
        let pinnedTabs = layout.tabs.filter { $0.isPinned }
        let docTabs = layout.tabs.filter { !$0.isPinned }

        HStack(spacing: 0) {
            // Home and Library stay anchored on the left. A document tab leaves the control with no selection.
            BindSegmentedControl(
                items: pinnedTabs.map(\.id),
                selection: pinnedTabs.first { $0.id == layout.selectedTabID }?.id,
                icon: { id in pinnedTabs.first { $0.id == id }?.icon ?? "" },
                label: { id in pinnedTabs.first { $0.id == id }?.title ?? "" },
                onSelect: { id in if let id { layout.selectTab(id: id) } }
            )
            .padding(.trailing, BindStyle.Size.pillIconSpacing)

            // Adaptive document tab strip: shrinks down to tabMinWidth, then scrolls horizontally
            GeometryReader { geo in
                let docCount = docTabs.count
                let plusReserved = BindStyle.Size.tabButtonSize + BindStyle.Size.pillIconSpacing * 2
                let availableForDocs = max(0, geo.size.width - plusReserved)
                let overlapTotal = CGFloat(max(0, docCount - 1)) * BindStyle.Size.tabOverlap
                let idealWidth = docCount > 0
                    ? (availableForDocs + overlapTotal) / CGFloat(docCount)
                    : BindStyle.Size.tabMaxWidth
                let docTabWidth = min(
                    max(idealWidth, BindStyle.Size.tabMinWidth),
                    BindStyle.Size.tabMaxWidth
                )
                let stripContentWidth = docCount > 0
                    ? max(0, CGFloat(docCount) * docTabWidth - overlapTotal)
                    : 0
                let visibleStripWidth = min(stripContentWidth, availableForDocs)

                HStack(spacing: 0) {
                    if docCount > 0 {
                        ScrollViewReader { proxy in
                            ScrollView(.horizontal, showsIndicators: false) {
                                HStack(spacing: -BindStyle.Size.tabOverlap) {
                                    ForEach(Array(docTabs.enumerated()), id: \.element.id) { index, tab in
                                        let isActive = layout.selectedTabID == tab.id
                                        let isHovered = hoveredTabID == tab.id
                                        let prevTab: TabModel? = index > 0 ? docTabs[index - 1] : nil
                                        let isPrevActive = prevTab.map { layout.selectedTabID == $0.id } ?? false
                                        let isPrevHovered = prevTab.map { hoveredTabID == $0.id } ?? false
                                        let showSeparator = prevTab != nil && !isActive && !isHovered && !isPrevActive && !isPrevHovered

                                        Rectangle()
                                            .fill(showSeparator ? BindStyle.Color.hairline : Color.clear)
                                            .frame(
                                                width: BindStyle.Size.tabSeparatorWidth,
                                                height: BindStyle.Size.tabSeparatorHeight
                                            )
                                            .zIndex(1)

                                        TabItemView(
                                            title: tab.title,
                                            icon: tab.icon,
                                            isActive: isActive,
                                            namespace: tabNamespace,
                                            onSelect: { layout.selectTab(id: tab.id) },
                                            onClose: { layout.closeTab(id: tab.id) },
                                            onHoverChanged: { hovering in
                                                hoveredTabID = hovering ? tab.id : (hoveredTabID == tab.id ? nil : hoveredTabID)
                                            }
                                        )
                                        .frame(width: docTabWidth)
                                        .id(tab.id)
                                    }
                                }
                                .frame(height: BindStyle.Size.tabBar)
                            }
                            .frame(width: visibleStripWidth, height: BindStyle.Size.tabBar)
                            .clipped()
                            .onChange(of: docCount) { oldCount, newCount in
                                // Only scroll when a new tab is appended via '+'
                                if newCount > oldCount {
                                    withAnimation(BindStyle.Motion.fast) {
                                        proxy.scrollTo(layout.selectedTabID, anchor: .trailing)
                                    }
                                }
                            }
                        }
                    }

                    // '+' Button stays adjacent to tabs and pins before the trailing pills when scrolling
                    Button(action: { layout.newNote() }) {
                        Image(systemName: "plus")
                            .font(BindStyle.Font.tab)
                            .foregroundStyle(.secondary)
                            .frame(
                                width: BindStyle.Size.tabButtonSize,
                                height: BindStyle.Size.tabButtonSize
                            )
                            .background(
                                isPlusHovered ? BindStyle.Color.hover : Color.clear,
                                in: RoundedRectangle(cornerRadius: BindStyle.Radius.control)
                            )
                    }
                    .buttonStyle(.plain)
                    .onHover { isPlusHovered = $0 }
                    .padding(.horizontal, BindStyle.Size.pillIconSpacing)

                    Spacer(minLength: 0)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
}
