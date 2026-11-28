import AppKit
import Foundation
import SwiftUI
import BindMarkdownUI

/// Observable view model coordinating the AI chat surface, streaming cadence,
/// workspace metacognition, client tools, conversation persistence, and provider configuration.
@Observable
@MainActor
public final class ChatViewModel {
    public static let shared = ChatViewModel()

    // MARK: - State

    public var turns: [Turn] = []
    public var inputText: String = ""
    public var isStreaming: Bool = false
    public var pendingAttachments: [TurnAttachment] = []
    public var inputResetToken: Int = 0
    public var showSettings: Bool = false
    public var showHistory: Bool = false
    /// A focus key asked for the composer. `AIChatView` owns the text view, so it applies this and clears it.
    public var composerWantsFocus = false
    public var errorMessage: String?
    public var copyFeedbackMessage: String?
    private var copyFeedbackTask: Task<Void, Never>?

    // Session
    public private(set) var sessionId: UUID = UUID() {
        didSet {
            // An empty chat has nothing worth returning to.
            if oldValue != sessionId, !turns.isEmpty { previousSessionID = oldValue }
        }
    }
    /// The chat that was open before this one; the target of "switch to last active".
    @ObservationIgnored public private(set) var previousSessionID: UUID?
    public private(set) var sessionTitle: String?
    public var sessionList: [ConversationMeta] = []

    // Workspace & Citation registry
    public weak var layoutState: LayoutState?
    public let citationSources: CitationSourceRegistry

    // Services
    public let engine: BackendChatEngine
    public let catalog: AIProviderCatalog
    public let store: SessionStore

    /// What the composer's lip shows. Replaced at message ends, never during streaming.
    public private(set) var contextSummary = ChatContextSummary()
    /// Messages waiting for the current reply to finish, oldest first.
    public var queuedMessages: [QueuedChatMessage] { followUps.messages }
    private var followUps = ChatFollowUpQueue()

    private var streamTask: Task<Void, Never>?
    private var activeStreamToken: String?
    public var onOpenCitation: ((String, CitationAnchor) -> Void)?

    public init(
        chatsDirectory: URL = BindStoragePaths.chatsDirectory,
        engine: BackendChatEngine? = nil,
        store: SessionStore? = nil,
        catalog: AIProviderCatalog = .shared,
        layoutState: LayoutState? = nil
    ) {
        let actualStore = store ?? SessionStore(baseDirectory: chatsDirectory)
        self.store = actualStore
        self.engine = engine ?? BackendChatEngine(store: actualStore)
        self.catalog = catalog
        self.layoutState = layoutState
        let sid = UUID()
        self.sessionId = sid
        self.citationSources = CitationSourceRegistry(sessionId: sid, directory: chatsDirectory)
    }

    // MARK: - Workspace Context & Tools

    /// Builds the client-side tool set bound to the current workspace snapshot and citation registry.
    public func makeTools(
        for snapshot: WorkspaceContextSnapshot,
        userAskedToRemember: Bool = false,
        readCharCap: Int = ToolOutput.characterCap
    ) -> [any AgentTool] {
        let targets = WorkspaceTargets(snapshot: snapshot, layout: layoutState)
        return [
            ReadDocumentTool(targets: targets, sources: citationSources, characterCap: readCharCap),
            SearchDocumentTool(targets: targets, sources: citationSources),
            OutlineTool(targets: targets),
            SearchLibraryTool(sources: citationSources),
            FindMarksTool(targets: targets),
            OpenMarksTool(),
            NavigateWorkspaceTool(layoutState: layoutState),
            PresentArtifactTool(layoutState: layoutState),
            UpdateMemoryTool(userAsked: userAskedToRemember),
            SetChatGoalTool(),
            UpdateGoalNotesTool(),
            ProposeGoalChangeTool()
        ] + (canSearchWeb ? [WebSearchTool(sources: citationSources)] : [])
    }

    /// Web search runs on the ChatGPT subscription, whichever model is answering.
    public var canSearchWeb: Bool {
        catalog.provider(for: WebSearchTool.providerID)?.auth.configured == true
    }

    // MARK: - Sending a Message

    /// When the user last sent a message. An agent jump only moves a PDF the reader hasn't touched since.
    public private(set) var lastSendAt: Date?

    public func sendMessage(text: String? = nil) {
        let rawContent = (text ?? inputText).trimmingCharacters(in: .whitespacesAndNewlines)
        let attachments = pendingAttachments

        guard !rawContent.isEmpty || !attachments.isEmpty else { return }
        lastSendAt = Date()

        // Clear input state
        inputText = ""
        pendingAttachments = []
        inputResetToken &+= 1
        errorMessage = nil

        guard !isStreaming else {
            queueFollowUp(rawContent, attachments: attachments)
            return
        }
        isStreaming = true

        let currentSessionId = sessionId

        // Set preliminary title if this is the first turn
        if sessionTitle == nil || sessionTitle?.isEmpty == true {
            let titleCandidate: String
            if !rawContent.isEmpty {
                let clean = PiMessage.modelText(from: rawContent)
                let firstLine = clean.components(separatedBy: .newlines).first ?? clean
                titleCandidate = String(firstLine.prefix(48)).trimmingCharacters(in: .whitespacesAndNewlines)
            } else if let firstAtt = attachments.first {
                titleCandidate = "Attachment: \(firstAtt.label)"
            } else {
                titleCandidate = "Chat"
            }
            sessionTitle = titleCandidate.isEmpty ? "Chat" : titleCandidate
        }

        // Active provider & model, and where the send goes if that model fails
        let (primary, fallback) = catalog.chatModels()
        let modelInfo = catalog.modelInfo(providerId: primary.providerId, modelId: primary.model)
        let thinkingLevel = (modelInfo?.reasoning == true && catalog.selectedThinkingLevel != "off") ? catalog.selectedThinkingLevel : nil
        let config = AIRequestConfig(
            providerId: primary.providerId,
            model: primary.model,
            thinkingLevel: thinkingLevel,
            fallback: fallback
        )

        let charBudget = LLMContextProvider.documentCharBudget(
            contextWindow: modelInfo?.contextWindow ?? 128_000
        )
        let toolContext = ToolExecutionContext(
            workingDirectory: BindStoragePaths.agentDirectory,
            sessionId: currentSessionId
        )

        streamTask?.cancel()
        streamTask = Task { @MainActor [weak self] in
            guard let self else { return }
            let snapshot = await LLMContextProvider.buildSnapshot(
                from: layoutState,
                documentCharBudget: charBudget
            )
            let userAskedToRemember = UpdateMemoryTool.messageAsksToRemember(rawContent)
            let tools = makeTools(
                for: snapshot,
                userAskedToRemember: userAskedToRemember,
                readCharCap: LLMContextProvider.readCharCap(contextWindow: modelInfo?.contextWindow ?? 128_000)
            )
            ActivityLog.shared.record(
                .asked,
                sourceID: snapshot.activeDocument.flatMap { UUID(uuidString: $0.itemId) },
                ref: currentSessionId.uuidString
            )
            var assistantTurnId: UUID?

            // 33ms / 256B Delta Coalescer from BindMarkdownUI
            let coalescer = DeltaCoalescer(byteThreshold: 256, idleMilliseconds: 33) { [weak self] chunk in
                guard let self,
                      let id = assistantTurnId,
                      let idx = self.turns.lastIndex(where: { $0.id == id }) else { return }
                self.turns[idx].content += chunk
            }

            do {
                // Ensure backend is alive
                await NodeBackend.shared.ensureRunning()

                // Compose base prompt from sidecar (base + citations + math-formatting)
                let composeResult = try? await NodeBackend.shared.call(
                    RPCMethod.promptsCompose,
                    params: PromptsComposeParams(
                        mixins: ["citations", "math-formatting"],
                        hasReadTool: true
                    ),
                    as: PromptsComposeResult.self
                )
                let agentContext = try? await BindMetadataStore.shared.promptContext(chatID: currentSessionId)
                let systemPrompt = LLMContextProvider.buildSystemPrompt(
                    basePrompt: composeResult?.prompt ?? "",
                    agentContext: agentContext,
                    snapshot: snapshot,
                    sources: citationSources,
                    documentCharBudget: charBudget,
                    canSearchWeb: canSearchWeb
                )

                let stream = await engine.send(
                    userContent: rawContent,
                    attachments: attachments,
                    sessionId: currentSessionId,
                    config: config,
                    systemPrompt: systemPrompt,
                    tools: tools,
                    toolContext: toolContext,
                    toolConfirmation: { call, category in
                        if call.name == UpdateMemoryTool.toolName && userAskedToRemember { return true }
                        return await Self.confirmWrite(call)
                    }
                )

                for try await event in stream {
                    guard sessionId == currentSessionId else { break }

                    switch event {
                    case .delta(let delta):
                        if assistantTurnId == nil {
                            let newTurn = Turn(role: .assistant, content: "", isStreaming: true)
                            assistantTurnId = newTurn.id
                            turns.append(newTurn)
                        }
                        coalescer.buffer(delta)

                    case .thinkingDelta(let text):
                        coalescer.finalize()
                        if let id = assistantTurnId,
                           let idx = turns.lastIndex(where: { $0.id == id }) {
                            if turns[idx].thinking == nil {
                                turns[idx].thinking = text
                            } else {
                                turns[idx].thinking! += text
                            }
                        } else {
                            let newTurn = Turn(role: .assistant, content: "", isStreaming: true, thinking: text)
                            assistantTurnId = newTurn.id
                            turns.append(newTurn)
                        }

                    case .thinkingFinished(let seconds):
                        if let id = assistantTurnId,
                           let idx = turns.lastIndex(where: { $0.id == id }) {
                            turns[idx].thinkingSeconds = seconds
                        }

                    case .toolInputDelta(let callId, let name, let input):
                        coalescer.finalize()
                        let idx: Int
                        if let id = assistantTurnId,
                           let existing = turns.lastIndex(where: { $0.id == id }) {
                            idx = existing
                        } else {
                            let newTurn = Turn(role: .assistant, content: "", isStreaming: true)
                            assistantTurnId = newTurn.id
                            turns.append(newTurn)
                            idx = turns.count - 1
                        }

                        if let toolIdx = turns[idx].toolUses.firstIndex(where: { $0.id == callId }) {
                            if turns[idx].toolUses[toolIdx].status == .streaming {
                                turns[idx].toolUses[toolIdx] = ToolUseRecord(streamingId: callId, name: name, input: input)
                            }
                        } else {
                            turns[idx].toolUses.append(ToolUseRecord(streamingId: callId, name: name, input: input))
                        }

                    case .toolUseStarted(let record):
                        coalescer.finalize()
                        let idx: Int
                        if let id = assistantTurnId,
                           let existing = turns.lastIndex(where: { $0.id == id }) {
                            idx = existing
                        } else {
                            let newTurn = Turn(role: .assistant, content: "", isStreaming: true)
                            assistantTurnId = newTurn.id
                            turns.append(newTurn)
                            idx = turns.count - 1
                        }
                        if let toolIdx = turns[idx].toolUses.firstIndex(where: { $0.id == record.id }) {
                            turns[idx].toolUses[toolIdx] = record
                        } else {
                            turns[idx].toolUses.append(record)
                        }

                    case .toolUsePending(let record):
                        coalescer.finalize()
                        let idx: Int
                        if let id = assistantTurnId,
                           let existing = turns.lastIndex(where: { $0.id == id }) {
                            idx = existing
                        } else {
                            let newTurn = Turn(role: .assistant, content: "", isStreaming: true)
                            assistantTurnId = newTurn.id
                            turns.append(newTurn)
                            idx = turns.count - 1
                        }
                        if let toolIdx = turns[idx].toolUses.firstIndex(where: { $0.id == record.id }) {
                            turns[idx].toolUses[toolIdx] = record
                        } else {
                            turns[idx].toolUses.append(record)
                        }

                    case .toolUseCompleted(let record):
                        coalescer.finalize()
                        if let id = assistantTurnId,
                           let idx = turns.lastIndex(where: { $0.id == id }),
                           let toolIdx = turns[idx].toolUses.firstIndex(where: { $0.id == record.id }) {
                            var finished = record
                            finished.liveStatus = turns[idx].toolUses[toolIdx].liveStatus
                            turns[idx].toolUses[toolIdx] = finished
                        }

                    case .toolProgress(let callId, let status):
                        if let id = assistantTurnId,
                           let idx = turns.lastIndex(where: { $0.id == id }),
                           let toolIdx = turns[idx].toolUses.firstIndex(where: { $0.id == callId }) {
                            turns[idx].toolUses[toolIdx].liveStatus = status
                        }

                    case .finished(let turn):
                        coalescer.finalize()
                        if turn.role == .user {
                            turns.append(turn)
                            assistantTurnId = nil
                        } else if let id = assistantTurnId,
                                  let idx = turns.lastIndex(where: { $0.id == id }) {
                            turns[idx].content = turn.content
                            turns[idx].isStreaming = false
                            turns[idx].error = turn.error
                            turns[idx].toolUses = turn.toolUses
                            turns[idx].usage = turn.usage
                            if let note = turn.modelNote {
                                turns[idx].modelNote = note
                            }
                            if let thinking = turn.thinking {
                                turns[idx].thinking = thinking
                            }
                            if let seconds = turn.thinkingSeconds {
                                turns[idx].thinkingSeconds = seconds
                            }
                            if !turn.toolUses.isEmpty {
                                assistantTurnId = nil
                            }
                        } else {
                            var finalTurn = turn
                            finalTurn.isStreaming = false
                            turns.append(finalTurn)
                            if !turn.toolUses.isEmpty {
                                assistantTurnId = nil
                            }
                        }
                        if turn.role == .assistant {
                            refreshContextSummary()
                        }

                    case .retrying:
                        coalescer.finalize()
                        if let id = assistantTurnId, let idx = turns.lastIndex(where: { $0.id == id }) {
                            turns[idx].content = ""
                            turns[idx].thinking = nil
                        }

                    case .fellBack(let note):
                        coalescer.finalize()
                        // The failed attempt left an empty reply on screen: the note goes on it.
                        if let id = assistantTurnId, let idx = turns.lastIndex(where: { $0.id == id }) {
                            turns[idx].modelNote = note
                        } else {
                            var newTurn = Turn(role: .assistant, content: "", isStreaming: true)
                            newTurn.modelNote = note
                            assistantTurnId = newTurn.id
                            turns.append(newTurn)
                        }

                    case .queueChanged(let waiting):
                        followUps.report(waiting: waiting)

                    case .compacted:
                        coalescer.finalize()
                        if let last = turns.indices.last { turns[last].markCompacted() }
                        refreshContextSummary()

                    case .error(let error):
                        coalescer.finalize()
                        errorMessage = error.localizedDescription
                    }
                }

                // Final commit
                coalescer.finalize()
                isStreaming = false
                clearQueue()
                refreshContextSummary()

                // Persist session meta to index.json (preserving original createdAt)
                let snippet = turns.last(where: { $0.role == .assistant })?.content
                    .prefix(80).trimmingCharacters(in: .whitespacesAndNewlines)
                let existingCreatedAt = sessionList.first(where: { $0.id == currentSessionId })?.createdAt ?? Date()
                let meta = ConversationMeta(
                    id: currentSessionId,
                    title: sessionTitle ?? "New Chat",
                    createdAt: existingCreatedAt,
                    updatedAt: Date(),
                    messageCount: turns.count,
                    snippet: snippet.map { String($0) }
                )
                try? await store.saveConversation(meta)
                await loadSessionList()

            } catch is CancellationError {
                coalescer.finalize()
                isStreaming = false
                clearQueue()
            } catch {
                coalescer.finalize()
                isStreaming = false
                clearQueue()
                errorMessage = error.localizedDescription
                // A fallback that failed too leaves its placeholder reply open.
                if let id = assistantTurnId, let idx = turns.lastIndex(where: { $0.id == id }) {
                    turns[idx].isStreaming = false
                }
                if turns.isEmpty {
                    inputText = rawContent
                }
            }
        }
    }

    /// A message sent during a reply joins the harness's queue and is answered after it. If the
    /// sidecar has no run to queue on, it's sent normally once the current task finishes.
    private func queueFollowUp(_ content: String, attachments: [TurnAttachment]) {
        let sessionWhenQueued = sessionId
        let running = streamTask
        let waiting = QueuedChatMessage(text: content.isEmpty ? (attachments.first?.label ?? "Attachment") : content)
        followUps.add(waiting)
        Task { @MainActor [weak self] in
            guard let self else { return }
            let queued = (try? await engine.queueFollowUp(
                userContent: content,
                attachments: attachments,
                sessionId: sessionWhenQueued
            )) ?? false
            guard !queued else { return }
            await running?.value
            followUps.remove(waiting.id)
            guard sessionId == sessionWhenQueued else { return }
            pendingAttachments = attachments
            sendMessage(text: content)
        }
    }

    private func clearQueue() {
        if followUps != ChatFollowUpQueue() { followUps.clear() }
    }

    private func refreshContextSummary() {
        let providerId = catalog.resolvedProviderId(preferred: catalog.selectedProviderId)
        let modelId = catalog.resolvedModelId(providerId: providerId, preferred: catalog.selectedModelId)
        let summary = ChatContextSummary(
            turns: turns,
            documents: citationSources.documents(),
            contextWindow: catalog.modelInfo(providerId: providerId, modelId: modelId)?.contextWindow
        )
        if summary != contextSummary { contextSummary = summary }
    }

    /// Asks before the agent changes anything durable on its own initiative.
    private static func confirmWrite(_ call: ToolCall) async -> Bool {
        // The main window, even when the pet's popup is the key window.
        guard let window = NSApp.windows.first(where: { $0 is BindWindow }) ?? NSApp.keyWindow else { return false }
        let alert = NSAlert()
        if call.name == UpdateMemoryTool.toolName {
            var old: [String] = []
            for ref in UpdateMemoryTool.refs(in: call.input) {
                if let item = try? await BindMetadataStore.shared.activeMemory(ref: ref) { old.append(item.text) }
            }
            let new = call.input["text"] ?? ""
            switch call.input["action"] {
            case "replace":
                alert.messageText = "Replace this memory?"
                alert.informativeText = old.joined(separator: "\n") + "\n\nwith\n\n" + new
                alert.addButton(withTitle: "Replace")
            case "remove":
                alert.messageText = "Forget this?"
                alert.informativeText = old.joined(separator: "\n")
                alert.addButton(withTitle: "Forget")
            default:
                alert.messageText = "Remember this?"
                alert.informativeText = new
                alert.addButton(withTitle: "Remember")
            }
        } else {
            alert.messageText = "Change this goal?"
            alert.informativeText = ["title", "intent", "status"].compactMap { call.input[$0] }.joined(separator: "\n\n")
            alert.addButton(withTitle: "Change")
        }
        alert.addButton(withTitle: "Don't")
        return await withCheckedContinuation { continuation in
            alert.beginSheetModal(for: window) { continuation.resume(returning: $0 == .alertFirstButtonReturn) }
        }
    }

    public func cancelStream() {
        streamTask?.cancel()
        streamTask = nil
        isStreaming = false
        clearQueue()
        if let lastIdx = turns.indices.last, turns[lastIdx].isStreaming {
            turns[lastIdx].isStreaming = false
        }
    }

    // MARK: - Sessions & History

    private var isBootstrapped = false

    /// Restores the most recent session and refreshes catalog on startup.
    public func bootstrap() async {
        guard !isBootstrapped else { return }
        isBootstrapped = true
        await loadSessionList()
        await catalog.refresh()

        if turns.isEmpty, let mostRecent = sessionList.first {
            loadSession(mostRecent.id)
        }
    }

    public func loadSessionList() async {
        do {
            sessionList = try await store.loadConversations()
        } catch {
            sessionList = []
        }
    }

    public func loadSession(_ id: UUID) {
        if id == sessionId {
            showHistory = false
            return
        }
        cancelStream()
        sessionId = id
        citationSources.activate(sessionId: id)

        if let existing = sessionList.first(where: { $0.id == id }) {
            sessionTitle = existing.title
        }

        turns = []
        errorMessage = nil
        refreshContextSummary()

        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let loaded = try await store.loadTurns(sessionId: id)
                self.turns = loaded
                self.refreshContextSummary()
                self.showHistory = false
                self.errorMessage = nil
            } catch {
                self.turns = []
                self.errorMessage = "Failed to load conversation: \(error.localizedDescription)"
            }
        }
    }

    /// The last chat you had open, or the next one in the list when there is no last one yet.
    public func switchToPreviousSession() {
        if let previous = previousSessionID, previous != sessionId {
            loadSession(previous)
            return
        }
        Task { @MainActor [weak self] in
            guard let self else { return }
            if self.sessionList.isEmpty { await self.loadSessionList() }
            guard let next = self.sessionList.first(where: { $0.id != self.sessionId }) else { return }
            self.loadSession(next.id)
        }
    }

    public func newSession() {
        cancelStream()
        sessionId = UUID()
        citationSources.activate(sessionId: sessionId)
        turns = []
        refreshContextSummary()
        sessionTitle = nil
        errorMessage = nil
        pendingAttachments = []
        showHistory = false
    }

    public func deleteSessionFromList(_ id: UUID) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            await store.deleteSession(id)
            sessionList.removeAll { $0.id == id }
            if sessionId == id {
                newSession()
            }
        }
    }

    public func renameSession(_ id: UUID, to newTitle: String) {
        let trimmed = newTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        if let idx = sessionList.firstIndex(where: { $0.id == id }) {
            var updated = sessionList[idx]
            updated.title = trimmed
            updated.updatedAt = Date()
            sessionList[idx] = updated
            Task { @MainActor [weak self] in
                try? await self?.store.saveConversation(updated)
            }
        }

        if sessionId == id {
            sessionTitle = trimmed
        }
    }

    // MARK: - Attachments

    public func addTextAttachment(label: String, text: String, pageIndex: Int? = nil) {
        let attachment = TurnAttachment(
            type: .textSelection,
            label: label,
            textContent: text,
            pageIndex: pageIndex
        )
        pendingAttachments.append(attachment)
    }

    public func addImageAttachment(imageData: Data, label: String = "Image") {
        let attachment = TurnAttachment(
            type: .imageCapture,
            label: label,
            imageData: imageData
        )
        pendingAttachments.append(attachment)
    }

    public func removeAttachment(_ id: UUID) {
        pendingAttachments.removeAll { $0.id == id }
    }

    // MARK: - Citations

    /// Resolves a `bind:N` or `oak:N` citation URL against the session's `CitationSourceRegistry`.
    public func resolveCitation(_ url: URL) -> (itemId: String, anchor: CitationAnchor)? {
        guard let id = CitationAnchor.sourceID(in: url),
              let source = citationSources.source(for: id) else { return nil }
        return (
            source.itemId,
            CitationAnchor(
                page: source.page,
                heading: source.heading,
                time: source.time,
                text: source.text,
                pageLabel: source.pageLabel
            )
        )
    }

    /// Resolves the human-readable document title for an `itemId` cited in a message.
    public func sourceTitle(for itemId: String) -> String? {
        if let title = citationSources.documentTitle(for: itemId), !title.isEmpty {
            return title
        }
        if let tab = layoutState?.findTab(byQuery: itemId) {
            return tab.title
        }
        return nil
    }

    /// Navigates the active workspace to the cited document passage and fires `onOpenCitation`.
    public func openCitation(itemId: String, anchor: CitationAnchor) {
        if let url = URL(string: itemId), url.scheme == "https" || url.scheme == "http" {
            NSWorkspace.shared.open(url)
            onOpenCitation?(itemId, anchor)
            return
        }
        ActivityLog.shared.record(.citedOpen, sourceID: UUID(uuidString: itemId), ref: sessionId.uuidString)
        guard let layoutState else { return }
        guard layoutState.citationNeedsOpening(itemId: itemId) else {
            layoutState.navigateToCitation(itemId: itemId, anchor: anchor)
            onOpenCitation?(itemId, anchor)
            return
        }
        Task {
            await layoutState.openCitedDocument(itemId: itemId, anchor: anchor)
            onOpenCitation?(itemId, anchor)
        }
    }

    // MARK: - Export & Clipboard

    public func copyChatLog() {
        let markdown = ChatLogFormatter.formatMarkdown(
            turns: turns,
            sessionTitle: sessionTitle,
            sessionId: sessionId,
            modelLabel: catalog.selectedModelId
        )
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(markdown, forType: .string)
        triggerCopyFeedback("Chat log copied to clipboard")
    }

    public func copyRawJSONL() {
        let raw = ChatLogFormatter.formatRawJSONL(
            sessionId: sessionId,
            store: store,
            turns: turns
        )
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(raw, forType: .string)
        triggerCopyFeedback("Raw log copied to clipboard")
    }

    private func triggerCopyFeedback(_ message: String) {
        copyFeedbackTask?.cancel()
        copyFeedbackMessage = message
        copyFeedbackTask = Task {
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            if !Task.isCancelled {
                copyFeedbackMessage = nil
            }
        }
    }
}
