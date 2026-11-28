import Foundation
import Testing
@testable import Bind

@MainActor
struct ActivityTrackerTests {
    private func waitUntil(_ cond: () -> Bool) async {
        for _ in 0..<300 where !cond() { try? await Task.sleep(for: .milliseconds(10)) }
    }

    @Test func appearsOnlyAfterDelayAndFadesAfterFinish() async throws {
        let t = ActivityTracker(showDelay: .milliseconds(150), hideDelay: .milliseconds(150))
        t.update(.indexing, label: "Indexing", done: 1, total: 10)
        #expect(!t.isShown)                                         // short bursts never flash
        await waitUntil { t.isShown }
        #expect(t.isShown && t.display?.text == "Indexing 1 / 10")
        t.update(.indexing, label: "Indexing", done: 5, total: 10)
        #expect(t.display?.fraction == 0.5)
        t.finish(.indexing)
        #expect(t.isShown)                                          // lingers briefly
        await waitUntil { !t.isShown }
        #expect(!t.isShown && t.display == nil)
    }

    @Test func shortWorkNeverShows() async throws {
        let t = ActivityTracker(showDelay: .milliseconds(80), hideDelay: .milliseconds(10))
        t.update(.importing, label: "Importing 2 files")
        t.finish(.importing)
        try await Task.sleep(for: .milliseconds(150))
        #expect(!t.isShown && t.display == nil)
    }

    @Test func importingTakesPrecedenceThenIndexingResumes() {
        let t = ActivityTracker(showDelay: .seconds(10), hideDelay: .milliseconds(10))
        t.update(.indexing, label: "Indexing", done: 2, total: 9)
        t.update(.importing, label: "Importing 3 files")
        #expect(t.display?.label == "Importing 3 files")
        t.finish(.importing)
        #expect(t.display?.label == "Indexing")
        t.finish(.indexing)
    }
}
