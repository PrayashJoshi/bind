import Foundation

// MARK: - Artifact Presentation

/// Interactive study, research, or note artifact created by the agent via `present_artifact`.
nonisolated public struct ArtifactPresentation: Identifiable, Codable, Hashable, Sendable {
    public enum Kind: String, Codable, Sendable, Hashable, CaseIterable {
        case quiz = "quiz"
        case flashcards = "flashcards"
        case visualization = "visualization"
        case diagram = "diagram"
        case note = "note"
    }

    public var id: UUID
    public var kind: Kind
    public var title: String
    public var content: String?
    public var payload: [String: JSONValue]?
    public var createdAt: Date

    public init(
        id: UUID = UUID(),
        kind: Kind,
        title: String,
        content: String? = nil,
        payload: [String: JSONValue]? = nil,
        createdAt: Date = Date()
    ) {
        self.id = id
        self.kind = kind
        self.title = title
        self.content = content
        self.payload = payload
        self.createdAt = createdAt
    }
}

// MARK: - Navigate Workspace Tool

/// Mutates the Bind workspace layout, tabs, or active document page in response to `navigate_workspace`.
nonisolated public struct NavigateWorkspaceTool: AgentTool, Sendable {
    public let name = "navigate_workspace"
    public let description = """
        Navigate or mutate the Bind workspace. Supported actions: \
        "select_tab" (switch to an open tab by index, ID, or title), \
        "open_tab" (open a document from the user's Bind library by name; it can't open anything outside the library, \
        so if nothing matches, tell the user rather than guessing a path), \
        "close_tab" (close an unpinned tab by index, ID, or title), \
        "jump_to_page" (move the active or specified PDF tab to a 1-based page number; use it only when the user \
        asked to go somewhere, and if they have moved since asking they get a button instead of being moved), \
        "toggle_sidebar" / "set_sidebar" (show or hide the left sidebar).
        """

    private let layoutState: LayoutState?
    private let names: SourceNameIndex

    public var inputSchema: [String: Any] {
        [
            "type": "object",
            "properties": [
                "action": [
                    "type": "string",
                    "enum": [
                        "select_tab",
                        "open_tab",
                        "close_tab",
                        "jump_to_page",
                        "toggle_sidebar",
                        "set_sidebar"
                    ],
                    "description": "The workspace navigation action to perform."
                ],
                "tab_id": [
                    "type": "string",
                    "description": "Target tab index (\"0\", \"1\"), UUID string, or title substring."
                ],
                "title": [
                    "type": "string",
                    "description": "Tab title when action is \"select_tab\"."
                ],
                "name": [
                    "type": "string",
                    "description": "The library document to open when action is \"open_tab\". Part of its name is enough."
                ],
                "source_id": [
                    "type": "string",
                    "description": "A document's id, when \"open_tab\" has listed several matches."
                ],
                "page": [
                    "type": "integer",
                    "description": "1-based page number when action is \"jump_to_page\"."
                ],
                "visible": [
                    "type": "boolean",
                    "description": "Explicit visibility state for \"set_sidebar\"."
                ]
            ],
            "required": ["action"]
        ]
    }

    public init(layoutState: LayoutState?) {
        self.init(layoutState: layoutState, names: .shared)
    }

    init(layoutState: LayoutState?, names: SourceNameIndex) {
        self.layoutState = layoutState
        self.names = names
    }

    public nonisolated func category(for input: ToolInput) -> ToolCategory {
        .workspaceUI
    }

    public func execute(input: ToolInput, context: ToolExecutionContext) async throws -> ToolOutput {
        guard let action = input["action"]?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !action.isEmpty else {
            return .error("Missing required parameter: action")
        }

        guard let layout = layoutState else {
            return .error("No active workspace layout is attached.")
        }

        if action == "open_tab" {
            return await openFromLibrary(input: input, layout: layout)
        }
        if action == "jump_to_page" {
            return await jumpToPage(input: input, layout: layout)
        }

        return await MainActor.run {
            switch action {
            case "select_tab":
                let query = input["tab_id"] ?? input["title"] ?? ""
                guard !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    return .error("select_tab requires 'tab_id' or 'title'.")
                }
                if let selected = layout.selectTab(byQuery: query) {
                    return .success("Switched to tab \"\(selected.title)\" (id: \(selected.id.uuidString)).")
                } else {
                    return .error("No open tab matched \"\(query)\".")
                }

            case "close_tab":
                let query = input["tab_id"] ?? input["title"]
                if let query, !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    guard let target = layout.findTab(byQuery: query) else {
                        return .error("No open tab matched \"\(query)\".")
                    }
                    if target.isPinned {
                        return .error("Cannot close pinned tab \"\(target.title)\".")
                    }
                    layout.closeTab(id: target.id)
                    return .success("Closed tab \"\(target.title)\".")
                } else {
                    guard let active = layout.activeTab else {
                        return .error("No active tab to close.")
                    }
                    if active.isPinned {
                        return .error("Cannot close pinned tab \"\(active.title)\".")
                    }
                    layout.closeTab(id: active.id)
                    return .success("Closed tab \"\(active.title)\".")
                }

            case "toggle_sidebar":
                if let explicit = input.bool(forKey: "visible") {
                    layout.showSidebar = explicit
                } else {
                    layout.toggleSidebar()
                }
                return .success("Sidebar is now \(layout.showSidebar ? "open" : "closed").")

            case "set_sidebar":
                let visible = input.bool(forKey: "visible") ?? true
                layout.showSidebar = visible
                return .success("Sidebar is now \(layout.showSidebar ? "open" : "closed").")

            default:
                return .error("Unsupported navigate_workspace action: \"\(action)\".")
            }
        }
    }

    /// Opens only what is really in the library, so a tab always has a document behind it and the
    /// agent can't reach a file through a path it made up.
    private func openFromLibrary(input: ToolInput, layout: LayoutState) async -> ToolOutput {
        let sourceID: UUID
        if let id = input["source_id"].flatMap(UUID.init(uuidString:)) {
            sourceID = id
        } else {
            guard let query = (input["name"] ?? input["title"])?.trimmingCharacters(in: .whitespacesAndNewlines), !query.isEmpty else {
                return .error("open_tab requires 'name': part of a library document's name.")
            }
            let matches = Self.libraryMatches(for: query, in: names)
            guard let first = matches.first else {
                return .error("Nothing in the user's Bind library matches \"\(query)\". Only library documents can be opened. Tell the user it wasn't found.")
            }
            guard matches.count == 1 else {
                let list = matches.map { "- \($0.name) (\($0.path.isEmpty ? "library" : $0.path)), source_id \($0.id.uuidString)" }.joined(separator: "\n")
                return .success("Several documents match \"\(query)\":\n\(list)\nOpen one with source_id, or ask the user which they mean.")
            }
            sourceID = first.id
        }
        guard let item = await layout.notes.item(forSourceID: sourceID) else {
            return .error("That document is no longer in the library.")
        }
        return await MainActor.run {
            let wasOpen = layout.tabs.contains { $0.sourceID == sourceID }
            let opened = layout.openTab(for: item)
            return .success(wasOpen
                ? "\"\(opened.title)\" was already open and is now in view (tab id: \(opened.id.uuidString))."
                : "Opened \"\(opened.title)\" (tab id: \(opened.id.uuidString)). Read it only if the user's request needs its content.")
        }
    }

    /// In the result of a `jump_to_page` that did not move the view. The chat step reads it to show its button.
    static let offerMarker = "offered a button to"

    /// Moves the PDF itself, and says so only when the page exists.
    private func jumpToPage(input: ToolInput, layout: LayoutState) async -> ToolOutput {
        let requested = input.int(forKey: "page") ?? (input["page"].flatMap { Int($0) })
        guard let requested, requested >= 1 else {
            return .error("jump_to_page requires a 1-based integer 'page' >= 1.")
        }
        let query = input["tab_id"] ?? input["title"]
        let target: TabModel? = await MainActor.run {
            if let query, !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return layout.findTab(byQuery: query) }
            return layout.activeTab
        }
        guard let target else { return .error("Could not jump to page \(requested): target tab not found.") }
        guard let url = target.fileURL, target.documentKind == .pdf || DocumentKind.infer(from: url) == .pdf else {
            return .error("\"\(target.title)\" is not a PDF, so it has no pages to jump to.")
        }
        let pageCount = await ReadableText.shared.pageCount(sourceID: target.sourceID, url: url)
        guard requested <= pageCount else {
            return .error("\"\(target.title)\" has \(pageCount) pages, so there is no page \(requested).")
        }
        return await MainActor.run {
            switch layout.agentJump(toPage: requested, tabID: target.id, pageCount: pageCount, sentAt: ChatViewModel.shared.lastSendAt) {
            case .moved(let page, let total):
                return .success("Jumped \"\(target.title)\" to page \(page) of \(total).")
            case .offered(let readerPage):
                // The reader moved after asking: their view stays where it is and the chat shows a button instead.
                return .success("The reader is looking at page \(readerPage); \(Self.offerMarker) page \(requested). The view was not moved.")
            case .missing:
                return .error("Could not jump to page \(requested): target tab not found.")
            }
        }
    }

    /// One document when the query names it exactly, otherwise everything whose name contains it.
    static func libraryMatches(for query: String, in names: SourceNameIndex) -> [NamedSource] {
        let stem = (query as NSString).deletingPathExtension
        var found = names.complete(query, limit: 8)
        if found.isEmpty, stem != query { found = names.complete(stem, limit: 8) }
        let key = LinkKey.make(query)
        let stemKey = LinkKey.make(stem)
        let inName = found.filter { LinkKey.make($0.name).contains(stemKey) }
        let exact = inName.filter { source in
            let name = LinkKey.make(source.name)
            return name == key || name == stemKey
        }
        return exact.count == 1 ? exact : inName
    }
}

// MARK: - Present Artifact Tool

/// Presents an interactive study or research artifact (quiz, flashcards, visualization, diagram, or note)
/// in the Bind workspace.
nonisolated public struct PresentArtifactTool: AgentTool, Sendable {
    public let name = "present_artifact"
    public let description = """
        Present an interactive study or research artifact in its own workspace tab. \
        Supported kinds: "quiz", "flashcards", "visualization", "diagram", "note".
        """

    private let layoutState: LayoutState?

    public var inputSchema: [String: Any] {
        [
            "type": "object",
            "properties": [
                "kind": [
                    "type": "string",
                    "enum": ["quiz", "flashcards", "visualization", "diagram", "note"],
                    "description": "The type of artifact to present."
                ],
                "title": [
                    "type": "string",
                    "description": "Human-readable title for the artifact."
                ],
                "content": [
                    "type": "string",
                    "description": "Markdown, SVG, HTML, or textual body of the artifact."
                ],
                "payload": [
                    "type": "object",
                    "description": "Structured JSON payload (e.g. questions for a quiz or cards for flashcards)."
                ]
            ],
            "required": ["kind", "title"]
        ]
    }

    public init(layoutState: LayoutState?) {
        self.layoutState = layoutState
    }

    public nonisolated func category(for input: ToolInput) -> ToolCategory {
        .workspaceUI
    }

    public func execute(input: ToolInput, context: ToolExecutionContext) async throws -> ToolOutput {
        guard let kindRaw = input["kind"]?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              let kind = ArtifactPresentation.Kind(rawValue: kindRaw) else {
            return .error("Invalid or missing 'kind'. Expected one of: quiz, flashcards, visualization, diagram, note.")
        }

        guard let title = input["title"]?.trimmingCharacters(in: .whitespacesAndNewlines),
              !title.isEmpty else {
            return .error("Missing required parameter: title")
        }

        // Always a tab: the chat has no inline artifact view, so "inline" showed nothing.
        let openInTab = true
        let content = input["content"]
        let payload = input.object(forKey: "payload")

        let artifact = ArtifactPresentation(
            kind: kind,
            title: title,
            content: content,
            payload: payload
        )

        guard let layout = layoutState else {
            return .success("Presented \(kind.rawValue) artifact \"\(title)\" (id: \(artifact.id.uuidString)).")
        }

        return await MainActor.run {
            layout.presentArtifact(artifact, openInTab: openInTab)
            if openInTab {
                return .success("Presented \(kind.rawValue) artifact \"\(title)\" in a new workspace tab (id: \(artifact.id.uuidString)).")
            } else {
                return .success("Presented inline \(kind.rawValue) artifact \"\(title)\" (id: \(artifact.id.uuidString)).")
            }
        }
    }
}
