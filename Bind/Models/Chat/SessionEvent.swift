import Foundation

/// High-level events emitted during a chat turn stream, bridging JSON-RPC events
/// to consumer concerns like Turn and ToolUseRecord.
nonisolated public enum SessionEvent: Sendable {
    case delta(String)
    case thinkingDelta(String)
    /// A tool call the model is still writing: its arguments parsed so far.
    case toolInputDelta(id: String, name: String, input: ToolInput)
    /// The model stopped thinking: its first text or tool call arrived.
    case thinkingFinished(seconds: Double)
    case toolUseStarted(ToolUseRecord)
    case toolUsePending(ToolUseRecord)
    case toolUseCompleted(ToolUseRecord)
    /// A running tool's latest status line.
    case toolProgress(id: String, status: String)
    case finished(Turn)
    /// The reply failed and is being sent again, so what arrived of it is void.
    case retrying
    /// The model failed and the fallback is answering this send.
    case fellBack(note: String)
    /// The harness's queue of follow-ups changed; this many are still waiting.
    case queueChanged(Int)
    /// Older messages were summarised to make room.
    case compacted
    case error(Error)
}
