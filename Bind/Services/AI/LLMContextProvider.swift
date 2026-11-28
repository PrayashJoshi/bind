import Foundation
import PDFKit

// MARK: - Workspace Context Snapshot

/// Value-type snapshot of the active Bind workspace state and open documents.
/// Captured on `@MainActor` before sending a chat turn and safely passed across concurrency boundaries.
nonisolated public struct WorkspaceContextSnapshot: Sendable, Equatable {

    /// Visibility and mode state of the workspace shell panes.
    public struct LayoutSnapshot: Sendable, Equatable {
        public var sidebarOpen: Bool
        public var rightPanelMode: String?

        public init(
            sidebarOpen: Bool = true,
            rightPanelMode: String? = "chat"
        ) {
            self.sidebarOpen = sidebarOpen
            self.rightPanelMode = rightPanelMode
        }
    }

    /// Summary of an open tab in the workspace tab bar.
    public struct TabSnapshot: Sendable, Equatable, Identifiable {
        public var id: String
        public var index: Int
        public var title: String
        public var kind: DocumentKind
        public var filePath: String?
        /// The library document behind the tab, if there is one.
        public var sourceID: UUID?
        /// 1-based current page number when `kind == .pdf`.
        public var currentPage: Int?
        /// Total page count when `kind == .pdf`.
        public var totalPages: Int?
        public var isPinned: Bool
        public var isActive: Bool
        /// Optional in-memory text or page map for tool access.
        public var textContent: String?
        public var pageTexts: [Int: String]?

        public init(
            id: String,
            index: Int,
            title: String,
            kind: DocumentKind = .untitled,
            filePath: String? = nil,
            sourceID: UUID? = nil,
            currentPage: Int? = nil,
            totalPages: Int? = nil,
            isPinned: Bool = false,
            isActive: Bool = false,
            textContent: String? = nil,
            pageTexts: [Int: String]? = nil
        ) {
            self.id = id
            self.index = index
            self.title = title
            self.kind = kind
            self.filePath = filePath
            self.sourceID = sourceID
            self.currentPage = currentPage
            self.totalPages = totalPages
            self.isPinned = isPinned
            self.isActive = isActive
            self.textContent = textContent
            self.pageTexts = pageTexts
        }
    }

    /// Detailed context for the currently focused document tab.
    public struct ActiveDocumentSnapshot: Sendable, Equatable {
        /// Stable identifier used to attribute citations in `CitationSourceRegistry`.
        public var itemId: String
        public var title: String
        public var filePath: String?
        public var kind: DocumentKind
        /// 1-based current page number.
        public var currentPage: Int
        public var totalPages: Int
        public var selectedText: String?
        public var currentPageText: String
        /// The current page's printed label, where it differs from the position.
        public var pageLabel: String?
        /// The current chapter's path in the book's outline ("II. Data Structures › 2. An Array of Sequences").
        public var chapter: String?

        public init(
            itemId: String,
            title: String,
            filePath: String? = nil,
            kind: DocumentKind,
            currentPage: Int = 1,
            totalPages: Int = 1,
            selectedText: String? = nil,
            currentPageText: String = "",
            pageLabel: String? = nil,
            chapter: String? = nil
        ) {
            self.pageLabel = pageLabel
            self.chapter = chapter
            self.itemId = itemId
            self.title = title
            self.filePath = filePath
            self.kind = kind
            self.currentPage = currentPage
            self.totalPages = totalPages
            self.selectedText = selectedText
            self.currentPageText = currentPageText
        }
    }

    public var layout: LayoutSnapshot
    public var openTabs: [TabSnapshot]
    public var activeDocument: ActiveDocumentSnapshot?

    public init(
        layout: LayoutSnapshot = LayoutSnapshot(),
        openTabs: [TabSnapshot] = [],
        activeDocument: ActiveDocumentSnapshot? = nil
    ) {
        self.layout = layout
        self.openTabs = openTabs
        self.activeDocument = activeDocument
    }
}

// MARK: - LLM Context Provider

/// Builds workspace metacognition snapshots and `<workspace-state>` XML system prompts.
nonisolated public enum LLMContextProvider {

    /// Computes how many characters of document body text to embed in the prompt
    /// based on the active model's token context window (~40% window at ~3 chars/token).
    public static func documentCharBudget(contextWindow: Int = 128_000) -> Int {
        let docTokens = max(2_000, Int(Double(contextWindow) * 0.4))
        return docTokens * 3
    }

    /// The most text one `read` may return: about 15% of the window at four characters a token.
    /// A small local model can't afford the general cap several times over.
    public static func readCharCap(contextWindow: Int = 128_000) -> Int {
        min(ToolOutput.characterCap, max(8_000, contextWindow * 6 / 10))
    }

    /// Captures a `WorkspaceContextSnapshot` from the live `@MainActor` `LayoutState`.
    @MainActor
    public static func buildSnapshot(
        from layout: LayoutState?,
        documentCharBudget: Int = 24_000,
        textProvider: DocumentTextProvider = .shared
    ) async -> WorkspaceContextSnapshot {
        guard let layout else {
            return WorkspaceContextSnapshot()
        }

        let layoutSnap = WorkspaceContextSnapshot.LayoutSnapshot(
            sidebarOpen: layout.showSidebar,
            rightPanelMode: layout.rightPanelMode?.rawValue.lowercased()
        )

        var tabSnapshots: [WorkspaceContextSnapshot.TabSnapshot] = []
        var activeDocSnap: WorkspaceContextSnapshot.ActiveDocumentSnapshot?

        for (index, tab) in layout.tabs.enumerated() {
            let isActive = tab.id == layout.selectedTabID
            let resolvedKind: DocumentKind
            if tab.documentKind != .untitled {
                resolvedKind = tab.documentKind
            } else if tab.isPinned && tab.title.lowercased() == "library" {
                resolvedKind = .library
            } else if let url = tab.fileURL {
                resolvedKind = DocumentKind.infer(from: url)
            } else {
                resolvedKind = .untitled
            }

            let isPaged = resolvedKind == .pdf
            let place = isPaged ? SurfaceStore.shared.pdfPlace(tabID: tab.id) : nil
            let currentPage = place?.page ?? tab.currentPage
            let totalPages = place?.pageCount ?? tab.totalPages
            let tabSnap = WorkspaceContextSnapshot.TabSnapshot(
                id: tab.id.uuidString,
                index: index,
                title: tab.title,
                kind: resolvedKind,
                filePath: tab.fileURL?.path,
                sourceID: tab.sourceID,
                currentPage: isPaged ? currentPage : nil,
                totalPages: isPaged ? totalPages : nil,
                isPinned: tab.isPinned,
                isActive: isActive,
                textContent: textProvider.text(for: tab.sourceID) ?? tab.artifact?.content,
                pageTexts: textProvider.pageTexts(for: tab.sourceID)
            )
            tabSnapshots.append(tabSnap)

            if isActive, resolvedKind != .library, resolvedKind != .settings {
                let (pageText, detectedPageCount) = await extractActiveText(
                    from: tab,
                    page: currentPage,
                    kind: resolvedKind,
                    charBudget: documentCharBudget,
                    textProvider: textProvider
                )
                // Labels and outline come from the index, read once per book; nothing here touches the PDF.
                let book = resolvedKind == .pdf ? await BookInfoCache.shared.info(tab.sourceID) : nil
                let pageIndex = max(0, currentPage - 1)
                activeDocSnap = WorkspaceContextSnapshot.ActiveDocumentSnapshot(
                    itemId: tab.id.uuidString,
                    title: tab.title,
                    filePath: tab.fileURL?.path,
                    kind: resolvedKind,
                    currentPage: max(1, currentPage),
                    totalPages: max(totalPages, detectedPageCount),
                    selectedText: textProvider.selectedText(for: tab.sourceID),
                    currentPageText: pageText,
                    pageLabel: book?.printedLabel(pageIndex),
                    chapter: book.flatMap { BookOutline.chapterPath($0.outline, page: pageIndex) }
                )
            }
        }

        return WorkspaceContextSnapshot(
            layout: layoutSnap,
            openTabs: tabSnapshots,
            activeDocument: activeDocSnap
        )
    }

    /// Extracts visible text for the active tab from in-memory content or file on disk.
    @MainActor
    private static func extractActiveText(
        from tab: TabModel,
        page: Int,
        kind: DocumentKind,
        charBudget: Int,
        textProvider: DocumentTextProvider
    ) async -> (text: String, totalPages: Int) {
        let zeroBasedPage = max(0, page - 1)

        if let pages = textProvider.pageTexts(for: tab.sourceID), let pageText = pages[zeroBasedPage], !pageText.isEmpty {
            let count = max(tab.totalPages, (pages.keys.max() ?? 0) + 1)
            return (String(pageText.prefix(charBudget)), count)
        }

        if let textContent = textProvider.text(for: tab.sourceID) ?? tab.artifact?.content, !textContent.isEmpty {
            return (String(textContent.prefix(charBudget)), max(1, tab.totalPages))
        }

        guard let url = tab.fileURL else {
            return ("", max(1, tab.totalPages))
        }

        switch kind {
        case .pdf:
            // Separate PDFDocument, off the main actor (never the displayed one).
            let count = await ReadableText.shared.pageCount(sourceID: tab.sourceID, url: url)
            guard count > 0 else { return ("", max(1, tab.totalPages)) }
            let raw = await textProvider.pageText(sourceID: tab.sourceID, fileURL: url, pageIndex: min(zeroBasedPage, count - 1)) ?? ""
            return (String(raw.prefix(charBudget)), count)

        case .html:
            guard let data = try? Data(contentsOf: url) else { return ("", 1) }
            let extracted = HTMLTextExtractor.extractText(from: data)
            return (String(extracted.prefix(charBudget)), 1)

        case .markdown, .plainText, .code, .artifact, .excalidraw:
            guard let content = try? String(contentsOf: url, encoding: .utf8) else {
                return ("", 1)
            }
            return (String(content.prefix(charBudget)), 1)

        case .home, .library, .settings, .untitled, .web, .other, .image:
            return ("", 1)
        }
    }

    // MARK: - XML Serialization

    /// Renders the `<workspace-state>` XML block, numbering all active document passages
    /// via `CitationSourceRegistry` so the model can immediately cite `[${BIND-SOURCE}](bind:N)`.
    public static func renderWorkspaceStateXML(
        snapshot: WorkspaceContextSnapshot,
        sources: CitationSourceRegistry,
        documentCharBudget: Int = 24_000
    ) -> String {
        var lines: [String] = []
        lines.append("<workspace-state>")

        // 1. Layout state
        let rightPanelAttr = snapshot.layout.rightPanelMode ?? "none"
        lines.append(
            "  <layout sidebar-open=\"\(snapshot.layout.sidebarOpen)\" right-panel=\"\(xmlEscape(rightPanelAttr))\" />"
        )

        // 2. Open tabs
        if !snapshot.openTabs.isEmpty {
            lines.append("  <open-tabs>")
            for tab in snapshot.openTabs {
                var attrs: [String] = [
                    "id=\"\(tab.index)\"",
                    "tab-id=\"\(xmlEscape(tab.id))\"",
                    "title=\"\(xmlEscape(tab.title))\""
                ]
                if tab.isPinned {
                    attrs.append("pinned=\"true\"")
                }
                if tab.kind != .untitled && tab.kind != .library && tab.kind != .settings {
                    attrs.append("kind=\"\(xmlEscape(tab.kind.rawValue))\"")
                }
                if let page = tab.currentPage, let total = tab.totalPages, tab.kind == .pdf {
                    attrs.append("page=\"\(page)\"")
                    attrs.append("total-pages=\"\(total)\"")
                }
                if tab.isActive {
                    attrs.append("active=\"true\"")
                }
                lines.append("    <tab \(attrs.joined(separator: " ")) />")
            }
            lines.append("  </open-tabs>")
        }

        // 3. Active document
        if let doc = snapshot.activeDocument {
            sources.registerDocumentTitle(doc.title, for: doc.itemId)

            var docAttrs: [String] = [
                "id=\"\(xmlEscape(doc.itemId))\"",
                "title=\"\(xmlEscape(doc.title))\"",
                "kind=\"\(xmlEscape(doc.kind.rawValue))\""
            ]
            if doc.kind == .pdf || doc.totalPages > 1 {
                docAttrs.append("current-page=\"\(doc.currentPage)\"")
                if let label = doc.pageLabel { docAttrs.append("printed-page=\"\(xmlEscape(label))\"") }
                docAttrs.append("total-pages=\"\(doc.totalPages)\"")
            }
            if let chapter = doc.chapter { docAttrs.append("chapter=\"\(xmlEscape(chapter))\"") }
            if let path = doc.filePath, !path.isEmpty {
                docAttrs.append("path=\"\(xmlEscape(path))\"")
            }

            if (doc.selectedText == nil || doc.selectedText?.isEmpty == true) && doc.currentPageText.isEmpty {
                lines.append("  <active-document \(docAttrs.joined(separator: " ")) />")
            } else {
                lines.append("  <active-document \(docAttrs.joined(separator: " "))>")

                if let selected = doc.selectedText, !selected.isEmpty {
                    let pageAttr = (doc.kind == .pdf || doc.totalPages > 1) ? " page=\"\(doc.currentPage)\"" : ""
                    lines.append("    <selected-text\(pageAttr)>\(xmlEscape(selected))</selected-text>")
                }

                if !doc.currentPageText.isEmpty {
                    let truncated = String(doc.currentPageText.prefix(documentCharBudget))
                    let zeroBasedPage: Int? = (doc.kind == .pdf || doc.totalPages > 1) ? max(0, doc.currentPage - 1) : nil
                    let numbered = sources.numbered(
                        truncated,
                        itemId: doc.itemId,
                        title: doc.title,
                        page: zeroBasedPage,
                        pageLabel: doc.pageLabel
                    )
                    // Runs on every send; encoding a long chat's table doesn't belong on the main thread.
                    Task.detached(priority: .utility) { sources.save() }

                    let pageAttr = (doc.kind == .pdf || doc.totalPages > 1) ? " page=\"\(doc.currentPage)\"" : ""
                    let indented = numbered
                        .components(separatedBy: "\n")
                        .map { "      \($0)" }
                        .joined(separator: "\n")
                    lines.append("    <current-page-content\(pageAttr)>\n\(indented)\n    </current-page-content>")
                }

                lines.append("  </active-document>")
            }
        }

        lines.append("</workspace-state>")
        return lines.joined(separator: "\n")
    }

    // MARK: - System Prompt Assembly

    /// Assembles the complete system prompt combining base persona/mixins, live `<workspace-state>`,
    /// and tool instructions.
    public static func buildSystemPrompt(
        basePrompt: String,
        agentContext: AgentPromptContext? = nil,
        snapshot: WorkspaceContextSnapshot,
        sources: CitationSourceRegistry,
        documentCharBudget: Int = 24_000,
        canSearchWeb: Bool = false
    ) -> String {
        var sections: [String] = []

        let trimmedBase = basePrompt.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedBase.isEmpty {
            sections.append(trimmedBase)
        }

        // Near the top and changed only when memory or a goal changes, so ordinary turns keep the prompt cache.
        sections += agentContext?.promptSections ?? []

        // The day, not the minute: it changes once a day, so it doesn't break the prompt cache.
        let today = Date.now.formatted(.dateTime.weekday(.wide).day().month(.wide).year())
        sections.append("<today>\(today), time zone \(TimeZone.current.identifier)</today>")

        let workspaceXML = renderWorkspaceStateXML(
            snapshot: snapshot,
            sources: sources,
            documentCharBudget: documentCharBudget
        )
        sections.append(workspaceXML)

        sections.append("""
            <workspace-tools>
            You have direct access to the user's Bind workspace and open documents via client tools:
            - `read`: Read specific pages (e.g. `pages: "1-5"` or `"3,7"`, 1-based positions), a whole chapter of a PDF (`chapter: "4"` or words from its title), or sections of the active document or any open tab. Every returned passage is numbered (`[N]`) so you can cite it as `[${BIND-SOURCE}](bind:N)`.
            - `search_document`: Search case-insensitively. In the PDF being read it searches the reader's chapter first and widens to the rest of the book when little is found; `scope: "document"` searches the whole book, `scope: "all_tabs"` every open tab. Returns numbered passages with page or line coordinates.
            - `outline`: The PDF's table of contents, with printed page ranges. Use it to find a chapter before reading it.
            \(canSearchWeb ? "- `web_search`: Live web search, several queries at once. Use it for anything current or recent, and cite its numbered sources.\n" : "")- `search_library`: Keyword search across every indexed document in the user's library, open or not, returning numbered passages grouped by document.
            - `navigate_workspace`: Switch tabs (`action: "select_tab"`), open a document from the user's library by name (`action: "open_tab"`, `name`), jump the active PDF to a page (`action: "jump_to_page"`), or toggle the sidebar (`action: "toggle_sidebar"`).
            - `present_artifact`: Present an interactive study or research artifact (`kind: "quiz" | "flashcards" | "visualization" | "diagram" | "note"`) in the workspace.
            - `update_memory`: Add, replace or remove a short preference or fact about the user. Check `<memory>` first and replace anything the new one changes.
            - `set_chat_goal`, `update_goal_notes`, `propose_goal_change`: Work with the user's goals, listed above when there are any.
            </workspace-tools>
            """)

        return sections.joined(separator: "\n\n")
    }

    /// Escapes special XML characters in attribute values and text nodes.
    public static func xmlEscape(_ string: String) -> String {
        string
            .replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
    }
}
