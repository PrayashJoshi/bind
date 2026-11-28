//
//  KeymapTests.swift
//  BindTests
//
//  Unit tests for KeyShortcut parsing/matching, KeymapStore persistence, and LayoutState action routing.
//

import AppKit
import Foundation
import SwiftUI
import Testing
@testable import Bind

@MainActor
struct KeymapTests {

    @Test func keyShortcutParsingAndFormatting() throws {
        // Spec test: "cmd+[" <-> "⌘["
        let toggleSidebarShortcut = try #require(KeyShortcut(string: "cmd+[" ))
        #expect(toggleSidebarShortcut.command == true)
        #expect(toggleSidebarShortcut.option == false)
        #expect(toggleSidebarShortcut.control == false)
        #expect(toggleSidebarShortcut.shift == false)
        #expect(toggleSidebarShortcut.key == "[")
        #expect(toggleSidebarShortcut.displaySymbols == "⌘[")
        #expect(toggleSidebarShortcut.keyString == "cmd+[")

        // Spec test: "cmd+opt+t" <-> "⌥⌘T"
        let optionShortcut = try #require(KeyShortcut(string: "cmd+opt+t"))
        #expect(optionShortcut.command == true)
        #expect(optionShortcut.option == true)
        #expect(optionShortcut.control == false)
        #expect(optionShortcut.shift == false)
        #expect(optionShortcut.key == "t")
        #expect(optionShortcut.displaySymbols == "⌥⌘T")
        #expect(optionShortcut.keyString == "cmd+opt+t")

        // Spec test: "ctrl+tab" <-> "⌃⇥"
        let nextTabShortcut = try #require(KeyShortcut(string: "ctrl+tab"))
        #expect(nextTabShortcut.control == true)
        #expect(nextTabShortcut.key == "tab")
        #expect(nextTabShortcut.displaySymbols == "⌃⇥")
        #expect(nextTabShortcut.keyString == "ctrl+tab")

        // Spec test: "ctrl+shift+tab" <-> "⌃⇧⇥"
        let prevTabShortcut = try #require(KeyShortcut(string: "ctrl+shift+tab"))
        #expect(prevTabShortcut.control == true)
        #expect(prevTabShortcut.shift == true)
        #expect(prevTabShortcut.key == "tab")
        #expect(prevTabShortcut.displaySymbols == "⌃⇧⇥")
        #expect(prevTabShortcut.keyString == "ctrl+shift+tab")

        // Additional default shortcuts
        let settingsShortcut = try #require(KeyShortcut(string: "cmd+,"))
        #expect(settingsShortcut.displaySymbols == "⌘,")
        #expect(settingsShortcut.keyString == "cmd+,")

        let chatShortcut = try #require(KeyShortcut(string: "cmd+n"))
        #expect(chatShortcut.displaySymbols == "⌘N")
        #expect(chatShortcut.keyString == "cmd+n")

        // Every BindAction case has a valid default shortcut that round-trips
        for action in BindAction.allCases where !action.defaultShortcutString.isEmpty {   // rebuildIndex has no default
            let parsed = try #require(action.defaultShortcut)
            #expect(parsed.keyString == action.defaultShortcutString)
            #expect(!parsed.displaySymbols.isEmpty)
        }
    }

    @Test func keyShortcutEventMatching() throws {
        let cmdBracket = try #require(KeyShortcut(string: "cmd+[" ))
        let cmdOptT = try #require(KeyShortcut(string: "cmd+opt+t"))
        let ctrlTab = try #require(KeyShortcut(string: "ctrl+tab"))
        let ctrlShiftTab = try #require(KeyShortcut(string: "ctrl+shift+tab"))

        // Synthetic event: Command + "["
        let eventCmdBracket = try #require(NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: [.command],
            timestamp: 0,
            windowNumber: 0,
            context: nil,
            characters: "[",
            charactersIgnoringModifiers: "[",
            isARepeat: false,
            keyCode: 33
        ))
        #expect(cmdBracket.matches(event: eventCmdBracket))
        #expect(!cmdOptT.matches(event: eventCmdBracket))

        // Synthetic event: Option + Command + "t"
        let eventCmdOptT = try #require(NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: [.command, .option],
            timestamp: 0,
            windowNumber: 0,
            context: nil,
            characters: "†",
            charactersIgnoringModifiers: "t",
            isARepeat: false,
            keyCode: 17
        ))
        #expect(cmdOptT.matches(event: eventCmdOptT))
        #expect(!cmdBracket.matches(event: eventCmdOptT))

        // Synthetic event: Control + Tab (keyCode 48)
        let eventCtrlTab = try #require(NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: [.control],
            timestamp: 0,
            windowNumber: 0,
            context: nil,
            characters: "\t",
            charactersIgnoringModifiers: "\t",
            isARepeat: false,
            keyCode: 48
        ))
        #expect(ctrlTab.matches(event: eventCtrlTab))
        #expect(!ctrlShiftTab.matches(event: eventCtrlTab))

        // Synthetic event: Control + Shift + Tab (keyCode 48)
        let eventCtrlShiftTab = try #require(NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: [.control, .shift],
            timestamp: 0,
            windowNumber: 0,
            context: nil,
            characters: "\u{19}",
            charactersIgnoringModifiers: "\t",
            isARepeat: false,
            keyCode: 48
        ))
        #expect(ctrlShiftTab.matches(event: eventCtrlShiftTab))
        #expect(!ctrlTab.matches(event: eventCtrlShiftTab))
    }

    @Test func keymapStorePersistenceAndConflictResolution() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("BindKeymapTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let tempFile = tempDir.appendingPathComponent("keymap.json")

        // 1. Initial creation writes default keymap.json
        let store = KeymapStore(fileURL: tempFile)
        #expect(FileManager.default.fileExists(atPath: tempFile.path))
        #expect(store.parseError == nil)

        for action in BindAction.allCases {
            #expect(store.shortcut(for: action) == action.defaultShortcut)
        }

        // 2. Setting custom shortcut saves and reloads accurately
        let customShortcut = try #require(KeyShortcut(string: "cmd+shift+s"))
        store.setShortcut(customShortcut, for: .toggleSidebar)
        #expect(store.shortcut(for: .toggleSidebar) == customShortcut)

        let reloadedStore = KeymapStore(fileURL: tempFile)
        #expect(reloadedStore.shortcut(for: .toggleSidebar) == customShortcut)

        // 3. Conflict resolution: Assigning an in-use shortcut to another action clears the first
        let newChatOriginal = try #require(store.shortcut(for: .newChatSession))
        #expect(store.conflictingAction(for: newChatOriginal, excluding: .toggleSidebar) == .newChatSession)

        store.setShortcut(newChatOriginal, for: .toggleSidebar)
        #expect(store.shortcut(for: .toggleSidebar) == newChatOriginal)
        #expect(store.shortcut(for: .newChatSession) == nil) // Automatically cleared

        // 4. Reset to defaults restores all original bindings
        store.resetToDefaults()
        #expect(store.shortcut(for: .toggleSidebar) == BindAction.toggleSidebar.defaultShortcut)
        #expect(store.shortcut(for: .newChatSession) == BindAction.newChatSession.defaultShortcut)

        // 5. Malformed JSON tolerance keeps current bindings intact and records diagnostic error
        try Data("malformed json { not valid".utf8).write(to: tempFile)
        store.reloadFromDisk()
        #expect(store.parseError != nil)
        #expect(!store.bindings.isEmpty)
        #expect(store.shortcut(for: .toggleSidebar) != nil)
    }

    @Test func layoutStatePerformActions() throws {
        let layout = LayoutState()

        // Toggle Sidebar
        let initialSidebar = layout.showSidebar
        layout.perform(.toggleSidebar)
        #expect(layout.showSidebar == !initialSidebar)

        // New Tab is a new note; a second one while the first is blank is the same draft.
        let initialCount = layout.tabs.count
        layout.perform(.newTab)
        #expect(layout.tabs.count == initialCount + 1)
        let tabA = layout.selectedTabID
        layout.perform(.newTab)
        #expect(layout.tabs.count == initialCount + 1)

        layout.openDocumentTab(id: UUID(), title: "B", kind: .plainText, sourceID: UUID(), initialText: "b")
        #expect(layout.tabs.count == initialCount + 2)
        let tabB = layout.selectedTabID
        #expect(tabA != tabB)

        // Previous and Next Tab navigation
        layout.perform(.previousTab)
        #expect(layout.selectedTabID == tabA)

        layout.perform(.nextTab)
        #expect(layout.selectedTabID == tabB)

        // Open Settings Tab
        layout.perform(.openSettings)
        #expect(layout.activeTab?.documentKind == .settings)

        // Close Tab
        let settingsTabID = layout.selectedTabID
        layout.perform(.closeTab)
        #expect(layout.tabs.contains { $0.id == settingsTabID } == false)

        // Toggle Right Panel (Chat)
        layout.perform(.toggleRightPanel)
        #expect(layout.rightPanelMode == .chat)
        layout.perform(.toggleRightPanel)
        #expect(layout.rightPanelMode == nil)
    }
}

extension KeymapTests {
    @Test func homeAndLibraryActionsSelectThePinnedTabs() throws {
        #expect(BindAction.showHome.defaultShortcutString == "cmd+opt+1")
        #expect(BindAction.showLibrary.defaultShortcutString == "cmd+opt+2")

        let layout = LayoutState()
        layout.perform(.showLibrary)
        #expect(layout.activeTab?.documentKind == .library)
        layout.perform(.showHome)
        #expect(layout.activeTab?.documentKind == .home)
    }

    @Test func panelActionsShowAMode() throws {
        #expect(BindAction.showPeek.defaultShortcutString == "cmd+opt+3")
        #expect(BindAction.showChat.defaultShortcutString == "cmd+opt+4")
        #expect(BindAction.openPeekInTab.defaultShortcutString == "cmd+opt+return")

        let layout = LayoutState()
        layout.perform(.showPeek)
        #expect(layout.rightPanelMode == .peek)
        layout.perform(.showChat)
        #expect(layout.rightPanelMode == .chat)
    }

    @Test func noGlobalDefaultTakesAnEditorKey() {
        for action in BindAction.allCases where action.scope == .global {
            #expect(!BindAction.reservedForEditor.contains(action.defaultShortcutString), "\(action) takes an editor key")
        }
    }

    @Test func globalActionsRefuseEditorKeysButScopedActionsMayUseThem() throws {
        for key in ["cmd+b", "cmd+i", "cmd+k", "cmd+z"] {
            let shortcut = try #require(KeyShortcut(string: key))
            #expect(BindAction.toggleSidebar.refusesEditorKey(shortcut), "\(key) should be refused")
            #expect(!BindAction.findInDocument.refusesEditorKey(shortcut), "\(key) is fine outside the global scope")
        }
        let free = try #require(KeyShortcut(string: "ctrl+cmd+s"))
        #expect(!BindAction.toggleSidebar.refusesEditorKey(free))
    }

    @Test func navigationLeavesTheBracketKeysToTheEditor() throws {
        #expect(BindAction.navigateBack.defaultShortcutString == "ctrl+cmd+left")
        #expect(BindAction.navigateForward.defaultShortcutString == "ctrl+cmd+right")
        #expect(BindAction.toggleSidebar.defaultShortcutString == "ctrl+cmd+s")
        #expect(BindAction.toggleRightPanel.defaultShortcutString == "cmd+r")
        #expect(BindAction.focusSidebar.defaultShortcutString == "cmd+shift+b")
        #expect(BindAction.focusRightPanel.defaultShortcutString == "cmd+shift+r")
        let parsed = BindAction.allCases.compactMap(\.defaultShortcut)
        #expect(Set(parsed).count == parsed.count)
    }

    @Test func tabKeysCountDocumentTabsAndNineIsTheLast() throws {
        #expect(BindAction.selectTab1.defaultShortcutString == "cmd+1")
        #expect(BindAction.selectTab9.defaultShortcutString == "cmd+9")

        let layout = LayoutState()
        layout.openDocumentTab(id: UUID(), title: "A", kind: .plainText, sourceID: UUID(), initialText: "a")
        let a = layout.selectedTabID
        layout.openDocumentTab(id: UUID(), title: "B", kind: .plainText, sourceID: UUID(), initialText: "b")
        let b = layout.selectedTabID
        layout.openDocumentTab(id: UUID(), title: "C", kind: .plainText, sourceID: UUID(), initialText: "c")
        let c = layout.selectedTabID

        // Home and Library are not counted, so ⌘1 is the first document tab.
        layout.perform(.selectTab1)
        #expect(layout.selectedTabID == a)
        layout.perform(.selectTab2)
        #expect(layout.selectedTabID == b)
        layout.perform(.selectTab9)
        #expect(layout.selectedTabID == c)
        // Past the end does nothing.
        layout.perform(.selectTab1)
        layout.perform(.selectTab8)
        #expect(layout.selectedTabID == a)
    }

    @Test func lastActiveTogglesBetweenTheTwoMostRecentTabs() throws {
        let layout = LayoutState()
        layout.openDocumentTab(id: UUID(), title: "A", kind: .plainText, sourceID: UUID(), initialText: "a")
        let a = layout.selectedTabID
        layout.openDocumentTab(id: UUID(), title: "B", kind: .plainText, sourceID: UUID(), initialText: "b")
        let b = layout.selectedTabID

        layout.perform(.cycleLastActive)
        #expect(layout.selectedTabID == a)
        layout.perform(.cycleLastActive)
        #expect(layout.selectedTabID == b)

        // A closed tab is not a target.
        layout.perform(.selectTab1)
        layout.closeTab(id: b)
        layout.perform(.cycleLastActive)
        #expect(layout.selectedTabID == a)
    }

    @Test func escapeStopsAReplyOnlyInChatWhileOneRuns() throws {
        #expect(BindAction.cancelStream.defaultShortcutString == "escape")
        #expect(BindAction.cancelStream.scope == .chat)
        // Nothing is streaming in a test, so the key must go on to the field that would have had it.
        #expect(LayoutState().isAvailable(.cancelStream) == false)
    }

    @Test func scopedKeysShareWithNobodyInScopeOnlyGlobalConflicts() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = KeymapStore(fileURL: dir.appendingPathComponent("keymap.json"))
        let escape = KeyShortcut(string: "escape")!
        // A chat key does not collide with a different chat key, but does with anything global.
        #expect(store.conflictingAction(for: escape, excluding: .toggleSidebar) == .cancelStream)
        #expect(store.conflictingAction(for: escape, excluding: .cancelStream) == nil)
        #expect(BindAction.cancelStream.scopeOverlaps(.toggleSidebar))
    }

    @Test func markKeysAreDocumentKeysWithNoConflict() throws {
        for action in [BindAction.nextMark, .previousMark] {
            #expect(action.scope == .document)
            let shortcut = try #require(action.defaultShortcut)
            let clashes = BindAction.allCases.filter { $0 != action && $0.defaultShortcut == shortcut && $0.scopeOverlaps(action) }
            #expect(clashes.isEmpty)
        }
    }

    @Test func oldPanelAndTabKeysMoveWithoutLosingRealChoices() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("keymap.json")
        try Data("""
        [{"action": "workspace.showHome", "key": "cmd+1"},
         {"action": "workspace.showLibrary", "key": "cmd+2"},
         {"action": "workspace.showPeek", "key": "cmd+opt+1"},
         {"action": "workspace.showChat", "key": "cmd+opt+2"},
         {"action": "workspace.openPeekInTab", "key": "cmd+opt+9"}]
        """.utf8).write(to: file)
        let store = KeymapStore(fileURL: file)
        #expect(store.shortcut(for: .showHome) == KeyShortcut(string: "cmd+opt+1"))
        #expect(store.shortcut(for: .showLibrary) == KeyShortcut(string: "cmd+opt+2"))
        #expect(store.shortcut(for: .showPeek) == KeyShortcut(string: "cmd+opt+3"))
        #expect(store.shortcut(for: .showChat) == KeyShortcut(string: "cmd+opt+4"))
        #expect(store.shortcut(for: .selectTab1) == KeyShortcut(string: "cmd+1"))
        #expect(store.shortcut(for: .openPeekInTab) == KeyShortcut(string: "cmd+opt+9"))
    }

    @Test func menuKeysAreBuiltFromTheBinding() throws {
        #expect(KeyShortcut(string: "cmd+opt+3")?.keyEquivalent == KeyEquivalent("3"))
        #expect(KeyShortcut(string: "ctrl+shift+tab")?.keyEquivalent == .tab)
        #expect(KeyShortcut(string: "cmd+\\")?.keyEquivalent == KeyEquivalent("\\"))
        #expect(KeyShortcut(string: "cmd+opt+3")?.eventModifiers == [.command, .option])
    }

    @Test func savedOldDefaultsGiveWayButRealChoicesStay() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("keymap.json")
        let saved = """
        [{"action": "workspace.toggleSidebar", "key": "cmd+["},
         {"action": "workspace.toggleRightPanel", "key": "cmd+opt+i"},
         {"action": "workspace.newTab", "key": "cmd+opt+y"},
         {"action": "workspace.toggleToolbar", "key": "cmd+opt+t"}]
        """
        try Data(saved.utf8).write(to: file)

        let store = KeymapStore(fileURL: file)
        #expect(store.shortcut(for: .toggleSidebar) == BindAction.toggleSidebar.defaultShortcut)
        #expect(store.shortcut(for: .navigateBack) == BindAction.navigateBack.defaultShortcut)
        #expect(store.shortcut(for: .toggleRightPanel) == BindAction.toggleRightPanel.defaultShortcut)
        #expect(store.shortcut(for: .newTab) == KeyShortcut(string: "cmd+opt+y"))
    }

    @Test func aCustomToggleBindingSurvives() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("keymap.json")
        try Data(#"[{"action": "workspace.toggleSidebar", "key": "cmd+opt+s"}]"#.utf8).write(to: file)
        #expect(KeymapStore(fileURL: file).shortcut(for: .toggleSidebar) == KeyShortcut(string: "cmd+opt+s"))
    }

    @Test(arguments: [
        (KeyboardRegion.main, KeyboardRegion.sidebar, RightPanelMode.chat, FocusTarget.sidebar),
        (.rightPanel, .sidebar, .peek, .sidebar),
        (.sidebar, .sidebar, .chat, .main),
        (.main, .rightPanel, .chat, .composer),
        (.main, .rightPanel, .peek, .peek),
        (.sidebar, .rightPanel, .peek, .peek),
        (.rightPanel, .rightPanel, .chat, .main),
        (.rightPanel, .rightPanel, .peek, .main)
    ])
    func focusKeysFollowOneRule(region: KeyboardRegion, side: KeyboardRegion, panel: RightPanelMode, expected: FocusTarget) {
        #expect(FocusTarget.next(pressing: side, from: region, panel: panel) == expected)
    }
}
