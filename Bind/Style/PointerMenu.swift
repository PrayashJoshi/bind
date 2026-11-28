import AppKit

/// A small keyboard-friendly choice with no new view: at the caret when there is one, else at the pointer.
@MainActor
enum PointerMenu {
    struct Choice {
        var title: String
        var indent = 0
    }

    /// The index picked, or nil when dismissed.
    static func choose(_ choices: [Choice], header: String? = nil) -> Int? {
        let menu = NSMenu()
        let picker = Picker()
        if let header {
            menu.addItem(withTitle: header, action: nil, keyEquivalent: "").isEnabled = false
        }
        for (index, choice) in choices.enumerated() {
            let item = NSMenuItem(title: choice.title, action: #selector(Picker.pick(_:)), keyEquivalent: "")
            item.target = picker
            item.tag = index
            item.indentationLevel = choice.indent
            menu.addItem(item)
        }
        menu.popUp(positioning: nil, at: anchor, in: nil)
        return picker.chosen
    }

    private static var anchor: NSPoint {
        guard let textView = NSApp.keyWindow?.firstResponder as? NSTextView else { return NSEvent.mouseLocation }
        let rect = textView.firstRect(forCharacterRange: textView.selectedRange(), actualRange: nil)
        return rect == .zero ? NSEvent.mouseLocation : NSPoint(x: rect.minX, y: rect.minY)
    }

    private final class Picker: NSObject {
        var chosen: Int?
        @objc func pick(_ sender: NSMenuItem) { chosen = sender.tag }
    }
}
