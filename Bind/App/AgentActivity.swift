import Foundation

/// What the agent is doing right now, read from `ChatViewModel` rather than copied from the stream.
/// The chat stays the one owner of the conversation. The pet only looks at it, so a chat you switched away
/// from, a cancelled reply and a restored session all come out right without a second set of events to keep in step.
nonisolated struct AgentActivity: Equatable, Sendable {
    enum Phase: Equatable, Sendable {
        case idle
        /// A reply is being written and nothing has been said or done yet.
        case thinking
        /// Reading, searching or writing the reply.
        case working
        /// A tool is waiting for the person's OK. The sheet is on the main window.
        case needsYou
        case done
        case failed
    }

    var phase: Phase = .idle
    var sessionID: UUID?
    /// The latest tool steps of this run, oldest first.
    var steps: [PetToolStepItem] = []
    /// The assistant message to show: the last one of this run that has words or an error.
    var reply: Turn?
    /// The reply ends in a question, so the pet invites an answer.
    var asksQuestion = false
    /// What the chat itself reported, for a failure with no message of its own.
    var error: String?
    /// What the person asked, shortened to a line.
    var question: String?
    /// How many questions this chat has had, for the popup's "2 / 5".
    var exchangeCount = 0

    var isLive: Bool { phase == .thinking || phase == .working || phase == .needsYou }
    var usedTools: Bool { !steps.isEmpty }
    var hasContent: Bool { reply != nil || !steps.isEmpty || error != nil }

    /// Most tool steps the pet lists at once.
    static let maxSteps = 4

    @MainActor
    static func read(from chat: ChatViewModel) -> AgentActivity {
        let turns = chat.turns
        // The run is everything after the person's last message.
        let lastUser = turns.lastIndex(where: { $0.role == .user })
        let runStart = lastUser.map { $0 + 1 } ?? 0
        var steps: [PetToolStepItem] = []
        var reply: Turn?
        for turn in turns[runStart...] where turn.role == .assistant {
            steps.append(contentsOf: turn.toolUses.map(PetToolStepItem.init(record:)))
            if !turn.content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || turn.error != nil {
                reply = turn
            }
        }
        steps = Array(steps.suffix(maxSteps))

        let error = reply?.error ?? chat.errorMessage
        let phase: Phase
        if steps.contains(where: { $0.status == .pending }) {
            phase = .needsYou
        } else if chat.isStreaming {
            phase = reply == nil && steps.isEmpty ? .thinking : .working
        } else if error != nil {
            phase = .failed
        } else if reply != nil {
            phase = .done
        } else {
            phase = .idle
        }

        let text = reply?.content.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return AgentActivity(
            phase: phase,
            sessionID: chat.sessionId,
            steps: steps,
            reply: reply,
            asksQuestion: phase == .done && text.hasSuffix("?"),
            error: error,
            question: lastUser.map { PetExchange.questionLine(turns[$0]) },
            exchangeCount: turns.reduce(0) { $0 + ($1.role == .user ? 1 : 0) }
        )
    }
}

/// One question and the answer it got, for stepping back through the chat in the popup.
nonisolated struct PetExchange: Equatable, Sendable {
    var question: String
    var reply: Turn?

    /// The exchange `back` questions before the latest (0 is the latest), or nil past the first.
    @MainActor
    static func at(back: Int, in turns: [Turn]) -> PetExchange? {
        let users = turns.indices.filter { turns[$0].role == .user }
        guard back >= 0, back < users.count else { return nil }
        let start = users[users.count - 1 - back]
        let end = back == 0 ? turns.endIndex : users[users.count - back]
        var reply: Turn?
        for turn in turns[(start + 1)..<end] where turn.role == .assistant {
            if !turn.content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || turn.error != nil { reply = turn }
        }
        return PetExchange(question: questionLine(turns[start]), reply: reply)
    }

    /// The first line of what was asked, without the attachment and context scaffolding the model sees.
    @MainActor
    static func questionLine(_ turn: Turn) -> String {
        let clean = PiMessage.modelText(from: turn.content)
        let first = clean.components(separatedBy: .newlines).first { !$0.trimmingCharacters(in: .whitespaces).isEmpty } ?? clean
        let line = first.trimmingCharacters(in: .whitespacesAndNewlines)
        return line.isEmpty && !turn.attachments.isEmpty ? "Attachment" : String(line.prefix(160))
    }
}

/// Reads a two-finger horizontal swipe from scroll-wheel events: one step per swipe, however long it runs on.
/// A gesture that starts more up-and-down than sideways is left to the scroll view, so the reply still scrolls.
nonisolated struct PetSwipeTracker {
    enum Step: Equatable, Sendable { case older, newer }

    /// How far the fingers travel before it counts, in points.
    static let threshold: CGFloat = 32

    private enum Axis { case undecided, horizontal, vertical }
    private var axis = Axis.undecided
    private var travelled: CGFloat = 0
    private var travelledY: CGFloat = 0
    private var fired = false

    /// Feed each event's finger movement (right is positive). `consumed` says the tracker owns the gesture,
    /// so the event should not also scroll. `step` is set once per swipe.
    mutating func feed(began: Bool, ended: Bool, dx: CGFloat, dy: CGFloat) -> (consumed: Bool, step: Step?) {
        if began { self = PetSwipeTracker() }
        defer { if ended { self = PetSwipeTracker() } }
        if axis == .undecided {
            travelled += dx
            travelledY += dy
            if abs(travelled) > 4 || abs(travelledY) > 4 {
                axis = abs(travelled) > abs(travelledY) * 1.5 ? .horizontal : .vertical
            }
        } else if axis == .horizontal {
            travelled += dx
        }
        guard axis == .horizontal else { return (false, nil) }
        if !fired && abs(travelled) >= Self.threshold {
            fired = true
            return (true, travelled > 0 ? .older : .newer)   // fingers right is back, as in Safari
        }
        return (true, nil)
    }
}

/// How big the reply bubble is for how much there is to say, so a short answer stays a small note
/// and a long one gets room to read. Past the cap it scrolls, as a notification or popover does.
nonisolated enum PetBubbleSizing {
    static let compactWidth: CGFloat = 248
    static let mediumWidth: CGFloat = 316
    static let wideWidth: CGFloat = 392

    /// By the length of the reply: one line or two, a paragraph or two, or something to study.
    static func width(forCharacters count: Int) -> CGFloat {
        switch count {
        case ..<90: return compactWidth
        case ..<420: return mediumWidth
        default: return wideWidth
        }
    }

    /// The reply may use up to 60% of the main column's height, never more than 460 pt or less than 160.
    static func maxReplyHeight(columnHeight: CGFloat) -> CGFloat {
        min(max(columnHeight * 0.6, 160), 460)
    }
}
