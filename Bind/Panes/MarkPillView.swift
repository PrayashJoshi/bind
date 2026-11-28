import AppKit
import SwiftUI

/// Sits in the main column, invisible, and hands the pill's state and the column's frame to `MarkPillPanel`.
struct MarkPillOverlay: View {
    let pill: MarkPill
    let panel: MarkPillPanel

    var body: some View {
        GeometryReader { proxy in
            Color.clear
                .onChange(of: proxy.frame(in: .global), initial: true) { _, frame in panel.column = frame }
                .onChange(of: pill.presentation, initial: true) { _, presentation in panel.update(presentation) }
        }
        .allowsHitTesting(false)
    }
}

/// The pill in its own borderless child window, like a menu or a popover. A window of its own owns the cursor and the
/// clicks over it, so the I-beam and drags of the text beneath stop at its edge (a SwiftUI overlay in the main window
/// let both through). It takes the keyboard only for the note field; a Bind shortcut typed there closes it and goes on
/// to the main window.
@MainActor
final class MarkPillPanel {
    private let pill: MarkPill
    /// The main column in the main window's content view (SwiftUI's global space, top-left origin): the pill stays inside.
    var column: CGRect = .zero
    private var size: CGSize = .zero
    private var shown: MarkPill.Presentation?
    private var fades = 0

    private(set) lazy var window: MarkPillWindow = {
        let window = MarkPillWindow(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = true
        window.becomesKeyOnlyIfNeeded = true
        window.hidesOnDeactivate = true
        window.isReleasedWhenClosed = false
        window.animationBehavior = .none          // the fade below is the pill's only motion
        let host = PillHostingView(rootView: MarkPillContent(pill: pill) { [weak self] size in self?.resized(size) })
        host.sizingOptions = []                   // the panel is placed and sized here, not by constraints
        window.contentView = host
        window.onShortcut = { [weak self] event in self?.forward(event) ?? false }
        return window
    }()

    init(pill: MarkPill) { self.pill = pill }

    private var parent: NSWindow? { NSApp?.mainWindow.flatMap { $0 === window ? nil : $0 } ?? window.parent }

    func update(_ presentation: MarkPill.Presentation?) {
        guard let presentation, let parent else { return hide() }
        let appearing = shown == nil
        shown = presentation
        if window.parent !== parent {
            window.parent?.removeChildWindow(window)
            parent.addChildWindow(window, ordered: .above)
        }
        place()
        if appearing { fade(in: true) }
        if presentation.editingNote { window.makeKey() } else if window.isKeyWindow { parent.makeKey() }
    }

    private func hide() {
        guard shown != nil else { return }
        shown = nil
        if window.isKeyWindow { window.parent?.makeKey() }
        fade(in: false)
    }

    private func resized(_ size: CGSize) {
        self.size = size
        if shown != nil { place() }
    }

    /// Under the line, starting just left of the pointer (or the line's start); above it when there's no room below.
    private func place() {
        guard let shown, let parent, let content = parent.contentView, size.width > 0 else { return }
        let line = parent.convertToScreen(shown.rectInWindow)
        let flippedColumn = content.isFlipped ? column : CGRect(x: column.minX, y: content.bounds.height - column.maxY, width: column.width, height: column.height)
        let bounds = parent.convertToScreen(content.convert(flippedColumn, to: nil))
        let gap: CGFloat = 6
        var y = line.minY - gap - size.height
        if y < bounds.minY + 4 { y = line.maxY + gap }
        let pointer = shown.pointerX.map { parent.convertToScreen(CGRect(x: $0, y: 0, width: 0, height: 0)).minX } ?? line.minX
        let x = min(max(pointer - 14, bounds.minX + 8), bounds.maxX - size.width - 8)
        window.setFrame(CGRect(x: x, y: y, width: size.width, height: size.height), display: true)
        window.invalidateShadow()
    }

    private func fade(in appearing: Bool) {
        fades += 1
        let fade = fades
        let reduce = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        if appearing {
            window.alphaValue = reduce ? 1 : 0
            window.orderFront(nil)
        }
        guard !reduce else {
            if !appearing { window.orderOut(nil) }
            return
        }
        NSAnimationContext.runAnimationGroup({ context in
            context.duration = BindStyle.Motion.fadeDuration
            context.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            window.animator().alphaValue = appearing ? 1 : 0
        }, completionHandler: { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.fades == fade, !appearing else { return }
                self.window.orderOut(nil)
            }
        })
    }

    /// A Bind shortcut typed in the note field (⌘' to the next mark): the pill closes and the main window takes it. Other ⌘-keys (the note field's ⌘V) stay here.
    private func forward(_ event: NSEvent) -> Bool {
        guard let parent = window.parent, KeymapStore.shared.action(for: event, activeScopes: [.global, .document]) != nil else { return false }
        pill.hide()
        parent.makeKey()
        return parent.performKeyEquivalent(with: event)
    }
}

final class MarkPillWindow: NSPanel {
    var onShortcut: ((NSEvent) -> Bool)?
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        super.performKeyEquivalent(with: event) || onShortcut?(event) == true
    }
}

/// A click on a button works the first time, without first making the panel key.
private final class PillHostingView<Content: View>: NSHostingView<Content> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

/// What the panel hosts: the pill, kept through its fade-out, reporting its size.
private struct MarkPillContent: View {
    let pill: MarkPill
    let resized: (CGSize) -> Void
    @State private var last: MarkPill.Presentation?

    var body: some View {
        Group {
            if let presentation = pill.presentation ?? last {
                MarkPillView(pill: pill, presentation: presentation)
                    .fixedSize()
                    .onGeometryChange(for: CGSize.self) { $0.size } action: { resized($0) }
            }
        }
        .onChange(of: pill.presentation, initial: true) { _, presentation in if let presentation { last = presentation } }
    }
}

struct MarkPillView: View {
    let pill: MarkPill
    let presentation: MarkPill.Presentation
    @State private var note = ""
    /// The choice under the pointer: one thumb sliding between them.
    @State private var highlighted: MarkIntent?
    @FocusState private var noteFocused: Bool
    @Namespace private var thumb

    /// The mark this pill is on, read through its own presentation so it stays during the fade-out.
    private var mark: MarkRecord? {
        guard case .mark(let id) = presentation.target else { return nil }
        return pill.book(presentation.sourceID)?.mark(id)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 2) {
                ForEach(MarkIntent.allCases, id: \.self) { intent in
                    intentButton(intent)
                }
                if mark != nil {
                    Divider().frame(height: 16).padding(.horizontal, 4)
                    iconButton("pencil.line", "Edit Note") { pill.editNote() }
                    iconButton("doc.on.doc", "Copy Quote") { pill.copyQuote() }
                    iconButton("trash", "Remove Mark") { pill.remove() }
                }
            }
            .animation(BindStyle.Motion.fast, value: highlighted)
            if presentation.editingNote {
                TextField("Note", text: $note, axis: .vertical)
                    .textFieldStyle(.plain)
                    .lineLimit(1...4)
                    .frame(width: 260)
                    .padding(.horizontal, 8).padding(.vertical, 5)
                    .background(RoundedRectangle(cornerRadius: 6).fill(BindStyle.Color.hover))
                    .focused($noteFocused)
                    .onKeyPress(keys: [.return], phases: .down) { press in
                        if press.modifiers.contains(.shift) { note += "\n"; return .handled }
                        pill.saveNote(note)
                        return .handled
                    }
            } else if let existing = mark?.noteText {
                Text(existing).font(.callout).foregroundStyle(.secondary).lineLimit(3).frame(maxWidth: 260, alignment: .leading)
                    .padding(.horizontal, 6)
            }
        }
        .padding(.horizontal, 6).padding(.vertical, 5)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(BindStyle.Color.hairline))
        .onAppear { syncFocus() }
        .onChange(of: presentation) { _, _ in syncFocus() }
    }

    private func intentButton(_ intent: MarkIntent) -> some View {
        let selected = mark?.intent == intent
        return Button { pill.choose(intent) } label: {
            Label(intent.title, systemImage: intent.symbol)
                .labelStyle(.titleAndIcon)
                .font(.callout.weight(selected ? .semibold : .regular))
                .foregroundStyle(selected ? BindStyle.Color.mark(intent) : .primary)
                .padding(.horizontal, 8).padding(.vertical, 4)
                .background {
                    if highlighted == intent {
                        Capsule().fill(BindStyle.Color.hover).matchedGeometryEffect(id: "thumb", in: thumb)
                    } else if selected {
                        Capsule().fill(BindStyle.Color.mark(intent).opacity(0.18))
                    }
                }
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .onHover { highlighted = $0 ? intent : (highlighted == intent ? nil : highlighted) }
        .help("\(intent.title) (\(intent.key))")
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func iconButton(_ symbol: String, _ label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol).frame(width: 22, height: 20).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(.secondary)
        .help(label)
        .accessibilityLabel(label)
    }

    private func syncFocus() {
        note = mark?.noteText ?? ""
        noteFocused = presentation.editingNote
    }
}

nonisolated extension MarkIntent {
    var title: String {
        switch self {
        case .revisit: "Revisit"
        case .explain: "Explain"
        case .note: "Note"
        }
    }

    var symbol: String {
        switch self {
        case .revisit: "bookmark"
        case .explain: "questionmark.circle"
        case .note: "pencil"
        }
    }

    /// The key that chooses it while the pill shows, in the pill's order.
    var key: String {
        switch self {
        case .revisit: "1"
        case .explain: "2"
        case .note: "3"
        }
    }
}
