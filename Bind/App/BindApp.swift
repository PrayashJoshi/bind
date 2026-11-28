//
//  BindApp.swift
//  Bind
//
//  Created by Prayash Joshi on 9/26/26.
//

import AppKit
import SwiftUI

public extension Notification.Name {
    static let bindOpenSettings = Notification.Name("bind.openSettings")
}

@main
struct BindApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var appDelegate

    init() {
        NSWindow.allowsAutomaticWindowTabbing = false
    }

    var body: some Scene {
        WindowGroup(for: String.self) { _ in
            EmptyView()
        }
        .commands {
            CommandGroup(replacing: .appSettings) {
                Button("Settings...") {
                    NotificationCenter.default.post(name: .bindOpenSettings, object: nil)
                }
                .keyboardShortcut(",", modifiers: .command)
            }
            TextEditingCommands()      // Edit ▸ Find and the rest: a text view's ⌘F opens its find bar through these
            BindCommands()
        }
    }
}
