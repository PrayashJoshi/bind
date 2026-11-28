import AppKit
import Observation
import SwiftUI

/// ⌘P and ⇧⌘P: one popup, three states of one text field. Empty shows recents, typing finds files by name, and a
/// leading `>` lists every available action. The view stays mounted, so opening it only fills a list and moves focus.
@MainActor
@Observable
final class CommandPaletteModel {
    enum Row: Identifiable, Hashable {
        case file(NamedSource)
        case action(BindAction, key: String?)

        var id: String {
            switch self {
            case .file(let source): return source.id.uuidString
            case .action(let action, _): return action.rawValue
            }
        }
    }

    nonisolated static let actionPrefix = ">"
    nonisolated static let fileLimit = 30
    static let placeholder = "Go to a file, or type > for actions"

    /// The one thing an action may ask, in the same field. ↩ with nothing changed takes the default, so it's never a step you have to do.
    struct Argument: Equatable {
        let action: BindAction
        let prompt: String
        let fallback: String
        let detail: String
    }

    private(set) var isOpen = false
    private(set) var argument: Argument?
    private(set) var query = ""
    private(set) var rows: [Row] = []
    private(set) var selection = 0

    @ObservationIgnored private weak var layout: LayoutState?
    @ObservationIgnored private let names: SourceNameIndex
    @ObservationIgnored private let keymap: KeymapStore
    @ObservationIgnored weak var field: PaletteTextField?
    @ObservationIgnored private weak var returnResponder: NSResponder?

    init(layout: LayoutState, names: SourceNameIndex = .shared, keymap: KeymapStore? = nil) {
        self.layout = layout
        self.names = names
        self.keymap = keymap ?? .shared
    }

    /// The other palette key switches state instead of closing.
    func toggle(actions: Bool) {
        if isOpen {
            if query.hasPrefix(Self.actionPrefix) == actions { close() } else { fill(actions ? Self.actionPrefix : "") }
            return
        }
        open()
        fill(actions ? Self.actionPrefix : "")
        placeCaretAtEnd()
    }

    private func open() {
        returnResponder = Self.resting(NSApp?.keyWindow?.firstResponder)
        isOpen = true
        field?.isLive = true
        field?.window?.makeFirstResponder(field)
    }

    /// Puts the action's question in the field, its default selected so typing replaces it.
    func ask(_ action: BindAction) {
        guard let asked = question(for: action) else { return }
        if !isOpen { open() }
        argument = asked
        rows = []
        selection = 0
        query = asked.fallback
        field?.placeholderString = asked.prompt
        field?.stringValue = asked.fallback
        field?.currentEditor()?.selectAll(nil)
    }

    private func question(for action: BindAction) -> Argument? {
        guard let layout else { return nil }
        switch action {
        case .newFolder:
            return Argument(action: action, prompt: "Folder name", fallback: "New Folder", detail: "In \(layout.newFolderLocation.displayName)")
        case .newGoal:
            return Argument(action: action, prompt: "Goal title", fallback: "", detail: "Something you are working toward")
        default:
            return nil
        }
    }

    /// A field being edited reports its shared field editor as the responder. The field itself is what can take focus back.
    private static func resting(_ responder: NSResponder?) -> NSResponder? {
        if let editor = responder as? NSTextView, editor.isFieldEditor, let owner = editor.delegate as? NSResponder { return owner }
        return responder
    }

    private func fill(_ text: String) {
        argument = nil
        field?.placeholderString = Self.placeholder
        field?.stringValue = text
        setQuery(text)
        placeCaretAtEnd()
    }

    private func placeCaretAtEnd() {
        field?.currentEditor()?.selectedRange = NSRange(location: (query as NSString).length, length: 0)
    }

    func setQuery(_ text: String) {
        query = text
        guard argument == nil else { return }
        selection = 0
        if text.hasPrefix(Self.actionPrefix) {
            rows = actionRows(matching: String(text.dropFirst(Self.actionPrefix.count)))
        } else {
            rows = names.complete(text, limit: Self.fileLimit, from: layout?.activeTab?.sourceID).map(Row.file)
        }
    }

    private func actionRows(matching text: String) -> [Row] {
        let available = BindAction.allCases.filter { !$0.isPaletteToggle && layout?.isAvailable($0) == true }
        let needle = text.trimmingCharacters(in: .whitespaces)
        var ranked = available
        if !needle.isEmpty {
            let matches = available.filter { $0.title.localizedCaseInsensitiveContains(needle) }
            ranked = matches.filter { $0.title.lowercased().hasPrefix(needle.lowercased()) }
                + matches.filter { !$0.title.lowercased().hasPrefix(needle.lowercased()) }
        }
        return ranked.map { .action($0, key: keymap.shortcut(for: $0)?.displaySymbols) }
    }

    func move(by delta: Int) {
        guard !rows.isEmpty else { return }
        selection = min(max(selection + delta, 0), rows.count - 1)
    }

    func select(_ index: Int) {
        if rows.indices.contains(index) { selection = index }
    }

    /// Runs the selected row. Files open with the link gestures: here, Peek, or a new tab.
    func confirm(_ target: LinkTarget = .here) {
        guard isOpen, let layout else { return }
        if let argument {
            let typed = query.trimmingCharacters(in: .whitespacesAndNewlines)
            close()
            layout.perform(argument.action, with: typed.isEmpty ? argument.fallback : typed)
            return
        }
        guard rows.indices.contains(selection) else { return }
        switch rows[selection] {
        case .action(let action, _):
            if question(for: action) != nil { ask(action); return }
            close()                 // first, so an action that asks where the keyboard is gets the real answer
            layout.perform(action)
        case .file(let source):
            // Peek leaves the caret where it was, and so does a file already showing. A newly shown surface takes focus itself.
            close(restoringFocus: target == .peek || layout.activeTab?.sourceID == source.id)
            Task { await layout.open(sourceID: source.id, target: target) }
        }
    }

    func close(restoringFocus: Bool = true) {
        guard isOpen else { return }
        isOpen = false
        argument = nil
        field?.placeholderString = Self.placeholder
        field?.isLive = false
        field?.window?.makeFirstResponder(restoringFocus ? returnResponder : nil)
        field?.stringValue = ""
        returnResponder = nil
    }

    /// While open, nothing but the palette's own keys acts on the view behind it.
    func blocks(_ action: BindAction) -> Bool { isOpen && !action.isPaletteToggle }
}

extension BindAction {
    var isPaletteToggle: Bool { self == .openPalette || self == .openPaletteActions }
}

extension LayoutState {
    /// The window's key hook. Returning false lets the event go on: ⌘A in the field, ⌘Q to the menu.
    func handleKeyEquivalent(_ event: NSEvent, keymap: KeymapStore? = nil) -> Bool {
        let action = (keymap ?? .shared).action(for: event, activeScopes: activeKeyScopes)
        guard palette.isOpen else {
            guard let action, isAvailable(action) else { return false }
            perform(action)
            return true
        }
        if event.keyCode == 36 || event.keyCode == 76, event.modifierFlags.contains(.command) {
            palette.confirm(LinkTarget(modifiers: event.modifierFlags))
            return true
        }
        guard let action else { return false }
        if action.isPaletteToggle { perform(action) }
        return true             // kept from the menu too, whose items carry the same keys
    }

    /// Opens a source the way a link would.
    func open(sourceID: UUID, target: LinkTarget) async {
        guard let item = await notes.item(forSourceID: sourceID) else { return }
        switch target {
        case .newTab:
            openTab(for: item, inBackground: true)
        case .peek:
            _ = await openPeek(item)
        case .here:
            if let from = activeTab?.sourceID { await navigate(from: from, to: item) } else { openTab(for: item) }
        }
    }

    /// The Library page's folder, or the library root from a view that isn't a folder.
    var newFolderLocation: ActiveStorageLocation { selectedStorageLocation.holdsFiles ? selectedStorageLocation : .rootLibrary }

    /// An action that asked the palette a question, with the answer.
    func perform(_ action: BindAction, with answer: String) {
        switch action {
        case .newFolder:
            let place = newFolderLocation
            Task {
                do { selectedStorageLocation = try await notes.createSubfolder(name: answer, in: place) }
                catch { LibraryImporter.present(error: error) }
            }
        case .newGoal:
            let title = answer.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !title.isEmpty else { return }
            Task {
                do { try await BindMetadataStore.shared.createGoal(GoalRecord(title: title)) }
                catch { LibraryImporter.present(error: error) }
            }
        default:
            perform(action)
        }
    }
}

/// Refuses the keyboard while the palette is closed, so a hidden field can't be tabbed into.
final class PaletteTextField: NSTextField {
    var isLive = false
    override var acceptsFirstResponder: Bool { isLive && super.acceptsFirstResponder }
    override var canBecomeKeyView: Bool { isLive && super.canBecomeKeyView }
}

/// An AppKit field because the arrows, Return and Esc arrive as commands here, before anything else can act on them.
private struct PaletteField: NSViewRepresentable {
    let model: CommandPaletteModel

    func makeNSView(context: Context) -> PaletteTextField {
        let field = PaletteTextField()
        field.isBordered = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.font = .systemFont(ofSize: 16)
        field.placeholderString = CommandPaletteModel.placeholder
        field.cell?.usesSingleLineMode = true
        field.cell?.lineBreakMode = .byTruncatingTail
        field.delegate = context.coordinator
        model.field = field
        return field
    }

    func updateNSView(_ field: PaletteTextField, context: Context) {}

    func makeCoordinator() -> Coordinator { Coordinator(model: model) }

    final class Coordinator: NSObject, NSTextFieldDelegate {
        let model: CommandPaletteModel
        init(model: CommandPaletteModel) { self.model = model }

        func controlTextDidChange(_ notification: Notification) {
            if let field = notification.object as? NSTextField { model.setQuery(field.stringValue) }
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
            switch selector {
            case #selector(NSResponder.moveUp(_:)): model.move(by: -1)
            case #selector(NSResponder.moveDown(_:)): model.move(by: 1)
            case #selector(NSResponder.insertNewline(_:)): model.confirm()
            case #selector(NSResponder.cancelOperation(_:)): model.close()
            default: return false
            }
            return true
        }
    }
}

struct CommandPaletteView: View {
    let model: CommandPaletteModel

    private static let rowHeight: CGFloat = 32
    private static let visibleRows = 10

    var body: some View {
        ZStack(alignment: .top) {
            if model.isOpen {
                Color.clear.contentShape(Rectangle()).onTapGesture { model.close() }
            }
            panel.padding(.top, 72)
        }
        .opacity(model.isOpen ? 1 : 0)
        .allowsHitTesting(model.isOpen)
        .accessibilityHidden(!model.isOpen)
    }

    private var panel: some View {
        VStack(spacing: 0) {
            PaletteField(model: model)
                .padding(.horizontal, 14)
                .frame(height: 44)
            if let argument = model.argument {
                Divider()
                Text(argument.detail)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 14)
                    .frame(maxWidth: .infinity, minHeight: Self.rowHeight + 8, alignment: .leading)
            } else if model.isOpen {
                Divider()
                results
            }
        }
        .frame(width: 560)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(.separator))
        .shadow(radius: 18, y: 8)
    }

    @ViewBuilder private var results: some View {
        if model.rows.isEmpty {
            Text("No matches")
                .font(.callout)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, minHeight: Self.rowHeight + 8)
        } else {
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(Array(model.rows.enumerated()), id: \.element.id) { index, row in
                            rowView(row, isSelected: index == model.selection)
                                .id(row.id)
                                .contentShape(Rectangle())
                                .onTapGesture {
                                    model.select(index)
                                    model.confirm(LinkTarget(modifiers: NSApp.currentEvent?.modifierFlags ?? []))
                                }
                        }
                    }
                    .padding(4)
                }
                .frame(height: CGFloat(min(model.rows.count, Self.visibleRows)) * Self.rowHeight + 8)
                .onChange(of: model.selection) { _, selected in
                    if model.rows.indices.contains(selected) { proxy.scrollTo(model.rows[selected].id) }
                }
            }
        }
    }

    private func rowView(_ row: CommandPaletteModel.Row, isSelected: Bool) -> some View {
        HStack(spacing: 8) {
            switch row {
            case .file(let source):
                Image(systemName: source.kind.sidebarIcon).foregroundStyle(.secondary).frame(width: 18)
                Text(source.name).lineLimit(1).layoutPriority(1)
                if let ext = source.ext, !ext.isEmpty { Text(ext).foregroundStyle(.secondary) }
                Spacer(minLength: 8)
                if !source.path.isEmpty { Text(source.path).foregroundStyle(.secondary).lineLimit(1).truncationMode(.head) }
            case .action(let action, let key):
                Text(action.title).lineLimit(1).layoutPriority(1)
                Spacer(minLength: 8)
                if let key { Text(key).foregroundStyle(.secondary).monospacedDigit() }
            }
        }
        .font(.callout)
        .padding(.horizontal, 10)
        .frame(height: Self.rowHeight)
        .background(isSelected ? Color.accentColor.opacity(0.18) : .clear, in: RoundedRectangle(cornerRadius: 6))
    }
}
