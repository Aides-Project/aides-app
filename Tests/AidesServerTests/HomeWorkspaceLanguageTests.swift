import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct HomeWorkspaceLanguageTests {
    @Test func aPassiveVerbDoesNotSupplyADeviceAndInclusiveListsKeepOtherStates() {
        for text in ["What tasks have been created in this workspace?",
                     "List all tasks with the devices that initiated them.",
                     "在当前工作区我发起过哪些任务？",
                     "工作区有哪些任务？把已完成和失败的也列上。"] {
            let query = HomeOverviewQuery(text)
            #expect(query.focus == .progress && query.deviceRole == nil &&
                    query.statuses.isEmpty && query.terms.isEmpty, "\(text)")
        }
        for text in ["Which tasks did finish or fail?", "有多少任务完成或者失败？"] {
            let query = HomeOverviewQuery(text)
            #expect(query.statuses == [.completed, .failed] && query.terms.isEmpty, "\(text)")
        }
        let specific = HomeOverviewQuery("List all tasks I submitted from Console")
        #expect(specific.deviceRole == .origin)
    }

    @Test func scopesAreSeparateFromNamesAndTense() {
        let samples: [(String, Set<WorkStatus>)] = [
            ("Show all tasks in my workspace, across all statuses.", []),
            ("List every task, not just those waiting for me.", []),
            ("List all tasks from this workspace.", []),
            ("All workspace tasks, page 1 please.", []),
            ("想看所有任务，无论是什么状态。", []),
            ("麻烦帮我把整个工作区里的所有任务列出来，谢谢。", []),
            ("请给我一份任务汇总，失败的也包括在内。", []),
            ("Could you list all workspace tasks, including failed ones, please?", []),
            ("Show me every job in this workspace, even the ones that failed.", []),
            ("Which jobs have been completed so far?", [.completed]),
            ("请问，目前都有哪些任务还在队列中等待运行？", [.queued]),
            ("Which tasks are still in the queue?", [.queued]),
            ("列出已完成的任务和失败的任务。", [.completed, .failed]),
            ("Show completed tasks, including failed ones.", [.completed, .failed])
        ]
        for (question, expected) in samples {
            let query = HomeOverviewQuery(question)
            #expect(query.focus == .progress && query.terms.isEmpty, "\(question) \(query.terms)")
            #expect(query.statuses == expected, "\(question)")
        }
        for phrase in ["Anything else?", "Is there anything more?", "接着往下列。", "请显示下一页", "剩下的呢？", "Could you show me the next page?", "Continue the list", "Show the rest, please"] {
            #expect(HomeOverviewQuery(phrase).focus == .more, "\(phrase)")
        }
    }

    @Test func finishedOutputInventoryHasADifferentSubjectFromAMissingReplyCheck() {
        for question in ["List every finished reply.", "Show me the list of all completed replies.", "What responses are ready?", "Show each generated answer.",
                         "How many replies have been completed?", "请问已经生成的回复有哪些？", "列出全部已完成的答复。"] {
            let q = HomeOverviewQuery(question)
            #expect(q.focus == .progress && q.statuses == [.completed] && !q.replyCheck && q.terms.isEmpty, "\(question)")
        }
        let narrowed = HomeOverviewQuery("All finished responses from this computer")
        #expect(narrowed.deviceRole == .origin && narrowed.statuses == [.completed])
        for question in ["Have all tasks got a reply?", "Are all the replies ready?", "Do all of them have replies?", "Does every task have a reply?", "刚才的任务都已生成回复吗？"] {
            #expect(HomeOverviewQuery(question).replyCheck, "\(question)")
        }
        for question in ["Draft a completed reply", "All of these replies are ready?", "列出没有生成的回复",
                         "All replies that aren't finished", "Show every message that was delivered",
                         "List unanswered replies", "给我改写所有已生成的回复"] {
            #expect(HomeWorkspaceLanguage(question.lowercased()).outputInventory == nil, "\(question)")
        }
        let exact = HomeOverviewQuery("Show tasks called ‘Finished responses’")
        #expect(exact.statuses.isEmpty && exact.terms == ["Finished responses"])
        #expect(HomeOverviewQuery("新图书馆有两项验收。照明尚未通过。现在能开馆吗？").focus == .general)
    }

    @Test func aspectAndClassifierDoNotImplyAGeneralQuestion() {
        for question in ["现在在执行的是哪几个？", "还在做的有几件？", "目前正在进行的是哪一项？"] {
            #expect(HomeListIntent(question).statusFollowUp == .running, "\(question)")
        }
        for question in ["还没有跑完的是什么？", "换个话题，什么是进行时？", "帮我写一份执行报告。"] {
            #expect(HomeListIntent(question).statusFollowUp == nil)
        }
    }

    @Test func explicitPageAndEntryAreIndependent() {
        for text in ["the third entry on the first page", "第二页的第四项", "page 2, the second result"] {
            let query = HomeOverviewQuery(text)
            #expect(query.focus == .detail && query.positions.isEmpty)
            let expected = text.hasPrefix("the") ? 2 : (text.hasPrefix("第") ? 11 : 9)
            #expect(query.absolutePosition == expected)
        }
        #expect(HomeOverviewQuery("Compare items one and two on this page.").positions == [0, 1])
        #expect(HomeOverviewQuery("Compare entries 3 and 5 on page 2").positions == [2, 4])
        #expect(HomeOverviewQuery("Compare entries 3 and 15 on page 2").focus == .choose)
        #expect(HomeOverviewQuery("Go back to the second entry on the very first page. What is its status?").absolutePosition == 1)
        #expect(HomeOverviewQuery("What is on page 3?").focus == .choose)
        #expect(HomeOverviewQuery("the ninth task on the first page").focus == .choose)
    }

    @Test func roleAndQuotedTitleSurviveScaffolding() {
        for (text, device) in [("请列出这台电脑上发起的所有任务。", HomeOverviewQuery.DeviceRole.origin),
                                ("Which jobs were submitted from this Mac?", .origin),
                                ("Which tasks have been executed on the workspace host?", .execution),
                                ("请列出由主机执行的任务。", .execution)] {
            let query = HomeOverviewQuery(text)
            #expect(query.deviceRole == device && query.terms.isEmpty)
        }
        for (question, title) in [("麻烦查一下「云」这个任务的进度", "云"), ("List the tasks called ‘In’", "In"),
                                  ("Show tasks named 'A'", "A"), ("请列出“运行”任务。", "运行")] {
            let query = HomeOverviewQuery(question)
            #expect(query.focus == .progress && query.terms == [title] && query.statuses.isEmpty)
            #expect(!query.matches([title + "x"], origin: nil))
        }
    }

    @Test func apostrophesAndIncompleteTitlesCannotTurnASpecificSearchIntoABroadList() {
        let short = HomeOverviewQuery("What's the status of task 'A'?")
        #expect(short.focus == .progress && short.matches(["A"], origin: nil))
        #expect(!short.matches(["AA"], origin: nil))
        let embedded = HomeOverviewQuery("Which tasks are named 'O'Neill'?")
        #expect(embedded.terms == ["O'Neill"] && embedded.focus == .progress)
        for question in ["Compare tasks 'A' and 'B'", "列出名为“鹿的任务", "Which tasks are called ''?"] {
            #expect(HomeOverviewQuery(question).focus == .choose)
        }
        let distribution = HomeOverviewQuery("How many completed tasks were submitted by each device?")
        #expect(distribution.distribution && distribution.statuses == [.completed])
        #expect(HomeOverviewQuery("Show all alpine tasks").focus == .choose)
        #expect(HomeOverviewQuery("“Statuses”").terms == ["Statuses"])
        #expect(HomeOverviewQuery("现在是 09:05。演播室有两项需要验收。只有灯光验收了，录音还没验。能开工吗？接下来先做什么？").focus == .general)
        #expect(HomeOverviewQuery("请替我列出已完成的任务").focus == .progress)
        #expect(HomeOverviewQuery("请替我批准这个任务").focus == .change)
        #expect(HomeOverviewQuery("List every task, including items waiting for approval").focus == .progress)
    }

    @Test func noUnanchoredPageOrUnknownScopeMayGenerateOrClaimTheListIsExhausted() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let state = await f.service.store.snapshot()
        for text in ["继续列出剩余任务", "How many of those?", "Please draft an update for all those tasks",
                     "What about the remaining ones?", "请总结前面那些任务", "Which tasks except the urgent ones?",
                     "Show the workspace report for the east region", "请汇总不含失败的所有任务。"] {
            var action = HomeAgentAction(workspaceID: try #require(state.workspaceID), action: .ask)
            action.question = text
            action.conversationID = UUID()
            let plan = try HomeReplyPlan(action, in: state, device: f.owner, now: .now)
            #expect(!plan.supportsGeneration && plan.tasks.isEmpty, "\(text)")
            let answer = plan.answer(interpretation: nil).text
            #expect(!answer.contains("no more") && !answer.contains("0 match"), "\(text)")
        }
    }
}

extension HomeWorkspaceLanguageTests {
    @Test func emptyReviewIsZeroWhileMissingHistoryCannotBecomeAnIndependentModelPrompt() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let state = await f.service.store.snapshot()
        func plan(_ text: String) throws -> HomeReplyPlan {
            var action = HomeAgentAction(workspaceID: try #require(state.workspaceID), action: .ask)
            action.question = text
            action.language = "zh"
            action.conversationID = UUID()
            return try HomeReplyPlan(action, in: state, device: f.owner, now: .now)
        }
        for text in ["今天有没有什么待我处理的事？", "现在有哪些待办事项需要我处理？", "What needs my attention today?"] {
            let result = try plan(text)
            #expect(result.page.totalMatches == 0 && result.answer(interpretation: nil).text.contains("0 项"))
            #expect(!result.supportsGeneration && result.tasks.isEmpty)
        }
        for text in ["刚才那条还有后续吗？", "还有没列完的吗？", "刚才那件事安全吗？", "What did you say before?",
                     "What about the earlier answer?", "都列完了吗？", "Did you show all of them?"] {
            let result = try plan(text)
            #expect(!result.supportsGeneration && result.modelHistory.isEmpty, "\(text)")
        }
        for text in ["换个话题，冰为什么会漂浮？", "换个话题，九乘八是多少？", "What is 11 + 12?"] {
            #expect(try plan(text).supportsGeneration, "\(text)")
        }
    }
}
