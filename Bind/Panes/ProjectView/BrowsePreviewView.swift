//
//  BrowsePreviewView.swift
//  Bind
//
//  The Library page's look at a file: Quick Look, or Bind's cover where Quick Look isn't used, and its facts. With the
//  graph open the file becomes a still picture between what links to it and what it links to.
//

import AppKit
import os
import QuickLook
import Quartz
import SwiftUI

/// Stays mounted over the folder page, so the one Quick Look view survives a pass over a folder row.
struct BrowsePreviewView: View {
    let layout: LayoutState
    /// Nil where a file can't be opened, as in Trash.
    let onOpen: ((BindStorageItem) -> Void)?

    /// Changes only when a threshold is crossed, so a live resize does no work here.
    nonisolated private enum PageWidth: Equatable, Sendable {
        case tight, medium, roomy

        init(_ width: CGFloat) {
            self = width < 560 ? .tight : width < 700 ? .medium : .roomy
        }
    }

    @State private var cover: NSImage?
    @State private var facts: DocumentFacts?
    @State private var pageWidth = PageWidth.roomy
    @FocusState private var isPageFocused: Bool

    private static let factsWidth: CGFloat = 220
    private static let factsSpacing: CGFloat = 24
    private static let padding: CGFloat = 20
    private static let minimumPreviewHeight: CGFloat = 220

    private var browser: LibraryBrowser { layout.browser }

    var body: some View {
        let item = browser.centre
        let coverOnly = item.flatMap { LibraryBrowser.hasLivePreview($0) ? nil : $0 }
        let coverToLoad = browser.isInPage ? item : coverOnly       // on arrival, so it's already there when ↓ asks for it
        ZStack {
            look(at: item, coverOnly: coverOnly)
                .opacity(browser.isGraphShown ? 0 : 1)
                .allowsHitTesting(!browser.isGraphShown)
                .accessibilityHidden(browser.isGraphShown)
            if browser.isGraphShown, let item {
                ConnectionsGraph(browser: browser, isCompact: pageWidth != .roomy, showsFocus: isPageFocused,
                                 open: { open(sourceID: $0, target: .here) }) {
                    if pageWidth == .roomy { graphCentre(of: item) } else { compactCentre(of: item) }
                }
                .transition(.opacity)
            }
        }
        .animation(BindStyle.Motion.fade, value: browser.isGraphShown)
        .padding(Self.padding)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(BindStyle.Color.pane)
        .onGeometryChange(for: PageWidth.self) { PageWidth($0.size.width) } action: { pageWidth = $0 }
        .opacity(item == nil ? 0 : 1)
        .allowsHitTesting(item != nil)
        .accessibilityHidden(item == nil)
        .focusable(item != nil)
        .focused($isPageFocused)
        .focusEffectDisabled()
        .onKeyPress(phases: [.down, .repeat], action: handle)
        .onChange(of: browser.keyboardRequests) { isPageFocused = true }
        .onChange(of: browser.isInPage) { _, inPage in
            if !inPage && isPageFocused { layout.returnKeyboardToTree() }     // the file went away under the keyboard, too
        }
        .onDisappear { browser.leavePage() }
        .quickLookPreview(Binding(get: { browser.quickLookURL }, set: { browser.quickLookURL = $0 }))
        .task(id: coverToLoad) { await loadCover(of: coverToLoad) }
        .task(id: item) { await loadFacts(of: item) }
        .task(id: browser.centreID) {                   // nil off the page, so a hidden graph does no work
            guard let id = browser.centreID else { return }
            for await answer in IndexingService.shared.backlinkService().followNeighbourhood(of: id) { browser.show(answer, for: id) }
        }
    }

    /// The live look. Under the graph it keeps its place and its file, so closing the graph costs nothing.
    private func look(at item: BindStorageItem?, coverOnly: BindStorageItem?) -> some View {
        let isTight = pageWidth == .tight
        let stack = isTight
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 16))
            : AnyLayout(HStackLayout(alignment: .top, spacing: Self.factsSpacing))
        return stack {
            ZStack {
                QuickLookArea(item: coverOnly == nil ? item : nil, isPaused: browser.isGraphShown,
                              onClick: { browser.focusCentre() }, onDoubleClick: { open(item) })
                if let coverOnly { coverLayer(of: coverOnly) }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .overlay { CentreFocusBorder(browser: browser, showsFocus: isPageFocused) }
            if facts != nil || browser.isInPage {
                factsColumn.frame(width: isTight ? nil : Self.factsWidth, alignment: .leading)
            }
        }
        .frame(minHeight: Self.minimumPreviewHeight, maxHeight: .infinity)
    }

    private func graphCentre(of item: BindStorageItem) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            coverLayer(of: item)
                .frame(width: GraphSize.centreWidth, height: GraphSize.pictureHeight)
                .clipped()
                .overlay { Rectangle().strokeBorder(BindStyle.Color.hairline, lineWidth: 1) }
                .overlay { CentreFocusBorder(browser: browser, showsFocus: isPageFocused) }
            factsColumn
        }
    }

    /// No room for a picture: the name stands in for it.
    private func compactCentre(of item: BindStorageItem) -> some View {
        Text(item.name)
            .font(BindStyle.Font.rowSelected)
            .lineLimit(1)
            .truncationMode(.middle)
            .padding(.horizontal, 8)
            .frame(maxWidth: .infinity, minHeight: ConnectionRow.height, alignment: .leading)
            .contentShape(Rectangle())
            .overlay { CentreFocusBorder(browser: browser, showsFocus: isPageFocused) }
            .onTapGesture(count: 2) { open(item) }
            .onTapGesture { browser.focusCentre() }
    }

    private var factsColumn: some View {
        VStack(alignment: .leading, spacing: 14) {
            if let facts { FactsHeader(facts: facts) }
            if browser.isInPage, let area = browser.neighbourhood { counts(of: area) }
        }
    }

    /// Says whether ↓ has anything to show, and is how a mouse gets there.
    @ViewBuilder
    private func counts(of area: Neighbourhood) -> some View {
        let parts = [(area.linkedFrom.count, LinkSectionTitle.linkedFrom), (area.linksTo.count, LinkSectionTitle.linksTo)]
            .filter { $0.0 > 0 }.map { "\($0.0) \($0.1.lowercased())" }
        if parts.isEmpty {
            Text("No links").font(.callout).foregroundStyle(.tertiary)
        } else {
            Button(parts.joined(separator: " · ")) { browser.toggleGraph() }
                .buttonStyle(.plain)
                .font(.callout)
                .foregroundStyle(.secondary)
                .focusable(false)
                .accessibilityHint(browser.isGraphShown ? "Hides connections" : "Shows connections")
        }
    }

    private func handle(_ press: KeyPress) -> KeyPress.Result {
        guard browser.isInPage else { return .ignored }
        let isCommand = press.modifiers.contains(.command)
        switch press.key {
        case .downArrow where isCommand:
            if press.phase == .down { openFocused(.here) }
        case .upArrow where !isCommand: browser.move(.up, isRepeat: press.phase == .repeat)
        case .downArrow: browser.move(.down)
        case .leftArrow where !isCommand: browser.move(.left)
        case .rightArrow where !isCommand: browser.move(.right)
        case .return:
            guard press.phase == .down else { break }
            if isCommand {
                openFocused(press.modifiers.contains(.shift) ? .newTab : .peek)
            } else if browser.focus == .centre {
                openFocused(.here)
            } else if let id = browser.focusedSourceID {
                Task { await browser.recentre(on: id) }
            }
        case .space:
            if press.phase == .down { Task { await browser.toggleQuickLook() } }
        case .escape:
            if !browser.closeQuickLook() { browser.leavePage() }
        default: return .ignored
        }
        return .handled
    }

    private func openFocused(_ target: LinkTarget) {
        if let id = browser.focusedSourceID { open(sourceID: id, target: target) }
    }

    private func open(sourceID: UUID, target: LinkTarget) {
        Task { await layout.openFromLibraryPage(sourceID: sourceID, target: target) }
    }

    private func coverLayer(of item: BindStorageItem) -> some View {
        ZStack {
            BindStyle.Color.pane
            if let cover {
                Image(nsImage: cover)
                    .resizable()
                    .aspectRatio(contentMode: .fit)
            } else {
                Image(systemName: item.kind.sidebarIcon)
                    .font(.system(size: 48))
                    .foregroundStyle(.tertiary)
            }
        }
        .contentShape(Rectangle())
        .onTapGesture(count: 2) { open(item) }
        .onTapGesture { browser.focusCentre() }
    }

    private func open(_ item: BindStorageItem?) {
        if let item { onOpen?(item) }
    }

    /// The previous cover stays up until this one is ready, so a cached cover never flashes the icon.
    private func loadCover(of item: BindStorageItem?) async {
        guard let item else { cover = nil; return }
        let image = try? await BindCoverRenderer.shared.preview(for: item, targetSize: BindPreviewCardView.gridCoverSize)
        guard !Task.isCancelled else { return }
        cover = image
    }

    private func loadFacts(of item: BindStorageItem?) async {
        guard let item else { facts = nil; return }
        var record: SourceRecord?
        if let id = item.resolvedSourceID { record = try? await BindMetadataStore.shared.fetchSource(id: id) }
        guard !Task.isCancelled else { return }
        facts = record.map { DocumentFacts($0, userName: DocumentFacts.userName) } ?? DocumentFacts(item)
    }
}

/// Its own view so an arrow step re-evaluates this, not the page around it.
private struct CentreFocusBorder: View {
    let browser: LibraryBrowser
    let showsFocus: Bool

    var body: some View {
        if showsFocus && browser.focus == .centre {
            Rectangle().strokeBorder(Color.accentColor, lineWidth: 2).allowsHitTesting(false)
        }
    }
}

/// Where the one line runs. Written by the rows and the centre and read only by the line, so moving it redraws nothing else.
@Observable
private final class FocusLine {
    static let space = "connections.graph"

    var centre = CGRect.zero
    var row: CGRect?
}

private enum GraphSize {
    static let centreWidth: CGFloat = 280
    static let pictureHeight: CGFloat = 224         // the 5:4 of a cover
    static let gutter: CGFloat = 40
    static let headerHeight: CGFloat = 26
}

/// Direction is position: what links here on the left, the file in the middle, what it links to on the right.
private struct ConnectionsGraph<Centre: View>: View {
    let browser: LibraryBrowser
    let isCompact: Bool
    let showsFocus: Bool
    let open: (UUID) -> Void
    @ViewBuilder let centre: Centre

    @State private var line = FocusLine()

    var body: some View {
        Group {
            if isCompact {
                VStack(spacing: 12) {
                    centre
                    HStack(alignment: .top, spacing: 16) {
                        column(.linkedFrom)
                        column(.linksTo)
                    }
                }
            } else {
                HStack(alignment: .top, spacing: GraphSize.gutter) {
                    column(.linkedFrom)
                    centre
                        .padding(.top, GraphSize.headerHeight)
                        .frame(width: GraphSize.centreWidth)
                        .onGeometryChange(for: CGRect.self) { $0.frame(in: .named(FocusLine.space)) } action: { line.centre = $0 }
                    column(.linksTo)
                }
                .overlay { ConnectionLine(browser: browser, line: line, showsFocus: showsFocus) }
                .coordinateSpace(.named(FocusLine.space))    // the row is centred in a wide page, and the line is drawn in the row
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .animation(BindStyle.Motion.fade, value: browser.answeredCentre)
    }

    private func column(_ side: Neighbourhood.Side) -> some View {
        ConnectionColumn(browser: browser, side: side, showsFocus: showsFocus, line: line, open: open)
            .id(browser.answeredCentre)                  // a new file starts at the top of its lists
            .transition(.opacity)
    }
}

/// One curve, from the file to the row the keyboard is on.
private struct ConnectionLine: View {
    let browser: LibraryBrowser
    let line: FocusLine
    let showsFocus: Bool

    private var isOnCard: Bool {
        if showsFocus, case .card = browser.focus { true } else { false }
    }

    var body: some View {
        let row = isOnCard ? line.row : nil
        let centre = line.centre
        Canvas { context, size in
            guard let row, centre != .zero else { return }
            let isLeft = row.midX < centre.minX
            let start = CGPoint(x: isLeft ? centre.minX : centre.maxX, y: centre.minY + GraphSize.headerHeight + GraphSize.pictureHeight / 2)
            // A row scrolled out of its column by a trackpad: the line waits at the column's edge.
            let end = CGPoint(x: isLeft ? row.maxX : row.minX, y: min(max(row.midY, GraphSize.headerHeight), size.height))
            let bend = (start.x + end.x) / 2
            var path = Path()
            path.move(to: start)
            path.addCurve(to: end, control1: CGPoint(x: bend, y: start.y), control2: CGPoint(x: bend, y: end.y))
            context.stroke(path, with: .color(.accentColor), lineWidth: 2)
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

private struct ConnectionColumn: View {
    let browser: LibraryBrowser
    let side: Neighbourhood.Side
    let showsFocus: Bool
    let line: FocusLine
    let open: (UUID) -> Void

    private var title: String { side == .linkedFrom ? LinkSectionTitle.linkedFrom : LinkSectionTitle.linksTo }

    private var focused: Neighbour.ID? {
        if showsFocus, case .card(let id) = browser.focus { id } else { nil }
    }

    var body: some View {
        let neighbours = browser.neighbourhood?.neighbours(on: side) ?? []
        let focused = focused
        VStack(alignment: .leading, spacing: 0) {
            header(count: neighbours.count)
            if neighbours.isEmpty {
                Text("None").font(.callout).foregroundStyle(.tertiary).padding(.horizontal, 8)
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(spacing: 1) {
                            ForEach(neighbours) { neighbour in
                                row(neighbour, isFocused: focused == neighbour.id).id(neighbour.id)
                            }
                        }
                    }
                    // The id may be in the other column, where this does nothing. Instant, so a held arrow keeps up.
                    .onChange(of: focused, initial: true) { _, id in if let id { proxy.scrollTo(id) } }
                }
            }
        }
        .frame(maxWidth: 360, maxHeight: .infinity, alignment: .topLeading)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(title)
    }

    private func header(count: Int) -> some View {
        HStack(spacing: 6) {
            Text(title.uppercased())
                .font(BindStyle.Font.sectionHeader)
                .tracking(BindStyle.Font.sectionHeaderTracking)
            if count > 0 { Text("\(count)").font(.caption).monospacedDigit() }
        }
        .foregroundStyle(.secondary)
        .padding(.horizontal, 8)
        .frame(height: GraphSize.headerHeight, alignment: .topLeading)
    }

    private func row(_ neighbour: Neighbour, isFocused: Bool) -> some View {
        let browser = browser, open = open
        return ConnectionRow(neighbour: neighbour, side: side, isFocused: isFocused,
                             onFocus: { browser.focusCard(neighbour.id) },
                             onOpen: { neighbour.sourceID.map(open) },
                             onRecentre: { id in Task { await browser.recentre(on: id) } })
            .equatable()
            .background {
                if isFocused {
                    Color.clear.onGeometryChange(for: CGRect.self) { $0.frame(in: .named(FocusLine.space)) } action: { line.row = $0 }
                }
            }
    }
}

/// Compared by what it shows: its actions only ever depend on the neighbour, so an arrow step redraws two rows.
private struct ConnectionRow: View, Equatable {
    static let height: CGFloat = 28

    let neighbour: Neighbour
    let side: Neighbourhood.Side
    let isFocused: Bool
    let onFocus: () -> Void
    let onOpen: () -> Void
    let onRecentre: (UUID) -> Void

    @State private var isHovered = false

    nonisolated static func == (a: ConnectionRow, b: ConnectionRow) -> Bool {
        a.isFocused == b.isFocused && a.side == b.side && a.neighbour == b.neighbour
    }

    private var showsCentreControl: Bool { neighbour.sourceID != nil && (isHovered || isFocused) }

    private var fill: Color {
        isFocused ? .accentColor.opacity(0.24) : isHovered ? BindStyle.Color.hover : .clear
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: BindStyle.Radius.control)
        Button(action: onFocus) {
            HStack(spacing: 6) {
                Image(systemName: neighbour.kind?.sidebarIcon ?? "questionmark.square.dashed")
                    .font(.system(size: 12))
                    .foregroundStyle(neighbour.kind?.iconTint ?? .secondary)
                    .frame(width: 16)
                Text(neighbour.name)
                    .font(.system(size: 13, weight: isFocused ? .semibold : .regular))
                    .foregroundStyle(neighbour.sourceID == nil ? .tertiary : .primary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer(minLength: 0)
                if neighbour.sourceID == nil { Text(ghostWord).font(.caption).foregroundStyle(.tertiary) }
                if neighbour.isEmbed { mark("paperclip") }
                if neighbour.isTwoWay { mark("arrow.left.arrow.right") }
            }
            .padding(.leading, 8)
            .padding(.trailing, showsCentreControl ? 30 : 8)
            .frame(maxWidth: .infinity, minHeight: Self.height, maxHeight: Self.height)
            .background(fill, in: shape)
            .overlay { if isFocused { shape.strokeBorder(Color.accentColor, lineWidth: 2) } }
            .contentShape(shape)
        }
        .buttonStyle(.plain)
        .focusable(false)
        .overlay(alignment: .trailing) {
            if let id = neighbour.sourceID, showsCentreControl { centreControl(id) }
        }
        .simultaneousGesture(TapGesture(count: 2).onEnded(onOpen))
        .onHover { isHovered = $0 }
        .contextMenu {
            if let id = neighbour.sourceID {
                Button("Centre on This") { onRecentre(id) }
                Button("Open", action: onOpen)
            }
        }
        .help(neighbour.name)
        .accessibilityLabel(accessibilityText)
    }

    private func centreControl(_ id: UUID) -> some View {
        Button { onRecentre(id) } label: {
            Image(systemName: "scope")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .frame(width: 24, height: Self.height - 6)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .focusable(false)
        .padding(.trailing, 3)
        .help("Centre on This")
        .accessibilityLabel("Centre on \(neighbour.name)")
    }

    private func mark(_ symbol: String) -> some View {
        Image(systemName: symbol).font(.system(size: 9)).foregroundStyle(.tertiary)
    }

    private var ghostWord: String {
        if case .ambiguous = neighbour.target { "Ambiguous" } else { "Missing" }
    }

    private var accessibilityText: String {
        if neighbour.sourceID == nil { return "\(neighbour.name), \(ghostWord.lowercased()) link" }
        let relation = neighbour.isTwoWay ? "links both ways" : side == .linkedFrom ? "links to this" : "linked from this"
        return "\(neighbour.name), \(relation), \(neighbour.links) link\(neighbour.links == 1 ? "" : "s")"
    }
}

private struct QuickLookArea: NSViewRepresentable {
    let item: BindStorageItem?
    /// Under the graph: it keeps its file and takes no clicks, so walking loads nothing.
    let isPaused: Bool
    let onClick: () -> Void
    let onDoubleClick: () -> Void

    func makeNSView(context: Context) -> QuickLookContainer { QuickLookContainer() }

    func updateNSView(_ view: QuickLookContainer, context: Context) {
        view.onClick = onClick
        view.onDoubleClick = onDoubleClick
        view.isPaused = isPaused
        if !isPaused { view.show(item) }
    }

    static func dismantleNSView(_ view: QuickLookContainer, coordinator: ()) { view.close() }
}

/// Holds the one `QLPreviewView`, built on first use. Clicks stop here so the preview can't take the keyboard from the
/// tree. Everything else reaches Quick Look, which is what lets a trackpad scroll a PDF.
final class QuickLookContainer: NSView {
    private(set) var preview: QLPreviewView?
    private var shown: BindStorageItem?
    var isPaused = false
    var onClick: (() -> Void)?
    var onDoubleClick: (() -> Void)?

    func show(_ item: BindStorageItem?) {
        guard item != shown else { return }
        shown = item
        guard let item, let url = item.fileURL else {
            preview?.previewItem = nil
            return
        }
        previewView().previewItem = LookedFile(url: url, title: item.name)
        BindSignposts.library.emitEvent("browse.live")
    }

    func close() {
        preview?.close()
        preview?.removeFromSuperview()
        preview = nil
        shown = nil
    }

    private func previewView() -> QLPreviewView {
        if let preview { return preview }
        let built: QLPreviewView = QLPreviewView(frame: bounds, style: .compact)
        built.autoresizingMask = [.width, .height]
        built.autostarts = false
        built.shouldCloseWithWindow = false
        addSubview(built)
        preview = built
        return built
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard !isPaused, shown != nil, let hit = super.hitTest(point) else { return nil }     // hidden over the folder page, it must not eat its clicks
        switch NSApp?.currentEvent?.type {
        case .leftMouseDown, .rightMouseDown, .otherMouseDown: return self
        default: return hit
        }
    }

    override func mouseDown(with event: NSEvent) {
        if event.clickCount == 2 { onDoubleClick?() } else { onClick?() }
    }
}

/// Managed files are named by UUID, so Quick Look is told the real name. Quick Look reads this off the main thread.
nonisolated private final class LookedFile: NSObject, QLPreviewItem {
    let previewItemURL: URL!
    let previewItemTitle: String!

    init(url: URL, title: String) {
        previewItemURL = url
        previewItemTitle = title
    }
}
