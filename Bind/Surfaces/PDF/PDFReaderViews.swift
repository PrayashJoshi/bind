import AppKit
import Observation
import PDFKit

/// The 0-based page in the middle of a PDF's view. Changes only when that page changes, so a view reading it
/// redraws once per page, not once per scroll step.
@MainActor @Observable
final class PDFReadingPage {
    var index: Int?
}

/// PDFKit's view with Bind's context menu items above its own, and a hook for the moves PDFKit makes itself.
final class BindPDFView: PDFView {
    /// Items for a right-click at this point in the view. Empty leaves PDFKit's menu as it is.
    var extraMenuItems: ((NSPoint) -> [NSMenuItem])?
    /// PDFKit is about to follow an internal link (a contents entry, a cross-reference).
    var willFollowLink: (() -> Void)?
    /// True while Bind moves the view, so the move isn't taken for a link.
    var movingForBind = false

    /// True when the keyboard is in the page itself: this view or PDFKit's own view inside it.
    static func contains(_ responder: NSResponder?) -> Bool {
        var view = responder as? NSView
        while let current = view {
            if current is BindPDFView { return true }
            view = current.superview
        }
        return false
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        let extra = extraMenuItems?(convert(event.locationInWindow, from: nil)) ?? []
        let menu = super.menu(for: event) ?? NSMenu()
        MarkMenu.insert(extra, into: menu)
        menu.appearance = superview?.effectiveAppearance      // this view is held in aqua under dark pages
        return menu
    }

    override func go(to destination: PDFDestination) {
        if !movingForBind { willFollowLink?() }
        super.go(to: destination)
    }
}

/// The PDF surface's root: the find bar above the page. PDF-scoped keys are live with the keyboard anywhere in it.
/// It lays out both itself, so the page has its final size by the time the surface's `viewDidLayout` reads it
/// (inside a stack view the page is sized one layout pass later, and fit width read a stale width).
final class PDFReaderRootView: NSView {
    /// Holds the page view. The surface moves and sizes it (`PDFSurface.placePage`).
    let pageHost = NSView()
    weak var bar: NSView?
    /// The room under the find bar, from the last layout.
    private(set) var pageArea = NSRect.zero
    var onPageArea: ((NSRect) -> Void)?
    /// Behind the page area: seen for a moment beside the held page while the column widens.
    var backdrop = NSColor.underPageBackgroundColor {
        didSet { needsDisplay = true }
    }
    var onAppearanceChange: (() -> Void)?
    var onEnterWindow: (() -> Void)?

    override var isFlipped: Bool { true }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil { onEnterWindow?() }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        onAppearanceChange?()
    }

    override func layout() {
        super.layout()
        var rest = bounds
        if let bar, !bar.isHidden {
            let height = bar.fittingSize.height
            bar.frame = NSRect(x: 0, y: 0, width: bounds.width, height: height)
            rest.origin.y = height
            rest.size.height = max(0, bounds.height - height)
        }
        pageArea = rest
        onPageArea?(rest)
    }

    override func draw(_ dirtyRect: NSRect) {
        backdrop.setFill()
        pageArea.intersection(dirtyRect).fill()
    }

    static func contains(_ responder: NSResponder?) -> Bool {
        var view = responder as? NSView
        while let current = view {
            if current is PDFReaderRootView { return true }
            view = current.superview
        }
        return false
    }
}

/// ⌘F's bar: a search field, the count, previous and next, and Done. Return goes to the next match, ⇧Return to
/// the previous one, and Esc closes it.
final class PDFFindBar: NSView, NSSearchFieldDelegate {
    var onQuery: ((String) -> Void)?
    var onStep: ((_ forward: Bool) -> Void)?
    var onClose: (() -> Void)?

    private let field = NSSearchField()
    private let status = NSTextField(labelWithString: "")
    private let steps = NSSegmentedControl(images: [
        NSImage(systemSymbolName: "chevron.left", accessibilityDescription: "Previous match")!,
        NSImage(systemSymbolName: "chevron.right", accessibilityDescription: "Next match")!
    ], trackingMode: .momentary, target: nil, action: nil)

    override init(frame: NSRect) {
        super.init(frame: frame)
        field.placeholderString = "Find in document"
        field.delegate = self
        field.sendsSearchStringImmediately = true
        field.target = self
        field.action = #selector(queryChanged)
        status.textColor = .secondaryLabelColor
        status.font = .monospacedDigitSystemFont(ofSize: NSFont.smallSystemFontSize, weight: .regular)
        status.setContentHuggingPriority(.required, for: .horizontal)
        steps.target = self
        steps.action = #selector(stepped)
        steps.controlSize = .small
        let done = NSButton(title: "Done", target: self, action: #selector(close))
        done.controlSize = .small
        done.bezelStyle = .rounded
        let stack = NSStackView(views: [field, status, steps, done])
        stack.spacing = 8
        stack.edgeInsets = NSEdgeInsets(top: 6, left: 10, bottom: 6, right: 10)
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor), stack.trailingAnchor.constraint(equalTo: trailingAnchor),
            stack.topAnchor.constraint(equalTo: topAnchor), stack.bottomAnchor.constraint(equalTo: bottomAnchor),
            field.widthAnchor.constraint(greaterThanOrEqualToConstant: 140)
        ])
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    var query: String { field.stringValue }
    func setStatus(_ text: String) { status.stringValue = text }

    func focus() {
        window?.makeFirstResponder(field)
        field.selectText(nil)
    }

    @objc private func queryChanged() { onQuery?(field.stringValue) }
    @objc private func stepped() { onStep?(steps.selectedSegment == 1) }
    @objc private func close() { onClose?() }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        switch selector {
        case #selector(NSResponder.insertNewline(_:)):
            onStep?(NSApp.currentEvent?.modifierFlags.contains(.shift) != true)
            return true
        case #selector(NSResponder.cancelOperation(_:)):
            onClose?()
            return true
        default:
            return false
        }
    }
}
