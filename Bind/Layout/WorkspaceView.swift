//
//  WorkspaceView.swift
//  Bind
//
//  HStack shell containing sidebar, main column, and right panel separated by hairlines.
//

import SwiftUI

struct WorkspaceView: View {
    @Bindable var layout: LayoutState

    var body: some View {
        GeometryReader { geometry in
            let rightMax = max(
                BindStyle.Size.rightPanelMin,
                geometry.size.width * BindStyle.Size.rightPanelMaxRatio
            )

            HStack(spacing: 0) {
                // Left sidebar pane: continuous width interpolation
                SidebarPane(layout: layout)
                    .frame(width: layout.sidebarWidth)
                    .frame(
                        width: layout.showSidebar ? layout.sidebarWidth : 0,
                        alignment: .leading
                    )
                    .clipped()
                    .allowsHitTesting(layout.showSidebar)
                    .accessibilityHidden(!layout.showSidebar)

                PaneDivider(
                    width: $layout.sidebarWidth,
                    range: BindStyle.Size.sidebarMin...BindStyle.Size.sidebarMax,
                    grows: .trailing,
                    isVisible: layout.showSidebar
                )

                MainColumn(layout: layout)
                    .frame(minWidth: BindStyle.Size.mainColumnMin, maxWidth: .infinity, maxHeight: .infinity)
                    .clipped()

                PaneDivider(
                    width: $layout.rightWidth,
                    range: BindStyle.Size.rightPanelMin...rightMax,
                    grows: .leading,
                    isVisible: layout.showRightPanel
                )

                // Right panel: identical continuous width interpolation
                RightPane(mode: layout.rightPanelMode ?? layout.displayedRightPanelMode, layout: layout)
                    .frame(width: layout.rightWidth, alignment: .leading)
                    .frame(
                        width: layout.showRightPanel ? layout.rightWidth : 0,
                        alignment: .leading
                    )
                    .clipped()
                    .allowsHitTesting(layout.showRightPanel)
                    .accessibilityHidden(!layout.showRightPanel)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(BindStyle.Color.pane)
            .animation(BindStyle.Motion.slow, value: layout.showSidebar)
            .animation(BindStyle.Motion.slow, value: layout.rightPanelMode)
        }
    }
}
