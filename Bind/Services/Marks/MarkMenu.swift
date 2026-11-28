import AppKit

/// The right-click items for marks, the same on every surface: Mark ▸ on a selection; Copy Quote, Copy as Quote (a
/// block quote with a link back, for a note), Change Intent ▸ and Remove Mark on a mark. Each surface puts them above its own menu.
@MainActor
enum MarkMenu {
    /// `markID` is the mark under the click. Otherwise `markSelection` is offered when non-nil.
    static func items(book: MarkBook, markID: UUID?, markSelection: ((MarkIntent) -> Void)?) -> [NSMenuItem] {
        if let markID, let mark = book.mark(markID) {
            let change = NSMenuItem(title: "Change Intent", action: nil, keyEquivalent: "")
            change.submenu = NSMenu(title: "Change Intent")
            for intent in MarkIntent.allCases {
                let item = ActionMenuItem(intent.title) { book.setIntent(markID, intent) }
                item.state = mark.intent == intent ? .on : .off
                change.submenu?.addItem(item)
            }
            return [
                ActionMenuItem("Copy Quote") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(mark.quote, forType: .string)
                },
                ActionMenuItem("Copy as Quote") { MarkClip.copy(mark) },
                change,
                ActionMenuItem("Remove Mark") { book.remove(markID) }
            ]
        }
        guard let markSelection else { return [] }
        let parent = NSMenuItem(title: "Mark", action: nil, keyEquivalent: "")
        parent.submenu = NSMenu(title: "Mark")
        for intent in MarkIntent.allCases { parent.submenu?.addItem(ActionMenuItem(intent.title) { markSelection(intent) }) }
        return [parent]
    }

    /// Puts `items` and a separator at the top of `menu`.
    static func insert(_ items: [NSMenuItem], into menu: NSMenu) {
        guard !items.isEmpty else { return }
        for (offset, item) in (items + [.separator()]).enumerated() { menu.insertItem(item, at: offset) }
    }
}

/// A menu item that runs a closure. Menu actions arrive on the main thread.
nonisolated final class ActionMenuItem: NSMenuItem {
    private let run: @MainActor () -> Void

    init(_ title: String, run: @escaping @MainActor () -> Void) {
        self.run = run
        super.init(title: title, action: #selector(runAction), keyEquivalent: "")
        target = self
    }

    required init(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    @objc private func runAction() {
        let run = run
        MainActor.assumeIsolated { run() }
    }
}
