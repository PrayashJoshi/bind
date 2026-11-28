import AppKit
import PDFKit
import os

/// PDF reader: continuous scroll, remembered page, selection → anchor from the page's readable text, marks (drawn by
/// `PDFMarkOverlay`, the pill on mouse-up, a click on a mark opens its pill),
/// Back and Forward inside the book, paging keys, go to page and find.
///
/// You drive: the reader's own scroll, keys and clicks always win. Every other move is a jump. A jump records
/// where the reader was, so ⌘[ undoes it, and one that was asked for before the reader last touched the view
/// (a saved position, a reveal waiting for layout) is dropped.
@MainActor
final class PDFSurface: NSViewController, DocumentSurface {
    let sourceID: UUID
    var viewController: NSViewController { self }
    let selection: AsyncStream<SelectionSnapshot?>

    /// What the index knows about a page on screen: whether its text layer failed, and its OCR lines if recognized.
    private struct PageInfo { var failing: Bool; var ocr: OCRPage? }

    private let continuation: AsyncStream<SelectionSnapshot?>.Continuation
    private let pdfView = BindPDFView()
    private let fileURL: URL?
    private let injectedStore: BindMetadataStore?
    private let injectedIndexing: IndexingService?
    private var store: BindMetadataStore { injectedStore ?? .shared }
    private var indexing: IndexingService { injectedIndexing ?? .shared }
    nonisolated(unsafe) private var observers: [NSObjectProtocol] = []
    nonisolated(unsafe) private var followTask: Task<Void, Never>?
    private var pendingPosition: (position: ReadingPosition, issuedAt: Int)?
    private var pendingReveal: (anchor: Anchor, flash: Bool, issuedAt: Int)?

    /// Raised by the reader's own scroll, keys and clicks in the page; never by a programmatic move.
    private(set) var interactionCount = 0
    /// When the reader last touched the page. An agent jump asks whether that was after the message was sent.
    private(set) var lastInteraction: Date?
    nonisolated(unsafe) private var eventMonitor: Any?
    private struct Place: Equatable { var page: Int; var point: CGPoint }
    /// Positions inside this book that ⌘[ and ⌘] step through, before the tab's own history.
    private var backStack: [Place] = [], forwardStack: [Place] = []
    static let historyCap = 50
    /// Lines of overlap kept when Space pages, and the step of an arrow key, in view points.
    static let lineStep: CGFloat = 40
    private(set) var labels = PageLabels([])
    /// The page being read, for views that follow it (the Outline tab's current chapter).
    let reading = PDFReadingPage()

    private let rootView = PDFReaderRootView()
    private let findBar = PDFFindBar()
    private(set) var findHits: [PDFFindHit] = []
    private(set) var findIndex: Int?
    private var findTask: Task<Void, Never>?
    /// The first move of a find records Back; stepping through matches does not fill the history.
    private var findRecordedBack = false
    private var wantsFocus = false

    /// The document, opened off the main thread with every page's size already read, so attaching it costs
    /// the view one cheap layout.
    nonisolated private struct Loaded: @unchecked Sendable { let document: PDFDocument; let pageSizes: [CGSize]; let labels: [String?] }
    private var openTask: Task<Void, Never>?
    private var openInterval: OSSignpostIntervalState?
    private(set) var fit = PDFFit.Mode.width
    private var pageSizes: [CGSize] = []
    private var fittedWidth: CGFloat = 0
    /// How long a new width must hold before the page is resized to it. Tests lengthen it.
    var refitSettle = Duration.milliseconds(80)
    private var refitTask: Task<Void, Never>?
    private var laidWidth: CGFloat = 0
    /// True from entering a window to the end of the first layout there, so a tab coming back at another width
    /// is resized before it shows.
    private var fitsAtOnce = false
    /// True while Bind sets the scale, so a scale change it didn't make is known to be the reader's zoom.
    private var settingScale = false

    private var pageInfo: [Int: PageInfo] = [:]
    /// The last selection's snapshot, kept for the Mark menu and for a mark made from it.
    private var lastSelection: SelectionSnapshot?
    private var decorations: [Decoration] = []
    private var flashed: [PDFSelection] = []

    /// The source's marks (4.4), drawn by a `PDFMarkOverlay` over each page on screen.
    private var book: MarkBook?
    private enum MarksState { case waiting, resolving, ready }
    /// Marks are placed once the document is showing and the book has its first list.
    private var marksState = MarksState.waiting
    /// Where each mark is drawn, and the anchor it was placed from. A mark with no entry isn't drawn.
    private(set) var placed: [UUID: (anchor: Anchor, page: Int, quads: [CGRect])] = [:]
    /// What each page draws, kept for pages PDFKit shows later.
    private var drawnPages: [Int: [PDFMarkOverlay.Shape]] = [:]
    /// The overlays of the pages PDFKit is showing, by page index.
    private var overlays: [Int: PDFMarkOverlay] = [:]
    private var markClick: ((UUID, CGRect) -> Void)?
    private var clickTask: Task<Void, Never>?
    /// A finished ⌥-drag: the crop's snapshot, for the pill.
    var onCrop: ((SelectionSnapshot) -> Void)?
    /// The ⌥-drag in progress (page and start in page space), and the region it left until it's marked or dropped.
    private var cropping: (page: Int, start: CGPoint)?
    private var pendingCrop: (page: Int, rect: CGRect)?
    /// Where crop pictures go. Tests use a temporary folder.
    var mediaDirectory = BindStoragePaths.mediaDirectory
    /// True while the pages are recoloured (`PDFDarkPages`).
    private(set) var darkPages = false
    /// Holds the dark pages setting. Tests use their own suite.
    var pageColorDefaults = UserDefaults.standard {
        didSet { updatePageColors() }
    }

    /// `store` and `indexing` default to the app's own, and are only touched once a document is showing.
    init(sourceID: UUID, fileURL: URL?, store: BindMetadataStore? = nil, indexing: IndexingService? = nil) {
        self.sourceID = sourceID
        self.fileURL = fileURL
        injectedStore = store
        injectedIndexing = indexing
        (selection, continuation) = AsyncStream.makeStream(of: SelectionSnapshot?.self, bufferingPolicy: .bufferingNewest(1))
        super.init(nibName: nil, bundle: nil)
        pdfView.displayMode = .singlePageContinuous
        pdfView.autoScales = false
        pdfView.displaysPageBreaks = true
        pdfView.extraMenuItems = { [weak self] in self?.menuItems(at: $0) ?? [] }
        pdfView.pageOverlayViewProvider = self
        observe(.PDFViewSelectionChanged) { $0.selectionChanged() }
        observe(.PDFViewScaleChanged) { if !$0.settingScale { $0.fit = .custom } }
        pdfView.willFollowLink = { [weak self] in self?.recordBack() }
        findBar.onQuery = { [weak self] in self?.runFind($0) }
        findBar.onStep = { [weak self] in self?.findStep(forward: $0) }
        findBar.onClose = { [weak self] in self?.closeFind() }
        guard let fileURL else { return }
        openInterval = BindSignposts.pdf.beginInterval("pdf.open")
        openTask = Task { [weak self] in
            let loaded = await Task.detached(priority: .userInitiated) { Self.load(fileURL) }.value
            if let loaded { self?.attach(loaded) }
        }
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }
    deinit {
        if let eventMonitor { NSEvent.removeMonitor(eventMonitor) }
        observers.forEach(NotificationCenter.default.removeObserver)
        followTask?.cancel()
    }

    private func observe(_ name: Notification.Name, _ handler: @escaping @MainActor (PDFSurface) -> Void) {
        observers.append(NotificationCenter.default.addObserver(forName: name, object: pdfView, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { if let self { handler(self) } }
        })
    }

    override func loadView() {
        findBar.isHidden = true
        rootView.pageHost.addSubview(pdfView)
        rootView.addSubview(rootView.pageHost)
        rootView.addSubview(findBar)
        rootView.bar = findBar
        rootView.clipsToBounds = true           // a held page can be wider than the column for a moment
        rootView.onPageArea = { [weak self] in self?.placePage(in: $0) }
        view = rootView
        rootView.onAppearanceChange = { [weak self] in self?.updatePageColors() }
        rootView.onEnterWindow = { [weak self] in self?.fitsAtOnce = true }
        observers.append(NotificationCenter.default.addObserver(forName: UserDefaults.didChangeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.updatePageColors() }
        })
        updatePageColors()
        watchReader()
    }

    /// Dark pages follow the appearance and the reader's setting. The appearance is read from the root view,
    /// because the page view is held in aqua while it's dark: PDFKit must draw light for the filters to darken.
    private func updatePageColors() {
        let dark = PDFDarkPages.isEnabled(in: pageColorDefaults)
            && rootView.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
        guard dark != darkPages else { return }
        darkPages = dark
        pdfView.wantsLayer = true
        pdfView.appearance = dark ? NSAppearance(named: .aqua) : nil
        pdfView.contentFilters = dark ? PDFDarkPages.filters() : []
        pdfView.pageShadowsEnabled = !dark          // recoloured, a shadow is a glow
        pdfView.backgroundColor = dark ? PDFDarkPages.gutter : .underPageBackgroundColor
        rootView.backdrop = dark ? PDFDarkPages.shownGutter : .underPageBackgroundColor
    }
    override func viewDidLayout() {
        super.viewDidLayout()
        applyPending()
    }

    // MARK: Size

    /// Sizes the page for the room it has. While the width is moving (a side panel animating, a divider or window
    /// drag) the page view's frame is left alone and only its host slides, centred: PDFKit goes to the top of the
    /// page whenever its own frame changes, even just its origin, and re-tiles at every new size, which showed as
    /// blank tiles and twitching words. It is resized once, when the width holds. The first width is applied at
    /// once, and so is a tab coming back.
    private func placePage(in area: NSRect) {
        guard area.width > 0, area.height > 0 else { return }       // collapsed: keep the size and the place
        let host = rootView.pageHost
        if host.frame.width > 0, area.width != host.frame.width, !fitsAtOnce {
            host.setFrameOrigin(NSPoint(x: area.minX + ((area.width - host.frame.width) / 2).rounded(), y: area.minY))
            if area.width != laidWidth { resizeWhenSettled() }
        } else {
            refitTask?.cancel()
            resizePage()
            if fitsAtOnce { DispatchQueue.main.async { [weak self] in self?.fitsAtOnce = false } }
        }
        laidWidth = area.width
    }

    /// Each new width starts the wait again.
    private func resizeWhenSettled() {
        refitTask?.cancel()
        refitTask = Task { [weak self, refitSettle] in
            try? await Task.sleep(for: refitSettle)
            if !Task.isCancelled { self?.resizePage() }
        }
    }

    /// The place is read before anything changes and put back last: the resize and the new scale each move it.
    private func resizePage() {
        let area = rootView.pageArea, host = rootView.pageHost
        let sized = pdfView.frame.width > 0 && pdfView.frame.height > 0
        let place = sized && pdfView.frame.size != area.size && pdfView.document != nil ? pdfView.currentDestination : nil
        host.frame = area
        pdfView.frame = host.bounds
        if pdfView.bounds.width != fittedWidth { applyFit() }
        if let place { move { pdfView.go(to: place) } }
    }

    override func viewDidAppear() { super.viewDidAppear(); if wantsFocus { focus() } }

    // MARK: Opening

    /// Off main: open the file and read every page's box. PDFKit reads these lazily, and reading them while
    /// attaching is what makes attaching a long book slow (50 to 110 ms on main for 1,100 pages; 1 ms after this).
    nonisolated private static func load(_ url: URL) -> Loaded? {
        guard let document = PDFDocument(url: url) else { return nil }
        var sizes: [CGSize] = [], labels: [String?] = []
        for index in 0..<document.pageCount {
            guard let page = document.page(at: index) else { continue }
            let box = page.bounds(for: .cropBox)
            if index < PDFFit.sampledPages { sizes.append(PDFFit.displaySize(box, rotation: page.rotation)) }
            labels.append(page.label)
        }
        return Loaded(document: document, pageSizes: sizes, labels: labels)
    }

    private func attach(_ loaded: Loaded) {
        pageSizes = loaded.pageSizes
        labels = PageLabels(loaded.labels)
        if isViewLoaded, pdfView.bounds.width > 0 { applyFit() }       // the scale first, so the first layout is the only one
        settingScale = true                     // attaching is not the reader zooming
        pdfView.document = loaded.document
        settingScale = false
        observe(.PDFViewVisiblePagesChanged) { surface in
            if let interval = surface.openInterval {
                BindSignposts.pdf.endInterval("pdf.open", interval)
                surface.openInterval = nil
            }
            surface.loadPageInfo()
            if !surface.findHits.isEmpty { surface.refreshHighlights() }
            surface.updateReadingPage()
        }
        observe(.PDFViewPageChanged) { $0.updateReadingPage() }
        followPageText()
        marksChanged()
        applyPending()
    }

    /// Returns once the document is showing (or failed to open). Tests wait on it.
    func opened() async { await openTask?.value }

    // MARK: Scale

    /// Sets the scale for the fit mode and the view's size, keeping the place being read.
    private func applyFit() {
        guard isViewLoaded else { return }
        fittedWidth = pdfView.bounds.width
        let current = pdfView.currentPage.map { PDFFit.displaySize($0.bounds(for: .cropBox), rotation: $0.rotation) }
        let margins = pdfView.displaysPageBreaks ? pdfView.pageBreakMargins : NSEdgeInsetsZero
        let scroller = NSScroller.preferredScrollerStyle == .legacy ? NSScroller.scrollerWidth(for: .regular, scrollerStyle: .legacy) : 0
        let size = CGSize(width: pdfView.bounds.width - scroller, height: pdfView.bounds.height)
        guard let scale = PDFFit.scale(fit, view: size, pages: pageSizes, current: current,
                                       margins: CGSize(width: margins.left + margins.right, height: margins.top + margins.bottom)),
              abs(scale - pdfView.scaleFactor) > 0.0005 else { return }
        let place = pdfView.document == nil ? nil : pdfView.currentDestination
        setScale(scale)
        if let place { move { pdfView.go(to: place) } }
    }

    private func setScale(_ scale: CGFloat) {
        settingScale = true
        pdfView.scaleFactor = scale
        settingScale = false
    }

    var scaleFactor: CGFloat { pdfView.scaleFactor }
    /// The open document, never written. Tests read it.
    var document: PDFDocument? { pdfView.document }

    func zoomIn() { pdfView.zoomIn(nil) }       // PDFKit posts the scale change, which leaves the fit mode
    func zoomOut() { pdfView.zoomOut(nil) }
    func zoomToFit() { fit = .width; applyFit() }
    /// ⌥⌘W: the whole page, or back to the page's width.
    func togglePageFit() { fit = fit == .page ? .width : .page; applyFit() }

    // MARK: Readable text for the pages on screen

    /// Fills `pageInfo` for visible pages off main, so building an anchor from a selection never waits.
    private func loadPageInfo() {
        guard let doc = pdfView.document else { return }
        let wanted = pdfView.visiblePages.map { doc.index(for: $0) }.filter { pageInfo[$0] == nil }
        if !wanted.isEmpty { Task { [weak self] in await self?.cachePageInfo(wanted) } }
    }

    func cachePageInfo(_ wanted: [Int]) async {
        let (id, database) = (sourceID, indexing.database)
        let texts = (try? await database.pageTexts(sourceID: id, pages: wanted)) ?? [:]
        let recognized = wanted.filter { texts[$0]?.origin == .ocr }
        let ocr = (try? await database.ocrPages(sourceID: id, pages: recognized, fingerprint: nil)) ?? [:]
        for index in wanted {
            if let text = texts[index] { pageInfo[index] = PageInfo(failing: text.failing, ocr: ocr[index]) }
        }
    }

    /// A page's text changed in the index (indexed, or OCR landed): what's cached for this book is out of date.
    private func followPageText() {
        let (id, changes) = (sourceID, indexing.database.pageTextChanges())
        followTask = Task { [weak self] in
            for await changed in changes where changed == id {
                guard let self else { return }
                self.pageInfo.removeAll()
                self.loadPageInfo()
            }
        }
    }

    // MARK: Selection

    private func selectionChanged() {
        guard let current = pdfView.currentSelection, let text = current.string, !text.isEmpty,
              let page = current.pages.first, let doc = pdfView.document else {
            lastSelection = nil
            continuation.yield(nil)
            return
        }
        let index = doc.index(for: page)
        let byLine = current.selectionsByLine()
        let quads = byLine.filter { $0.pages.first === page }.map { $0.bounds(for: page) }
        let built = anchor(for: current, on: page, index: index, quads: quads, pdfKitText: text)
        let rect = pdfView.convert(current.bounds(for: page), from: page)
        let edges = [byLine.first, byLine.last].compactMap { line in
            line.flatMap { l in l.pages.first.map { pdfView.convert(pdfView.convert(l.bounds(for: $0), from: $0), to: nil) } }
        }
        let snapshot = SelectionSnapshot(text: built.text, anchor: built.anchor, rectInWindow: pdfView.convert(rect, to: nil),
                                         textIsUnreliable: built.unreliable, edgeLines: edges, touchingMarkID: mark(touching: quads, onPage: index))
        lastSelection = snapshot
        continuation.yield(snapshot)
    }

    /// The quote comes from the page's readable text: its OCR text under the selection's rects when recognized,
    /// its text layer when that passes the check. A failing page not yet recognized keeps PDFKit's words, flagged.
    func anchor(for selection: PDFSelection, on page: PDFPage, index: Int, quads: [CGRect], pdfKitText: String) -> (anchor: Anchor, text: String, unreliable: Bool) {
        let info = pageInfo[index]
        if let ocr = info?.ocr, let range = PDFSelectionAnchor.span(of: quads, in: ocr),
           let anchor = PDFSelectionAnchor.make(sourceID: sourceID, pageIndex: index, label: page.label, quads: quads, text: ocr.text as NSString, range: range) {
            return (anchor, Self.quote(of: anchor) ?? pdfKitText, false)
        }
        let layer = (page.string ?? "") as NSString
        let failing = info?.failing ?? PageTextQuality.check(layer as String).failing
        let ranges = selection.numberOfTextRanges(on: page)
        if !failing, ranges > 0 {
            let range = NSUnionRange(selection.range(at: 0, on: page), selection.range(at: ranges - 1, on: page))
            if let anchor = PDFSelectionAnchor.make(sourceID: sourceID, pageIndex: index, label: page.label, quads: quads, text: layer, range: range) {
                return (anchor, pdfKitText, false)
            }
        }
        let anchor = Anchor(sourceID: sourceID, selectors: [
            .pdfPage(index: index, label: page.label, quads: quads),
            .textQuote(exact: String(pdfKitText.prefix(PDFSelectionAnchor.maxQuoteLength)), prefix: "", suffix: "")
        ])
        return (anchor, pdfKitText, failing)
    }

    private static func quote(of anchor: Anchor) -> String? {
        for case let .textQuote(exact, _, _) in anchor.selectors { return exact }
        return nil
    }

    private static func page(of anchor: Anchor) -> (index: Int, quads: [CGRect])? {
        for case let .pdfPage(index, _, quads) in anchor.selectors { return (index, quads) }
        return nil
    }

    // MARK: Marks

    var marksMode: MarksMode { .reading }

    func attach(_ book: MarkBook) {
        self.book = book
        book.onChange(self) { [weak self] in self?.marksChanged() }
        marksChanged()
    }

    func onMarkClick(_ action: @escaping (UUID, CGRect) -> Void) { markClick = action }

    func collapseSelection() {
        pdfView.clearSelection()
        showPendingCrop(nil)
    }

    /// The book changed, or the document arrived. The first time both are there, every mark is resolved against the
    /// file. After that a mark whose anchor is new to this view (made here, or its words recognized) is drawn from
    /// its own boxes, which were taken from this file.
    private func marksChanged() {
        guard let book, pdfView.document != nil else { return }
        switch marksState {
        case .waiting: if book.isLoaded { resolveMarks(book) }; return
        case .resolving: return
        case .ready: break
        }
        let live = book.marks.filter { $0.status != .orphaned }
        let ids = Set(live.map(\.id))
        placed = placed.filter { ids.contains($0.key) }
        for mark in live where placed[mark.id]?.anchor != mark.anchor {
            guard let place = Self.page(of: mark.anchor), !place.quads.isEmpty else { continue }
            placed[mark.id] = (mark.anchor, place.index, place.quads)
            recognizeIfUnreliable(mark, book: book)
            makeCropImage(mark, book: book)
        }
        drawMarks()
    }

    /// Off main: stored boxes while the file is unchanged, else the quote nearby, else anywhere. What isn't found is
    /// orphaned, and an orphaned mark found again is active.
    private func resolveMarks(_ book: MarkBook) {
        marksState = .resolving
        let marks = book.marks
        let (id, url, database) = (sourceID, fileURL, indexing.database)
        Task { [weak self] in
            let placements = marks.isEmpty ? [:] : await Task.detached(priority: .userInitiated) {
                await PDFMarkResolver.place(marks, database: database, sourceID: id, url: url)
            }.value
            guard let self, let doc = self.pdfView.document else { return }
            var orphan: [UUID] = [], activate: [UUID] = []
            for mark in marks {
                switch placements[mark.id] {
                case .quads(let page, let quads) where page < doc.pageCount:
                    self.placed[mark.id] = (mark.anchor, page, quads)
                case .quads:
                    if mark.status == .active { orphan.append(mark.id) }        // a crop whose page is gone
                    continue
                case .range(let page, let range):
                    let lines = doc.page(at: page).flatMap { p in p.selection(for: range)?.selectionsByLine().map { $0.bounds(for: p) } } ?? []
                    guard !lines.isEmpty else { continue }
                    self.placed[mark.id] = (mark.anchor, page, lines)
                case .orphaned, nil:
                    if mark.status == .active { orphan.append(mark.id) }
                    continue
                }
                if mark.status == .orphaned { activate.append(mark.id) }
            }
            self.marksState = .ready
            book.orphan(ids: orphan)
            book.activate(ids: activate)
            self.marksChanged()
        }
    }

    /// Each page's marks; the overlays on screen redraw only when theirs changed.
    private func drawMarks() {
        guard let book else { return }
        var pages: [Int: [PDFMarkOverlay.Shape]] = [:]
        for mark in book.marks {
            guard let place = placed[mark.id] else { continue }
            pages[place.page, default: []].append(PDFMarkOverlay.Shape(rects: place.quads, intent: mark.intent, author: mark.author,
                                                                       crop: mark.cropAssetID != nil))
        }
        drawnPages = pages
        for (index, overlay) in overlays { overlay.shapes = pages[index] ?? [] }
    }

    /// The reader view and the last selection's snapshot. Tests read them.
    var pdfViewForTests: PDFView { pdfView }
    var lastSnapshotForTests: SelectionSnapshot? { lastSelection }
    /// What a page draws. Tests read it.
    func shapes(onPage index: Int) -> [PDFMarkOverlay.Shape] { drawnPages[index] ?? [] }
    /// The overlay over a page PDFKit is showing. Tests read it.
    func overlay(onPage index: Int) -> PDFMarkOverlay? { overlays[index] }

    /// A mark made from a selection on a page whose text layer is broken: recognize that page now and save the
    /// words the reader meant.
    private func recognizeIfUnreliable(_ mark: MarkRecord, book: MarkBook) {
        guard let snapshot = lastSelection, snapshot.textIsUnreliable, snapshot.anchor == mark.anchor,
              let place = Self.page(of: mark.anchor) else { return }
        let (indexing, id) = (indexing, sourceID)
        Task {
            guard let ocr = await indexing.recognizePage(id, page: place.index),
                  let range = PDFSelectionAnchor.span(of: place.quads, in: ocr),
                  let anchor = PDFSelectionAnchor.make(sourceID: id, pageIndex: place.index, label: nil, quads: place.quads, text: ocr.text as NSString, range: range),
                  let quote = Self.quote(of: anchor) else { return }
            book.reanchor([(id: mark.id, anchor: anchor, quote: quote)])
        }
    }

    /// A crop new to this view without its picture: render it and read its words off main, then save them as the
    /// quote (which feeds search).
    private func makeCropImage(_ mark: MarkRecord, book: MarkBook) {
        guard let assetID = mark.cropAssetID, let fileURL, let place = Self.page(of: mark.anchor), let rect = place.quads.first else { return }
        let directory = mediaDirectory
        guard !FileManager.default.fileExists(atPath: CropImage.url(assetID, in: directory).path) else { return }
        let id = mark.id, quote = mark.quote, anchor = mark.anchor
        cropTasks[id] = Task {
            let text = await Task.detached(priority: .userInitiated) {
                await CropImage.make(pdf: fileURL, pageIndex: place.index, rect: rect, assetID: assetID, directory: directory)
            }.value
            if let text, !text.isEmpty, text != quote { book.reanchor([(id: id, anchor: anchor, quote: text)]) }
        }
    }

    /// Crops being made, by mark. Tests wait on them.
    private(set) var cropTasks: [UUID: Task<Void, Never>] = [:]

    /// True once the marks have been resolved against the file. Tests wait on it.
    var marksAreReady: Bool { marksState == .ready }

    /// The topmost mark drawn under a point in the view: the last one drawn wins, as on screen.
    private func mark(at point: NSPoint) -> UUID? {
        guard let doc = pdfView.document, let page = pdfView.page(for: point, nearest: false) else { return nil }
        return mark(onPage: doc.index(for: page), at: pdfView.convert(point, to: page))
    }

    func mark(onPage index: Int, at point: CGPoint) -> UUID? {
        book?.marks.last { mark in
            guard let place = placed[mark.id], place.page == index else { return false }
            return place.quads.contains { $0.insetBy(dx: -1, dy: -1).contains(point) }
        }?.id
    }

    /// The first mark in reading order whose boxes overlap `quads` on the page. One mark per span.
    private func mark(touching quads: [CGRect], onPage index: Int) -> UUID? {
        book?.marks.first { mark in
            guard let place = placed[mark.id], place.page == index else { return false }
            return place.quads.contains { box in quads.contains { $0.intersection(box).width > 1 } }
        }?.id
    }

    /// One line of a mark in the window: the one under `point` (view coordinates), else its last.
    private func rectInWindow(of id: UUID, near point: NSPoint? = nil) -> CGRect? {
        guard let place = placed[id], let page = pdfView.document?.page(at: place.page), let last = place.quads.last else { return nil }
        let line = point.flatMap { p in place.quads.first { $0.insetBy(dx: -1, dy: -1).contains(pdfView.convert(p, to: page)) } } ?? last
        return pdfView.convert(pdfView.convert(line, from: page), to: nil)
    }

    func rectInWindow(ofMark id: UUID) -> CGRect? { rectInWindow(of: id) }

    /// ⌘' and ⇧⌘': the mark after (or before) the one last opened, or after the top of the view, wrapping.
    func revealMark(forward: Bool) -> (id: UUID, rectInWindow: CGRect)? {
        guard let book, let doc = pdfView.document else { return nil }
        // Reading order on a page: top line first (page space has y up), then left to right.
        func key(_ page: Int, _ box: CGRect) -> (Int, CGFloat, CGFloat) { (page, -box.maxY, box.minX) }
        let order = book.marks.compactMap { mark -> (id: UUID, key: (Int, CGFloat, CGFloat))? in
            guard let place = placed[mark.id], let first = place.quads.first else { return nil }
            return (mark.id, key(place.page, first))
        }.sorted { $0.key < $1.key }
        let from: (Int, CGFloat, CGFloat)
        if let selected = book.selectedMarkID, let current = order.first(where: { $0.id == selected }) {
            from = current.key
        } else if let page = pdfView.page(for: CGPoint(x: pdfView.bounds.midX, y: pdfView.bounds.maxY - 1), nearest: true) {
            let top = pdfView.convert(CGPoint(x: 0, y: pdfView.bounds.maxY), to: page)
            from = key(doc.index(for: page), CGRect(x: -1, y: top.y, width: 0, height: 0))
        } else { return nil }
        guard let next = forward ? (order.first { $0.key > from } ?? order.first) : (order.last { $0.key < from } ?? order.last),
              let place = placed[next.id], let page = doc.page(at: place.page) else { return nil }
        move { pdfView.go(to: place.quads.first ?? page.bounds(for: .cropBox), on: page) }      // not a Back step
        guard let rect = rectInWindow(of: next.id) else { return nil }
        return (next.id, rect)
    }

    private func menuItems(at point: NSPoint) -> [NSMenuItem] {
        guard let book else { return [] }
        let touching = lastSelection?.touchingMarkID
        let make = lastSelection.flatMap { snapshot in touching != nil ? nil : snapshot }.map { snapshot in
            { [weak self] (intent: MarkIntent) in
                book.add(intent: intent, snapshot: snapshot)
                self?.collapseSelection()
            }
        }
        return MarkMenu.items(book: book, markID: mark(at: point) ?? touching, markSelection: make)
    }

    /// A press on a mark: if the button comes up where it went down with nothing selected, it was a click, and the
    /// mark's pill opens. PDFKit tracks the press in its own loop, so the button is read rather than the mouse-up.
    private func watchClick(on id: UUID, from start: NSPoint) {
        clickTask?.cancel()
        clickTask = Task { [weak self] in
            while NSEvent.pressedMouseButtons & 1 != 0 {
                try? await Task.sleep(for: .milliseconds(30))
                if Task.isCancelled { return }
            }
            guard let self, let window = self.pdfView.window else { return }
            let end = window.mouseLocationOutsideOfEventStream
            guard hypot(end.x - start.x, end.y - start.y) < 4, self.pdfView.currentSelection?.string?.isEmpty ?? true,
                  self.placed[id] != nil, let rect = self.rectInWindow(of: id, near: self.pdfView.convert(end, from: nil)) else { return }
            self.markClick?(id, rect)
        }
    }

    // MARK: Highlights

    private func selections(page index: Int, quads: [CGRect], color: NSColor) -> [PDFSelection] {
        guard let page = pdfView.document?.page(at: index) else { return [] }
        return quads.compactMap { page.selection(for: $0) }.map { $0.color = color; return $0 }
    }

    private func highlights(for anchors: [(Anchor, NSColor)]) -> [PDFSelection] {
        anchors.flatMap { anchor, color in Self.page(of: anchor).map { selections(page: $0.index, quads: $0.quads, color: color) } ?? [] }
    }

    /// What the shell asked for, find matches, then a passing flash. One place sets `highlightedSelections`; marks are
    /// drawn by their pages.
    private func refreshHighlights() {
        let drawn = highlights(for: decorations.map { ($0.anchor, $0.style.color) }) + findHighlights() + flashed
        pdfView.highlightedSelections = drawn.isEmpty ? nil : drawn
    }

    func setDecorations(_ decorations: [Decoration]) {
        self.decorations = decorations
        refreshHighlights()
    }

    /// A jump: Back is recorded, then the view moves. Before the page is laid out it waits, and is dropped if
    /// the reader touches the view first.
    func reveal(_ anchor: Anchor, flash: Bool) {
        guard isViewLoaded, pdfView.bounds.width > 0, let doc = pdfView.document else {
            pendingReveal = (anchor, flash, interactionCount)
            return
        }
        guard let place = Self.page(of: anchor), let page = doc.page(at: place.index) else { return }
        jump { pdfView.go(to: place.quads.first ?? page.bounds(for: .cropBox), on: page) }
        guard flash else { return }
        flashed = highlights(for: [(anchor, DecorationStyle.flash.color)])
        refreshHighlights()
        Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(1200))
            self?.flashed = []
            self?.refreshHighlights()
        }
    }

    // MARK: You drive

    /// Watches the reader's own scroll, keys and clicks in the page, and takes the view's paging keys. PDFKit's
    /// inner views handle these events themselves, so a monitor is the one place that sees them all.
    private func watchReader() {
        eventMonitor = NSEvent.addLocalMonitorForEvents(matching: [.scrollWheel, .keyDown, .leftMouseDown, .leftMouseDragged, .leftMouseUp]) { [weak self] event in
            let consumed = MainActor.assumeIsolated { self?.readerEvent(event) ?? false }
            return consumed ? nil : event
        }
    }

    /// True when the event was a paging key this view took. Each open PDF (a tab, Peek) has its own monitor, so
    /// each looks only at its own view.
    private func readerEvent(_ event: NSEvent) -> Bool {
        guard let window = pdfView.window, event.window === window, !pdfView.isHiddenOrHasHiddenAncestor else { return false }
        if event.type == .keyDown {
            guard let responder = window.firstResponder as? NSView, responder.isDescendant(of: pdfView) else { return false }
            readerTouched()
            return handleViewKey(event)
        }
        let point = pdfView.convert(event.locationInWindow, from: nil)
        if let consumed = cropEvent(event, at: point) { return consumed }
        guard event.type == .leftMouseDown || event.type == .scrollWheel, pdfView.bounds.contains(point) else { return false }
        readerTouched()
        if event.type == .leftMouseDown, event.clickCount == 1, markClick != nil, let id = mark(at: point) {
            watchClick(on: id, from: event.locationInWindow)
        }
        return false
    }

    /// ⌥-drag on a page draws a crop region; release offers the pill on it. Nil when the event isn't the crop's; true
    /// when it is and PDFKit must not see it (no text selection starts under an ⌥-drag).
    private func cropEvent(_ event: NSEvent, at point: NSPoint) -> Bool? {
        switch event.type {
        case .leftMouseDown:
            if pendingCrop != nil { showPendingCrop(nil) }        // a click away drops an unmarked region
            guard event.modifierFlags.contains(.option), onCrop != nil, pdfView.bounds.contains(point),
                  let doc = pdfView.document, let page = pdfView.page(for: point, nearest: false) else { return nil }
            cropping = (doc.index(for: page), pdfView.convert(point, to: page))
            return true
        case .leftMouseDragged, .leftMouseUp:
            guard let cropping, let page = pdfView.document?.page(at: cropping.page) else { return nil }
            let end = pdfView.convert(point, to: page)
            let rect = CGRect(x: min(cropping.start.x, end.x), y: min(cropping.start.y, end.y),
                              width: abs(end.x - cropping.start.x), height: abs(end.y - cropping.start.y))
                .intersection(page.bounds(for: .cropBox))
            showPendingCrop(rect.isNull ? nil : (cropping.page, rect))
            if event.type == .leftMouseUp {
                self.cropping = nil
                if rect.isNull || rect.width < 6 || rect.height < 6 { showPendingCrop(nil) } else { offerCrop(rect, onPage: cropping.page) }
            }
            return true
        default:
            return nil
        }
    }

    private func showPendingCrop(_ crop: (page: Int, rect: CGRect)?) {
        if let old = pendingCrop?.page { overlays[old]?.pendingCrop = nil }
        pendingCrop = crop
        if let crop { overlays[crop.page]?.pendingCrop = crop.rect }
    }

    /// The crop's snapshot: its region as the anchor, the words PDFKit sees inside as a first quote (the picture's
    /// text replaces it once read).
    func offerCrop(_ rect: CGRect, onPage index: Int) {
        guard let page = pdfView.document?.page(at: index) else { return }
        let anchor = Anchor(sourceID: sourceID, selectors: [.crop(rect: rect, assetID: UUID()), .pdfPage(index: index, label: page.label, quads: [rect])])
        let text = (page.selection(for: rect)?.string ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let inWindow = pdfView.convert(pdfView.convert(rect, from: page), to: nil)
        let bottom = CGRect(x: inWindow.minX, y: inWindow.minY, width: inWindow.width, height: 1)
        onCrop?(SelectionSnapshot(text: text, anchor: anchor, rectInWindow: bottom, edgeLines: [bottom]))
    }

    func readerTouched() {
        interactionCount += 1
        lastInteraction = Date()
    }

    /// Bind moving the view without it counting as a link PDFKit followed.
    private func move(_ body: () -> Void) {
        pdfView.movingForBind = true
        body()
        pdfView.movingForBind = false
    }

    /// Every move that isn't the reader's own scroll or keys: record where they were, then go.
    private func jump(_ body: () -> Void) {
        recordBack()
        move(body)
    }

    private var currentPlace: Place? {
        guard let doc = pdfView.document, let destination = pdfView.currentDestination, let page = destination.page else { return nil }
        return Place(page: doc.index(for: page), point: destination.point)
    }

    private func recordBack() {
        guard let here = currentPlace, backStack.last != here else { return }
        backStack.append(here)
        if backStack.count > Self.historyCap { backStack.removeFirst() }
        forwardStack.removeAll()
    }

    /// ⌘[ inside the book. False when there is nowhere to go back to here, so the tab's history takes it.
    func goBack() -> Bool { step(from: &backStack, to: &forwardStack) }
    func goForward() -> Bool { step(from: &forwardStack, to: &backStack) }

    private func step(from: inout [Place], to: inout [Place]) -> Bool {
        guard let target = from.popLast(), let page = pdfView.document?.page(at: target.page) else { return false }
        if let here = currentPlace { to.append(here) }
        move { pdfView.go(to: PDFDestination(page: page, at: target.point)) }
        return true
    }

    /// A saved position or a reveal that arrived before the page could show it. Dropped if the reader has
    /// touched the view since it was asked for.
    private func applyPending() {
        guard isViewLoaded, pdfView.bounds.width > 0, let doc = pdfView.document else { return }
        if let pending = pendingPosition {
            pendingPosition = nil
            if pending.issuedAt == interactionCount, case let .pdf(index, point, scale) = pending.position, let page = doc.page(at: index) {
                // A stored scale is the reader's own zoom and wins over the fit mode.
                if let scale { fit = .custom; setScale(scale) }
                move { pdfView.go(to: PDFDestination(page: page, at: point)) }
            }
        }
        if let pending = pendingReveal {
            pendingReveal = nil
            if pending.issuedAt == interactionCount { reveal(pending.anchor, flash: pending.flash) }
        }
    }

    // MARK: Keys in the view

    private enum ReaderMove { case screen(forward: Bool), line(forward: Bool), edge(end: Bool) }

    /// Space and ⇧Space page with a line of overlap, arrows move a line, Page Up and Down a screen, Home and End
    /// go to the ends. Esc closes the find bar. Anything with ⌘, ⌥ or ⌃ is left for the keymap.
    private func handleViewKey(_ event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection([.command, .option, .control, .shift])
        guard flags.subtracting(.shift).isEmpty else { return false }
        let shift = flags.contains(.shift)
        switch event.keyCode {
        case 49: scrollReader(.screen(forward: !shift))
        case 121 where !shift: scrollReader(.screen(forward: true))
        case 116 where !shift: scrollReader(.screen(forward: false))
        case 125 where !shift: scrollReader(.line(forward: true))
        case 126 where !shift: scrollReader(.line(forward: false))
        case 115 where !shift: scrollReader(.edge(end: false))
        case 119 where !shift: scrollReader(.edge(end: true))
        case 53 where !findBar.isHidden: closeFind()
        default: return false
        }
        return true
    }

    private lazy var readerScrollView: NSScrollView? = Self.scrollView(in: pdfView)

    private static func scrollView(in view: NSView) -> NSScrollView? {
        for child in view.subviews {
            if let found = child as? NSScrollView ?? scrollView(in: child) { return found }
        }
        return nil
    }

    private func scrollReader(_ move: ReaderMove) {
        guard let scroll = readerScrollView, let document = scroll.documentView else { return }
        let clip = scroll.contentView, visible = clip.bounds
        let onward: CGFloat = document.isFlipped ? 1 : -1          // further into the book, in the clip view's coordinates
        var y = visible.origin.y
        switch move {
        case .screen(let forward): y += (forward ? 1 : -1) * onward * max(visible.height - Self.lineStep, Self.lineStep)
        case .line(let forward): y += (forward ? 1 : -1) * onward * Self.lineStep
        case .edge(let end): y = end == document.isFlipped ? document.frame.maxY - visible.height : document.frame.minY
        }
        y = min(max(y, document.frame.minY), max(document.frame.minY, document.frame.maxY - visible.height))
        clip.scroll(to: NSPoint(x: visible.origin.x, y: y))
        scroll.reflectScrolledClipView(clip)
    }

    // MARK: Go to page

    /// ⌥⌘G: a small sheet with one field. A printed label first ("xii"), then a position.
    func showGoToPage() {
        guard let window = view.window, pdfView.document != nil else { return }
        let alert = NSAlert()
        alert.messageText = "Go to Page"
        alert.informativeText = labels.rangeDescription
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 220, height: 24))
        field.placeholderString = "Page"
        alert.accessoryView = field
        alert.addButton(withTitle: "Go")
        alert.addButton(withTitle: "Cancel")
        alert.window.initialFirstResponder = field
        alert.beginSheetModal(for: window) { [weak self] response in
            guard response == .alertFirstButtonReturn, let self else { return }
            if !self.goToPage(field.stringValue) { NSSound.beep() }
            self.focus()
        }
    }

    /// An outline entry's page. Records Back.
    func goToPage(index: Int) {
        guard let page = pdfView.document?.page(at: index) else { return }
        jump { pdfView.go(to: page) }
    }

    @discardableResult
    func goToPage(_ input: String) -> Bool {
        guard let index = labels.pageIndex(for: input), let page = pdfView.document?.page(at: index) else { return false }
        jump { pdfView.go(to: page) }
        return true
    }

    // MARK: Find

    var isFinding: Bool { !findBar.isHidden }

    /// ⌘F: shows the bar and puts the keyboard in its field.
    func showFind() {
        guard pdfView.document != nil else { return }
        findBar.isHidden = false
        rootView.needsLayout = true
        findBar.focus()
    }

    func closeFind() {
        findTask?.cancel()
        findBar.isHidden = true
        rootView.needsLayout = true
        findBar.setStatus("")
        findHits = []
        findIndex = nil
        refreshHighlights()
        focus()
    }

    /// Searches after a short pause in typing, then shows the first match at or after the page being read.
    func runFind(_ query: String, pause: Duration = .milliseconds(150)) {
        findTask?.cancel()
        findHits = []
        findIndex = nil
        findRecordedBack = false
        guard !query.trimmingCharacters(in: .whitespaces).isEmpty else {
            findBar.setStatus("")
            refreshHighlights()
            return
        }
        findBar.setStatus("Searching…")
        let (id, url, search) = (sourceID, fileURL, indexing.searchService(store: store))
        findTask = Task { [weak self] in
            try? await Task.sleep(for: pause)
            guard !Task.isCancelled else { return }
            let hits = await PDFFinder.hits(query, sourceID: id, url: url, search: search)
            guard !Task.isCancelled, let self else { return }
            self.findHits = hits
            let here = (self.place?.page ?? 1) - 1
            self.findIndex = hits.isEmpty ? nil : (hits.firstIndex { $0.page >= here } ?? 0)
            if hits.isEmpty { self.findBar.setStatus("Not found") }
            await self.showCurrentHit()
        }
    }

    /// Returns once the running search has shown its first match. Tests wait on it.
    func findFinished() async { await findTask?.value }

    /// Return, ⌘G and the next button; ⇧Return, ⇧⌘G and the previous button. Wraps at the ends.
    func findStep(forward: Bool) {
        guard !findHits.isEmpty else { return }
        let count = findHits.count
        findIndex = ((findIndex ?? (forward ? -1 : 0)) + (forward ? 1 : count - 1)) % count
        Task { await showCurrentHit() }
    }

    private func showCurrentHit() async {
        guard let index = findIndex, findHits.indices.contains(index) else { refreshHighlights(); return }
        let hit = findHits[index]
        if pageInfo[hit.page] == nil { await cachePageInfo([hit.page]) }      // a recognized page is drawn from its OCR lines
        guard findIndex == index, findHits.indices.contains(index), findHits[index] == hit else { return }
        findBar.setStatus("\(index + 1) of \(findHits.count)")
        if !findRecordedBack { findRecordedBack = true; recordBack() }
        if let page = pdfView.document?.page(at: hit.page) {
            let rect = selections(for: hit, color: DecorationStyle.flash.color).first?.bounds(for: page)
            show(rect ?? page.bounds(for: .cropBox), on: page)
        }
        refreshHighlights()
    }

    /// Brings a match into view a third of the way down, so the lines before it show too. A match already fully
    /// in view stays where it is, so stepping through one page's matches doesn't move the page.
    private func show(_ rect: CGRect, on page: PDFPage) {
        guard !pdfView.bounds.contains(pdfView.convert(rect, from: page)) else { return }
        let lead = pdfView.bounds.height / max(pdfView.scaleFactor, 0.01) / 3
        let box = page.bounds(for: .cropBox)
        let point = CGPoint(x: max(box.minX, rect.minX - 20), y: min(box.maxY, rect.maxY + lead))
        move { pdfView.go(to: PDFDestination(page: page, at: point)) }
    }

    /// A match as PDFKit selections: the text layer's range on a passing page, the OCR lines' rects on a recognized one.
    private func selections(for hit: PDFFindHit, color: NSColor) -> [PDFSelection] {
        guard let page = pdfView.document?.page(at: hit.page) else { return [] }
        if let ocr = pageInfo[hit.page]?.ocr {
            return selections(page: hit.page, quads: PDFSelectionAnchor.rects(of: hit.range, in: ocr), color: color)
        }
        guard let selection = page.selection(for: hit.range) else { return [] }
        selection.color = color
        return [selection]
    }

    /// Matches on the pages in view, with the current one picked out.
    private func findHighlights() -> [PDFSelection] {
        guard !findHits.isEmpty, let doc = pdfView.document else { return [] }
        let visible = Set(pdfView.visiblePages.map { doc.index(for: $0) })
        return findHits.enumerated().flatMap { index, hit -> [PDFSelection] in
            guard visible.contains(hit.page) else { return [] }
            return selections(for: hit, color: (index == findIndex ? DecorationStyle.flash : .searchHit).color)
        }
    }

    // MARK: Position

    private func updateReadingPage() {
        let index = place.map { $0.page - 1 }
        if reading.index != index { reading.index = index }
    }

    /// The 1-based page filling the middle of the view, and the document's length. A continuous
    /// view's `currentPage` can name a sliver left over at the top.
    var place: (page: Int, pageCount: Int)? {
        guard let doc = pdfView.document, doc.pageCount > 0 else { return nil }
        let middle = NSPoint(x: pdfView.bounds.midX, y: pdfView.bounds.midY)
        guard let page = pdfView.page(for: middle, nearest: true) ?? pdfView.currentPage else { return nil }
        return (doc.index(for: page) + 1, doc.pageCount)
    }

    func readingPosition() -> ReadingPosition {
        guard let doc = pdfView.document, let dest = pdfView.currentDestination, let page = dest.page else {
            return .pdf(pageIndex: 0, pointInPage: .zero, scale: nil)
        }
        return .pdf(pageIndex: doc.index(for: page), pointInPage: dest.point, scale: fit == .custom ? pdfView.scaleFactor : nil)
    }

    func restore(_ position: ReadingPosition) {
        guard case .pdf = position else { return }
        pendingPosition = (position, interactionCount)
        applyPending()
    }

    func focus() {
        wantsFocus = true
        guard isViewLoaded, let window = view.window else { return }
        wantsFocus = false
        window.makeFirstResponder(pdfView)
    }

    func prepareForClose() async {
        clickTask?.cancel()
        findTask?.cancel()
        openTask?.cancel()
        followTask?.cancel()
        refitTask?.cancel()
        continuation.finish()
    }
}

// MARK: - Mark overlays

extension PDFSurface: @preconcurrency PDFPageOverlayViewProvider {
    /// Every page PDFKit shows gets one, so a new mark draws at once wherever it lands.
    func pdfView(_ view: PDFView, overlayViewFor page: PDFPage) -> NSView? {
        guard let index = view.document?.index(for: page) else { return nil }
        let overlay = PDFMarkOverlay(pdfView: view, page: page)
        overlay.shapes = drawnPages[index] ?? []
        overlays[index] = overlay
        return overlay
    }

    func pdfView(_ pdfView: PDFView, willEndDisplayingOverlayView overlayView: NSView, for page: PDFPage) {
        overlays = overlays.filter { $0.value !== overlayView }
    }
}
