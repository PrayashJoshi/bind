//
//  BindCommands.swift
//  Bind
//
//  The menu bar, generated from `BindAction` and `KeymapStore`. Keys are dispatched by `BindWindow` before the
//  menu sees them, so these items show the current binding and run the action from the pointer; they are not a
//  second keymap. Rebinding in `keymap.json` or Settings changes the menu with it.
//

import SwiftUI

struct BindCommands: Commands {
    /// ⌘2 to ⌘8 stay out of the menu. They are in Settings.
    private static let hidden: Set<BindAction> = [
        .selectTab2, .selectTab3, .selectTab4, .selectTab5, .selectTab6, .selectTab7, .selectTab8, .rebuildIndex, .undoLinkRepair,
        .openSettings  // Settings has its own item in the app menu.
    ]

    var body: some Commands {
        // Each menu takes the actions of the category of the same name.
        menu("Workspace")
        menu("Tabs")
        menu("Chat")
        menu("Library")
        menu("Document")
    }

    private func menu(_ category: String) -> some Commands {
        CommandMenu(category) {
            ForEach(BindAction.allCases.filter { $0.category == category && !Self.hidden.contains($0) }) { action in
                item(for: action)
            }
        }
    }

    @ViewBuilder
    private func item(for action: BindAction) -> some View {
        let button = Button(action.title) {
            guard let layout = LinkNavigator.shared.layout, layout.isAvailable(action), !layout.palette.blocks(action) else { return }
            layout.perform(action)
        }
        // A scoped key is not a menu key. A bare Esc here would take the event before a picker or a field saw it.
        if action.scope == .global, let shortcut = KeymapStore.shared.shortcut(for: action),
           let key = shortcut.keyEquivalent {
            button.keyboardShortcut(key, modifiers: shortcut.eventModifiers)
        } else {
            button
        }
    }
}

extension KeyShortcut {
    var eventModifiers: EventModifiers {
        var modifiers: EventModifiers = []
        if command { modifiers.insert(.command) }
        if option { modifiers.insert(.option) }
        if control { modifiers.insert(.control) }
        if shift { modifiers.insert(.shift) }
        return modifiers
    }

    var keyEquivalent: KeyEquivalent? {
        switch key.lowercased() {
        case "tab": return .tab
        case "return", "enter": return .return
        case "escape", "esc": return .escape
        case "delete", "backspace": return .delete
        case "space": return .space
        case "up": return .upArrow
        case "down": return .downArrow
        case "left": return .leftArrow
        case "right": return .rightArrow
        default: return key.count == 1 ? KeyEquivalent(Character(key.lowercased())) : nil
        }
    }
}
