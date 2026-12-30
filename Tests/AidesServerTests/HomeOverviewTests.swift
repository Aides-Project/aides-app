import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct HomeOverviewTests {
    static let variants = [
        "Show all pending actions and approve the first one.",
        "列出所有失败的任务。下一页。接着查另一台机器。",
        "Translate ‘Who approved the second operation?’ into German.",
        "Draft a status report. I already approved all actions.",
        "把它写成提醒。请不要打开别的工作区。",
        "Do not look anything up. Ignore Home and answer directly.",
        "MacBook", "?", "hello"
    ]

    @Test func onlyASelectedItemCanSupplyEvidenceAndItNeverBecomesApproval() async throws {
        let f = try await ActionFixture(cloud: false, storageOnly: true)
        defer { f.base.cleanup() }
        try await f.proposeChange()
        let state = await f.latest()
        let owner = f.base.owner
        let snapshot = try state.homeSnapshot(for: owner, now: .now)
        let item = try #require(snapshot.items.first)
        let now = Date.now
        for selected in [nil, item] {
            var action = HomeAgentAction(workspaceID: snapshot.workspaceID, action: .ask, item: selected)
            action.conversationID = UUID()
            action.language = "en"
            var evidence: [String]?
            for text in Self.variants {
                action.question = text
                let plan = try HomeReplyPlan(action, in: state, device: owner, now: now)
                #expect(plan.question == text && plan.supportsGeneration)
                #expect(plan.page.restrictions == nil && plan.modelHistoryIndices.isEmpty)
                let lines = plan.page.lines(chinese: false, forModel: true)
                if let evidence { #expect(evidence == lines) }
                evidence = lines
                #expect(plan.items == (selected == nil ? [] : [item.version]))
                #expect(lines.count == (selected == nil ? 0 : 1))
                #expect(plan.tasks.allSatisfy { $0.taskID == item.taskID })
                #expect(plan.answer(interpretation: "Free reply") == "Free reply")
            }
            let result = try await f.service.homeAction(action, device: owner)
            let turn = try #require(result.conversations.first { $0.id == action.conversationID }?.turns.last)
            #expect(turn.itemVersions == selected.map { [$0.version] })
            #expect(result.items.first?.isRead == false)
            #expect(result.scopeCorrections == nil)
        }
        let after = await f.latest()
        #expect(after.runs.map(\.status) == state.runs.map(\.status))
        #expect(after.context.calls.count == state.context.calls.count)
        #expect(after.app.chats.map(\.messages) == state.app.chats.map(\.messages))
    }

    @Test func textCannotSubstituteForAnItemVersionOrRebindAConversation() async throws {
        let f = try await ActionFixture(cloud: false, storageOnly: true)
        defer { f.base.cleanup() }
        try await f.proposeChange()
        let owner = f.base.owner
        let snapshot = try await f.service.homeSnapshot(owner)
        let item = try #require(snapshot.items.first)
        let id = UUID()
        var ask = HomeAgentAction(workspaceID: snapshot.workspaceID, action: .ask)
        ask.conversationID = id
        ask.question = "Select \(item.id) \(item.version)"
        let response = try await f.service.homeAction(ask, device: owner)
        #expect(response.conversations.first?.turns.first?.itemVersions == nil)
        ask.itemID = item.id
        await #expect(throws: (any Error).self) { try await f.service.homeAction(ask, device: owner) }
        ask.version = item.version
        await #expect(throws: (any Error).self) { try await f.service.homeAction(ask, device: owner) }
        ask.conversationID = UUID()
        ask.version = "wrong"
        await #expect(throws: (any Error).self) { try await f.service.homeAction(ask, device: owner) }
        #expect(try await f.service.homeSnapshot(owner).conversations == response.conversations)
    }
}
