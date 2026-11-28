import Foundation
import Testing
@testable import Bind

struct MemoryStoreTests {
    private func fact(_ text: String, status: MemoryStatus = .active, at seconds: TimeInterval = 0, kind: MemoryKind = .fact, supersedes: UUID? = nil) -> MemoryItemRecord {
        MemoryItemRecord(kind: kind, text: text, author: .agent, status: status, supersedesID: supersedes, createdAt: Date(timeIntervalSince1970: 1_000_000 + seconds))
    }

    @Test func aSupersedingItemHidesTheOldOneAndKeepsIt() async throws {
        let store = BindMetadataStore(inMemory: true)
        let old = try await store.addMemory(fact("old preference"))
        try await store.addMemory(fact("new preference", at: 10, supersedes: old.id))
        let rendered = try await store.renderedMemory()
        #expect(!rendered.text.contains("old preference"))
        #expect(rendered.text.contains("new preference"))
        let all = try await store.memoryItems(scope: .global)
        #expect(all.count == 2)
        #expect(all.first { $0.id == old.id }?.status == .superseded)
    }

    @Test func theRenderRespectsTheBudgetAndReportsTheRemainder() async throws {
        let store = BindMetadataStore(inMemory: true)
        for i in 0..<5 { try await store.addMemory(fact(String(repeating: "x", count: 100) + "\(i)", at: Double(i))) }
        let rendered = try await store.renderedMemory(budget: 60)
        #expect(rendered.text.split(separator: "\n").count == 2)
        #expect(rendered.leftOut == 3)
        #expect(rendered.text.contains("x4"))
    }

    @Test func instructionsComeFirstThenNewest() async throws {
        let store = BindMetadataStore(inMemory: true)
        try await store.addMemory(fact("older fact", at: 0))
        try await store.addMemory(fact("newer fact", at: 20))
        try await store.addMemory(fact("an instruction", at: 10, kind: .instruction))
        let lines = try await store.renderedMemory().text.split(separator: "\n").map(String.init)
        #expect(lines.map { $0.replacingOccurrences(of: #"\[[0-9a-f]{8}\] "#, with: "", options: .regularExpression) } == ["- an instruction", "- newer fact", "- older fact"])
    }

    @Test func aProposedItemIsNeverRendered() async throws {
        let store = BindMetadataStore(inMemory: true)
        try await store.addMemory(fact("waiting", status: .proposed))
        #expect(try await store.renderedMemory().text.isEmpty)
    }

    @Test func anotherGoalsItemsStayOut() async throws {
        let store = BindMetadataStore(inMemory: true)
        var item = fact("goal item")
        let goal = UUID()
        item.scope = .goal(goal)
        try await store.addMemory(item)
        #expect(try await store.renderedMemory().text.isEmpty)
        #expect(try await store.renderedMemory(goalID: UUID()).text.isEmpty)
        #expect(try await store.renderedMemory(goalID: goal).text.contains("goal item"))
    }

    @Test func everyChangeWritesAnEvent() async throws {
        let store = BindMetadataStore(inMemory: true)
        let item = try await store.addMemory(fact("a"))
        #expect(try await store.events(kinds: [.memoryChanged]).first?.ref == item.id.uuidString)
    }

    @Test func theToolRefusesBadInputNamingValidValues() async throws {
        let store = BindMetadataStore(inMemory: true)
        let tool = UpdateMemoryTool(store: store, userAsked: true)
        let context = ToolExecutionContext()
        let badKind = try await tool.execute(input: ["action": "add", "scope": "global", "kind": "opinion", "text": "x"], context: context)
        #expect(badKind.isError && badKind.content.contains("instruction"))
        let badScope = try await tool.execute(input: ["action": "add", "scope": "project:1", "kind": "fact", "text": "x"], context: context)
        #expect(badScope.isError && badScope.content.contains("global"))
        let long = String(repeating: "y", count: 281)
        let tooLong = try await tool.execute(input: ["action": "add", "scope": "global", "kind": "fact", "text": .string(long)], context: context)
        #expect(tooLong.isError && tooLong.content.contains("280"))
        #expect(try await store.memoryItems(scope: .global).isEmpty)
    }

    @Test func detectsAnExplicitRequestToChangeMemory() {
        for asked in ["Please remember I prefer metric", "From now on, be brief", "add to my preferences that units are inches",
                      "I no longer want metric units", "forget what I said about units", "add it to memory",
                      "save this fact to your memory", "remove all existing preferences", "clear your memory"] {
            #expect(UpdateMemoryTool.messageAsksToRemember(asked), "\(asked)")
        }
        for topic in ["What does this page say?", "what papers cover sleep and memory?", "add sleep and memory to the outline",
                      "what is the role of REM in memory?"] {
            #expect(!UpdateMemoryTool.messageAsksToRemember(topic), "\(topic)")
        }
    }

    private func ref(_ store: BindMetadataStore, _ text: String) async throws -> String {
        let rendered = try await store.renderedMemory().text
        let line = try #require(rendered.split(separator: "\n").first { $0.hasSuffix(text) })
        return String(line.dropFirst(3).prefix(8))
    }

    @Test func replacingRetiresEveryConflictingItemAtOnce() async throws {
        let store = BindMetadataStore(inMemory: true)
        try await store.addMemory(fact("metric units", kind: .instruction))
        try await store.addMemory(fact("only centimeters", at: 1, kind: .instruction))
        try await store.addMemory(fact("likes brevity", at: 2, kind: .instruction))
        let tool = UpdateMemoryTool(store: store, userAsked: true)
        let refs = try await ref(store, "metric units") + ", " + ref(store, "only centimeters")
        let output = try await tool.execute(input: ["action": "replace", "ref": .string(refs), "text": "American units"], context: ToolExecutionContext())
        #expect(!output.isError)
        #expect(try await store.globalMemoryLines() == ["American units", "likes brevity"])
        let items = try await store.memoryItems(scope: .global)
        #expect(items.first { $0.text == "American units" }?.kind == .instruction)
        #expect(items.filter { $0.status == .superseded }.count == 2)
    }

    @Test func removingForgetsAndAnUnknownRefChangesNothing() async throws {
        let store = BindMetadataStore(inMemory: true)
        try await store.addMemory(fact("keep me"))
        try await store.addMemory(fact("drop me", at: 1))
        let tool = UpdateMemoryTool(store: store, userAsked: true)
        let unknown = try await tool.execute(input: ["action": "replace", "ref": "deadbeef", "text": "new"], context: ToolExecutionContext())
        #expect(unknown.isError && unknown.content.contains("deadbeef"))
        #expect(try await store.globalMemoryLines().count == 2)
        let removed = try await tool.execute(input: ["action": "remove", "ref": .string(try await ref(store, "drop me"))], context: ToolExecutionContext())
        #expect(!removed.isError)
        #expect(try await store.globalMemoryLines() == ["keep me"])
    }

    @Test func addingTheSameTextTwiceSavesItOnce() async throws {
        let store = BindMetadataStore(inMemory: true)
        let tool = UpdateMemoryTool(store: store, userAsked: true)
        _ = try await tool.execute(input: ["action": "add", "text": "be brief"], context: ToolExecutionContext())
        _ = try await tool.execute(input: ["action": "add", "text": "be brief"], context: ToolExecutionContext())
        #expect(try await store.globalMemoryLines() == ["be brief"])
    }

    @Test func editingThePlainTextTouchesOnlyWhatChanged() async throws {
        let store = BindMetadataStore(inMemory: true)
        let kept = try await store.addMemory(fact("kept"))
        try await store.addMemory(fact("removed", at: 1))
        let before = try await store.globalMemoryLines()
        try await store.addMemory(fact("saved by the agent meanwhile", at: 2))

        try await store.editGlobalMemory(from: before, to: ["first new", "second new", "", "kept"])

        let lines = try await store.globalMemoryLines()
        #expect(lines == ["first new", "second new", "saved by the agent meanwhile", "kept"])
        #expect(try await store.memoryItems(scope: .global).first { $0.text == "kept" }?.id == kept.id)
    }

    @Test func anOverlongLineIsRefusedByNumber() async {
        let store = BindMetadataStore(inMemory: true)
        await #expect(throws: MemoryError.lineTooLong(line: 2, length: 281)) {
            try await store.editGlobalMemory(from: [], to: ["ok", String(repeating: "y", count: 281)])
        }
        #expect((try? await store.globalMemoryLines())?.isEmpty == true)
    }
}
