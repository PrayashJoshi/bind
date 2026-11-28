//
//  RootView.swift
//  Bind
//
//  Root layout container: top tab bar strip and full-bleed workspace panes.
//

import AppKit
import SwiftUI

struct RootView: View {
    @State private var layout = LayoutState()
    @State private var isFullScreen: Bool = false
    @State private var linkRepair = LinkRepair.shared

    var body: some View {
        VStack(spacing: 0) {
            // TabBar view with 80pt / 8pt traffic light inset, tabs and panel control
            TabBarView(layout: layout, isFullScreen: isFullScreen)

            // Full-bleed workspace shell
            WorkspaceView(layout: layout)
        }
        .background(BindStyle.Color.base)
        .overlay { CommandPaletteView(model: layout.palette) }
        .ignoresSafeArea(.container, edges: .top)
        .task {
            LinkNavigator.shared.layout = layout
            AgentPetController.shared.attach(layout: layout)
            await layout.followLibraryEvents()
        }
        .task { await layout.followNameChanges() }
        .task { await linkRepair.run() }
        .sheet(item: $linkRepair.plan) { LinkRepairSheet(plan: $0) }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            Task { await LibraryWatcher.shared.refreshLocations() }
        }
        .onReceive(NotificationCenter.default.publisher(for: Notification.Name("bind.openSettings"))) { _ in
            layout.openSettingsTab()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didEnterFullScreenNotification)) { notification in
            if let window = notification.object as? NSWindow, window is BindWindow {
                isFullScreen = true
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didExitFullScreenNotification)) { notification in
            if let window = notification.object as? NSWindow, window is BindWindow {
                isFullScreen = false
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { notification in
            if let window = notification.object as? BindWindow {
                attachKeymapHandler(to: window)
            }
        }
        .onAppear {
            if let window = NSApp.windows.first(where: { $0 is BindWindow }) as? BindWindow {
                isFullScreen = window.styleMask.contains(.fullScreen)
                attachKeymapHandler(to: window)
            }
            DispatchQueue.main.async {
                attachKeymapHandler()
            }
        }
    }

    private func attachKeymapHandler(to window: BindWindow? = nil) {
        guard let target = window ?? (NSApp.windows.first(where: { $0 is BindWindow }) as? BindWindow) else {
            return
        }
        target.onPerformKeyEquivalent = { event in
            guard !KeymapStore.shared.isRecording else { return false }
            return layout.handleKeyEquivalent(event)
        }
    }
}
