import Foundation
import Testing
@testable import Bind

struct ActivityLogTests {
    private func makeStoreWithSource() async throws -> (BindMetadataStore, UUID) {
        let store = BindMetadataStore(inMemory: true)
        let id = UUID()
        try await store.insertTestSource(id: id)
        return (store, id)
    }

    @Test func aBatchIsWrittenOnce() async throws {
        let (store, id) = try await makeStoreWithSource()
        let log = ActivityLog(store: store, flushDelay: .seconds(60))
        for _ in 0..<3 { log.record(.asked, sourceID: id) }
        await log.flush()
        await log.flush()
        #expect(try await store.events().count == 3)
    }

    @Test func droppingTheLogLosesOnlyTheBuffer() async throws {
        let (store, id) = try await makeStoreWithSource()
        var log: ActivityLog? = ActivityLog(store: store, flushDelay: .seconds(60))
        log?.record(.asked, sourceID: id)
        await log?.flush()
        log?.record(.asked, sourceID: id)
        log = nil
        #expect(try await store.events().count == 1)
    }

    @Test func tenSettlesInAMinuteAreOneEditedRow() async throws {
        let (store, id) = try await makeStoreWithSource()
        let clock = TestClock()
        let log = ActivityLog(store: store, flushDelay: .seconds(60), now: { clock.now })
        for _ in 0..<10 {
            log.record(.edited, sourceID: id)
            clock.advance(6)
        }
        await log.flush()
        #expect(try await store.events(kinds: [.edited]).count == 1)
        clock.advance(600)
        log.record(.edited, sourceID: id)
        await log.flush()
        #expect(try await store.events(kinds: [.edited]).count == 2)
    }

    @Test func deletingASourceRemovesItsEvents() async throws {
        let (store, id) = try await makeStoreWithSource()
        try await store.appendEvents([ActivityEventRecord(kind: .opened, sourceID: id)])
        try await store.deleteDocument(id: id)
        #expect(try await store.events().isEmpty)
    }

    @Test func anEventForAGoneSourceDoesNotFailItsBatch() async throws {
        let (store, id) = try await makeStoreWithSource()
        try await store.appendEvents([
            ActivityEventRecord(kind: .opened, sourceID: UUID()),
            ActivityEventRecord(kind: .opened, sourceID: id),
        ])
        #expect(try await store.events().count == 1)
    }

    @Test func sourcesTouchedReturnsEachOnceWithTheLatestTime() async throws {
        let (store, id) = try await makeStoreWithSource()
        let early = Date(timeIntervalSince1970: 1_000_000)
        let late = early.addingTimeInterval(500)
        try await store.appendEvents([
            ActivityEventRecord(time: early, kind: .opened, sourceID: id),
            ActivityEventRecord(time: late, kind: .edited, sourceID: id),
        ])
        let touched = try await store.sourcesTouched(since: early.addingTimeInterval(-1))
        #expect(touched.count == 1)
        #expect(abs(touched[0].latest.timeIntervalSince(late)) < 0.01)
        #expect(try await store.sourcesTouched(since: late.addingTimeInterval(1)).isEmpty)
        #expect(try await store.sourcesTouched(since: early, kinds: [.marked]).isEmpty)
    }

    @Test func anUnknownKindIsKept() async throws {
        let store = BindMetadataStore(inMemory: true)
        try await store.appendEvents([ActivityEventRecord(kind: .unknown("future_kind"))])
        #expect(try await store.events().first?.kind == .unknown("future_kind"))
    }
}

/// A settable clock for time-spaced behaviour.
final class TestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var current = Date(timeIntervalSince1970: 2_000_000_000)
    var now: Date { lock.withLock { current } }
    func advance(_ seconds: TimeInterval) { lock.withLock { current += seconds } }
}

extension BindMetadataStore {
    /// A managed note row, for tests that only need a source to point at.
    func insertTestSource(id: UUID, name: String = "Note") async throws {
        _ = try await createDocument(BindDocumentRecord(id: id, name: name))
    }
}
