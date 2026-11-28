import Foundation
import Testing
@testable import Bind

/// Counts requests, and can hold one open until released.
private actor MockDigestModel {
    var requests = 0
    private var gate: CheckedContinuation<Void, Never>?
    private var holds = false

    func hold() { holds = true }

    func release() {
        holds = false
        gate?.resume()
        gate = nil
    }

    func reply() async -> SourceDigestService.Response {
        requests += 1
        let text = "summary \(requests)"
        if holds { await withCheckedContinuation { gate = $0 } }
        return .init(summary: text, topics: ["Recursion", "recursion "], model: "mock/1")
    }
}

private final class FingerprintBox: @unchecked Sendable {
    private let lock = NSLock()
    private var value = "f1"
    var current: String {
        get { lock.withLock { value } }
        set { lock.withLock { value = newValue } }
    }
}

struct SourceDigestServiceTests {
    private func make(opened: Bool = true) async throws -> (BindMetadataStore, UUID, MockDigestModel, FingerprintBox, SourceDigestService) {
        let store = BindMetadataStore(inMemory: true)
        let id = UUID()
        try await store.insertTestSource(id: id)
        if opened { try await store.markOpened(sourceID: id) }
        let mock = MockDigestModel()
        let box = FingerprintBox()
        let service = SourceDigestService(
            store: store,
            loadInput: { _ in .init(fingerprint: box.current, text: "text") },
            model: { _ in await mock.reply() },
            settleDelay: .milliseconds(20)
        )
        return (store, id, mock, box, service)
    }

    private func waitFor(_ condition: () async -> Bool) async {
        for _ in 0..<400 {
            if await condition() { return }
            try? await Task.sleep(for: .milliseconds(5))
        }
    }

    @Test func anUnchangedFingerprintMakesNoRequest() async throws {
        let (store, id, mock, _, service) = try await make()
        await service.sourceSettled(id)
        await waitFor { (try? await store.digest(sourceID: id)) != nil }
        await service.sourceSettled(id)
        try await Task.sleep(for: .milliseconds(120))
        #expect(await mock.requests == 1)
    }

    @Test func aNeverOpenedSourceMakesNoRequest() async throws {
        let (_, id, mock, _, service) = try await make(opened: false)
        await service.sourceSettled(id)
        try await Task.sleep(for: .milliseconds(120))
        #expect(await mock.requests == 0)
    }

    @Test func twoSettlesInQuickSuccessionMakeOneRequest() async throws {
        let (store, id, mock, _, service) = try await make()
        await service.sourceSettled(id)
        await service.sourceSettled(id)
        await waitFor { (try? await store.digest(sourceID: id)) != nil }
        try await Task.sleep(for: .milliseconds(60))
        #expect(await mock.requests == 1)
    }

    @Test func aChangeDuringARequestDropsTheStaleResult() async throws {
        let (store, id, mock, box, service) = try await make()
        await mock.hold()
        await service.sourceSettled(id)
        await waitFor { await mock.requests == 1 }

        box.current = "f2"
        await service.sourceSettled(id)
        await mock.release()
        await waitFor { (try? await store.digest(sourceID: id))?.fingerprint == "f2" }

        let digest = try await store.digest(sourceID: id)
        #expect(digest?.fingerprint == "f2")
        #expect(digest?.summary == "summary 2")
    }

    @Test func topicsGoThroughTheResolver() async throws {
        let (store, id, _, _, service) = try await make()
        await service.sourceSettled(id)
        await waitFor { (try? await store.digest(sourceID: id)) != nil }
        #expect(try await store.topics().count == 1)
        #expect(try await store.digest(sourceID: id)?.topicIDs.count == 2)
    }
}
