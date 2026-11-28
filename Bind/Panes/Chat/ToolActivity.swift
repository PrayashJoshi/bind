import Foundation

/// What a tool step says in the chat: "Reading pages 113-119", then "Read pages 113-119".
/// Plain words, so what the agent is doing can be followed without opening anything.
nonisolated enum ToolActivity {
    /// A `jump_to_page` that left the reader's view alone: the page it wanted, for the step's "Go to p. N" button.
    static func pageOffer(_ record: ToolUseRecord) -> (page: Int, tab: String?)? {
        guard record.name == "navigate_workspace", record.input["action"] == "jump_to_page",
              record.result?.contains(NavigateWorkspaceTool.offerMarker) == true,
              let page = record.input.int(forKey: "page") ?? record.input["page"].flatMap({ Int($0) }) else { return nil }
        return (page, record.input["tab_id"] ?? record.input["title"])
    }

    /// "page 465", "pages 113-119": one page is singular.
    static func pagesPhrase(_ pages: String) -> String {
        let one = !pages.contains(where: { $0 == "-" || $0 == "," || $0 == "–" || $0 == " " })
        return (one ? "page " : "pages ") + pages
    }

    static func title(_ record: ToolUseRecord) -> String {
        if let live = record.liveStatus { return live }
        if record.status == .pending { return "Waiting for you to confirm" }
        let running = record.status == .executing || record.status == .streaming
        let input = record.input
        func verb(_ now: String, _ done: String) -> String { running ? now : done }
        func quoted(_ key: String) -> String { input[key].map { " \u{201C}\($0)\u{201D}" } ?? "" }

        switch record.name {
        case "read":
            if let path = input["path"] {
                let skill = path.split(separator: "/").dropLast().last.map(String.init) ?? path
                return verb("Loading skill ", "Loaded skill ") + skill
            }
            if let chapter = input["chapter"] { return verb("Reading chapter ", "Read chapter ") + chapter }
            return verb("Reading ", "Read ") + (input["pages"].map(Self.pagesPhrase) ?? "the page in view")
        case "outline":
            return verb("Reading the outline", "Read the outline")
        case "search_document":
            return verb("Searching", "Searched") + " the document for" + quoted("query")
        case "search_library":
            return verb("Searching", "Searched") + " the library for" + quoted("query")
        case "web_search":
            return verb("Searching the web", "Searched the web")
        case "navigate_workspace":
            switch input["action"] {
            case "open_tab": return verb("Opening", "Opened") + quoted("name")
            case "jump_to_page": return verb("Going to page ", "Went to page ") + (input["page"] ?? "")
            case "select_tab": return verb("Switching tabs", "Switched tabs")
            case "toggle_sidebar": return verb("Toggling the sidebar", "Toggled the sidebar")
            default: return verb("Moving around the workspace", "Moved around the workspace")
            }
        case "present_artifact":
            return verb("Opening ", "Opened ") + (input["kind"] ?? "artifact") + quoted("title")
        case "update_memory":
            switch input["action"] {
            case "replace": return verb("Updating memory", "Updated memory")
            case "remove": return verb("Removing from memory", "Removed from memory")
            default: return verb("Saving to memory", "Saved to memory")
            }
        case "set_chat_goal", "update_goal_notes", "propose_goal_change":
            return verb("Updating goals", "Updated goals")
        default:
            return record.name
        }
    }

    /// Lines under the title: the queries of a web search.
    static func details(_ record: ToolUseRecord) -> [String] {
        guard record.name == "web_search" else { return [] }
        if let listed = record.input.values["queries"]?.arrayValue?.compactMap(\.stringValue), !listed.isEmpty { return listed }
        return [record.input["queries"] ?? record.input["query"]].compactMap { $0 }
    }
}
