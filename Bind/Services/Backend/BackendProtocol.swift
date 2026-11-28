import Foundation

nonisolated public enum BackendProtocol {
    public static let version = 2
}

nonisolated public enum RPCErrorCode {
    public static let parseError = -32700
    public static let invalidRequest = -32600
    public static let methodNotFound = -32601
    public static let invalidParams = -32602
    public static let internalError = -32603
    public static let providerAuth = -32001
    public static let providerRateLimit = -32002
    public static let providerUnavailable = -32003
    public static let notConfigured = -32004
}

nonisolated public enum RPCMethod {
    public static let ping = "ping"
    public static let providersList = "providers/list"
    public static let credentialsSet = "credentials/set"
    public static let credentialsGet = "credentials/get"
    public static let credentialsDelete = "credentials/delete"
    public static let configSetBaseUrl = "config/setBaseUrl"
    public static let configSetLocalUrl = "config/setLocalUrl"
    public static let configModelsFile = "config/modelsFile"
    public static let customProvidersSave = "providers/custom/save"
    public static let customProvidersDelete = "providers/custom/delete"
    public static let modelsRefresh = "models/refresh"
    public static let promptsCompose = "prompts/compose"
    public static let complete = "complete"
    public static let chatSend = "chat/send"
    public static let chat = "chat"
    public static let chatFollowUp = "chat/followUp"
    public static let oauthLogin = "oauth/login"
    public static let cancelRequest = "$/cancelRequest"

    // Notifications from sidecar
    public static let chatDelta = "chat/delta"
    public static let chatThinking = "chat/thinking"
    public static let chatToolCall = "chat/toolcall"
    public static let chatEntry = "chat/entry"
    public static let chatStopped = "chat/stopped"
    // Sent for the shell to show later; nothing reads this yet.
    public static let chatCompaction = "chat/compaction"
    public static let chatRetry = "chat/retry"
    public static let chatQueue = "chat/queue"
    public static let chatFallback = "chat/fallback"

    public static let oauthNotify = "oauth/notify"

    // Reverse calls from sidecar
    public static let toolExecute = "tool/execute"
    public static let oauthPrompt = "oauth/prompt"
}

// MARK: - Sign-in

nonisolated public struct OAuthLoginParams: Codable, Sendable {
    public var providerId: String
    public init(providerId: String) { self.providerId = providerId }
}

nonisolated public struct OAuthNotifyParams: Codable, Sendable {
    public var kind: String // "auth_url" | "device_code" | "info" | "progress"
    public var url: String?
    public var message: String?
    public var userCode: String?
    public var verificationUri: String?
}

nonisolated public struct OAuthPromptOption: Codable, Hashable, Identifiable, Sendable {
    public var id: String
    public var label: String
}

nonisolated public struct OAuthPromptParams: Codable, Sendable {
    public var promptType: String
    public var message: String
    public var placeholder: String?
    public var options: [OAuthPromptOption]?
}

nonisolated public struct OAuthPromptResult: Codable, Sendable {
    public var value: String
    public init(value: String) { self.value = value }
}

// MARK: - Tool Definitions

nonisolated public struct WireToolDef: Codable, Sendable {
    public var name: String
    public var description: String
    public var inputSchema: [String: JSONValue]

    public init(name: String, description: String = "", inputSchema: [String: JSONValue] = [:]) {
        self.name = name
        self.description = description
        self.inputSchema = inputSchema
    }

    public init(name: String, description: String = "", rawSchema: [String: Any]) {
        self.name = name
        self.description = description
        self.inputSchema = rawSchema.mapValues(JSONValue.init(any:))
    }
}

// MARK: - Provider and Model Summaries

nonisolated public struct BackendModelSummary: Codable, Identifiable, Hashable, Sendable {
    public var id: String
    public var name: String
    public var reasoning: Bool
    public var contextWindow: Int
    public var maxTokens: Int
    public var vision: Bool

    public init(
        id: String,
        name: String,
        reasoning: Bool,
        contextWindow: Int,
        maxTokens: Int,
        vision: Bool
    ) {
        self.id = id
        self.name = name
        self.reasoning = reasoning
        self.contextWindow = contextWindow
        self.maxTokens = maxTokens
        self.vision = vision
    }
}

nonisolated public struct BackendProviderAuth: Codable, Hashable, Sendable {
    public var kind: String // "api-key" | "oauth" | "none"
    public var oauthAvailable: Bool
    public var oauthLabel: String?
    public var signedIn: Bool?
    public var configured: Bool
    public var source: String?
    /// Bind's credential file holds an API key for this provider.
    public var hasStoredKey: Bool?
    public var hasBackupKey: Bool?

    public init(kind: String, oauthAvailable: Bool, configured: Bool, source: String? = nil) {
        self.kind = kind
        self.oauthAvailable = oauthAvailable
        self.configured = configured
        self.source = source
    }
}

/// A model on a provider, as chat requests and the fallback setting name it.
nonisolated public struct ModelRef: Codable, Hashable, Sendable {
    public var providerId: String
    public var model: String

    public init(providerId: String, model: String) {
        self.providerId = providerId
        self.model = model
    }
}

nonisolated public struct BackendProviderSummary: Codable, Identifiable, Hashable, Sendable {
    public var id: String
    public var name: String
    public var models: [BackendModelSummary]
    public var defaultModel: String?
    public var auth: BackendProviderAuth
    public var isLocal: Bool
    public var custom: Bool
    public var baseUrlOverride: String?
    public var localUrl: String?

    public init(
        id: String,
        name: String,
        models: [BackendModelSummary],
        defaultModel: String? = nil,
        auth: BackendProviderAuth,
        isLocal: Bool,
        custom: Bool,
        baseUrlOverride: String? = nil,
        localUrl: String? = nil
    ) {
        self.id = id
        self.name = name
        self.models = models
        self.defaultModel = defaultModel
        self.auth = auth
        self.isLocal = isLocal
        self.custom = custom
        self.baseUrlOverride = baseUrlOverride
        self.localUrl = localUrl
    }
}

// MARK: - RPC Request & Response Payloads

nonisolated public struct PingParams: Codable, Sendable {
    public init() {}
}

nonisolated public struct PingResult: Codable, Sendable {
    public var protocolVersion: Int
    public var backend: String

    enum CodingKeys: String, CodingKey {
        case protocolVersion = "protocol"
        case backend
    }

    public init(protocolVersion: Int, backend: String) {
        self.protocolVersion = protocolVersion
        self.backend = backend
    }
}

nonisolated public struct ProvidersListParams: Codable, Sendable {
    public init() {}
}

nonisolated public struct ProvidersListResult: Codable, Sendable {
    public var providers: [BackendProviderSummary]
    public var modelsConfigError: String?

    public init(providers: [BackendProviderSummary] = [], modelsConfigError: String? = nil) {
        self.providers = providers
        self.modelsConfigError = modelsConfigError
    }
}

/// A provider's two key slots. The backup takes over when the main key is limited or refused.
nonisolated public enum APIKeySlot: String, Codable, Sendable {
    case primary
    case backup
}

nonisolated public struct CredentialsSetParams: Codable, Sendable {
    public var providerId: String
    public var apiKey: String?
    public var key: String?
    public var slot: APIKeySlot

    public init(providerId: String, apiKey: String, slot: APIKeySlot = .primary) {
        self.providerId = providerId
        self.apiKey = apiKey
        self.key = apiKey
        self.slot = slot
    }
}

nonisolated public struct CredentialsGetParams: Codable, Sendable {
    public var providerId: String

    public init(providerId: String) {
        self.providerId = providerId
    }
}

nonisolated public struct CredentialsGetResult: Codable, Sendable {
    public var apiKey: String?

    public init(apiKey: String? = nil) {
        self.apiKey = apiKey
    }
}

/// Removing the main key removes its backup too.
nonisolated public struct CredentialsDeleteParams: Codable, Sendable {
    public var providerId: String
    public var slot: APIKeySlot

    public init(providerId: String, slot: APIKeySlot = .primary) {
        self.providerId = providerId
        self.slot = slot
    }
}

nonisolated public struct ConfigSetBaseUrlParams: Codable, Sendable {
    public var providerId: String
    public var baseUrl: String?

    public init(providerId: String, baseUrl: String?) {
        self.providerId = providerId
        self.baseUrl = baseUrl
    }
}

nonisolated public struct ConfigSetLocalUrlParams: Codable, Sendable {
    public var providerId: String
    public var baseUrl: String

    public init(providerId: String, baseUrl: String) {
        self.providerId = providerId
        self.baseUrl = baseUrl
    }
}

/// Add-only. The backend makes the provider id from the name and refuses a taken id.
nonisolated public struct CustomProviderSaveParams: Codable, Sendable {
    public var name: String
    public var baseUrl: String
    public var models: [String]
    public var apiKey: String?
    public var backupApiKey: String?

    public init(name: String, baseUrl: String, models: [String], apiKey: String? = nil, backupApiKey: String? = nil) {
        self.name = name
        self.baseUrl = baseUrl
        self.models = models
        self.apiKey = apiKey
        self.backupApiKey = backupApiKey
    }
}

nonisolated public struct CustomProviderSaveResult: Codable, Sendable {
    public var id: String
}

nonisolated public struct CustomProviderDeleteParams: Codable, Sendable {
    public var id: String

    public init(id: String) {
        self.id = id
    }
}

nonisolated public struct ConfigModelsFileParams: Codable, Sendable {
    public var create: Bool

    public init(create: Bool = false) {
        self.create = create
    }
}

nonisolated public struct ConfigModelsFileResult: Codable, Sendable {
    public var path: String
    public var exists: Bool
    public var error: String?

    public init(path: String, exists: Bool, error: String? = nil) {
        self.path = path
        self.exists = exists
        self.error = error
    }
}

nonisolated public struct ModelsRefreshParams: Codable, Sendable {
    public var providerId: String?

    public init(providerId: String? = nil) {
        self.providerId = providerId
    }
}

nonisolated public struct ModelsRefreshResult: Codable, Sendable {
    public var models: [BackendModelSummary]

    public init(models: [BackendModelSummary] = []) {
        self.models = models
    }
}

nonisolated public struct PromptsComposeParams: Codable, Sendable {
    public var mixins: [String]
    public var hasReadTool: Bool

    public init(mixins: [String] = [], hasReadTool: Bool = false) {
        self.mixins = mixins
        self.hasReadTool = hasReadTool
    }
}

nonisolated public struct PromptsComposeResult: Codable, Sendable {
    public var prompt: String

    public init(prompt: String) {
        self.prompt = prompt
    }
}

nonisolated public struct CompleteParams: Codable, Sendable {
    public var providerId: String
    public var model: String
    public var system: String?
    public var prompt: String?
    public var messages: [JSONValue]?
    public var maxTokens: Int?
    public var baseUrl: String?
    public var apiKey: String?

    public init(
        providerId: String,
        model: String,
        system: String? = nil,
        prompt: String? = nil,
        messages: [JSONValue]? = nil,
        maxTokens: Int? = nil,
        baseUrl: String? = nil,
        apiKey: String? = nil
    ) {
        self.providerId = providerId
        self.model = model
        self.system = system
        self.prompt = prompt
        self.messages = messages
        self.maxTokens = maxTokens
        self.baseUrl = baseUrl
        self.apiKey = apiKey
    }
}

nonisolated public struct CompleteResult: Codable, Sendable {
    public var text: String?
    public var stopReason: String

    public init(text: String? = nil, stopReason: String) {
        self.text = text
        self.stopReason = stopReason
    }
}

nonisolated public struct ChatParams: Codable, Sendable {
    public var providerId: String
    public var model: String
    public var system: String?
    public var sessionId: String
    public var user: JSONValue
    public var display: [String: JSONValue]?
    public var tools: [WireToolDef]
    public var maxTokens: Int
    public var reasoning: String?
    public var maxIterations: Int
    public var fallback: ModelRef?

    /// Model responses allowed per message sent, never per chat.
    public static let responseLimit = 25

    public init(
        providerId: String,
        model: String,
        system: String? = nil,
        sessionId: String,
        user: JSONValue,
        display: [String: JSONValue]? = nil,
        tools: [WireToolDef] = [],
        maxTokens: Int = 16384,
        reasoning: String? = nil,
        maxIterations: Int = ChatParams.responseLimit,
        fallback: ModelRef? = nil
    ) {
        self.fallback = fallback
        self.providerId = providerId
        self.model = model
        self.system = system
        self.sessionId = sessionId
        self.user = user
        self.display = display
        self.tools = tools
        self.maxTokens = maxTokens
        self.reasoning = reasoning
        self.maxIterations = maxIterations
    }
}

nonisolated public struct ChatFollowUpParams: Codable, Sendable {
    public var sessionId: String
    public var user: JSONValue
    public var display: [String: JSONValue]?

    public init(sessionId: String, user: JSONValue, display: [String: JSONValue]? = nil) {
        self.sessionId = sessionId
        self.user = user
        self.display = display
    }
}

nonisolated public struct ChatFollowUpResult: Codable, Sendable {
    public var queued: Bool
}

/// The send moved to the fallback model. `note` is the line to show on its reply.
nonisolated public struct ChatFallbackParams: Codable, Sendable {
    public var token: String
    public var providerId: String
    public var model: String
    public var note: String
}

nonisolated public struct ChatStoppedParams: Codable, Sendable {
    public var token: String
    public var reason: String
    public var limit: Int
}

nonisolated public struct ChatRetryParams: Codable, Sendable {
    public var token: String
    public var phase: String
}

nonisolated public struct ChatQueueParams: Codable, Sendable {
    public var token: String
    public var followUps: Int
}

nonisolated public struct ChatResult: Codable, Sendable {
    public var stopReason: String

    public init(stopReason: String) {
        self.stopReason = stopReason
    }
}

nonisolated public struct CancelRequestParams: Codable, Sendable {
    public var id: String

    public init(id: String) {
        self.id = id
    }
}

// MARK: - Streaming Notification Payloads

nonisolated public struct ChatDeltaParams: Codable, Sendable {
    public var token: String
    public var text: String

    public init(token: String, text: String) {
        self.token = token
        self.text = text
    }
}

nonisolated public struct ChatThinkingParams: Codable, Sendable {
    public var token: String
    public var text: String

    public init(token: String, text: String) {
        self.token = token
        self.text = text
    }
}

nonisolated public struct ChatToolCallParams: Codable, Sendable {
    public var token: String
    public var callId: String
    public var name: String
    public var args: [String: JSONValue]
    public var done: Bool

    public init(token: String, callId: String, name: String, args: [String: JSONValue], done: Bool) {
        self.token = token
        self.callId = callId
        self.name = name
        self.args = args
        self.done = done
    }
}

nonisolated public struct ChatEntryParams: Codable, Sendable {
    public var token: String
    public var entry: JSONValue

    public init(token: String, entry: JSONValue) {
        self.token = token
        self.entry = entry
    }
}

// MARK: - Reverse Request Payloads

nonisolated public struct ToolExecuteParams: Codable, Sendable {
    public var token: String
    public var callId: String?
    public var name: String
    public var args: [String: JSONValue]

    public init(token: String, callId: String? = nil, name: String, args: [String: JSONValue]) {
        self.token = token
        self.callId = callId
        self.name = name
        self.args = args
    }
}

nonisolated public struct ToolExecuteResult: Codable, Sendable {
    public var content: String
    public var isError: Bool
    public var denied: Bool?

    public init(content: String, isError: Bool = false, denied: Bool? = nil) {
        self.content = content
        self.isError = isError
        self.denied = denied
    }
}

// MARK: - AI Request Config

nonisolated public struct AIRequestConfig: Sendable, Hashable {
    public var providerId: String
    public var model: String
    public var reasoningEffort: String?
    public var thinkingLevel: String? {
        get { reasoningEffort }
        set { reasoningEffort = newValue }
    }
    public var maxTokens: Int?
    /// Takes over a send that `model` fails.
    public var fallback: ModelRef?

    public init(
        providerId: String,
        model: String,
        reasoningEffort: String? = nil,
        thinkingLevel: String? = nil,
        maxTokens: Int? = nil,
        fallback: ModelRef? = nil
    ) {
        self.fallback = fallback
        self.providerId = providerId
        self.model = model
        self.reasoningEffort = thinkingLevel ?? reasoningEffort
        self.maxTokens = maxTokens
    }
}
