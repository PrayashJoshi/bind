//
//  SidebarPane.swift
//  Bind
//
//  Workspace left sidebar hosting contextual panes (document outline or settings navigation).
//

import SwiftUI

struct SidebarPane: View {
    @Bindable var layout: LayoutState

    var body: some View {
        Group {
            switch layout.activeTab?.documentKind {
            case .settings:
                SettingsSidebarView(layout: layout)
            default:
                SidebarTreeView(layout: layout)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(BindStyle.Color.pane)
    }
}
