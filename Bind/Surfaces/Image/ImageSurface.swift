import AppKit

/// A zoomable image: pinch, scroll-wheel with ⌘, or two-finger double tap. It opens fitted to the pane. No
/// editing, marks or text, so it has no selection and no position to keep.
@MainActor
final class ImageSurface: NSViewController, DocumentSurface {
    let sourceID: UUID
    var viewController: NSViewController { self }
    let selection: AsyncStream<SelectionSnapshot?>

    private let scrollView = NSScrollView()
    private let imageView = NSImageView()
    private var wantsFocus = false
    private var fitted = false

    init(sourceID: UUID, fileURL: URL?) {
        self.sourceID = sourceID
        // Nothing is ever selected, so the stream ends at once.
        let (stream, continuation) = AsyncStream.makeStream(of: SelectionSnapshot?.self)
        continuation.finish()
        selection = stream
        super.init(nibName: nil, bundle: nil)
        scrollView.contentView = CenteringClipView()
        scrollView.allowsMagnification = true
        scrollView.minMagnification = 0.05
        scrollView.maxMagnification = 10
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = true
        scrollView.drawsBackground = false
        imageView.imageScaling = .scaleNone
        imageView.animates = true
        scrollView.documentView = imageView
        if let fileURL { load(fileURL) }
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func loadView() { view = scrollView }

    /// The file is read off main; making the image from the bytes is cheap, since decoding waits until it draws.
    private func load(_ url: URL) {
        Task { [weak self] in
            let data = await Task.detached { try? Data(contentsOf: url) }.value
            guard let self, let data, let image = NSImage(data: data) else { return }
            self.imageView.image = image
            self.imageView.frame = NSRect(origin: .zero, size: image.size)
            self.fitted = false
            self.fit()
        }
    }

    override func viewDidLayout() {
        super.viewDidLayout()
        if !fitted { fit() }
    }

    /// Shrinks a large image to the pane. A small one stays at its own size.
    private func fit() {
        guard let image = imageView.image, image.size.width > 0, image.size.height > 0,
              scrollView.bounds.width > 0, scrollView.bounds.height > 0 else { return }
        fitted = true
        let ratio = min(scrollView.bounds.width / image.size.width, scrollView.bounds.height / image.size.height)
        scrollView.magnification = min(1, ratio)
    }

    override func viewDidAppear() { super.viewDidAppear(); if wantsFocus { focus() } }

    func reveal(_ anchor: Anchor, flash: Bool) {}
    func setDecorations(_ decorations: [Decoration]) {}
    func readingPosition() -> ReadingPosition { .text(utf16Offset: 0) }
    func restore(_ position: ReadingPosition) {}

    func focus() {
        wantsFocus = true
        guard isViewLoaded, let window = view.window else { return }
        wantsFocus = false
        window.makeFirstResponder(scrollView)
    }

    func prepareForClose() async {}
}

/// Keeps a document smaller than the pane in the middle of it.
private final class CenteringClipView: NSClipView {
    override func constrainBoundsRect(_ proposed: NSRect) -> NSRect {
        var rect = super.constrainBoundsRect(proposed)
        guard let document = documentView else { return rect }
        if rect.width > document.frame.width { rect.origin.x = (document.frame.width - rect.width) / 2 }
        if rect.height > document.frame.height { rect.origin.y = (document.frame.height - rect.height) / 2 }
        return rect
    }
}
