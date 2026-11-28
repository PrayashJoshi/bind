import Foundation

/// Observable client catalog mirroring the backend's provider and model registry.
///
/// `providers/list` is the single source of truth; this catalog caches the snapshot
/// for synchronous SwiftUI views and routes mutations back through `NodeBackend`.
@MainActor
@Observable
public final class AIProviderCatalog {
    public static let shared = AIProviderCatalog()

    private static let selectedProviderKey = "bind.ai.selectedProviderId"
    private static let selectedModelKey = "bind.ai.selectedModelId"
    private static let selectedThinkingLevelKey = "bind.ai.selectedThinkingLevel"
    private static let fallbackEnabledKey = "bind.ai.fallbackEnabled"
    private static let fallbackProviderKey = "bind.ai.fallbackProviderId"
    private static let fallbackModelKey = "bind.ai.fallbackModelId"

    private let defaults: UserDefaults

    public private(set) var providers: [BackendProviderSummary] = []
    public private(set) var isLoading = false
    public private(set) var backendError: String?

    public var selectedProviderId: String? {
        didSet {
            defaults.set(selectedProviderId, forKey: Self.selectedProviderKey)
        }
    }

    public var selectedModelId: String? {
        didSet {
            defaults.set(selectedModelId, forKey: Self.selectedModelKey)
        }
    }

    public var selectedThinkingLevel: String = "medium" {
        didSet {
            defaults.set(selectedThinkingLevel, forKey: Self.selectedThinkingLevelKey)
        }
    }

    public var isFallbackEnabled: Bool = false {
        didSet {
            defaults.set(isFallbackEnabled, forKey: Self.fallbackEnabledKey)
        }
    }

    /// Kept while the setting is off, so turning it on again doesn't ask twice.
    public var fallbackModel: ModelRef? {
        didSet {
            defaults.set(fallbackModel?.providerId, forKey: Self.fallbackProviderKey)
            defaults.set(fallbackModel?.model, forKey: Self.fallbackModelKey)
        }
    }

    public init(defaults: UserDefaults = .standard, providers: [BackendProviderSummary] = []) {
        self.defaults = defaults
        self.providers = providers
        self.selectedProviderId = defaults.string(forKey: Self.selectedProviderKey)
        self.selectedModelId = defaults.string(forKey: Self.selectedModelKey)
        self.selectedThinkingLevel = defaults.string(forKey: Self.selectedThinkingLevelKey) ?? "medium"
        self.isFallbackEnabled = defaults.bool(forKey: Self.fallbackEnabledKey)
        if let providerId = defaults.string(forKey: Self.fallbackProviderKey),
           let model = defaults.string(forKey: Self.fallbackModelKey) {
            self.fallbackModel = ModelRef(providerId: providerId, model: model)
        }
    }

    /// Resets the sidecar process and re-queries available providers.
    public func retryBackend() async {
        _ = await NodeBackend.shared.restart()
        await refresh()
    }

    // MARK: - Queries

    public func provider(for id: String) -> BackendProviderSummary? {
        providers.first { $0.id == id }
    }

    public var configuredProviders: [BackendProviderSummary] {
        providers.filter { $0.auth.configured && !$0.models.isEmpty }
    }

    public var unconfiguredProviders: [BackendProviderSummary] {
        providers.filter { !($0.auth.configured && !$0.models.isEmpty) }
    }

    public var availableModels: [(provider: BackendProviderSummary, model: BackendModelSummary)] {
        configuredProviders.flatMap { provider in
            provider.models.map { (provider: provider, model: $0) }
        }
    }

    public func resolvedProviderId(preferred: String?) -> String {
        if let preferred, provider(for: preferred)?.auth.configured == true {
            return preferred
        }
        return configuredProviders.first?.id ?? preferred ?? "openai"
    }

    public func resolvedModelId(providerId: String, preferred: String?) -> String {
        guard let info = provider(for: providerId) else {
            return preferred ?? ""
        }
        if let preferred, !preferred.isEmpty, info.models.contains(where: { $0.id == preferred }) {
            return preferred
        }
        return info.defaultModel ?? info.models.first?.id ?? preferred ?? ""
    }

    public func modelInfo(providerId: String, modelId: String) -> BackendModelSummary? {
        provider(for: providerId)?.models.first { $0.id == modelId }
    }

    /// The default model as it resolves today.
    public var defaultModel: ModelRef {
        let providerId = resolvedProviderId(preferred: selectedProviderId)
        return ModelRef(providerId: providerId, model: resolvedModelId(providerId: providerId, preferred: selectedModelId))
    }

    public func setDefaultModel(_ ref: ModelRef) {
        selectedProviderId = ref.providerId
        selectedModelId = ref.model
    }

    /// "Provider — Model", for the model menus.
    public func label(for ref: ModelRef) -> String {
        let providerName = provider(for: ref.providerId)?.name ?? ref.providerId
        let modelName = modelInfo(providerId: ref.providerId, modelId: ref.model)?.name ?? ref.model
        return "\(providerName) — \(modelName)"
    }

    /// True when the model is listed and its provider is set up.
    public func isUsable(_ ref: ModelRef) -> Bool {
        guard let info = provider(for: ref.providerId), info.auth.configured else { return false }
        return info.models.contains { $0.id == ref.model }
    }

    /// The model a message goes to, and the one that takes over if it fails.
    public func chatModels() -> (primary: ModelRef, fallback: ModelRef?) {
        let fallback = isFallbackEnabled ? fallbackModel.flatMap { isUsable($0) ? $0 : nil } : nil
        // The default's provider lost its key: the chosen fallback stands in before any other provider.
        if let fallback, let selectedProviderId, provider(for: selectedProviderId)?.auth.configured != true {
            return (fallback, nil)
        }
        let primary = defaultModel
        return (primary, fallback == primary ? nil : fallback)
    }

    // MARK: - Refresh

    public func refresh() async {
        isLoading = true
        defer { isLoading = false }
        do {
            let result = try await NodeBackend.shared.call(
                RPCMethod.providersList,
                params: ProvidersListParams(),
                as: ProvidersListResult.self
            )
            self.providers = result.providers
            self.backendError = nil
        } catch {
            self.backendError = error.localizedDescription
        }
    }

    // MARK: - Mutations

    @discardableResult
    private func mutate<P: Encodable & Sendable>(_ method: String, _ params: P) async -> String? {
        do {
            try await NodeBackend.shared.call(method, params: params)
            await refresh()
            return nil
        } catch {
            return error.localizedDescription
        }
    }

    public func setAPIKey(_ key: String, providerId: String, slot: APIKeySlot = .primary) async -> String? {
        await mutate(
            RPCMethod.credentialsSet,
            CredentialsSetParams(providerId: providerId, apiKey: key, slot: slot)
        )
    }

    public func deleteCredential(providerId: String, slot: APIKeySlot = .primary) async -> String? {
        await mutate(
            RPCMethod.credentialsDelete,
            CredentialsDeleteParams(providerId: providerId, slot: slot)
        )
    }

    public func setBaseUrl(_ baseUrl: String?, providerId: String) async -> String? {
        await mutate(
            RPCMethod.configSetBaseUrl,
            ConfigSetBaseUrlParams(providerId: providerId, baseUrl: baseUrl)
        )
    }

    public func setLocalUrl(_ baseUrl: String, providerId: String) async -> String? {
        if let error = await mutate(
            RPCMethod.configSetLocalUrl,
            ConfigSetLocalUrlParams(providerId: providerId, baseUrl: baseUrl)
        ) {
            return error
        }
        return await refreshModels(providerId: providerId)
    }

    public func refreshModels(providerId: String? = nil) async -> String? {
        await mutate(
            RPCMethod.modelsRefresh,
            ModelsRefreshParams(providerId: providerId)
        )
    }

    /// Adds a custom OpenAI-compatible provider. Returns its id, or the backend's message.
    public func addCustomProvider(
        name: String,
        baseUrl: String,
        models: [String],
        apiKey: String?,
        backupApiKey: String? = nil
    ) async -> Result<String, Error> {
        do {
            let result = try await NodeBackend.shared.call(
                RPCMethod.customProvidersSave,
                params: CustomProviderSaveParams(
                    name: name,
                    baseUrl: baseUrl,
                    models: models,
                    apiKey: apiKey,
                    backupApiKey: backupApiKey
                ),
                as: CustomProviderSaveResult.self
            )
            await refresh()
            return .success(result.id)
        } catch {
            return .failure(error)
        }
    }

    /// Removes a custom provider. If it was active, the selection is cleared so the
    /// default provider resolves again instead of keeping a deleted id in UserDefaults.
    public func deleteCustomProvider(id: String) async -> String? {
        let error = await mutate(RPCMethod.customProvidersDelete, CustomProviderDeleteParams(id: id))
        if error == nil, selectedProviderId == id {
            selectedProviderId = nil
            selectedModelId = nil
        }
        if error == nil, fallbackModel?.providerId == id {
            fallbackModel = nil
        }
        return error
    }

    public func modelsFile(create: Bool = false) async -> ConfigModelsFileResult? {
        try? await NodeBackend.shared.call(
            RPCMethod.configModelsFile,
            params: ConfigModelsFileParams(create: create),
            as: ConfigModelsFileResult.self
        )
    }

    public static func apiKey(for providerId: String) async -> String? {
        let result = try? await NodeBackend.shared.call(
            RPCMethod.credentialsGet,
            params: CredentialsGetParams(providerId: providerId),
            as: CredentialsGetResult.self
        )
        guard let key = result?.apiKey, !key.isEmpty, key != "local" else {
            return nil
        }
        return key
    }
}
