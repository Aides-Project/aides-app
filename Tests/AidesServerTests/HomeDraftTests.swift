import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct HomeDraftTests {
    @Test func editOnlyTheLastDraftFromTheSameAuthorizedConversation() async throws {
        let f = try await ActionFixture(cloud: false)
        defer { f.base.cleanup() }
        try await f.proposeChange()
        let snapshot = try await f.service.homeSnapshot(f.base.owner)
        let item = try #require(snapshot.items.first)
        let now = Date.now
        var state = await f.latest()
        var action = HomeAgentAction(workspaceID: snapshot.workspaceID, action: .ask, item: item)
        action.conversationID = UUID()
        action.question = "帮我写一条回复"
        let first = try HomeReplyPlan(action, in: state, device: f.base.owner, now: now)
        #expect(first.writing == .compose && first.supportsGeneration)
        try first.save("Draft for editing only", in: &state, now: now, isDraft: true)
        action.question = "再短一点"
        let editor = try HomeReplyPlan(action, in: state, device: f.base.owner, now: now)
        #expect(editor.writing == .revise && editor.supportsGeneration)
        #expect(editor.draft?.answer == "Draft for editing only")
        #expect(editor.items == [item.version])
        #expect(throws: (any Error).self) { try HomeReplyPlan(action, in: state, device: f.base.peer, now: now) }
        action.question = "Why now?"
        let fact = try HomeReplyPlan(action, in: state, device: f.base.owner, now: now)
        #expect(fact.writing == .none && fact.draft == nil)
        #expect(!fact.page.lines(chinese: false, forModel: true).joined().contains("Draft for editing only"))
        action.question = "Send it"
        let execution = try HomeReplyPlan(action, in: state, device: f.base.owner, now: now)
        #expect(!execution.supportsGeneration && execution.draft == nil)
        try fact.save("The real approval is pending.", in: &state, now: now)
        action.question = "Make it shorter."
        let missing = try HomeReplyPlan(action, in: state, device: f.base.owner, now: now)
        #expect(missing.draft == nil && !missing.supportsGeneration)
        #expect(throws: (any Error).self) { try editor.save("late", in: &state, now: now, isDraft: true) }
        #expect(state.runs.count == 1 && state.runs[0].status == .waiting)
    }

    @Test func aMissingModelDoesNotCreateAReusableDraft() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let snapshot = try await f.service.homeSnapshot(f.owner)
        var action = HomeAgentAction(workspaceID: snapshot.workspaceID, action: .ask)
        action.conversationID = UUID()
        action.question = "Draft a reply."
        let initial = try await f.service.homeAction(action, device: f.owner)
        #expect(initial.conversations.first?.turns.first?.answer.contains("unavailable") == true)
        action.question = "Make it shorter"
        let refused = try await f.service.homeAction(action, device: f.owner)
        #expect(refused.conversations.first?.turns.last?.answer.contains("draft") == true)
        #expect(await f.service.store.snapshot().context.calls.isEmpty)
    }
}
