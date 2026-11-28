//
//  KeymapStore.swift
//  Bind
//
//  Lightweight keymap engine and persistent keymap.json store.
//

import AppKit
import Foundation
import Observation

// MARK: - BindAction

public enum BindAction: String, CaseIterable, Codable, Identifiable, Sendable {
    case toggleSidebar = "workspace.toggleSidebar"
    case toggleRightPanel = "workspace.toggleRightPanel"
    case focusSidebar = "workspace.focusSidebar"
    case focusRightPanel = "workspace.focusRightPanel"
    case showHome = "workspace.showHome"
    case showLibrary = "workspace.showLibrary"
    /// Every image on the Library page. No default key, so it can be bound.
    case showGallery = "workspace.showGallery"
    /// The sidebar's Info tab, for the document in the main area.
    case showInfo = "workspace.showInfo"
    case showPeek = "workspace.showPeek"
    case showChat = "workspace.showChat"
    case openPeekInTab = "workspace.openPeekInTab"
    case newNote = "workspace.newNote"
    case newQuickNote = "workspace.newQuickNote"
    case addToAbout = "workspace.addToAbout"
    case saveDocument = "document.save"
    /// ⌥⌘W: a note's reading column or full width; a PDF's page width or whole page.
    case toggleMarkdownWidth = "markdown.toggleWidth"
    case zoomIn = "pdf.zoomIn"
    case zoomOut = "pdf.zoomOut"
    /// Back to the page's width.
    case zoomToFit = "pdf.zoomToFit"
    case goToPage = "pdf.goToPage"
    /// Dark PDF pages in a dark appearance, on or off. No default key.
    case toggleDarkPages = "pdf.toggleDarkPages"
    case findInDocument = "pdf.find"
    case findNext = "pdf.findNext"
    case findPrevious = "pdf.findPrevious"
    /// ⌘' / ⇧⌘': the next or previous mark in the document, with its pill.
    case nextMark = "document.nextMark"
    case previousMark = "document.previousMark"
    /// Lock or unlock the document in the main tab. No default key.
    case toggleDocumentLock = "document.toggleLock"
    case newFolder = "workspace.newFolder"
    case importSkill = "chat.importSkill"
    case toggleAgentPet = "chat.togglePet"
    /// Puts the keyboard in the pet's reply popup. No default key.
    case replyToAgentPet = "chat.replyInPet"
    case newGoal = "chat.newGoal"
    case openPalette = "workspace.openPalette"
    /// The same popup, starting with `>`.
    case openPaletteActions = "workspace.openPaletteActions"
    case newTab = "workspace.newTab"
    case closeTab = "workspace.closeTab"
    case nextTab = "workspace.nextTab"
    case previousTab = "workspace.previousTab"
    /// ⌘1 to ⌘8 are the document tabs in strip order; ⌘9 is always the last one.
    case selectTab1 = "workspace.selectTab1"
    case selectTab2 = "workspace.selectTab2"
    case selectTab3 = "workspace.selectTab3"
    case selectTab4 = "workspace.selectTab4"
    case selectTab5 = "workspace.selectTab5"
    case selectTab6 = "workspace.selectTab6"
    case selectTab7 = "workspace.selectTab7"
    case selectTab8 = "workspace.selectTab8"
    case selectTab9 = "workspace.selectTab9"
    /// Back to what was active before: the last tab, the last chat, or Peek's previous item, by where the keyboard is.
    case cycleLastActive = "workspace.cycleLastActive"
    case navigateBack = "workspace.navigateBack"
    case navigateForward = "workspace.navigateForward"
    case openSettings = "workspace.openSettings"
    case newChatSession = "chat.newSession"
    /// Stops a running reply. Escape, but only with the keyboard in Chat and a reply running.
    case cancelStream = "chat.cancelStream"
    case toggleChatHistory = "chat.toggleHistory"
    case importFiles = "library.import"
    /// Debug aid: deletes and rebuilds the search index. No default shortcut.
    case rebuildIndex = "index.rebuild"
    /// Reverses the last link repair. No default key.
    case undoLinkRepair = "links.undoRepair"

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .toggleSidebar: return "Toggle Left Sidebar"
        case .toggleRightPanel: return "Toggle Right Panel"
        case .focusSidebar: return "Toggle Focus: Left Sidebar"
        case .focusRightPanel: return "Toggle Focus: Right Panel"
        case .showHome: return "Show Home"
        case .showLibrary: return "Show Library"
        case .showGallery: return "Show Gallery"
        case .showInfo: return "Show Info"
        case .showPeek: return "Show Peek"
        case .showChat: return "Show Chat"
        case .openPeekInTab: return "Open Peek in Tab"
        case .newNote: return "New Note"
        case .newQuickNote: return "New Quick Note"
        case .addToAbout: return "Add to About"
        case .saveDocument: return "Save or File Note"
        case .toggleMarkdownWidth: return "Toggle Page Width"
        case .zoomIn: return "Zoom In"
        case .zoomOut: return "Zoom Out"
        case .zoomToFit: return "Zoom to Fit Width"
        case .goToPage: return "Go to Page…"
        case .toggleDarkPages: return "Darken PDF Pages in Dark Mode"
        case .findInDocument: return "Find…"
        case .findNext: return "Find Next"
        case .findPrevious: return "Find Previous"
        case .nextMark: return "Next Mark"
        case .previousMark: return "Previous Mark"
        case .toggleDocumentLock: return "Lock or Unlock Document"
        case .newFolder: return "New Folder…"
        case .importSkill: return "Import Skill…"
        case .toggleAgentPet: return "Toggle Agent Pet"
        case .replyToAgentPet: return "Reply from Pet…"
        case .newGoal: return "New Goal…"
        case .openPalette: return "Go to File…"
        case .openPaletteActions: return "Command Palette…"
        case .newTab: return "New Tab"
        case .closeTab: return "Close Active Tab"
        case .nextTab: return "Select Next Tab"
        case .previousTab: return "Select Previous Tab"
        case .selectTab1: return "Select Tab 1"
        case .selectTab2: return "Select Tab 2"
        case .selectTab3: return "Select Tab 3"
        case .selectTab4: return "Select Tab 4"
        case .selectTab5: return "Select Tab 5"
        case .selectTab6: return "Select Tab 6"
        case .selectTab7: return "Select Tab 7"
        case .selectTab8: return "Select Tab 8"
        case .selectTab9: return "Select Last Tab"
        case .cycleLastActive: return "Switch to Last Active"
        case .navigateBack: return "Back"
        case .navigateForward: return "Forward"
        case .openSettings: return "Open Settings Tab"
        case .newChatSession: return "New Chat Conversation"
        case .cancelStream: return "Stop Generating"
        case .toggleChatHistory: return "Toggle Chat History"
        case .importFiles: return "Import Files…"
        case .rebuildIndex: return "Rebuild Search Index"
        case .undoLinkRepair: return "Undo Link Repair"
        }
    }

    public var category: String {
        switch self {
        case .toggleSidebar, .toggleRightPanel, .focusSidebar, .focusRightPanel, .showHome, .showLibrary, .showGallery, .showInfo, .showChat, .showPeek, .openPeekInTab, .newNote, .newQuickNote, .addToAbout, .saveDocument, .toggleMarkdownWidth, .toggleDocumentLock, .openSettings, .newFolder, .openPalette, .openPaletteActions:
            return "Workspace"
        case .newTab, .closeTab, .nextTab, .previousTab, .navigateBack, .navigateForward, .cycleLastActive,
             .selectTab1, .selectTab2, .selectTab3, .selectTab4, .selectTab5,
             .selectTab6, .selectTab7, .selectTab8, .selectTab9:
            return "Tabs"
        case .newChatSession, .cancelStream, .toggleChatHistory, .importSkill, .toggleAgentPet, .replyToAgentPet, .newGoal:
            return "Chat"
        case .importFiles, .rebuildIndex, .undoLinkRepair:
            return "Library"
        case .zoomIn, .zoomOut, .zoomToFit, .goToPage, .findInDocument, .findNext, .findPrevious, .nextMark, .previousMark, .toggleDarkPages:
            return "Document"
        }
    }

    public var defaultShortcutString: String {
        switch self {
        // ⌘B is bold. The editor owns its keys (see `reservedForEditor`), so the sidebar has Apple's Show Sidebar.
        case .toggleSidebar: return "ctrl+cmd+s"
        case .toggleRightPanel: return "cmd+r"
        case .focusSidebar: return "cmd+shift+b"
        case .focusRightPanel: return "cmd+shift+r"
        case .showHome: return "cmd+opt+1"
        case .showLibrary: return "cmd+opt+2"
        case .showGallery: return ""
        case .showInfo: return "cmd+opt+i"
        case .showPeek: return "cmd+opt+3"
        case .showChat: return "cmd+opt+4"
        case .openPeekInTab: return "cmd+opt+return"
        case .newNote: return "cmd+n"
        case .newQuickNote: return "cmd+opt+n"
        case .addToAbout: return "cmd+opt+a"
        case .saveDocument: return "cmd+s"
        case .toggleMarkdownWidth: return "cmd+opt+w"
        case .zoomIn: return "cmd+="
        case .zoomOut: return "cmd+-"
        case .zoomToFit: return "cmd+0"
        case .goToPage: return "cmd+opt+g"
        // macOS's find keys, taken only with the keyboard in a PDF, where no text field can have them.
        case .findInDocument: return "cmd+f"
        case .findNext: return "cmd+g"
        case .findPrevious: return "cmd+shift+g"
        // ⌘M is the system's Minimize, so the ⇧⌘ layer's "same region" reading gives way here, as for ⇧⌘I.
        // Xcode's next and previous issue.
        case .nextMark: return "cmd+'"
        case .previousMark: return "cmd+shift+'"
        case .toggleDocumentLock: return ""
        case .toggleDarkPages: return ""
        case .newFolder: return ""
        case .importSkill: return ""
        case .toggleAgentPet: return ""
        case .replyToAgentPet: return "cmd+opt+5"
        case .newGoal: return ""
        case .openPalette: return "cmd+p"
        case .openPaletteActions: return "cmd+shift+p"
        case .newTab: return ""
        case .closeTab: return "cmd+w"
        case .nextTab: return "ctrl+tab"
        case .previousTab: return "ctrl+shift+tab"
        case .selectTab1: return "cmd+1"
        case .selectTab2: return "cmd+2"
        case .selectTab3: return "cmd+3"
        case .selectTab4: return "cmd+4"
        case .selectTab5: return "cmd+5"
        case .selectTab6: return "cmd+6"
        case .selectTab7: return "cmd+7"
        case .selectTab8: return "cmd+8"
        case .selectTab9: return "cmd+9"
        case .cycleLastActive: return "cmd+\\"
        case .navigateBack: return "ctrl+cmd+left"
        case .navigateForward: return "ctrl+cmd+right"
        case .openSettings: return "cmd+,"
        case .newChatSession: return "cmd+t"
        case .cancelStream: return "escape"
        // Not ⌥⌘H: that is Hide Others.
        case .toggleChatHistory: return "cmd+shift+h"
        case .importFiles: return "cmd+shift+i"
        case .rebuildIndex, .undoLinkRepair: return ""
        }
    }

    /// Defaults that have since moved. Saved copies of these give way to the current default.
    static let retiredDefaults: [BindAction: Set<String>] = [
        .toggleSidebar: ["cmd+[", "cmd+b"],
        // ⌘[ and ⌘] outdent and indent in a text view.
        .navigateBack: ["cmd+["],
        .navigateForward: ["cmd+]"],
        .toggleRightPanel: ["cmd+]", "cmd+opt+i"],
        .newChatSession: ["cmd+n"],
        .newTab: ["cmd+t"],
        // ⌘1 to ⌘9 now select tabs, and the panel group moved to ⌘⌥1 to ⌘⌥4.
        .showHome: ["cmd+1"],
        .showLibrary: ["cmd+2"],
        .showPeek: ["cmd+opt+1"],
        .showChat: ["cmd+opt+2"]
    ]

    /// Where an action applies. A key can mean different things in different scopes.
    public enum Scope: Sendable {
        case global
        /// Only with the keyboard in Chat (composer or transcript).
        case chat
        /// Only with the keyboard in a PDF.
        case pdf
        /// Only with the keyboard in a document: a PDF, a note, a text or code file.
        case document
        /// The keyboard is in an editable text view. Not an action scope: it makes reserved keys go to the editor.
        case textEditing
    }

    /// Keys that belong to a text editor. No global action may default to one, and with the keyboard in an
    /// editable text view they are never taken as global actions.
    static let reservedForEditor: Set<String> = [
        "cmd+b", "cmd+i", "cmd+u", "cmd+k", "cmd+e", "cmd+[", "cmd+]",
        "cmd+z", "cmd+a", "cmd+c", "cmd+v", "cmd+x",
        "cmd+shift+k", "cmd+shift+x", "cmd+/"
    ]

    /// A global action may not take an editor key: in a text view the editor would always get it first.
    func refusesEditorKey(_ shortcut: KeyShortcut) -> Bool {
        scope == .global && Self.reservedForEditor.contains(shortcut.keyString)
    }

    public var scope: Scope {
        switch self {
        case .cancelStream: return .chat
        case .zoomIn, .zoomOut, .zoomToFit, .goToPage, .findInDocument, .findNext, .findPrevious: return .pdf
        case .nextMark, .previousMark: return .document
        default: return .global
        }
    }

    /// Two actions can share a key only when their scopes can never both be active.
    func scopeOverlaps(_ other: BindAction) -> Bool {
        scope == .global || other.scope == .global || scope == other.scope
    }

    public var defaultShortcut: KeyShortcut? {
        KeyShortcut(string: defaultShortcutString)
    }

    public static var defaultBindings: [BindAction: KeyShortcut] {
        var dict: [BindAction: KeyShortcut] = [:]
        for action in allCases {
            if let shortcut = action.defaultShortcut {
                dict[action] = shortcut
            }
        }
        return dict
    }
}

// MARK: - KeyShortcut

nonisolated public struct KeyShortcut: Equatable, Hashable, Codable, Sendable {
    public var key: String
    public var command: Bool
    public var option: Bool
    public var control: Bool
    public var shift: Bool

    public init(
        key: String,
        command: Bool = false,
        option: Bool = false,
        control: Bool = false,
        shift: Bool = false
    ) {
        self.key = key.lowercased()
        self.command = command
        self.option = option
        self.control = control
        self.shift = shift
    }

    public var modifierFlags: NSEvent.ModifierFlags {
        var flags: NSEvent.ModifierFlags = []
        if control { flags.insert(.control) }
        if option { flags.insert(.option) }
        if shift { flags.insert(.shift) }
        if command { flags.insert(.command) }
        return flags
    }

    /// Normalized lowercase string format (e.g. "cmd+[", "cmd+opt+t", "ctrl+shift+tab").
    public var keyString: String {
        var parts: [String] = []
        if control { parts.append("ctrl") }
        if command { parts.append("cmd") }
        if option { parts.append("opt") }
        if shift { parts.append("shift") }
        parts.append(key.lowercased())
        return parts.joined(separator: "+")
    }

    /// macOS HIG standard symbols representation (e.g. "⌘[", "⌥⌘T", "⌃⇥", "⌃⇧⇥").
    public var displaySymbols: String {
        var symbols = ""
        if control { symbols.append("⌃") }
        if option { symbols.append("⌥") }
        if shift { symbols.append("⇧") }
        if command { symbols.append("⌘") }
        symbols.append(Self.displayKey(for: key))
        return symbols
    }

    public static func displayKey(for key: String) -> String {
        switch key.lowercased() {
        case "tab": return "⇥"
        case "return", "enter": return "↩"
        case "escape", "esc": return "⎋"
        case "delete", "backspace": return "⌫"
        case "space": return "␣"
        case "up": return "↑"
        case "down": return "↓"
        case "left": return "←"
        case "right": return "→"
        default:
            if key.count == 1 {
                return key.uppercased()
            }
            return key.capitalized
        }
    }

    /// Parses normalized strings such as `"cmd+["`, `"cmd+opt+t"`, `"ctrl+shift+tab"`.
    public init?(string: String) {
        let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !trimmed.isEmpty else { return nil }

        let rawTokens = trimmed.components(separatedBy: "+")
        guard !rawTokens.isEmpty else { return nil }

        var cmd = false
        var opt = false
        var ctrl = false
        var shft = false
        var parsedKey: String?

        // Edge case: ending with "++" means key is "+"
        if trimmed.hasSuffix("++") {
            parsedKey = "+"
        }

        for token in rawTokens {
            let t = token.trimmingCharacters(in: .whitespaces)
            switch t {
            case "cmd", "command":
                cmd = true
            case "opt", "option", "alt":
                opt = true
            case "ctrl", "control":
                ctrl = true
            case "shift":
                shft = true
            default:
                if !t.isEmpty && parsedKey == nil {
                    parsedKey = t
                }
            }
        }

        guard let key = parsedKey, !key.isEmpty else { return nil }
        self.key = key
        self.command = cmd
        self.option = opt
        self.control = ctrl
        self.shift = shft
    }

    /// Constructs a `KeyShortcut` from an `NSEvent`, requiring at least one modifier key.
    public init?(event: NSEvent) {
        let flags = event.modifierFlags.intersection([.command, .option, .control, .shift])
        let cmd = flags.contains(.command)
        let opt = flags.contains(.option)
        let ctrl = flags.contains(.control)
        let shft = flags.contains(.shift)

        guard cmd || opt || ctrl || shft else { return nil }

        let parsedKey: String
        switch event.keyCode {
        case 48:
            parsedKey = "tab"
        case 36, 76:
            parsedKey = "return"
        case 53:
            parsedKey = "escape"
        case 51:
            parsedKey = "delete"
        case 49:
            parsedKey = "space"
        case 126:
            parsedKey = "up"
        case 125:
            parsedKey = "down"
        case 123:
            parsedKey = "left"
        case 124:
            parsedKey = "right"
        default:
            guard let chars = event.charactersIgnoringModifiers?.lowercased(), !chars.isEmpty else {
                return nil
            }
            parsedKey = String(chars.prefix(1))
        }

        self.key = parsedKey
        self.command = cmd
        self.option = opt
        self.control = ctrl
        self.shift = shft
    }

    /// Tests whether an `NSEvent` matches this shortcut.
    public func matches(event: NSEvent) -> Bool {
        let eventModifiers = event.modifierFlags.intersection([.command, .option, .control, .shift])
        guard eventModifiers == self.modifierFlags else { return false }

        let lowerKey = key.lowercased()

        // Tab (keyCode 48 or \t / backtab)
        if lowerKey == "tab" {
            if event.keyCode == 48 { return true }
            if let chars = event.charactersIgnoringModifiers,
               chars == "\t" || chars == "\u{19}" || chars == "\u{0019}" {
                return true
            }
            return false
        }

        // Return / Enter (keyCode 36/76 or \r/\n)
        if lowerKey == "return" || lowerKey == "enter" {
            if event.keyCode == 36 || event.keyCode == 76 { return true }
            if let chars = event.charactersIgnoringModifiers, chars == "\r" || chars == "\n" {
                return true
            }
            return false
        }

        // Escape (keyCode 53 or \u{1b})
        if lowerKey == "escape" || lowerKey == "esc" {
            if event.keyCode == 53 { return true }
            if let chars = event.charactersIgnoringModifiers, chars == "\u{1b}" {
                return true
            }
            return false
        }

        // Delete / Backspace (keyCode 51 or \u{7f}/\u{08})
        if lowerKey == "delete" || lowerKey == "backspace" {
            if event.keyCode == 51 { return true }
            if let chars = event.charactersIgnoringModifiers, chars == "\u{7f}" || chars == "\u{08}" {
                return true
            }
            return false
        }

        // Space
        if lowerKey == "space" {
            if event.keyCode == 49 { return true }
            if let chars = event.charactersIgnoringModifiers, chars == " " {
                return true
            }
            return false
        }

        // Arrow keys
        if lowerKey == "up" && event.keyCode == 126 { return true }
        if lowerKey == "down" && event.keyCode == 125 { return true }
        if lowerKey == "left" && event.keyCode == 123 { return true }
        if lowerKey == "right" && event.keyCode == 124 { return true }

        // Standard character comparison
        if let chars = event.charactersIgnoringModifiers?.lowercased(), chars == lowerKey { return true }
        // ⇧ on a punctuation key changes the character (⇧⌘' arrives as `"`); the unshifted one names the key.
        return event.modifierFlags.contains(.shift) && event.characters(byApplyingModifiers: [])?.lowercased() == lowerKey
    }

    // Codable conformance via SingleValueContainer
    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        let raw = try container.decode(String.self)
        guard let parsed = KeyShortcut(string: raw) else {
            throw DecodingError.dataCorruptedError(
                in: container,
                debugDescription: "Invalid KeyShortcut string: \(raw)"
            )
        }
        self = parsed
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(keyString)
    }
}

// MARK: - KeymapConfigItem

public struct KeymapConfigItem: Codable, Equatable, Sendable {
    public var action: String
    public var key: String

    public init(action: String, key: String) {
        self.action = action
        self.key = key
    }
}

// MARK: - KeymapStore

@MainActor
@Observable
public final class KeymapStore {
    public static let shared = KeymapStore()

    public let fileURL: URL
    public private(set) var bindings: [BindAction: KeyShortcut] = [:]
    public var isRecording: Bool = false
    public private(set) var parseError: String? = nil

    private var fileWatcherSource: (any DispatchSourceFileSystemObject)?
    private var didBecomeActiveObserver: (any NSObjectProtocol)?
    private var isSavingInternally: Bool = false

    public init(fileURL: URL = BindStoragePaths.keymapFile) {
        self.fileURL = fileURL

        if !FileManager.default.fileExists(atPath: fileURL.path) {
            self.bindings = BindAction.defaultBindings
            saveToDisk()
        } else {
            reloadFromDisk()
        }

        startWatching()
    }

    public func shortcut(for action: BindAction) -> KeyShortcut? {
        bindings[action]
    }

    public func conflictingAction(for shortcut: KeyShortcut, excluding action: BindAction) -> BindAction? {
        for (existingAction, existingShortcut) in bindings {
            if existingAction != action && existingShortcut == shortcut && existingAction.scopeOverlaps(action) {
                return existingAction
            }
        }
        return nil
    }

    public func setShortcut(_ shortcut: KeyShortcut?, for action: BindAction) {
        if let shortcut {
            if let conflict = conflictingAction(for: shortcut, excluding: action) {
                bindings.removeValue(forKey: conflict)
            }
            bindings[action] = shortcut
        } else {
            bindings.removeValue(forKey: action)
        }
        saveToDisk()
    }

    public func resetToDefaults() {
        bindings = BindAction.defaultBindings
        parseError = nil
        saveToDisk()
    }

    public func reloadFromDisk() {
        guard FileManager.default.fileExists(atPath: fileURL.path) else {
            resetToDefaults()
            return
        }

        do {
            let data = try Data(contentsOf: fileURL)
            let items = try JSONDecoder().decode([KeymapConfigItem].self, from: data)

            var newBindings = BindAction.defaultBindings
            for item in items {
                guard let action = BindAction(rawValue: item.action) else { continue }
                let trimmed = item.key.trimmingCharacters(in: .whitespacesAndNewlines)
                // The file saves every binding, so an old default looks like a choice. It isn't one.
                if BindAction.retiredDefaults[action]?.contains(trimmed) == true { continue }
                if trimmed.isEmpty {
                    newBindings.removeValue(forKey: action)
                } else if let parsed = KeyShortcut(string: trimmed) {
                    // Evict any existing conflicts
                    for (otherAction, otherShortcut) in newBindings where otherShortcut == parsed {
                        if otherAction != action && otherAction.scopeOverlaps(action) {
                            newBindings.removeValue(forKey: otherAction)
                        }
                    }
                    newBindings[action] = parsed
                }
            }

            self.bindings = newBindings
            self.parseError = nil
        } catch {
            // Keep current in-memory bindings intact and record diagnostic error
            self.parseError = error.localizedDescription
        }
    }

    public func action(for event: NSEvent, activeScopes: Set<BindAction.Scope> = [.global]) -> BindAction? {
        let editing = activeScopes.contains(.textEditing)
        for (action, shortcut) in bindings where activeScopes.contains(action.scope) {
            if editing, action.refusesEditorKey(shortcut) { continue }
            if shortcut.matches(event: event) {
                return action
            }
        }
        return nil
    }

    private func saveToDisk() {
        isSavingInternally = true
        defer { isSavingInternally = false }

        do {
            try FileManager.default.createDirectory(
                at: fileURL.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )

            let items: [KeymapConfigItem] = BindAction.allCases
                .sorted(by: { $0.rawValue < $1.rawValue })
                .map { action in
                    KeymapConfigItem(
                        action: action.rawValue,
                        key: bindings[action]?.keyString ?? ""
                    )
                }

            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let data = try encoder.encode(items)
            try data.write(to: fileURL, options: .atomic)
            self.parseError = nil
        } catch {
            self.parseError = "Failed to save keymap.json: \(error.localizedDescription)"
        }
    }

    private func startWatching() {
        stopWatching()

        let path = fileURL.path
        let fd = open(path, O_EVTONLY)
        if fd >= 0 {
            let source = DispatchSource.makeFileSystemObjectSource(
                fileDescriptor: fd,
                eventMask: [.write, .rename, .delete],
                queue: .main
            )
            source.setEventHandler { [weak self] in
                guard let self else { return }
                guard !self.isSavingInternally else { return }
                self.reloadFromDisk()
                let flags = source.data
                if flags.contains(.rename) || flags.contains(.delete) {
                    self.startWatching()
                }
            }
            source.setCancelHandler {
                close(fd)
            }
            source.resume()
            self.fileWatcherSource = source
        }

        if didBecomeActiveObserver == nil {
            didBecomeActiveObserver = NotificationCenter.default.addObserver(
                forName: NSApplication.didBecomeActiveNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                guard let self, !self.isSavingInternally else { return }
                self.reloadFromDisk()
            }
        }
    }

    private func stopWatching() {
        fileWatcherSource?.cancel()
        fileWatcherSource = nil
        if let observer = didBecomeActiveObserver {
            NotificationCenter.default.removeObserver(observer)
            didBecomeActiveObserver = nil
        }
    }
}
