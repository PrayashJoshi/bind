import Foundation

/// Why a reply ended before the model was finished.
public enum ChatStopError: LocalizedError {
    case responseLimit(Int)

    public var errorDescription: String? {
        switch self {
        case .responseLimit(let limit):
            return "Stopped after \(limit) model responses, the limit for one message. Send another message to continue."
        }
    }
}

/// High-level chat engine coordinating between the `NodeBackend` JSON-RPC sidecar
/// and the Swift UI / tool execution layer.
public actor BackendChatEngine {
    private let store: SessionStore
    /// Messages queued on a running chat, shown when the harness delivers them.
    private var queuedTurns: [UUID: [Turn]] = [:]

    public init(store: SessionStore = SessionStore()) {
        self.store = store
    }

    public init(chatsDirectory: URL) {
        self.store = SessionStore(baseDirectory: chatsDirectory)
    }

    // MARK: - Sending a Turn

    public func send(
        userContent: String,
        attachments: [TurnAttachment] = [],
        sessionId: UUID,
        config: AIRequestConfig,
        systemPrompt: String? = nil,
        turnMetadata: [String: String] = [:],
        tools: [any AgentTool]? = nil,
        toolContext: ToolExecutionContext? = nil,
        maxIterations: Int = ChatParams.responseLimit,
        toolConfirmation: (@Sendable (ToolCall, ToolCategory) async -> Bool)? = nil
    ) -> AsyncThrowingStream<SessionEvent, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                var assistantTurn = Turn(role: .assistant, content: "", isStreaming: true)
                do {
                    try Task.checkCancellation()

                    // 1. Emit user turn
                    let userTurn = Turn(
                        role: .user,
                        content: userContent,
                        timestamp: Date(),
                        isStreaming: false,
                        metadata: turnMetadata,
                        attachments: attachments
                    )
                    continuation.yield(.finished(userTurn))

                    let userParts = PiMessage.userParts(for: userTurn)
                    let userMessage = PiMessage.user(userParts, at: userTurn.timestamp)

                    // 2. Map tools
                    let activeTools = tools ?? []
                    var toolsByName: [String: any AgentTool] = [:]
                    for tool in activeTools {
                        toolsByName[tool.name] = tool
                    }
                    let toolDefs = activeTools.map { tool in
                        WireToolDef(name: tool.name, description: tool.description, rawSchema: tool.inputSchema)
                    }

                    // 3. Prepare parameters
                    let params = ChatParams(
                        providerId: config.providerId,
                        model: config.model,
                        system: systemPrompt,
                        sessionId: sessionId.uuidString,
                        user: userMessage,
                        display: PiSession.display(for: userTurn),
                        tools: toolDefs,
                        maxTokens: config.maxTokens ?? 16384,
                        reasoning: config.reasoningEffort,
                        maxIterations: maxIterations,
                        fallback: config.fallback
                    )

                    var iterationRecords: [ToolUseRecord] = []
                    var pendingCalls: [ToolCall] = []
                    var settledCalls = 0
                    var thinkingStart: TimeInterval?
                    var sawFirstUserEntry = false

                    func endThinking() {
                        guard let start = thinkingStart else { return }
                        thinkingStart = nil
                        let seconds = ProcessInfo.processInfo.systemUptime - start
                        assistantTurn.thinkingSeconds = seconds
                        continuation.yield(.thinkingFinished(seconds: seconds))
                    }

                    func finishIteration() {
                        assistantTurn.isStreaming = false
                        if !iterationRecords.isEmpty {
                            assistantTurn.toolUses = iterationRecords
                        }
                        continuation.yield(.finished(assistantTurn))
                        assistantTurn = Turn(role: .assistant, content: "", isStreaming: true)
                        iterationRecords = []
                        pendingCalls = []
                        settledCalls = 0
                        thinkingStart = nil
                    }

                    // 4. Stream loop
                    let stream = await NodeBackend.shared.stream(RPCMethod.chatSend, params: params)
                    for try await streamEvent in stream {
                        try Task.checkCancellation()

                        switch streamEvent {
                        case .notification(let method, let raw):
                            switch method {
                            case RPCMethod.chatDelta:
                                guard let p = try? RPCCoding.decode(ChatDeltaParams.self, from: raw) else { break }
                                endThinking()
                                assistantTurn.content += p.text
                                continuation.yield(.delta(p.text))

                            case RPCMethod.chatThinking:
                                guard let p = try? RPCCoding.decode(ChatThinkingParams.self, from: raw) else { break }
                                if assistantTurn.thinking == nil {
                                    thinkingStart = ProcessInfo.processInfo.systemUptime
                                }
                                assistantTurn.thinking = (assistantTurn.thinking ?? "") + p.text
                                continuation.yield(.thinkingDelta(p.text))

                            case RPCMethod.chatToolCall:
                                guard let p = try? RPCCoding.decode(ChatToolCallParams.self, from: raw) else { break }
                                endThinking()
                                continuation.yield(.toolInputDelta(
                                    id: p.callId,
                                    name: p.name,
                                    input: ToolInput(values: p.args)
                                ))

                            case RPCMethod.chatEntry:
                                guard let p = try? RPCCoding.decode(ChatEntryParams.self, from: raw) else { break }
                                if p.entry["type"]?.stringValue == "compaction" { continuation.yield(.compacted) }
                                guard p.entry["type"]?.stringValue == "message",
                                      let message = p.entry["message"] else { break }

                                switch PiMessage.role(message) {
                                case "user":
                                    defer { sawFirstUserEntry = true }
                                    guard sawFirstUserEntry, var queued = await self.takeQueuedTurn(for: sessionId) else { break }
                                    if let entryId = p.entry["id"]?.stringValue {
                                        queued.id = PiSession.turnId(entryId)
                                    }
                                    continuation.yield(.finished(queued))

                                case "assistant":
                                    endThinking()
                                    if let entryId = p.entry["id"]?.stringValue {
                                        assistantTurn.id = PiSession.turnId(entryId)
                                    }
                                    assistantTurn.content = PiMessage.text(message)
                                    if let thinking = PiMessage.thinking(message) {
                                        assistantTurn.thinking = thinking
                                    }
                                    if let failure = PiMessage.failure(message) {
                                        assistantTurn.error = failure
                                    }
                                    assistantTurn.usage = PiMessage.usage(message)
                                    pendingCalls = PiMessage.toolCalls(message)
                                    if pendingCalls.isEmpty {
                                        finishIteration()
                                    }

                                case "toolResult":
                                    let callId = message["toolCallId"]?.stringValue
                                    if !iterationRecords.contains(where: { $0.id == callId }),
                                       let call = pendingCalls.first(where: { $0.id == callId }) {
                                        var record = ToolUseRecord(from: call)
                                        record.result = PiMessage.text(message)
                                        record.isError = message["isError"]?.boolValue ?? false
                                        record.status = .completed
                                        iterationRecords.append(record)
                                        continuation.yield(.toolUseCompleted(record))
                                    }
                                    settledCalls += 1
                                    if settledCalls == pendingCalls.count {
                                        finishIteration()
                                    }

                                default:
                                    break
                                }

                            case RPCMethod.chatStopped:
                                guard let p = try? RPCCoding.decode(ChatStoppedParams.self, from: raw) else { break }
                                continuation.yield(.error(ChatStopError.responseLimit(p.limit)))

                            case RPCMethod.chatRetry:
                                guard let p = try? RPCCoding.decode(ChatRetryParams.self, from: raw), p.phase == "start" else { break }
                                assistantTurn.content = ""
                                assistantTurn.thinking = nil
                                continuation.yield(.retrying)

                            case RPCMethod.chatFallback:
                                guard let p = try? RPCCoding.decode(ChatFallbackParams.self, from: raw) else { break }
                                thinkingStart = nil
                                assistantTurn.content = ""
                                assistantTurn.thinking = nil
                                assistantTurn.modelNote = p.note
                                continuation.yield(.retrying)
                                continuation.yield(.fellBack(note: p.note))

                            case RPCMethod.chatQueue:
                                guard let p = try? RPCCoding.decode(ChatQueueParams.self, from: raw) else { break }
                                continuation.yield(.queueChanged(p.followUps))

                            default:
                                break
                            }

                        case .request(let rpcId, let method, let raw):
                            guard method == RPCMethod.toolExecute,
                                  let p = try? RPCCoding.decode(ToolExecuteParams.self, from: raw) else {
                                continue
                            }

                            let callId = p.callId ?? rpcId
                            let name = p.name
                            let input = ToolInput(values: p.args)
                            let call = ToolCall(id: callId, name: name, input: input)
                            var record = ToolUseRecord(from: call)

                            var approved = true
                            let category = toolsByName[name]?.category(for: input) ?? .readOnly
                            if let confirm = toolConfirmation, category == .write {
                                record.status = .pending
                                continuation.yield(.toolUsePending(record))
                                approved = await confirm(call, category)
                            }

                            let resultContent: String
                            let resultIsError: Bool
                            if !approved {
                                record.status = .denied
                                record.result = "User denied tool execution."
                                record.isError = true
                                resultContent = "User denied tool execution."
                                resultIsError = true
                            } else {
                                record.status = .executing
                                continuation.yield(.toolUseStarted(record))

                                if let tool = toolsByName[name] {
                                    var effectiveContext = toolContext ?? ToolExecutionContext(
                                        workingDirectory: BindStoragePaths.agentDirectory
                                    )
                                    effectiveContext.progress = { status in
                                        continuation.yield(.toolProgress(id: callId, status: status))
                                    }
                                    do {
                                        let output = try await tool.run(input: input, context: effectiveContext)
                                        let content = ToolOutput.capped(output.content)
                                        record.result = content
                                        record.isError = output.isError
                                        resultContent = content
                                        resultIsError = output.isError
                                    } catch {
                                        record.result = "Tool error: \(error.localizedDescription)"
                                        record.isError = true
                                        resultContent = record.result ?? ""
                                        resultIsError = true
                                    }
                                } else {
                                    record.result = "Unknown tool: \(name)"
                                    record.isError = true
                                    resultContent = record.result ?? ""
                                    resultIsError = true
                                }
                                record.status = .completed
                            }

                            iterationRecords.append(record)
                            continuation.yield(.toolUseCompleted(record))

                            await NodeBackend.shared.respond(
                                to: rpcId,
                                with: ToolExecuteResult(
                                    content: resultContent,
                                    isError: resultIsError,
                                    denied: !approved
                                )
                            )
                        }
                    }

                    if assistantTurn.isStreaming && (!assistantTurn.content.isEmpty || !assistantTurn.toolUses.isEmpty || assistantTurn.thinking != nil) {
                        finishIteration()
                    }
                    await self.clearQueuedTurns(for: sessionId)
                    continuation.finish()
                } catch is CancellationError {
                    await self.clearQueuedTurns(for: sessionId)
                    continuation.finish()
                } catch {
                    assistantTurn.error = error.localizedDescription
                    assistantTurn.isStreaming = false
                    if !assistantTurn.content.isEmpty || !assistantTurn.toolUses.isEmpty {
                        continuation.yield(.finished(assistantTurn))
                    }
                    continuation.yield(.error(error))
                    await self.clearQueuedTurns(for: sessionId)
                    continuation.finish(throwing: error)
                }
            }

            continuation.onTermination = { @Sendable _ in
                task.cancel()
            }
        }
    }

    // MARK: - Queueing on a Running Chat

    /// Adds a message to the chat's running reply. False when no reply is running in the sidecar
    /// (it hasn't started, or has just ended), so the caller sends it the ordinary way.
    public func queueFollowUp(
        userContent: String,
        attachments: [TurnAttachment] = [],
        sessionId: UUID
    ) async throws -> Bool {
        let turn = Turn(role: .user, content: userContent, timestamp: Date(), isStreaming: false, attachments: attachments)
        queuedTurns[sessionId, default: []].append(turn)
        let result = try await NodeBackend.shared.call(
            RPCMethod.chatFollowUp,
            params: ChatFollowUpParams(
                sessionId: sessionId.uuidString,
                user: PiMessage.user(PiMessage.userParts(for: turn), at: turn.timestamp),
                display: PiSession.display(for: turn)
            ),
            as: ChatFollowUpResult.self
        )
        if !result.queued {
            queuedTurns[sessionId]?.removeAll { $0.id == turn.id }
        }
        return result.queued
    }

    private func takeQueuedTurn(for sessionId: UUID) -> Turn? {
        guard queuedTurns[sessionId]?.isEmpty == false else { return nil }
        return queuedTurns[sessionId]?.removeFirst()
    }

    private func clearQueuedTurns(for sessionId: UUID) {
        queuedTurns[sessionId] = nil
    }

    // MARK: - Sessions

    public func loadSession(_ sessionId: UUID) async throws -> [Turn] {
        try await store.loadTurns(sessionId: sessionId)
    }

    public func deleteSession(_ sessionId: UUID) async {
        await store.deleteSession(sessionId)
    }
}
