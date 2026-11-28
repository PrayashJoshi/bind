//
//  PeekPane.swift
//  Bind
//
//  The right panel's one peeked file: a normal surface on a normal session, with its own Back and Forward.
//

import SwiftUI

struct PeekPane: View {
    let layout: LayoutState

    var body: some View {
        if let tab = layout.peekTab {
            VStack(spacing: 0) {
                BindToolbar {
                    historyButton("chevron.left", label: "Back", isEnabled: !tab.back.isEmpty) {
                        Task { await layout.goBack(inPeek: true) }
                    }
                    historyButton("chevron.right", label: "Forward", isEnabled: !tab.forward.isEmpty) {
                        Task { await layout.goForward(inPeek: true) }
                    }
                    Text(tab.title)
                        .font(BindStyle.Font.tab)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer(minLength: 0)
                    LoadingIndicator(isActive: layout.pendingPeekLoads > 0)
                    ToolbarIconButton(systemImage: "arrow.up.forward.square", label: "Open in Tab") { layout.perform(.openPeekInTab) }
                    ToolbarIconButton(systemImage: "xmark", label: "Close Peek") { layout.closePeek() }
                }
                ZStack {
                    BindStyle.Color.pane
                    DocumentSessionContent(session: layout.sessions.session(for: tab.sourceID), tab: tab, surfaces: layout.surfaces)
                        .id(tab.sourceID)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        } else if layout.pendingPeekLoads > 0 {
            VStack(spacing: 0) {
                BindToolbar {
                    Spacer()
                    LoadingIndicator(isActive: true)
                }
                BindStyle.Color.pane
            }
        } else {
            BindStyle.Color.pane     // only behind a closed panel: showing Peek starts a draft
        }
    }

    private func historyButton(_ image: String, label: String, isEnabled: Bool, action: @escaping () -> Void) -> some View {
        ToolbarIconButton(systemImage: image, label: label, action: action)
            .disabled(!isEnabled)
            .opacity(isEnabled ? 1 : 0.4)
    }
}
