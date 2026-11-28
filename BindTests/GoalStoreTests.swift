import Foundation
import Testing
@testable import Bind

struct GoalStoreTests {
    private let context = ToolExecutionContext(sessionId: UUID())

    @Test func aFolderMemberIncludesAFileAddedLater() async throws {
        let store = BindMetadataStore(inMemory: true)
        let parent = try await store.createFolder(BindFolderRecord(name: "p")).id
        let child = try await store.createFolder(BindFolderRecord(name: "c", parentFolderID: parent)).id
        let goal = try await store.createGoal(GoalRecord(title: "G"))
        try await store.addGoalMember(goalID: goal.id, kind: .folder, memberID: parent)
        #expect(try await store.goalSourceIDs(goal.id).isEmpty)
        let doc = try await store.createDocument(BindDocumentRecord(name: "late", folderID: child))
        #expect(try await store.goalSourceIDs(goal.id) == [doc.id])
    }

    @Test func aFileInTwoGoalsAppearsInBoth() async throws {
        let store = BindMetadataStore(inMemory: true)
        let doc = try await store.createDocument(BindDocumentRecord(name: "shared"))
        let a = try await store.createGoal(GoalRecord(title: "A"))
        let b = try await store.createGoal(GoalRecord(title: "B"))
        try await store.addGoalMember(goalID: a.id, kind: .source, memberID: doc.id)
        try await store.addGoalMember(goalID: b.id, kind: .source, memberID: doc.id)
        #expect(try await store.goalSourceIDs(a.id) == [doc.id])
        #expect(try await store.goalSourceIDs(b.id) == [doc.id])
    }

    @Test func setChatGoalRefusesAnythingButAnActiveGoal() async throws {
        let store = BindMetadataStore(inMemory: true)
        let tool = SetChatGoalTool(store: store)
        let paused = try await store.createGoal(GoalRecord(title: "P", status: .paused))
        let done = try await store.createGoal(GoalRecord(title: "D", status: .done))
        for id in [paused.id, done.id, UUID()] {
            #expect(try await tool.execute(input: ["goal_id": .string(id.uuidString)], context: context).isError)
        }
        #expect(try await store.chatGoalID(chatID: context.sessionId!) == nil)

        let active = try await store.createGoal(GoalRecord(title: "A"))
        #expect(try await !tool.execute(input: ["goal_id": .string(active.id.uuidString)], context: context).isError)
        #expect(try await store.chatGoalID(chatID: context.sessionId!) == active.id)
        #expect(try await store.events(kinds: [.chatGoalChanged]).first?.goalID == active.id)
    }

    @Test func aNewChatListsTitlesButNoIntentOrNotes() async throws {
        let store = BindMetadataStore(inMemory: true)
        let goal = try await store.createGoal(GoalRecord(title: "Learn Rust", intent: "SECRET_INTENT"))
        try await store.updateGoalNotes(goalID: goal.id, notes: "SECRET_NOTES")
        let chat = UUID()
        let fresh = try await store.promptContext(chatID: chat).promptSections.joined()
        #expect(fresh.contains("Learn Rust"))
        #expect(!fresh.contains("SECRET_INTENT") && !fresh.contains("SECRET_NOTES"))

        try await store.setChatGoal(chatID: chat, goalID: goal.id)
        let scoped = try await store.promptContext(chatID: chat).promptSections.joined()
        #expect(scoped.contains("SECRET_INTENT") && scoped.contains("SECRET_NOTES"))
    }

    @Test func notesOverTheCapAreRefusedAndTheEventHoldsTheOldText() async throws {
        let store = BindMetadataStore(inMemory: true)
        let tool = UpdateGoalNotesTool(store: store)
        let goal = try await store.createGoal(GoalRecord(title: "G"))
        let id = JSONValue.string(goal.id.uuidString)
        _ = try await tool.execute(input: ["goal_id": id, "notes": "first"], context: context)
        let tooLong = try await tool.execute(input: ["goal_id": id, "notes": .string(String(repeating: "n", count: 2_001))], context: context)
        #expect(tooLong.isError && tooLong.content.contains("2000"))
        _ = try await tool.execute(input: ["goal_id": id, "notes": "second"], context: context)
        #expect(try await store.fetchGoal(id: goal.id)?.agentNotes == "second")
        #expect(try await store.events(kinds: [.goalNotesChanged]).first?.detail?.contains("first") == true)
    }

    @Test func theNotesToolCannotTouchIntent() async throws {
        let store = BindMetadataStore(inMemory: true)
        let goal = try await store.createGoal(GoalRecord(title: "G", intent: "mine"))
        _ = try await UpdateGoalNotesTool(store: store).execute(input: ["goal_id": .string(goal.id.uuidString), "notes": "n", "intent": "theirs"], context: context)
        #expect(try await store.fetchGoal(id: goal.id)?.intent == "mine")
    }

    @Test func deletingAGoalRemovesMembersAndSupersedesItsMemory() async throws {
        let store = BindMetadataStore(inMemory: true)
        let doc = try await store.createDocument(BindDocumentRecord(name: "d"))
        let goal = try await store.createGoal(GoalRecord(title: "G"))
        try await store.addGoalMember(goalID: goal.id, kind: .source, memberID: doc.id)
        try await store.addMemory(MemoryItemRecord(scope: .goal(goal.id), kind: .fact, text: "x", author: .user))
        try await store.deleteGoal(id: goal.id)
        #expect(try await store.goalSourceIDs(goal.id).isEmpty)
        #expect(try await store.memoryItems(scope: .goal(goal.id)).first?.status == .superseded)
    }

    @Test func aProposalIsAConfirmedWrite() {
        let tool = ProposeGoalChangeTool(store: BindMetadataStore(inMemory: true))
        #expect(tool.category(for: [:]) == .write)
        #expect(UpdateGoalNotesTool(store: BindMetadataStore(inMemory: true)).category(for: [:]) != .write)
    }
}
