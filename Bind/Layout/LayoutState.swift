//
//  LayoutState.swift
//  Bind
//
//  Workspace layout state for panes, widths, tabs, and panel modes.
//

import Foundation
import Observation
import os
import SwiftUI

public enum RightPanelMode: String, CaseIterable, Sendable {
    case peek = "Peek"
    case chat = "Chat"

    public var icon: String {
        switch self {
        case .peek: return "eye"
        case .chat: return "bubble.left.and.bubble.right"
        }
    }
}

public enum SettingsCategory: String, CaseIterable, Identifiable, Sendable {
    case general = "General"
    case aiModels = "AI Models"
    case skills = "Skills"
    case pet = "Pet"
    case memory = "Memory"
    case keybindings = "Keybindings"
    case storage = "Storage"

    public var id: String { rawValue }

    public var icon: String {
        switch self {
        case .general: return "slider.horizontal.3"
        case .aiModels: return "sparkles"
        case .skills: return "puzzlepiece.extension"
        case .pet: return "pawprint"
        case .memory: return "brain"
        case .keybindings: return "keyboard"
        case .storage: return "internaldrive"
        }
    }
}

public struct TabModel: Identifiable, Hashable, Sendable {
    public let id: UUID
    public var title: String
    public var icon: String?
    public var isPinned: Bool
    public var showSidebar: Bool
    public var rightPanelMode: RightPanelMode?
    /// This tab's sidebar choice. Nil until it has one: `resolvedSidebarMode` gives the default for its kind.
    public var sidebarMode: SidebarMode?

    /// A document the Info tab can describe. Web gets its own treatment later.
    public var hasInfo: Bool { sourceID != nil && documentKind != .web }

    /// The first tab of the group this view belongs to, unless the tab has chosen and the choice still applies.
    public var resolvedSidebarMode: SidebarMode {
        if let sidebarMode, hasInfo || !SidebarMode.viewNative.contains(sidebarMode) { return sidebarMode }
        return hasInfo ? SidebarMode.viewNative[0] : SidebarMode.navigation[0]
    }

    // Document & Citation metadata
    public var documentKind: DocumentKind
    public var fileURL: URL?
    /// 1-based current page number for paged documents.
    public var currentPage: Int
    /// Total number of pages for paged documents.
    public var totalPages: Int
    /// Permanent source identity; document text lives in `DocumentSessionStore`, never on the tab.
    public var sourceID: UUID?
    /// Last navigated citation anchor in this tab.
    public var highlightedAnchor: CitationAnchor?
    /// Attached artifact when `documentKind == .artifact`.
    public var artifact: ArtifactPresentation?
    /// Sources this tab navigated through, oldest first. Reading positions restore by source.
    public var back: [UUID] = []
    public var forward: [UUID] = []

    public init(
        id: UUID = UUID(),
        title: String,
        icon: String? = nil,
        isPinned: Bool = false,
        showSidebar: Bool = true,
        rightPanelMode: RightPanelMode? = nil,
        documentKind: DocumentKind = .untitled,
        fileURL: URL? = nil,
        currentPage: Int = 1,
        totalPages: Int = 1,
        sourceID: UUID? = nil,
        highlightedAnchor: CitationAnchor? = nil,
        artifact: ArtifactPresentation? = nil
    ) {
        self.id = id
        self.title = title
        self.icon = icon
        self.isPinned = isPinned
        self.showSidebar = showSidebar
        self.rightPanelMode = rightPanelMode
        self.documentKind = documentKind
        self.fileURL = fileURL
        self.currentPage = max(1, currentPage)
        self.totalPages = max(1, totalPages)
        self.sourceID = sourceID
        self.highlightedAnchor = highlightedAnchor
        self.artifact = artifact
    }
}

private extension UserDefaults {
    func cgFloat(_ key: String) -> CGFloat? {
        guard object(forKey: key) != nil else { return nil }
        return CGFloat(double(forKey: key))
    }
}

public enum ActiveSurface: String, Sendable, CaseIterable {
    case editor
    case projectFolder
}

@Observable @MainActor
public final class LayoutState {
    @ObservationIgnored public let sessions: DocumentSessionStore = .shared
    @ObservationIgnored let surfaces: SurfaceStore = .shared
    /// The marks pill, one per window, and the events it watches.
    @ObservationIgnored let markPill = MarkPill()
    @ObservationIgnored private(set) lazy var markPillPanel = MarkPillPanel(pill: markPill)
    @ObservationIgnored private(set) lazy var markPillEvents = MarkPillEvents(pill: markPill, pillWindow: markPillPanel.window)
    /// Where quick notes are stored.
    @ObservationIgnored var notes: BindStorageProvider = .shared
    @ObservationIgnored lazy var palette = CommandPaletteModel(layout: self)
    /// How ⌘S asks where to file a note. A menu in the app, a stand-in in tests.
    @ObservationIgnored var chooseFolder: @MainActor ([LibraryFolderChoice]) -> LibraryFolderChoice? = LibraryFolderChoice.chooseFromMenu
    static let logger = Logger(subsystem: "com.bind.app", category: "LayoutState")
    private static let sidebarWidthKey = "bind.sidebarWidth"
    private static let rightWidthKey = "bind.rightWidth"

    public var tabs: [TabModel]
    /// The tab that was active before this one. May since have closed, so check it before use.
    @ObservationIgnored public private(set) var previousTabID: UUID?
    public var selectedTabID: UUID {
        didSet {
            if oldValue != selectedTabID {
                let leftSource = tabs.first { $0.id == oldValue }?.sourceID
                noteLeftTab(sessions.session(for: leftSource))
                sessions.settle(sourceID: leftSource)
                previousTabID = oldValue
            }
            if let tab = tabs.first(where: { $0.id == selectedTabID }) {
                if tab.documentKind == .library {
                    activeSurface = .projectFolder
                } else {
                    activeSurface = .editor
                }
                // Two visible editors on one session would rebuild each other on every keystroke.
                if tab.sourceID != nil, tab.sourceID == peekTab?.sourceID { closePeek() }
                startDraftIfPeekIsEmpty()
                refreshDraftStarter()
            }
        }
    }
    /// The panel's one peeked file. Held beside `tabs`, so tab cycling, the strip and the chat never see it.
    public internal(set) var peekTab: TabModel?
    /// Link targets being read while the current page stays on screen. Drives the toolbar spinners.
    public private(set) var pendingPageLoads = 0
    public private(set) var pendingPeekLoads = 0
    public var isLoadingPage: Bool {
        pendingPageLoads > 0 || sessions.session(for: activeTab?.sourceID)?.state == .loading
    }
    public var selectedSettingsCategory: SettingsCategory = .general
    public var activeSurface: ActiveSurface = .editor
    public var selectedStorageLocation: ActiveStorageLocation = .rootLibrary {
        didSet {
            activeSurface = .projectFolder
            // A folder is the Library's page, so the tab bar has to say Library.
            if let library = tabs.first(where: { $0.documentKind == .library }) { selectedTabID = library.id }
            browser.locationChanged(to: selectedStorageLocation)
        }
    }
    let browser = LibraryBrowser()
    /// Set after an import so the sidebar can select the new row.
    public var revealItemID: String?
    public private(set) var displayedRightPanelMode: RightPanelMode = .chat
    public private(set) var presentedArtifacts: [ArtifactPresentation] = []
    /// A focus key's request for the sidebar tree, applied and cleared by `SidebarTreeView`.
    public var sidebarFocusRequest: Bool?
    /// Mirrors the tree's `@FocusState`, which `SidebarTreeView` owns.
    @ObservationIgnored public var sidebarTreeHasFocus = false
    /// The next switch to Peek came from a key that wants the keyboard there, so `RightPane` leaves it alone.
    @ObservationIgnored var peekTakesKeyboard = false

    public init() {
        let initialTabs = [
            TabModel(title: "Home", icon: DocumentKind.home.sidebarIcon, isPinned: true, documentKind: .home),
            TabModel(title: "Library", icon: DocumentKind.library.sidebarIcon, isPinned: true, documentKind: .library)
        ]
        self.tabs = initialTabs
        self.selectedTabID = initialTabs[0].id

        if UserDefaults.standard.object(forKey: Self.sidebarWidthKey) != nil {
            let saved = CGFloat(UserDefaults.standard.double(forKey: Self.sidebarWidthKey))
            self.sidebarWidth = min(max(saved, BindStyle.Size.sidebarMin), BindStyle.Size.sidebarMax)
        } else {
            self.sidebarWidth = BindStyle.Size.sidebarDefault
        }

        if UserDefaults.standard.object(forKey: Self.rightWidthKey) != nil {
            let saved = CGFloat(UserDefaults.standard.double(forKey: Self.rightWidthKey))
            self.rightWidth = max(saved, BindStyle.Size.rightPanelMin)
        } else {
            self.rightWidth = BindStyle.Size.rightPanelDefault
        }
    }

    private var selectedIndex: Int {
        tabs.firstIndex(where: { $0.id == selectedTabID }) ?? 0
    }

    /// Currently active tab model, if any.
    public var activeTab: TabModel? {
        get {
            guard tabs.indices.contains(selectedIndex) else { return nil }
            return tabs[selectedIndex]
        }
        set {
            guard let newValue, tabs.indices.contains(selectedIndex) else { return }
            tabs[selectedIndex] = newValue
        }
    }

    // Per-tab layout visibility
    public var showSidebar: Bool {
        get {
            guard tabs.indices.contains(selectedIndex) else { return true }
            return tabs[selectedIndex].showSidebar
        }
        set {
            guard tabs.indices.contains(selectedIndex) else { return }
            tabs[selectedIndex].showSidebar = newValue
        }
    }

    public var rightPanelMode: RightPanelMode? {
        get {
            guard tabs.indices.contains(selectedIndex) else { return nil }
            return tabs[selectedIndex].rightPanelMode
        }
        set {
            guard tabs.indices.contains(selectedIndex) else { return }
            if let newValue {
                displayedRightPanelMode = newValue
            }
            tabs[selectedIndex].rightPanelMode = newValue
            startDraftIfPeekIsEmpty()
        }
    }

    public var showRightPanel: Bool {
        get { rightPanelMode != nil }
        set {
            if newValue {
                if rightPanelMode == nil {
                    rightPanelMode = .chat
                }
            } else {
                rightPanelMode = nil
            }
        }
    }

    /// Opening takes the keyboard, and closing gives it back if the sidebar had it.
    public func toggleSidebar() {
        guard showSidebar else { focus(.sidebar); return }
        let isLeaving = sidebarHasFocus
        withAnimation(BindStyle.Motion.slow) { showSidebar = false }
        if isLeaving { focusMain() }
    }

    /// Opening takes the keyboard, and closing gives it back if the panel had it.
    public func toggleRightPanel(mode: RightPanelMode = .chat) {
        guard rightPanelMode == mode else { focus(mode == .peek ? .peek : .composer); return }
        let isLeaving = rightPanelHasFocus
        setRightPanelMode(nil)
        if isLeaving { focusMain() }
    }

    public func setRightPanelMode(_ mode: RightPanelMode?) {
        // Showing an empty Peek on purpose starts a draft to write in. A ⌘-click never comes through here.
        if mode == .peek, peekTab == nil, pendingPeekLoads == 0 {
            peekTakesKeyboard = rightPanelMode != .peek
            surfaces.focusPeek()
        }
        withAnimation(BindStyle.Motion.slow) { rightPanelMode = mode }
    }

    /// The sidebar tab the active main tab shows.
    public var activeSidebarMode: SidebarMode { activeTab?.resolvedSidebarMode ?? .library }

    /// Remembers a tab's sidebar choice. The active tab's unless one is named.
    public func setSidebarMode(_ mode: SidebarMode, forTab id: UUID? = nil) {
        guard let index = tabs.firstIndex(where: { $0.id == (id ?? selectedTabID) }) else { return }
        tabs[index].sidebarMode = mode
    }

    public func selectTab(id: UUID) {
        withAnimation(BindStyle.Motion.fast) {
            selectedTabID = id
            if let tab = tabs.first(where: { $0.id == id }) {
                if tab.documentKind == .library {
                    activeSurface = .projectFolder
                } else {
                    activeSurface = .editor
                }
            }
            if let mode = rightPanelMode {
                displayedRightPanelMode = mode
            }
        }
    }

    /// Selects a storage location and switches the active surface to the project folder view.
    public func selectPinnedTab(_ kind: DocumentKind) {
        if let tab = tabs.first(where: { $0.isPinned && $0.documentKind == kind }) { selectTab(id: tab.id) }
    }

    public func selectFolder(_ location: ActiveStorageLocation) {
        selectedStorageLocation = location
        activeSurface = .projectFolder
    }

    /// Finds a tab by 0-based index string, UUID string, exact title, or case-insensitive substring.
    public func findTab(byQuery query: String) -> TabModel? {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        if let index = Int(trimmed), tabs.indices.contains(index) {
            return tabs[index]
        }
        let lower = trimmed.lowercased()
        if let exact = tabs.first(where: {
            $0.id.uuidString.lowercased() == lower || $0.title.lowercased() == lower
        }) {
            return exact
        }
        return tabs.first(where: { $0.title.lowercased().contains(lower) })
    }

    /// Selects a tab matching `query` and returns the selected `TabModel`.
    @discardableResult
    public func selectTab(byQuery query: String) -> TabModel? {
        guard let target = findTab(byQuery: query) else { return nil }
        selectTab(id: target.id)
        return target
    }

    /// Moves a PDF tab's reader to a page. It shows the page now if the surface is live, or when it's built.
    private func revealPage(zeroBased page: Int, inTabAt idx: Int) {
        guard let sourceID = tabs[idx].sourceID else { return }
        let anchor = Anchor(sourceID: sourceID, selectors: [.pdfPage(index: page, label: nil, quads: [])])
        surfaces.reveal(anchor, sourceID: sourceID, tabID: tabs[idx].id)
    }

    /// Jumps the active or queried tab to the given 1-based page number. `pageCount` is the
    /// document's real length, which the tab doesn't otherwise know.
    @discardableResult
    public func jumpToPage(_ page: Int, tabQuery: String? = nil, pageCount: Int? = nil) -> TabModel? {
        let targetID: UUID
        if let q = tabQuery, !q.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            guard let found = findTab(byQuery: q) else { return nil }
            targetID = found.id
        } else {
            targetID = selectedTabID
        }
        guard let idx = tabs.firstIndex(where: { $0.id == targetID }) else { return nil }
        if let pageCount { tabs[idx].totalPages = max(1, pageCount) }
        let maxPage = max(1, tabs[idx].totalPages)
        let clamped = min(max(1, page), maxPage)
        tabs[idx].currentPage = clamped
        selectedTabID = targetID
        revealPage(zeroBased: clamped - 1, inTabAt: idx)
        return tabs[idx]
    }

    enum AgentJump: Equatable { case moved(page: Int, pageCount: Int), offered(readerPage: Int), missing }

    /// An agent's `jump_to_page`. It moves the view only if the reader has not touched that PDF since `sentAt`,
    /// when they sent the message being answered. Otherwise nothing moves, and the chat step offers a button.
    func agentJump(toPage page: Int, tabID: UUID, pageCount: Int, sentAt: Date?) -> AgentJump {
        if let sentAt, let surface = surfaces.pdfSurface(tabID: tabID), let touched = surface.lastInteraction, touched > sentAt,
           let place = surface.place {
            return .offered(readerPage: place.page)
        }
        guard let moved = jumpToPage(page, tabQuery: tabID.uuidString, pageCount: pageCount) else { return .missing }
        return .moved(page: moved.currentPage, pageCount: moved.totalPages)
    }

    /// Navigates to a cited passage (`bind:N` / `oak:N`), selecting the tab, jumping to its 1-based page,
    /// and recording `highlightedAnchor` on the tab.
    @discardableResult
    public func navigateToCitation(itemId: String, anchor: CitationAnchor) -> TabModel? {
        let sourceID = UUID(uuidString: itemId)
        guard let target = tabs.first(where: { sourceID != nil && $0.sourceID == sourceID }) ?? findTab(byQuery: itemId) ?? activeTab,
              let idx = tabs.firstIndex(where: { $0.id == target.id }) else {
            return nil
        }
        selectedTabID = tabs[idx].id
        if let zeroBasedPage = anchor.page {
            tabs[idx].currentPage = max(1, zeroBasedPage + 1)
            revealPage(zeroBased: max(0, zeroBasedPage), inTabAt: idx)
        }
        tabs[idx].highlightedAnchor = anchor
        return tabs[idx]
    }

    /// True for a library document, from a library search, that isn't in a tab.
    public func citationNeedsOpening(itemId: String) -> Bool {
        guard let sourceID = UUID(uuidString: itemId) else { return false }
        return !tabs.contains { $0.sourceID == sourceID || $0.id == sourceID }
    }

    /// Goes to a citation, first opening its document if it isn't in a tab.
    public func openCitedDocument(itemId: String, anchor: CitationAnchor) async {
        if citationNeedsOpening(itemId: itemId), let sourceID = UUID(uuidString: itemId),
           let item = await notes.item(forSourceID: sourceID) {
            openTab(for: item)
        }
        navigateToCitation(itemId: itemId, anchor: anchor)
    }

    /// Opens a new document tab and selects it.
    @discardableResult
    public func openDocumentTab(
        id: UUID? = nil,
        title: String,
        kind: DocumentKind = .untitled,
        fileURL: URL? = nil,
        sourceID: UUID? = nil,
        initialText: String? = nil,
        totalPages: Int = 1,
        panelsClosed: Bool = false,
        inBackground: Bool = false
    ) -> TabModel {
        let icon = kind.sidebarIcon
        let tabID = id ?? UUID()
        // A tab without a backing source (agent-created) is its own source, kept in memory only.
        let resolvedSourceID = sourceID ?? (initialText != nil ? tabID : nil)
        let tab = TabModel(
            id: tabID,
            title: title,
            icon: icon,
            isPinned: false,
            showSidebar: panelsClosed ? false : showSidebar,
            rightPanelMode: panelsClosed ? nil : rightPanelMode,
            documentKind: kind,
            fileURL: fileURL,
            currentPage: 1,
            totalPages: max(1, totalPages),
            sourceID: resolvedSourceID
        )
        if let resolvedSourceID {
            surfaces.forgetTextPosition(sourceID: resolvedSourceID)
            sessions.retain(sourceID: resolvedSourceID, tabID: tabID, kind: kind, fileURL: fileURL, ephemeralText: initialText)
        }
        withAnimation(BindStyle.Motion.fast) {
            tabs.append(tab)
            if !inBackground {
                selectedTabID = tab.id
                activeSurface = .editor
            }
        }
        return tab
    }

    // MARK: In-place navigation

    /// A plain link click: the tab showing `sourceID` becomes `item`, with a Back entry. A target that is
    /// already open is selected instead, because a source lives in one tab. Tabs with no file (agent notes)
    /// hold their only copy in memory, so they are never replaced. The current page stays until `item` has loaded.
    @discardableResult
    public func navigate(from sourceID: UUID, to item: BindStorageItem) async -> TabModel? {
        func origin() -> Int? { tabs.firstIndex { $0.sourceID == sourceID && $0.fileURL != nil } }
        guard origin() != nil, !isOpen(item), let target = Self.sourceID(of: item) else { return openTab(for: item) }
        await load(item, sourceID: target, counter: \.pendingPageLoads)
        defer { releaseLoad(target) }
        guard let index = origin(), !isOpen(item) else { return nil }
        surfaces.forgetTextPosition(sourceID: target)
        tabs[index].back.append(sourceID)
        tabs[index].forward = []
        return replaceTab(at: index, with: item)
    }

    /// Holds a session under the source's own id, the id its tab will use, until the file is read.
    private func load(_ item: BindStorageItem, sourceID: UUID, counter: ReferenceWritableKeyPath<LayoutState, Int>) async {
        self[keyPath: counter] += 1
        let session = sessions.retain(sourceID: sourceID, tabID: sourceID, kind: item.kind, fileURL: item.fileURL)
        await session.opened()
        self[keyPath: counter] -= 1
    }

    private func releaseLoad(_ sourceID: UUID) {
        if !tabs.contains(where: { $0.id == sourceID }) { sessions.release(tabID: sourceID) }
    }

    public var canGoBack: Bool { activeTab?.back.isEmpty == false }
    public var canGoForward: Bool { activeTab?.forward.isEmpty == false }

    public typealias SourceResolver = @Sendable (UUID) async -> BindStorageItem?

    public func goBack(inPeek: Bool = false, resolve: SourceResolver = { await BindStorageProvider.shared.item(forSourceID: $0) }) async {
        if inPeek { await stepPeekHistory(from: \.back, to: \.forward, resolve: resolve) }
        else { await stepHistory(from: \.back, to: \.forward, resolve: resolve) }
    }

    public func goForward(inPeek: Bool = false, resolve: SourceResolver = { await BindStorageProvider.shared.item(forSourceID: $0) }) async {
        if inPeek { await stepPeekHistory(from: \.forward, to: \.back, resolve: resolve) }
        else { await stepHistory(from: \.forward, to: \.back, resolve: resolve) }
    }

    /// Takes the newest entry that still resolves. Entries for sources that are gone are dropped.
    private func stepHistory(from: WritableKeyPath<TabModel, [UUID]>, to: WritableKeyPath<TabModel, [UUID]>, resolve: SourceResolver) async {
        let tabID = selectedTabID
        func index() -> Int? { tabs.firstIndex { $0.id == tabID } }
        while let start = index(), let target = tabs[start][keyPath: from].popLast() {
            guard let item = await resolve(target) else { continue }
            if isOpen(item) { openTab(for: item); return }
            await load(item, sourceID: target, counter: \.pendingPageLoads)
            defer { releaseLoad(target) }
            guard let index = index(), let current = tabs[index].sourceID, !isOpen(item) else { return }
            tabs[index][keyPath: to].append(current)
            replaceTab(at: index, with: item)
            return
        }
    }

    private func isOpen(_ item: BindStorageItem) -> Bool {
        let id = Self.sourceID(of: item)
        let path = item.fileURL?.standardizedFileURL.path
        return tabs.contains { $0.id == id || (path != nil && $0.fileURL?.standardizedFileURL.path == path) }
    }

    /// Swaps a tab's document in place: same strip position, panels and history. Going back is a normal open.
    @discardableResult
    private func replaceTab(at index: Int, with item: BindStorageItem) -> TabModel {
        let old = tabs[index]
        let sourceID = Self.sourceID(of: item) ?? UUID()
        surfaces.close(tabID: old.id)
        sessions.release(tabID: old.id)
        var tab = TabModel(
            id: sourceID,
            title: item.name,
            icon: item.kind.sidebarIcon,
            showSidebar: old.showSidebar,
            rightPanelMode: old.rightPanelMode,
            documentKind: item.kind,
            fileURL: item.fileURL,
            sourceID: sourceID
        )
        tab.back = old.back
        tab.forward = old.forward
        tab.sidebarMode = old.sidebarMode
        sessions.retain(sourceID: sourceID, tabID: tab.id, kind: item.kind, fileURL: item.fileURL)
        tabs[index] = tab
        if selectedTabID == old.id { selectedTabID = tab.id }
        return tab
    }

    // MARK: Peek

    /// True while the keyboard is in the Peek surface, so Back, Forward and Close act on it.
    public var peekHasFocus: Bool { surfaces.peekContains(NSApp?.keyWindow?.firstResponder) }

    /// Shows `item` in the panel, unless the active tab already shows it. What it replaces stays on Back, so a
    /// ⌘-click can't hide a note with no way back. Returns the slot when it holds `item`, so a reveal can go to that surface.
    @discardableResult
    public func openPeek(_ item: BindStorageItem) async -> TabModel? {
        guard let sourceID = Self.sourceID(of: item) else { openTab(for: item); return nil }
        guard sourceID != activeTab?.sourceID else { return nil }
        // Counted before the panel shows, so showing it doesn't start a draft under the link.
        pendingPeekLoads += 1
        defer {
            pendingPeekLoads -= 1
            startDraftIfPeekIsEmpty()
        }
        rightPanelMode = .peek
        guard peekTab?.sourceID != sourceID else { return peekTab }
        await load(item, sourceID: sourceID, counter: \.pendingPeekLoads)
        defer { releaseLoad(sourceID) }
        guard sourceID != activeTab?.sourceID else { return nil }
        surfaces.forgetTextPosition(sourceID: sourceID)
        setPeek(item, back: peekBackStack)
        return peekTab
    }

    public func closePeek() {
        setPeek(nil)
        if rightPanelMode == .peek { rightPanelMode = nil }
    }

    /// Moves the file to a tab of its own. Selecting that tab closes Peek.
    public func openPeekInTab() {
        guard let tab = peekTab, let sourceID = tab.sourceID else { return }
        guard tab.fileURL == nil else {
            openTab(id: sourceID, title: tab.title, kind: tab.documentKind, fileURL: tab.fileURL)
            return
        }
        // A draft with writing becomes its file first. An untouched one has nothing to move.
        Task {
            await sessions.session(for: sourceID)?.flush()
            if peekTab?.sourceID == sourceID, peekTab?.fileURL != nil { openPeekInTab() }
        }
    }

    func clearPeekSlot(keepingFocus: Bool) {
        if keepingFocus, peekHasFocus { surfaces.focusNextPeekSurface() }
        let leaving = sessions.session(for: peekTab?.sourceID)
        surfaces.close(tabID: SurfaceStore.peekTabID)
        sessions.release(tabID: SurfaceStore.peekTabID)
        peekTab = nil
        if let leaving { noteLeftPeek(leaving) }
    }

    private func setPeek(_ item: BindStorageItem?, back: [UUID] = [], forward: [UUID] = []) {
        clearPeekSlot(keepingFocus: item != nil)
        guard let item, let sourceID = Self.sourceID(of: item) else { return }
        var tab = TabModel(
            id: SurfaceStore.peekTabID,
            title: item.name,
            icon: item.kind.sidebarIcon,
            documentKind: item.kind,
            fileURL: item.fileURL,
            sourceID: sourceID
        )
        tab.back = back
        tab.forward = forward
        sessions.retain(sourceID: sourceID, tabID: tab.id, kind: item.kind, fileURL: item.fileURL)
        peekTab = tab
    }

    /// The active tab's own document is skipped, because it can't also be shown in Peek.
    private func stepPeekHistory(from: WritableKeyPath<TabModel, [UUID]>, to: WritableKeyPath<TabModel, [UUID]>, resolve: SourceResolver) async {
        while let target = peekTab?[keyPath: from].popLast() {
            guard let item = await resolve(target), target != activeTab?.sourceID else { continue }
            await load(item, sourceID: target, counter: \.pendingPeekLoads)
            defer { releaseLoad(target) }
            guard var tab = peekTab, target != activeTab?.sourceID else { continue }
            // An untouched draft leaves no trace, so Forward has nothing to return to.
            if let current = tab.sourceID, sessions.session(for: current)?.isBlankDraft != true {
                tab[keyPath: to].append(current)
            }
            setPeek(item, back: tab.back, forward: tab.forward)
            return
        }
    }

    /// Tabs are keyed by the permanent source id, so a renamed or moved file keeps its tab.
    static func sourceID(of item: BindStorageItem) -> UUID? {
        if let sid = item.sourceID { return sid }
        if case .managed(let docID, _) = item.locationType { return docID }
        return nil
    }

    /// Opens an editor tab for a document or switches to it if already open.
    @discardableResult
    public func openTab(
        id: UUID? = nil,
        title: String,
        kind: DocumentKind = .untitled,
        fileURL: URL? = nil,
        sourceID: UUID? = nil,
        initialText: String? = nil,
        totalPages: Int = 1,
        panelsClosed: Bool = false,
        inBackground: Bool = false
    ) -> TabModel {
        let existing = tabs.first { tab in
            if let id, tab.id == id { return true }
            guard let fileURL, let tabURL = tab.fileURL else { return false }
            return tabURL.standardizedFileURL.path == fileURL.standardizedFileURL.path
        }
        if let existing {
            if !inBackground {
                selectTab(id: existing.id)
                activeSurface = .editor
            }
            return existing
        }
        return openDocumentTab(
            id: id,
            title: title,
            kind: kind,
            fileURL: fileURL,
            sourceID: sourceID ?? id,
            initialText: initialText,
            totalPages: totalPages,
            panelsClosed: panelsClosed,
            inBackground: inBackground
        )
    }

    /// Updates the title of open tabs matching the given ID or file URL.
    public func updateTabTitle(id: UUID? = nil, fileURL: URL? = nil, newTitle: String) {
        for idx in tabs.indices {
            var matches = false
            if let id, tabs[idx].id == id {
                matches = true
            } else if let fileURL, let tabURL = tabs[idx].fileURL, tabURL.standardizedFileURL.path == fileURL.standardizedFileURL.path {
                matches = true
            }
            if matches {
                tabs[idx].title = newTitle
            }
        }
    }

    /// Brings open file tabs in step with their source: tabs are keyed by source id, so a rename or move
    /// only changes the title and file URL. Missing files keep their tab (and any unsaved text).
    public func refreshTabs(using provider: BindStorageProvider = .shared) async {
        for tab in tabs where tab.fileURL != nil {
            guard let item = await provider.item(forSourceID: tab.id),
                  let idx = tabs.firstIndex(where: { $0.id == tab.id }) else { continue }
            if tabs[idx].title != item.name { tabs[idx].title = item.name }
            if let url = item.fileURL, tabs[idx].fileURL != url { tabs[idx].fileURL = url }
        }
        if let id = peekTab?.sourceID, let item = await provider.item(forSourceID: id), peekTab?.sourceID == id {
            peekTab?.title = item.name
            if let url = item.fileURL { peekTab?.fileURL = url }
        }
        refreshDraftStarter()
    }

    /// Refreshes tabs whenever the library reports a moved or renamed file.
    public func followLibraryEvents(using provider: BindStorageProvider = .shared) async {
        for await event in LibraryEventHub.shared.subscribe() {
            if case .moved = event { await refreshTabs(using: provider) }
        }
    }

    /// Convenience helper to open an editor tab for a `BindStorageItem`.
    @discardableResult
    public func openTab(for item: BindStorageItem, panelsClosed: Bool = false, inBackground: Bool = false) -> TabModel {
        return openTab(
            id: Self.sourceID(of: item),
            title: item.name,
            kind: item.kind,
            fileURL: item.fileURL,
            panelsClosed: panelsClosed,
            inBackground: inBackground
        )
    }

    /// From the Library page's look: the document gets the width, and a new tab waits without leaving the page.
    func openFromLibraryPage(sourceID: UUID, target: LinkTarget) async {
        guard let item = await notes.item(forSourceID: sourceID) else { return }
        switch target {
        case .here: openTab(for: item, panelsClosed: true)
        case .newTab: openTab(for: item, panelsClosed: true, inBackground: true)
        case .peek: _ = await openPeek(item)
        }
    }

    /// Convenience helper to open an editor tab for a `BindDocumentRecord`.
    @discardableResult
    public func openTab(for record: BindDocumentRecord, fileURL: URL? = nil) -> TabModel {
        return openTab(
            id: record.id,
            title: record.name,
            kind: record.documentKind,
            fileURL: fileURL
        )
    }

    /// Opens or selects the in-app Settings tab, optionally focusing a specific category.
    @discardableResult
    public func openSettingsTab(category: SettingsCategory? = nil) -> TabModel {
        if let category {
            selectedSettingsCategory = category
        }
        if let existing = tabs.first(where: { $0.documentKind == .settings }) {
            selectTab(id: existing.id)
            return existing
        }
        let tab = TabModel(
            title: "Settings",
            icon: "gearshape",
            isPinned: false,
            showSidebar: true,
            rightPanelMode: rightPanelMode,
            documentKind: .settings
        )
        withAnimation(BindStyle.Motion.fast) {
            tabs.append(tab)
            selectedTabID = tab.id
        }
        return tab
    }

    /// Records an `ArtifactPresentation` and optionally opens it in a dedicated workspace tab.
    @discardableResult
    public func presentArtifact(_ artifact: ArtifactPresentation, openInTab: Bool = true) -> TabModel? {
        presentedArtifacts.append(artifact)
        guard openInTab else { return nil }

        let icon: String
        switch artifact.kind {
        case .quiz: icon = "checklist"
        case .flashcards: icon = "rectangle.on.rectangle.angled"
        case .visualization: icon = "chart.xyaxis.line"
        case .diagram: icon = "point.3.connected.trianglepath.dotted"
        case .note: icon = "note.text"
        }

        let tab = TabModel(
            title: artifact.title,
            icon: icon,
            isPinned: false,
            showSidebar: showSidebar,
            rightPanelMode: rightPanelMode,
            documentKind: .artifact,
            artifact: artifact
        )
        withAnimation(BindStyle.Motion.fast) {
            tabs.append(tab)
            selectedTabID = tab.id
        }
        return tab
    }

    public func closeTab(id: UUID) {
        withAnimation(BindStyle.Motion.fast) {
            guard let index = tabs.firstIndex(where: { $0.id == id }), !tabs[index].isPinned else { return }
            noteLeftTab(sessions.session(for: tabs[index].sourceID))
            tabs.remove(at: index)
            surfaces.close(tabID: id)
            sessions.release(tabID: id)
            if tabs.isEmpty {
                activeSurface = .projectFolder
                return
            }
            if selectedTabID == id {
                let nextIndex = max(0, min(index, tabs.count - 1))
                if tabs.indices.contains(nextIndex) {
                    selectedTabID = tabs[nextIndex].id
                    if tabs[nextIndex].documentKind == .library {
                        activeSurface = .projectFolder
                    } else {
                        activeSurface = .editor
                    }
                } else {
                    activeSurface = .projectFolder
                }
            }
        }
    }

    public func selectNextTab() {
        guard !tabs.isEmpty else { return }
        let nextIndex = (selectedIndex + 1) % tabs.count
        selectTab(id: tabs[nextIndex].id)
    }

    public func selectPreviousTab() {
        guard !tabs.isEmpty else { return }
        let prevIndex = (selectedIndex - 1 + tabs.count) % tabs.count
        selectTab(id: tabs[prevIndex].id)
    }

    /// ⌘1 to ⌘8 pick the nth document tab as drawn in the strip; Home and Library live in their own control, so they
    /// are not counted. ⌘9 is the last one.
    public func selectDocumentTab(number: Int) {
        let documents = tabs.filter { !$0.isPinned }
        guard !documents.isEmpty else { return }
        let target = number >= 9 ? documents.last : (documents.indices.contains(number - 1) ? documents[number - 1] : nil)
        if let target { selectTab(id: target.id) }
    }

    /// The scopes a key can act in right now, from where the keyboard is.
    var activeKeyScopes: Set<BindAction.Scope> {
        let responder = NSApp?.keyWindow?.firstResponder
        var scopes: Set<BindAction.Scope> = [.global]
        if let text = responder as? NSTextView, text.isEditable { scopes.insert(.textEditing) }
        if ChatNSTextView.isChat(responder) { return scopes.union([.chat]) }
        if PDFReaderRootView.contains(responder) { return scopes.union([.pdf, .document]) }
        return surfaces.documentSurface(containing: responder) != nil ? scopes.union([.document]) : scopes
    }

    /// Connects the pill to the surfaces and starts watching events. Called once the window shows the main column.
    func connectMarkPill() {
        guard surfaces.markPill !== markPill else { return }
        let surfaces = surfaces
        surfaces.markPill = markPill
        markPill.book = { [weak surfaces] in surfaces?.markBook(sourceID: $0) }
        markPill.collapseSelection = { [weak surfaces] in surfaces?.surface(showing: $0)?.collapseSelection() }
        markPill.returnFocus = { [weak surfaces] in surfaces?.surface(showing: $0)?.focus() }
        _ = markPillEvents
    }

    /// The document surface with the keyboard, for ⌘' and ⇧⌘'.
    var focusedDocumentSurface: DocumentSurface? {
        surfaces.documentSurface(containing: NSApp?.keyWindow?.firstResponder)
    }

    /// The PDF a reader command acts on: Peek's when the keyboard is there, otherwise the active tab's.
    var focusedPDF: PDFSurface? {
        (peekHasFocus ? peekTab : activeTab).flatMap { surfaces.pdfSurface(tabID: $0.id) }
    }

    /// False when a key has nothing to do, so the event goes on to whatever would have had it.
    func isAvailable(_ action: BindAction) -> Bool {
        switch action {
        case .cancelStream:
            // Escape also cancels an input method's composition, which comes first.
            let composing = (NSApp?.keyWindow?.firstResponder as? NSTextView)?.hasMarkedText() == true
            return ChatViewModel.shared.isStreaming && !composing
        case .undoLinkRepair:
            return LinkRepair.shared.canUndo
        case .showInfo:
            return activeTab?.hasInfo == true
        case .zoomIn, .zoomOut, .zoomToFit, .goToPage, .findInDocument:
            return focusedPDF != nil
        case .nextMark, .previousMark:
            return (focusedDocumentSurface?.marksMode ?? .none) != .none
        case .findNext, .findPrevious:
            return focusedPDF?.isFinding == true
        default: return true
        }
    }

    /// Back to what was active before, in whichever region has the keyboard.
    func cycleLastActive() {
        if peekHasFocus {
            Task { await goBack(inPeek: true) }
        } else if rightPanelHasFocus {
            ChatViewModel.shared.switchToPreviousSession()
        } else if let previous = previousTabID, previous != selectedTabID, tabs.contains(where: { $0.id == previous }) {
            selectTab(id: previous)
        }
    }

    public func perform(_ action: BindAction) {
        switch action {
        case .toggleSidebar:
            toggleSidebar()
        case .toggleRightPanel:
            toggleRightPanel(mode: rightPanelMode ?? displayedRightPanelMode)
        case .focusSidebar:
            moveFocus(to: .sidebar)
        case .focusRightPanel:
            moveFocus(to: .rightPanel)
        case .showChat:
            setRightPanelMode(.chat)
        case .showHome:
            selectPinnedTab(.home)
        case .showLibrary:
            selectPinnedTab(.library)
        case .showGallery:
            selectedStorageLocation = .gallery
        case .showInfo:
            guard activeTab?.hasInfo == true else { return }
            setSidebarMode(.info)
            if !showSidebar { withAnimation(BindStyle.Motion.slow) { showSidebar = true } }
        case .showPeek:
            setRightPanelMode(.peek)
        case .openPeekInTab:
            openPeekInTab()
        case .newNote:
            newNote()
        case .newQuickNote:
            newQuickNote()
        case .addToAbout:
            addToAbout()
        case .saveDocument:
            let tab = peekHasFocus ? peekTab : activeTab
            Task { await saveNote(sourceID: tab?.sourceID) }
        case .nextMark, .previousMark:
            guard let surface = focusedDocumentSurface, let hit = surface.revealMark(forward: action == .nextMark) else { return }
            markPill.openMark(hit.id, rectInWindow: hit.rectInWindow, sourceID: surface.sourceID, byMouse: false)
        case .zoomIn: focusedPDF?.zoomIn()
        case .zoomOut: focusedPDF?.zoomOut()
        case .zoomToFit: focusedPDF?.zoomToFit()
        case .goToPage: focusedPDF?.showGoToPage()
        case .toggleDarkPages:
            UserDefaults.standard.set(!PDFDarkPages.isEnabled(), forKey: PDFDarkPages.key)
        case .findInDocument: focusedPDF?.showFind()
        case .findNext: focusedPDF?.findStep(forward: true)
        case .findPrevious: focusedPDF?.findStep(forward: false)
        case .toggleMarkdownWidth:
            if let pdf = focusedPDF { pdf.togglePageFit(); return }
            guard activeTab?.documentKind == .markdown else { return }
            let defaults = UserDefaults.standard
            defaults.set(!defaults.bool(forKey: MarkdownEditorHost.fullWidthKey), forKey: MarkdownEditorHost.fullWidthKey)
        case .newFolder:
            palette.ask(.newFolder)
        case .importSkill:
            importSkill()
        case .toggleAgentPet:
            AgentPetController.shared.toggle()
        case .replyToAgentPet:
            AgentPetController.shared.focusReply()
        case .newGoal:
            palette.ask(.newGoal)
        case .openPalette:
            palette.toggle(actions: false)
        case .openPaletteActions:
            palette.toggle(actions: true)
        case .newTab:
            newNote()
        case .toggleDocumentLock:
            toggleDocumentLock()
        case .closeTab:
            if peekHasFocus { closePeek() } else { closeTab(id: selectedTabID) }
        case .nextTab:
            selectNextTab()
        case .previousTab:
            selectPreviousTab()
        case .selectTab1: selectDocumentTab(number: 1)
        case .selectTab2: selectDocumentTab(number: 2)
        case .selectTab3: selectDocumentTab(number: 3)
        case .selectTab4: selectDocumentTab(number: 4)
        case .selectTab5: selectDocumentTab(number: 5)
        case .selectTab6: selectDocumentTab(number: 6)
        case .selectTab7: selectDocumentTab(number: 7)
        case .selectTab8: selectDocumentTab(number: 8)
        case .selectTab9: selectDocumentTab(number: 9)
        case .cycleLastActive:
            cycleLastActive()
        case .navigateBack:
            let inPeek = peekHasFocus
            if !inPeek, browser.isInPage, browser.goBack() { break }
            if focusedPDF?.goBack() == true { break }                   // places inside the book come first
            Task { await goBack(inPeek: inPeek) }
        case .navigateForward:
            let inPeek = peekHasFocus
            if !inPeek, browser.isInPage, browser.goForward() { break }
            if focusedPDF?.goForward() == true { break }
            Task { await goForward(inPeek: inPeek) }
        case .openSettings:
            openSettingsTab()
        case .newChatSession:
            if rightPanelMode != .chat {
                toggleRightPanel(mode: .chat)
            }
            ChatViewModel.shared.newSession()
            ChatViewModel.shared.composerWantsFocus = true
        case .cancelStream:
            ChatViewModel.shared.cancelStream()
        case .toggleChatHistory:
            if rightPanelMode != .chat { setRightPanelMode(.chat) }
            let chat = ChatViewModel.shared
            chat.showHistory.toggle()
            if chat.showHistory { Task { await chat.loadSessionList() } }
        case .importFiles:
            Task { revealItemID = await LibraryImporter.presentImportPanel().first?.id }
        case .rebuildIndex:
            Task { await IndexingService.shared.rebuild() }
        case .undoLinkRepair:
            Task { await LinkRepair.shared.undoLast() }
        }
    }

    // Global shared widths persisted to UserDefaults
    public var sidebarWidth: CGFloat {
        didSet {
            UserDefaults.standard.set(Double(sidebarWidth), forKey: Self.sidebarWidthKey)
        }
    }

    public var rightWidth: CGFloat {
        didSet {
            UserDefaults.standard.set(Double(rightWidth), forKey: Self.rightWidthKey)
        }
    }
}
