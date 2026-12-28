import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct HomeFollowUpIntentTests {
    #if DEBUG
    @Test func assistantReplyAndProofOfDeliveryNeedDifferentEvidence() async throws {
        let questions = ["有答复了吗？", "Has it been answered yet?", "助手回了没？", "Did I get a reply?",
                         "有交付凭证吗？", "Show me the delivery receipt.", "有什么证据说明已经送达？",
                         "Translate “Has it been answered?”", "换个话题，为什么玻璃可以透光？"]
        let pairs = questions.enumerated().map { index, question in
            """
            {"op":"ask","conversation":"q\(index)","text":"Check the status of “Harbor”","inspectPlan":true},
            {"op":"ask","conversation":"q\(index)","text":"\(question)","inspectPlan":true}
            """
        }
        let story = """
        {"id":"selected","fixture":"tasks","tasks":[
          {"id":"a","title":"Harbor","status":"completed"},{"id":"b","title":"Lake","status":"queued"}],
          "events":[\(pairs.joined(separator: ","))]}
        """
        let steps = try await HomeReplay.run(Data(story.utf8)).steps
        for (index, question) in questions.enumerated() {
            let initial = try #require(steps[index * 2].snapshot?.conversations.first?.turns.last?.tasks?.first)
            let step = steps[index * 2 + 1]
            let plan = try #require(step.plan)
            if index < 4 {
                #expect(!plan.permitsGeneration && plan.shown == 1, "\(question)")
                #expect(step.snapshot?.conversations.first?.turns.last?.tasks == [initial], "\(question)")
            } else if index < 7 {
                #expect(!plan.permitsGeneration && plan.receiptOnly && plan.shown == 0, "\(question)")
            } else {
                #expect(plan.permitsGeneration && plan.evidenceCount == 0 && plan.historyCount == 0, "\(question)")
            }
        }
    }
    #endif

    @Test func aQuestionAboutTimingKeepsTheVerifiedEventAndReview() async throws {
        let f = try await HomeLinksTests.Fixture(localOnly: true)
        defer { f.approval.base.cleanup() }
        _ = try await f.service.linkHomeEvent(.init(target: f.target, change: .link(f.selected.source)), device: f.owner)
        try await f.move("pinned", time: "15:30")
        let snapshot = try await f.service.homeSnapshot(f.owner)
        let event = try #require(snapshot.items.first { $0.kind == .meeting })
        for bound in [false, true] {
            var state = await f.service.store.snapshot()
            var action = HomeAgentAction(workspaceID: snapshot.workspaceID, action: .ask, item: bound ? event : nil)
            action.conversationID = UUID()
            if !bound {
                action.question = "What are the cross-area dependencies?"
                let initial = try HomeReplyPlan(action, in: state, device: f.owner, now: .now)
                try #require(initial.items == [event.version])
                try initial.save(initial.answer(interpretation: nil).text, in: &state, now: .now)
            }
            for question in ["为什么现在？", "为什么现在就需要我处理？", "Why now?", "Why is now the right time to act?",
                             "Why do I need to act now?"] {
                action.question = question
                action.language = "zh"
                let plan = try HomeReplyPlan(action, in: state, device: f.owner, now: .now)
                #expect(!plan.supportsGeneration && plan.items == [event.version], "\(question)")
                let text = plan.answer(interpretation: nil).text
                #expect(text.contains("15:30") && text.contains("审批"), "\(question)")
            }
            for question in ["换个话题，为什么玻璃可以透光？", "Translate “Why now?”", "只讲一般原则，不看这件事。",
                             "把这句话翻译成英语：助手回复了吗？", "Translate to French: Show me the delivery receipt."] {
                action.question = question
                let plan = try HomeReplyPlan(action, in: state, device: f.owner, now: .now)
                #expect(plan.supportsGeneration && plan.items.isEmpty && plan.modelHistory.isEmpty, "\(question)")
            }
        }
    }
}
