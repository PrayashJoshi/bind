import Foundation
import Testing
@testable import Bind

struct UnderstandingStoreTests {
    @Test func anObservationMustCiteRealEvidence() async throws {
        let store = BindMetadataStore(inMemory: true)
        let topic = try await store.resolveOrCreateTopic(name: "Recursion")
        await #expect(throws: UnderstandingError.noEvidenceCited) {
            try await store.observe(topicID: topic.id, kind: .note, text: "x", evidenceIDs: [])
        }
        await #expect(throws: UnderstandingError.unknownEvidence([999])) {
            try await store.observe(topicID: topic.id, kind: .note, text: "x", evidenceIDs: [999])
        }
    }

    @Test func casingAndSpacesResolveToOneTopic() async throws {
        let store = BindMetadataStore(inMemory: true)
        let a = try await store.resolveOrCreateTopic(name: "Recursion")
        let b = try await store.resolveOrCreateTopic(name: "recursion ")
        #expect(a.id == b.id)
        #expect(try await store.topics().count == 1)
    }

    @Test func accuracyUsesOnlyGradedRowsAndExplainCountsAsSeen() async throws {
        let store = BindMetadataStore(inMemory: true)
        let topic = try await store.resolveOrCreateTopic(name: "T")
        try await store.recordEvidence(EvidenceRecord(topicID: topic.id, kind: .practice, outcome: 1, grader: .rule))
        try await store.recordEvidence(EvidenceRecord(topicID: topic.id, kind: .practice, outcome: 0, grader: .model))
        try await store.recordEvidence(EvidenceRecord(topicID: topic.id, kind: .explain))
        let state = try #require(try await store.state(topicID: topic.id))
        #expect(state.attempts == 3)
        #expect(state.accuracy == 0.5)
    }

    @Test func accuracyLooksAtTheLastTen() async throws {
        let store = BindMetadataStore(inMemory: true)
        let topic = try await store.resolveOrCreateTopic(name: "T")
        for i in 0..<15 {
            try await store.recordEvidence(EvidenceRecord(time: Date(timeIntervalSince1970: Double(1_000 + i)), topicID: topic.id, kind: .practice, outcome: i < 5 ? 0 : 1, grader: .rule))
        }
        #expect(try await store.state(topicID: topic.id)?.accuracy == 1)
    }

    @Test func calibrationGapIsConfidenceMinusOutcome() async throws {
        let store = BindMetadataStore(inMemory: true)
        let topic = try await store.resolveOrCreateTopic(name: "T")
        for _ in 0..<3 {
            try await store.recordEvidence(EvidenceRecord(topicID: topic.id, kind: .probe, outcome: 0, grader: .rule, confidence: 0.9))
        }
        // No confidence: not part of the gap.
        try await store.recordEvidence(EvidenceRecord(topicID: topic.id, kind: .probe, outcome: 1, grader: .rule))
        let gap = try #require(try await store.state(topicID: topic.id)?.calibrationGap)
        #expect(abs(gap - 0.9) < 0.0001)
    }

    @Test func aSupersededObservationIsNotReturnedByDefault() async throws {
        let store = BindMetadataStore(inMemory: true)
        let topic = try await store.resolveOrCreateTopic(name: "T")
        let evidence = try await store.recordEvidence(EvidenceRecord(topicID: topic.id, kind: .probe, outcome: 0, grader: .rule))
        let first = try await store.observe(topicID: topic.id, kind: .misconception, text: "old", evidenceIDs: [evidence.id!])
        try await store.observe(topicID: topic.id, kind: .strength, text: "new", evidenceIDs: [evidence.id!], supersedes: first.id)
        #expect(try await store.observations(topicID: topic.id).map(\.text) == ["new"])
        #expect(try await store.observations(topicID: topic.id, includeSuperseded: true).count == 2)
    }

    @Test func evidenceWritesAnEventAndFindsItsSource() async throws {
        let store = BindMetadataStore(inMemory: true)
        let source = UUID()
        try await store.insertTestSource(id: source)
        let topic = try await store.resolveOrCreateTopic(name: "T")
        let anchor = Anchor(sourceID: source, selectors: [.textPosition(start: 1, end: 5)])
        try await store.recordEvidence(EvidenceRecord(topicID: topic.id, kind: .practice, outcome: 1, grader: .rule, sourceID: source, anchor: anchor))
        #expect(try await store.events(kinds: [.evidenceRecorded]).count == 1)
        #expect(try await store.state(forSources: [source]).map(\.topicID) == [topic.id])
        #expect(try await store.evidence(topicID: topic.id).first?.anchor == anchor)
    }

    @Test func aTopicsEvidenceDeletesInOneCall() async throws {
        let store = BindMetadataStore(inMemory: true)
        let topic = try await store.resolveOrCreateTopic(name: "T")
        let evidence = try await store.recordEvidence(EvidenceRecord(topicID: topic.id, kind: .probe, outcome: 1, grader: .rule))
        try await store.observe(topicID: topic.id, kind: .note, text: "x", evidenceIDs: [evidence.id!])
        try await store.deleteEvidence(topicID: topic.id)
        #expect(try await store.evidence(topicID: topic.id).isEmpty)
        #expect(try await store.observations(topicID: topic.id, includeSuperseded: true).isEmpty)
    }
}
