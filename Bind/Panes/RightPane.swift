//
//  RightPane.swift
//  Bind
//
//  Right panel: Peek or Chat, one at a time. Chat keeps its draft and any running reply in `ChatViewModel`,
//  so neither depends on the view staying mounted.
//

import SwiftUI

struct RightPane: View {
    var mode: RightPanelMode?
    var layout: LayoutState?
    @State private var chatVM = ChatViewModel.shared

    var body: some View {
        Group {
            if mode == .peek, let layout {
                PeekPane(layout: layout)
            } else {
                AIChatView(chatVM: chatVM)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(BindStyle.Color.pane)
        .onAppear {
            if let layout {
                chatVM.layoutState = layout
            }
        }
        .onChange(of: layout?.selectedTabID) { _, _ in
            if let layout {
                chatVM.layoutState = layout
            }
        }
        .onChange(of: layout?.rightPanelMode) { _, new in
            guard let layout else { return }
            if new == .peek, layout.peekTakesKeyboard {
                layout.peekTakesKeyboard = false
            } else if new == .peek || (new == nil && layout.rightPanelHasFocus) {
                // A closed panel stays mounted at zero width, so typing must not keep going to it.
                layout.surfaces.focusActive()
            }
        }
    }
}
