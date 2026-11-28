import Foundation
import Testing
@testable import Bind

@MainActor
struct ModelFallbackTests {
    private let main = ModelRef(providerId: "openai", model: "gpt-4o")
    private let spare = ModelRef(providerId: "google", model: "gemini-flash-latest")

    private func provider(_ ref: ModelRef, configured: Bool = true) -> BackendProviderSummary {
        BackendProviderSummary(
            id: ref.providerId,
            name: ref.providerId.capitalized,
            models: [BackendModelSummary(id: ref.model, name: ref.model, reasoning: true, contextWindow: 128_000, maxTokens: 16_384, vision: false)],
            auth: BackendProviderAuth(kind: "api-key", oauthAvailable: false, configured: configured),
            isLocal: false,
            custom: false
        )
    }

    private func makeDefaults() throws -> (UserDefaults, String) {
        let suite = "bind-fallback-tests-\(UUID().uuidString)"
        return (try #require(UserDefaults(suiteName: suite)), suite)
    }

    private func catalog(_ defaults: UserDefaults, mainConfigured: Bool = true, spareConfigured: Bool = true) -> AIProviderCatalog {
        let catalog = AIProviderCatalog(
            defaults: defaults,
            providers: [provider(main, configured: mainConfigured), provider(spare, configured: spareConfigured)]
        )
        catalog.setDefaultModel(main)
        return catalog
    }

    @Test func fallbackIsSentOnlyWhenItIsOnAndUsable() throws {
        let (defaults, suite) = try makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let catalog = catalog(defaults)
        catalog.fallbackModel = spare
        #expect(catalog.chatModels().fallback == nil, "off by default")

        catalog.isFallbackEnabled = true
        #expect(catalog.chatModels().primary == main)
        #expect(catalog.chatModels().fallback == spare)

        catalog.fallbackModel = main
        #expect(catalog.chatModels().fallback == nil, "the default model is no fallback for itself")

        catalog.fallbackModel = ModelRef(providerId: "google", model: "retired-model")
        #expect(catalog.chatModels().fallback == nil, "an unlisted model is not sent")
    }

    @Test func anUnconfiguredFallbackIsNotSent() throws {
        let (defaults, suite) = try makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let catalog = catalog(defaults, spareConfigured: false)
        catalog.fallbackModel = spare
        catalog.isFallbackEnabled = true
        #expect(catalog.chatModels().fallback == nil)
    }

    @Test func theFallbackStandsInWhenTheDefaultProviderHasNoKey() throws {
        let (defaults, suite) = try makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let catalog = catalog(defaults, mainConfigured: false)
        catalog.fallbackModel = spare
        catalog.isFallbackEnabled = true
        #expect(catalog.chatModels().primary == spare)
        #expect(catalog.chatModels().fallback == nil)
        #expect(catalog.selectedProviderId == main.providerId, "the chosen default is kept")
    }

    @Test func theChoiceSurvivesARelaunch() throws {
        let (defaults, suite) = try makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let first = catalog(defaults)
        first.fallbackModel = spare
        first.isFallbackEnabled = true

        let second = AIProviderCatalog(defaults: defaults)
        #expect(second.isFallbackEnabled)
        #expect(second.fallbackModel == spare)
    }

    @Test func aReloadedFallbackReplyKeepsItsNoteAndDropsTheFailedAttempt() throws {
        let jsonl = """
        {"type":"message","id":"u1","message":{"role":"user","content":[{"type":"text","text":"hi"}],"timestamp":1}}
        {"type":"message","id":"a1","message":{"role":"assistant","content":[],"stopReason":"error","errorMessage":"503: unavailable","timestamp":2}}
        {"type":"message","id":"a2","message":{"role":"assistant","content":[{"type":"text","text":"hello"}],"stopReason":"stop","timestamp":3}}
        {"type":"custom","customType":"bind.display","id":"c1","data":{"targetId":"a2","metadata":{"modelNote":"A failed. B answered instead."}}}
        """
        let turns = PiSession.turns(from: try PiSession.read(from: Data(jsonl.utf8)))
        #expect(turns.map(\.content) == ["hi", "hello"])
        #expect(turns.last?.error == nil)
        #expect(turns.last?.modelNote == "A failed. B answered instead.")
    }

    @Test func theNoteIsShownAboveItsReply() {
        var turn = Turn(role: .assistant, content: "hello")
        turn.modelNote = "A failed. B answered instead."
        let items = ChatDisplayItem.build(from: [turn], isStreaming: false)
        #expect(items.count == 2)
        guard case .notice(_, let text) = items.first, case .turn = items.last else {
            Issue.record("expected a notice, then the reply")
            return
        }
        #expect(text == turn.modelNote)
    }

    @Test func requestsCarryTheFallbackAndTheKeySlot() throws {
        let chat = ChatParams(providerId: "openai", model: "m", sessionId: "s", user: .object([:]), fallback: spare)
        let decoded = try JSONDecoder().decode(ChatParams.self, from: JSONEncoder().encode(chat))
        #expect(decoded.fallback == spare)

        let key = try JSONEncoder().encode(CredentialsSetParams(providerId: "openai", apiKey: "k", slot: .backup))
        #expect(try JSONDecoder().decode(CredentialsSetParams.self, from: key).slot == .backup)
    }
}
