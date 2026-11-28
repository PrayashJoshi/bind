import AppKit
import Foundation
import Testing
@testable import Bind

@MainActor
@Suite struct BindCommandPaletteTests {
    @MainActor final class Env {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("bind-palette-\(UUID().uuidString)", isDirectory: true)
        let names = SourceNameIndex()
        let layout = LayoutState()
        let keymap: KeymapStore
        let palette: CommandPaletteModel

        init() throws {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            keymap = KeymapStore(fileURL: dir.appendingPathComponent("keymap.json"))
            palette = CommandPaletteModel(layout: layout, names: names, keymap: keymap)
            layout.palette = palette
        }
        isolated deinit { try? FileManager.default.removeItem(at: dir) }
    }

    private func source(_ name: String, opened: TimeInterval? = nil, path: String = "") -> NamedSource {
        NamedSource(id: UUID(), name: name, ext: "md", kind: .markdown, folderKey: "f", rootKey: "r",
                    lastOpenedAt: opened.map { Date(timeIntervalSince1970: $0) }, path: path)
    }

    private func key(_ character: String, code: UInt16, _ flags: NSEvent.ModifierFlags) throws -> NSEvent {
        try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: 0, context: nil,
                                      characters: character, charactersIgnoringModifiers: character, isARepeat: false, keyCode: code))
    }

    private func fileNames(_ palette: CommandPaletteModel) -> [String] {
        palette.rows.compactMap { if case .file(let source) = $0 { source.name } else { nil } }
    }

    @Test func emptyShowsRecentsAndTypingRanksAndCaps() throws {
        let env = try Env()
        env.names.replace(with: [source("Alpha", opened: 2), source("Beta", opened: 1), source("Not Alpha"), source("Unopened")]
                          + (0..<20_000).map { source("Note \($0) topic") })
        env.palette.toggle(actions: false)
        #expect(env.palette.isOpen)
        #expect(fileNames(env.palette) == ["Alpha", "Beta"])

        env.palette.setQuery("alpha")
        #expect(fileNames(env.palette) == ["Alpha", "Not Alpha"])      // a prefix before a contains

        env.palette.setQuery("topic")
        #expect(env.palette.rows.count == CommandPaletteModel.fileLimit)
        #expect(env.palette.selection == 0)
    }

    @Test func actionModeListsExactlyWhatIsAvailableWithItsKey() throws {
        let env = try Env()
        env.palette.toggle(actions: true)
        #expect(env.palette.query == ">")
        let listed = env.palette.rows.compactMap { row -> (BindAction, String?)? in
            if case .action(let action, let key) = row { (action, key) } else { nil }
        }
        let expected = BindAction.allCases.filter { !$0.isPaletteToggle && env.layout.isAvailable($0) }
        #expect(listed.map(\.0) == expected)
        #expect(!listed.contains { $0.0 == .showInfo })                // no document open
        #expect(listed.first { $0.0 == .toggleSidebar }?.1 == "⌃⌘S")
        #expect(listed.first { $0.0 == .newFolder }?.1 == nil)

        env.palette.setQuery("> new n")
        guard case .action(.newNote, _)? = env.palette.rows.first else { Issue.record("expected New Note first"); return }
    }

    @Test func confirmingAnActionPerformsItAndCloses() throws {
        let env = try Env()
        let before = env.layout.showSidebar
        env.palette.toggle(actions: true)
        env.palette.setQuery(">Toggle Left")
        env.palette.confirm()
        #expect(!env.palette.isOpen)
        #expect(env.layout.showSidebar != before)
    }

    private func folderNames(_ store: BindMetadataStore, until wanted: String) async throws -> [String] {
        for _ in 0..<200 {
            let names = try await store.fetchAllFolders().map(\.name)
            if names.contains(wanted) { return names }
            try await Task.sleep(for: .milliseconds(10))
        }
        return try await store.fetchAllFolders().map(\.name)
    }

    @Test func newFolderAsksOnceAndReturnTakesTheDefault() async throws {
        let env = try Env()
        let store = BindMetadataStore(inMemory: true)
        env.layout.notes = BindStorageProvider(metadataStore: store, contentStorage: BindContentStorage(baseDirectory: env.dir))

        env.palette.toggle(actions: true)
        env.palette.setQuery(">New Folder")
        env.palette.confirm()
        #expect(env.palette.isOpen)                                    // the question, not the action
        #expect(env.palette.argument?.action == .newFolder)
        #expect(env.palette.query == "New Folder")
        #expect(try await store.fetchAllFolders().allSatisfy { $0.name != "New Folder" })

        env.palette.confirm()                                          // ↩ straight through
        #expect(!env.palette.isOpen)
        #expect(env.palette.argument == nil)
        #expect(try await folderNames(store, until: "New Folder").contains("New Folder"))

        env.layout.perform(.newFolder)                                 // a key or the menu asks the same way
        #expect(env.palette.argument?.action == .newFolder)
        env.palette.setQuery("  Research ")
        env.palette.confirm()
        #expect(try await folderNames(store, until: "Research").contains("Research"))

        env.layout.perform(.newFolder)
        env.palette.setQuery("")                                       // cleared: still the default, never a blank name
        env.palette.confirm()
        for _ in 0..<200 where try await store.fetchAllFolders().filter({ $0.name == "New Folder" }).count < 2 { try await Task.sleep(for: .milliseconds(10)) }
        #expect(try await store.fetchAllFolders().filter { $0.name == "New Folder" }.count == 2)
    }

    @Test func switchingToActionsLeavesTheQuestion() throws {
        let env = try Env()
        env.layout.perform(.newFolder)
        env.palette.toggle(actions: true)
        #expect(env.palette.argument == nil)
        #expect(env.palette.query == ">")
        #expect(!env.palette.rows.isEmpty)
    }

    @Test func arrowsStayInsideTheList() throws {
        let env = try Env()
        env.names.replace(with: [source("A", opened: 2), source("B", opened: 1)])
        env.palette.toggle(actions: false)
        env.palette.move(by: -1)
        #expect(env.palette.selection == 0)
        env.palette.move(by: 5)
        #expect(env.palette.selection == 1)
    }

    @Test func theDefaultKeysAreBound() throws {
        let env = try Env()
        #expect(env.keymap.shortcut(for: .openPalette)?.keyString == "cmd+p")
        #expect(env.keymap.shortcut(for: .openPaletteActions)?.keyString == "cmd+shift+p")
        #expect(env.keymap.shortcut(for: .newNote)?.keyString == "cmd+n")
    }

    @Test func whileOpenOtherCommandsAreHeldBackAndItsKeysStillWork() throws {
        let env = try Env()
        let open = try key("p", code: 35, [.command])
        #expect(env.layout.handleKeyEquivalent(open, keymap: env.keymap))
        #expect(env.palette.isOpen)

        let sidebar = env.layout.showSidebar
        #expect(env.layout.handleKeyEquivalent(try key("s", code: 1, [.control, .command]), keymap: env.keymap))     // taken, so the menu doesn't run it
        #expect(env.layout.showSidebar == sidebar)
        #expect(!env.layout.handleKeyEquivalent(try key("a", code: 0, [.command]), keymap: env.keymap))     // the field's Select All
        #expect(env.palette.isOpen)

        #expect(env.layout.handleKeyEquivalent(try key("P", code: 35, [.command, .shift]), keymap: env.keymap))
        #expect(env.palette.isOpen)
        #expect(env.palette.query == ">")                              // the other key switches
        #expect(env.layout.handleKeyEquivalent(try key("P", code: 35, [.command, .shift]), keymap: env.keymap))
        #expect(!env.palette.isOpen)

        #expect(env.layout.handleKeyEquivalent(try key("s", code: 1, [.control, .command]), keymap: env.keymap))     // and everything is back
        #expect(env.layout.showSidebar != sidebar)
    }
}
