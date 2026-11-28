import AppKit
import BindMarkdownUI
import SwiftUI

/// A multi-line text input that sends on Enter and inserts a newline on Shift+Enter or Cmd+Enter.
/// Reports its content height so the parent can size it to fit (from 40pt to 180pt).
/// Intercepts image paste and guards against IME composition candidates.
public struct ChatInputTextView: NSViewRepresentable {
    @Binding public var text: String
    public var placeholder: String = "Ask anything..."
    public var onSend: () -> Void
    public var onPasteImage: ((Data) -> Void)?
    @Binding public var contentHeight: CGFloat
    public var resetToken: Int = 0
    public var fontSize: CGFloat = 13.5
    /// The height the field reports at one line and at most. A small popup asks for less than the panel does.
    public var minHeight: CGFloat = ChatInputTextView.minContentHeight
    public var maxHeight: CGFloat = ChatInputTextView.maxContentHeight

    public static let minContentHeight: CGFloat = 40
    public static let maxContentHeight: CGFloat = 180

    public final class FocusRef {
        weak var textView: ChatNSTextView?
        public init() {}
        public func focus() {
            guard let textView else { return }
            textView.window?.makeFirstResponder(textView)
        }
    }

    public let focusRef: FocusRef

    public init(
        text: Binding<String>,
        placeholder: String = "Ask anything...",
        contentHeight: Binding<CGFloat>,
        resetToken: Int = 0,
        fontSize: CGFloat = 13.5,
        minHeight: CGFloat = ChatInputTextView.minContentHeight,
        maxHeight: CGFloat = ChatInputTextView.maxContentHeight,
        focusRef: FocusRef = FocusRef(),
        onSend: @escaping () -> Void,
        onPasteImage: ((Data) -> Void)? = nil
    ) {
        self._text = text
        self.placeholder = placeholder
        self._contentHeight = contentHeight
        self.resetToken = resetToken
        self.fontSize = fontSize
        self.minHeight = minHeight
        self.maxHeight = maxHeight
        self.focusRef = focusRef
        self.onSend = onSend
        self.onPasteImage = onPasteImage
    }

    public func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }

    public func makeNSView(context: Context) -> NSScrollView {
        let scrollView = NSScrollView()
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = false
        scrollView.autohidesScrollers = true
        scrollView.drawsBackground = false
        scrollView.borderType = .noBorder

        let textView = ChatNSTextView()
        textView.delegate = context.coordinator
        textView.onSend = onSend
        textView.onPasteImage = onPasteImage
        textView.isRichText = false
        textView.allowsUndo = true
        textView.font = .systemFont(ofSize: fontSize)
        textView.textColor = .labelColor
        textView.drawsBackground = false
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.autoresizingMask = [.width]
        textView.textContainerInset = NSSize(width: 0, height: 4)
        textView.textContainer?.lineFragmentPadding = 0
        textView.textContainer?.widthTracksTextView = true

        textView.onPlainTextChanged = { [weak coordinator = context.coordinator, weak textView] in
            guard let textView else { return }
            coordinator?.syncTextFromTextView(textView)
        }
        textView.onCompositionChanged = { [weak coordinator = context.coordinator] in
            coordinator?.updatePlaceholder()
        }

        scrollView.documentView = textView
        context.coordinator.textView = textView
        focusRef.textView = textView

        if text.isEmpty {
            textView.string = ""
            context.coordinator.updatePlaceholder()
        } else {
            textView.string = text
        }

        DispatchQueue.main.async {
            context.coordinator.updateHeight()
        }

        return scrollView
    }

    public func updateNSView(_ scrollView: NSScrollView, context: Context) {
        guard let textView = scrollView.documentView as? ChatNSTextView else { return }
        // The coordinator reads its settings from the latest copy of this view, so a changed placeholder shows.
        let placeholderChanged = context.coordinator.parent.placeholder != placeholder
        context.coordinator.parent = self
        if placeholderChanged { context.coordinator.updatePlaceholder() }

        if context.coordinator.lastResetToken != resetToken {
            context.coordinator.lastResetToken = resetToken
            context.coordinator.isUpdating = true
            textView.textStorage?.setAttributedString(NSAttributedString())
            textView.string = ""
            context.coordinator.updatePlaceholder()
            context.coordinator.updateHeight()
            context.coordinator.isUpdating = false
        }

        let current = textView.string
        if current != text && !context.coordinator.isUpdating {
            context.coordinator.isUpdating = true
            textView.string = text
            context.coordinator.updatePlaceholder()
            context.coordinator.updateHeight()
            context.coordinator.isUpdating = false
        }

        textView.onSend = onSend
        textView.onPasteImage = onPasteImage
        if textView.font?.pointSize != fontSize {
            textView.font = .systemFont(ofSize: fontSize)
        }
        focusRef.textView = textView
    }

    // MARK: - Coordinator

    public final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: ChatInputTextView
        weak var textView: ChatNSTextView?
        var isUpdating = false
        var lastResetToken: Int
        private var placeholderView: NSTextField?

        init(_ parent: ChatInputTextView) {
            self.parent = parent
            self.lastResetToken = parent.resetToken
        }

        public func textDidChange(_ notification: Notification) {
            guard let textView = notification.object as? ChatNSTextView else { return }
            syncTextFromTextView(textView)
        }

        func syncTextFromTextView(_ textView: ChatNSTextView) {
            guard !isUpdating else { return }
            isUpdating = true
            parent.text = textView.string
            updatePlaceholder()
            updateHeight()
            isUpdating = false
        }

        func updateHeight() {
            guard let textView, let textContainer = textView.textContainer, let layoutManager = textView.layoutManager else { return }
            layoutManager.ensureLayout(for: textContainer)
            let usedRect = layoutManager.usedRect(for: textContainer)
            let fittingHeight = ceil(usedRect.height + textView.textContainerInset.height * 2 + 2)
            let newHeight = min(max(fittingHeight, parent.minHeight), parent.maxHeight)
            DispatchQueue.main.async {
                guard abs(self.parent.contentHeight - newHeight) > 0.5 else { return }
                self.parent.contentHeight = newHeight
            }
        }

        func updatePlaceholder() {
            guard let textView else { return }
            let isEmpty = textView.string.isEmpty && !textView.hasMarkedText()
            if isEmpty {
                if placeholderView == nil {
                    let label = PassthroughTextField(labelWithString: parent.placeholder)
                    label.textColor = .placeholderTextColor
                    label.font = textView.font
                    label.isEditable = false
                    label.isSelectable = false
                    label.drawsBackground = false
                    label.isBordered = false
                    label.translatesAutoresizingMaskIntoConstraints = false
                    textView.addSubview(label)
                    NSLayoutConstraint.activate([
                        label.leadingAnchor.constraint(equalTo: textView.leadingAnchor),
                        label.topAnchor.constraint(equalTo: textView.topAnchor, constant: 4),
                    ])
                    placeholderView = label
                }
                placeholderView?.stringValue = parent.placeholder
                placeholderView?.isHidden = false
            } else {
                placeholderView?.isHidden = true
            }
        }
    }
}

// MARK: - Click-through placeholder label

private final class PassthroughTextField: NSTextField {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

// MARK: - Custom NSTextView

public final class ChatNSTextView: NSTextView {
    /// True for the composer and for selectable text in the transcript.
    static func isChat(_ responder: NSResponder?) -> Bool {
        responder is ChatNSTextView || ProseText.isTranscript(responder)
    }

    public var onSend: (() -> Void)?
    public var onPasteImage: ((Data) -> Void)?
    public var onPlainTextChanged: (() -> Void)?
    public var onCompositionChanged: (() -> Void)?

    public override var acceptsFirstResponder: Bool { true }
    public override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    public override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        insertionPointColor = .labelColor
    }

    // MARK: - IME Composition

    public override func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) {
        super.setMarkedText(string, selectedRange: selectedRange, replacementRange: replacementRange)
        onCompositionChanged?()
    }

    public override func unmarkText() {
        super.unmarkText()
        onCompositionChanged?()
    }

    // MARK: - Key Handling

    public override func keyDown(with event: NSEvent) {
        let isReturnOrEnter = event.keyCode == 36 || event.keyCode == 76
        let hasNewlineModifier = event.modifierFlags.contains(.shift)
            || event.modifierFlags.contains(.command)
            || event.modifierFlags.contains(.option)
            || event.modifierFlags.contains(.control)

        if isReturnOrEnter {
            // Guard Return-to-send while IME marked text is active
            if hasMarkedText() {
                super.keyDown(with: event)
                return
            }

            if hasNewlineModifier {
                insertNewline(nil)
                return
            }

            onSend?()
            return
        }

        super.keyDown(with: event)
    }

    // MARK: - Paste

    public override func paste(_ sender: Any?) {
        guard let handler = onPasteImage else {
            super.paste(sender)
            return
        }

        let pb = NSPasteboard.general
        let types = pb.types ?? []

        // Direct image data (PNG / TIFF)
        let hasImage = types.contains(.tiff) || types.contains(.png)
        if hasImage,
           let image = NSImage(pasteboard: pb),
           let png = image.pngData() {
            handler(png)
            return
        }

        // Image file URLs pasted from Finder
        if types.contains(.fileURL) {
            let urls = pb.readObjects(forClasses: [NSURL.self], options: nil) as? [URL] ?? []
            for url in urls {
                let ext = url.pathExtension.lowercased()
                if ["png", "jpg", "jpeg", "gif", "bmp", "tiff", "webp"].contains(ext),
                   let image = NSImage(contentsOf: url),
                   let png = image.pngData() {
                    handler(png)
                    return
                }
            }
        }

        super.paste(sender)
    }
}
