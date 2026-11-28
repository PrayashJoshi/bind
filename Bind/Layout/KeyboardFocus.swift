//
//  KeyboardFocus.swift
//  Bind
//
//  ⇧⌘B and ⇧⌘R: one rule for both side panels, with no focus history.
//

import AppKit
import SwiftUI

/// Where the keyboard is, as far as the focus keys care.
enum KeyboardRegion: Equatable {
    case main, sidebar, rightPanel
}

enum FocusTarget: Equatable {
    case main, sidebar, peek, composer

    /// From outside a panel its key goes in. From inside, it goes to the main document.
    static func next(pressing side: KeyboardRegion, from region: KeyboardRegion, panel: RightPanelMode) -> FocusTarget {
        if side == region { return .main }
        switch side {
        case .sidebar: return .sidebar
        case .rightPanel: return panel == .peek ? .peek : .composer
        case .main: return .main
        }
    }
}

extension LayoutState {
    private var firstResponder: NSResponder? { NSApp?.keyWindow?.firstResponder }

    /// The tree's focus state can trail a click into a document, so a text view always wins.
    var sidebarHasFocus: Bool { sidebarTreeHasFocus && !(firstResponder is NSTextView) }
    var rightPanelHasFocus: Bool { peekHasFocus || ChatNSTextView.isChat(firstResponder) }

    private var keyboardRegion: KeyboardRegion {
        if rightPanelHasFocus { return .rightPanel }
        return sidebarHasFocus ? .sidebar : .main
    }

    func moveFocus(to side: KeyboardRegion) {
        let panel = rightPanelMode ?? displayedRightPanelMode
        focus(FocusTarget.next(pressing: side, from: keyboardRegion, panel: panel))
    }

    /// Opens what it needs. A panel that opens takes the keyboard, so no second key is needed.
    func focus(_ target: FocusTarget) {
        switch target {
        case .main:
            if activeTab?.documentKind == .library, browser.enterPage() { return }
            focusMain()
        case .sidebar:
            if !showSidebar { withAnimation(BindStyle.Motion.slow) { showSidebar = true } }
            sidebarFocusRequest = true
            revealActiveDocumentInSidebar()
        case .peek:
            peekTakesKeyboard = rightPanelMode != .peek
            setRightPanelMode(.peek)
            surfaces.focusPeek()
        case .composer:
            setRightPanelMode(.chat)
            ChatViewModel.shared.composerWantsFocus = true
        }
    }

    /// The Library page gave up the keyboard. The tree has to be on screen to take it.
    func returnKeyboardToTree() {
        guard activeTab?.documentKind == .library else { return }
        if !showSidebar { withAnimation(BindStyle.Motion.slow) { showSidebar = true } }
        sidebarFocusRequest = true
    }

    /// The sidebar opens on what is being read, not wherever its selection was left.
    private func revealActiveDocumentInSidebar() {
        guard let id = activeTab?.sourceID else { return }
        Task { if let item = await notes.item(forSourceID: id) { revealItemID = item.id } }
    }

    func focusMain() {
        if activeTab?.documentKind == .library {
            // A panel closing shouldn't draw connections nobody asked for, so the tree takes the keyboard back if it can.
            if browser.isInPage || !showSidebar, browser.enterPage() { return }
            if showSidebar { sidebarFocusRequest = true; return }
        }
        if sidebarTreeHasFocus { sidebarFocusRequest = false }
        surfaces.focusActive()
    }
}
