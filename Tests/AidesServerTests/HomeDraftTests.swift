import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct HomeDraftTests {
    @Test func unrelatedQuestionsDoNotSelectTheOnlyPendingAction() async throws {
        let f = try await ActionFixture(cloud: false)
        defer { f.base.cleanup() }
        try await f.proposeChange()
        var snapshot = try await f.service.homeSnapshot(f.base.owner)
        let item = try #require(snapshot.items.first)
        let state = await f.latest()
        for count in 0...2 {
            snapshot.items = Array(repeating: item, count: count)
            for question in ["玄武岩为什么有气孔？", "Why do stars twinkle?"] {
                let page = state.homeOverviewPage(question: question, snapshot: snapshot,
                    conversation: .init(id: UUID()), device: f.base.owner, now: .now)
                #expect(page.focus == .general && page.rows.isEmpty)
            }
        }
        var action = HomeAgentAction(workspaceID: snapshot.workspaceID, action: .ask)
        action.conversationID = UUID()
        action.question = "叶片为什么呈绿色？"
        let free = try HomeReplyPlan(action, in: state, device: f.base.owner, now: .now)
        #expect(free.items.isEmpty && free.tasks.isEmpty && free.modelHistory.isEmpty)
        action.question = "Why?"
        let clarify = try HomeReplyPlan(action, in: state, device: f.base.owner, now: .now)
        #expect(clarify.page.focus == .choose && clarify.items.isEmpty)
    }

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
        let title = try #require(first.page.rows.first?.task?.title)
        for name in [title, title + " Annex"] {
            action.question = "Make the update for task “\(name)” shorter."
            let followUp = try HomeReplyPlan(action, in: state, device: f.base.owner, now: now)
            if name == title {
                #expect(followUp.draft == editor.draft && followUp.tasks == editor.tasks)
                #expect(followUp.supportsGeneration && followUp.items == [item.version])
            } else {
                let result = followUp.answer(interpretation: "Draft for editing only")
                #expect(followUp.draft == nil && followUp.modelHistory.isEmpty && !followUp.supportsGeneration)
                #expect(followUp.items.isEmpty && followUp.tasks.isEmpty && !result.isDraft)
                #expect(!result.text.contains("Draft for editing only") && !result.text.contains(title))
            }
        }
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
