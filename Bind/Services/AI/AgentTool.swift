import Foundation

// MARK: - Tool Output

/// The result of executing a client-side `AgentTool` in response to a `tool/execute` reverse RPC call.
nonisolated public struct ToolOutput: Sendable, Equatable {
    /// Textual result returned to the model in the `toolResult` message block.
    public var content: String
    /// Whether the tool invocation failed or encountered an error.
    public var isError: Bool
    /// Whether the user explicitly denied confirmation to run this tool.
    public var denied: Bool

    /// The most text one tool result may hand the model.
    public static let characterCap = 50_000

    /// `text`, cut at the cap with a note saying so, so the model knows there is more.
    public static func capped(_ text: String, at limit: Int = characterCap) -> String {
        let kept = text.prefix(limit)
        guard kept.endIndex < text.endIndex else { return text }
        return kept + "\n\n[Cut at \(limit) characters. Ask for a narrower range to see the rest.]"
    }

    public init(content: String, isError: Bool = false, denied: Bool = false) {
        self.content = content
        self.isError = isError
        self.denied = denied
    }

    /// Creates a successful tool output carrying the given text.
    public static func success(_ text: String) -> ToolOutput {
        ToolOutput(content: text)
    }

    /// Creates an error tool output with the given diagnostic message.
    public static func error(_ message: String) -> ToolOutput {
        ToolOutput(content: message, isError: true)
    }

    /// Creates a denied tool output when the user rejects confirmation.
    public static func denied(_ message: String = "User denied tool execution.") -> ToolOutput {
        ToolOutput(content: message, isError: true, denied: true)
    }
}

// MARK: - Tool Execution Context

/// Sandbox and workspace context passed to `AgentTool.execute(input:context:)`.
nonisolated public struct ToolExecutionContext: Sendable {
    /// Working directory for any file-relative operations.
    public let workingDirectory: URL
    /// Explicitly allowed directory roots for file access.
    public let allowedPaths: [URL]
    /// Active conversation session identifier.
    public let sessionId: UUID?
    /// A one-line status for a long tool to show while it runs, such as "2 of 3 searches done".
    public var progress: (@Sendable (String) -> Void)?

    public init(
        workingDirectory: URL = BindStoragePaths.agentDirectory,
        allowedPaths: [URL] = [],
        sessionId: UUID? = nil
    ) {
        self.workingDirectory = workingDirectory
        self.allowedPaths = allowedPaths
        self.sessionId = sessionId
    }
}

// MARK: - AgentTool Protocol

/// Contract for all client-side tools executed in Swift when `bind-backend` sends `tool/execute`.
public protocol AgentTool: Sendable {
    /// Wire identifier of the tool (e.g. `"read"`).
    nonisolated var name: String { get }
    /// Instructions shown to the model explaining when and how to invoke the tool.
    nonisolated var description: String { get }
    /// JSON Schema dictionary describing the tool's parameters.
    nonisolated var inputSchema: [String: Any] { get }
    /// Safety classification determining whether user confirmation is required.
    nonisolated func category(for input: ToolInput) -> ToolCategory
    /// Does the tool's work. Don't call this from the app; call `run`. A tool that touches the UI hops to the main actor itself.
    nonisolated func execute(input: ToolInput, context: ToolExecutionContext) async throws -> ToolOutput
}

extension AgentTool {
    /// Runs the tool away from every actor. A protocol picks up the project's default main-actor
    /// isolation, so without this a slow tool freezes the window and a busy one stalls the engine.
    @concurrent
    nonisolated public func run(input: ToolInput, context: ToolExecutionContext) async throws -> ToolOutput {
        try await execute(input: input, context: context)
    }

    nonisolated public func category(for input: ToolInput) -> ToolCategory {
        .readOnly
    }
}
