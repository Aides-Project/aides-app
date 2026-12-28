import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct HomeAttentionQueryTests {
    @Test func aPoliteLeadInDoesNotBecomeAFilterOrChangeTheActor() {
        let examples: [(String, HomeAttentionQuery)] = [
            ("我回来了。工作区里有哪些事还需要我处理？", .inbox),
            ("I'm back, what in my workspace requires my attention?", .inbox),
            ("麻烦查一下，目前有多少任务在等我确认？", .waitingForUser),
            ("Please check. Which jobs are still waiting on me?", .waitingForUser),
            ("请列出工作区中全部仍在等我的任务", .waitingForUser),
            ("List all approvals waiting for me", .approvals),
            ("哪些审批需要我确认？", .approvals),
            ("请问，有没有任务中途停下了？", .interrupted),
            ("Which of my tasks were interrupted?", .interrupted),
            ("Did any jobs stop halfway through?", .interrupted),
            ("工作区里有几项任务停在中途了？", .interrupted)
        ]
        for (question, expected) in examples {
            #expect(HomeListIntent(question).language.attentionQuery == expected, "\(question)")
        }
    }

    @Test func theWaitBelongsToTheActorBeforeTheTaskNoun() {
        for text in ["请列出工作区中全部仍在等我的任务", "列出所有等我的审批"] {
            let query = HomeOverviewQuery(text)
            #expect(HomeListIntent(text).language.awaitedActor == .user)
            #expect(query.focus == .review && query.attentionQuery != nil)
        }
        for text in ["还在等我的同事回复的任务", "Which tasks are waiting for my colleague?"] {
            #expect(HomeListIntent(text).language.awaitedActor == .other)
            #expect(HomeOverviewQuery(text).focus == .choose)
        }
        #expect(HomeListIntent("哪些任务还在等我的助手回复？").language.awaitedActor == .assistant)
    }

    @Test func qualifiersAndNegationsAreNotBackground() {
        for question in ["For the legal team, did any tasks stop midway?", "哪些财务任务中断了？",
                         "Which tasks were not interrupted?", "哪些任务没有中断？",
                         "Which tasks are no longer waiting for me?", "还有几项任务不用等我处理？",
                         "Yesterday, which jobs were interrupted?", "请查一下，昨天有任务停在半路吗？"] {
            #expect(HomeListIntent(question).language.attentionQuery == .unresolved, "\(question)")
        }
        for question in ["Which tasks are waiting for the assistant?", "哪些任务还在等助手回复？",
                         "List every job, not just those waiting for me.", "刚才的清单里哪些任务中断了？",
                         "Did my download stop halfway?", "中断是什么意思？"] {
            #expect(HomeListIntent(question).language.attentionQuery == nil, "\(question)")
        }
    }

    @Test func onlyARecoveredInterruptedTaskQualifiesAndVisibilityStillApplies() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let active = try await ContinuityConversation(fixture: f).submit("Interrupted tasks — 中断")
        var interrupted = await f.service.store.snapshot()
        interrupted.recoverChatQueue()
        interrupted.reconcileHome(now: .now, force: true)
        try await f.service.store.update {
            try $0.stopReply(active, status: .waiting, reason: "Task interrupted halfway")
        }
        var ordinary = await f.service.store.snapshot()
        ordinary.reconcileHome(now: .now, force: true)

        func count(_ question: String, in state: ServerState) throws -> Int? {
            var action = HomeAgentAction(workspaceID: try #require(state.workspaceID), action: .ask)
            action.conversationID = UUID()
            action.question = question
            let plan = try HomeReplyPlan(action, in: state, device: f.owner, now: .now)
            return plan.page.totalMatches
        }
        let stopped = "How many tasks were interrupted?"
        let waiting = "请帮我查一下，有几项任务还在等我处理？"
        #expect(try count(stopped, in: ordinary) == 0)
        #expect(try count(waiting, in: ordinary) == 1)
        #expect(try count(stopped, in: interrupted) == 1)
        #expect(try count(waiting, in: interrupted) == 1)
        interrupted.disabledMemory = [.chat(f.chat.id)]
        interrupted.reconcileHome(now: .now, force: true)
        #expect(try count(stopped, in: interrupted) == 0)
        #expect(try count(waiting, in: interrupted) == 0)
    }
}
