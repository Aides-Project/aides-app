#if DEBUG
import AidesCore
import Foundation
import Testing
@testable import AidesServer

extension HomeReplayTests {
    @Test func oneDeviceAnswerReplaysTheOriginalSearchUnderCurrentPermissions() async throws {
        let story = """
        {"id":"missing","fixture":"tasks","tasks":[
          {"id":"blue","title":"Violet","device":"peer"},
          {"id":"red","title":"Violet","device":"peer","status":"failed"},
          {"id":"local","title":"Violet"},{"id":"other","title":"Garden","device":"peer"}],"events":[
          {"op":"ask","conversation":"q","text":"List queued tasks from Elm","inspectPlan":true},
          {"op":"restart"},
          {"op":"ask","device":"peer","conversation":"q","text":"From Studio","inspectPlan":true},
          {"op":"excludeTask","task":"blue","device":"peer"},
          {"op":"ask","conversation":"q","text":"MacBook","inspectPlan":true},
          {"op":"ask","conversation":"q","text":"How many in total?","inspectPlan":true},
          {"op":"ask","conversation":"r","text":"来自 Elm 的“Violet”现在怎样？","language":"zh","inspectPlan":true},
          {"op":"ask","conversation":"r","text":"我指的是 MacBook","language":"zh","inspectPlan":true},
          {"op":"ask","conversation":"s","text":"Which jobs from Elm are queued?","inspectPlan":true},
          {"op":"ask","conversation":"s","text":"New topic: how do plants grow?","inspectPlan":true},
          {"op":"ask","conversation":"s","text":"From Studio","inspectPlan":true}
        ]}
        """
        let steps = try await HomeReplay.run(Data(story.utf8)).steps
        for i in [0, 6, 8] {
            #expect(steps[i].plan?.pendingDevice == true && steps[i].plan?.shown == 0)
            #expect(steps[i].plan?.permitsGeneration == false)
        }
        #expect(steps[2].status == 409 && steps[2].plan == nil)
        #expect(steps[3].status == 200)
        for i in [4, 5, 7] {
            #expect(steps[i].plan?.totalMatches == 1 && steps[i].plan?.permitsGeneration == false)
        }
        #expect(steps[4].snapshot?.conversations.first?.turns.last?.answer.contains("Garden") == true)
        #expect(steps[7].snapshot?.conversations.first?.turns.last?.answer.contains("失败") == true)
        #expect(steps[9].plan?.permitsGeneration == true && steps[9].plan?.historyCount == 0)
        #expect(steps[10].plan?.priorAnchor == HomeReplay.Plan.Anchor.none && steps[10].plan?.shown == 0)
    }

    @Test(arguments: ["completed", "waiting", "failed", "queued"])
    func checkingOneNamedTaskDoesNotFilterByItsAnswerOrReplaceTheExceptionPopulation(_ status: String) async throws {
        let story = """
        {"id":"scope","fixture":"tasks","tasks":[
          {"id":"a","title":"Forest","status":"\(status)"},
          {"id":"b","title":"Meadow","device":"peer","status":"failed"},
          {"id":"c","title":"Meadow","status":"completed"}],"events":[
          {"op":"ask","conversation":"a","text":"Is “Forest” waiting for me?","inspectPlan":true},
          {"op":"ask","conversation":"a","text":"List all tasks"},
          {"op":"ask","conversation":"a","text":"Did all of those have replies?","inspectPlan":true},
          {"op":"ask","conversation":"a","text":"“Meadow”需要我处理吗？","inspectPlan":true},
          {"op":"ask","conversation":"a","text":"后者","inspectPlan":true},
          {"op":"restart"},
          {"op":"ask","conversation":"a","text":"Only the exceptions","inspectPlan":true}
        ]}
        """
        let steps = try await HomeReplay.run(Data(story.utf8)).steps
        #expect(steps[0].plan?.shown == 1 && steps[0].plan?.resultScope == "progress")
        #expect(steps[3].plan?.shown == 2 && steps[4].plan?.shown == 1)
        let replies = status == "completed" ? 2 : 1
        for i in [2, 6] {
            #expect(steps[i].plan?.totalMatches == 3 && steps[i].plan?.replyCount == replies)
            #expect(steps[i].plan?.permitsGeneration == false)
        }
        #expect(steps[2].snapshot?.conversations.first?.turns.last?.tasks ==
                steps[6].snapshot?.conversations.first?.turns.last?.tasks)
    }

    @Test func aChoiceRechecksEveryNamedCandidateAndNeverReusesTheEarlierList() async throws {
        let story = """
        {"id":"choice","fixture":"tasks","tasks":[
          {"id":"a","title":"Gate"},{"id":"b","title":"Gate","device":"peer"},{"id":"c","title":"Window"}],
          "events":[
          {"op":"ask","conversation":"a","text":"List all tasks"},
          {"op":"ask","conversation":"a","text":"Has “Gate” finished?","inspectPlan":true},
          {"op":"restart"},
          {"op":"ask","conversation":"a","text":"The latter","inspectPlan":true},
          {"op":"ask","conversation":"b","text":"“Gate”完成了吗？","language":"zh","inspectPlan":true},
          {"op":"startTask","task":"a"},
          {"op":"ask","conversation":"b","text":"前者","language":"zh","inspectPlan":true},
          {"op":"ask","conversation":"b","device":"peer","text":"The former","inspectPlan":true}
        ]}
        """
        let steps = try await HomeReplay.run(Data(story.utf8)).steps
        let choice = try #require(steps[1].snapshot?.conversations.first?.turns.last)
        #expect(choice.answer.contains("MacBook") && choice.answer.contains("Studio"))
        let refs = try #require(choice.tasks)
        try #require(refs.count == 2)
        #expect(steps[3].snapshot?.conversations.first?.turns.last?.tasks == [refs[1]])
        #expect(steps[6].plan?.clarification == .scopeChanged && steps[6].plan?.shown == 0)
        #expect(steps[7].status == 409 && steps[7].plan == nil)
        for i in [1, 3, 4, 6] { #expect(steps[i].plan?.permitsGeneration == false) }
    }

    @Test func diagnosticShowsOnlyTheUnresolvedPartOfTheAuthorizedQuery() async throws {
        let story = """
        {"id":"anchor","fixture":"tasks","tasks":[{"id":"one","title":"Cedar"}],"events":[
          {"op":"ask","conversation":"q","text":"List all queued tasks","inspectPlan":true},
          {"op":"ask","conversation":"q","text":"Those from Quartz West","inspectPlan":true},
          {"op":"ask","conversation":"q","text":"Next page","inspectPlan":true},
          {"op":"ask","conversation":"q","device":"peer","text":"Next page","inspectPlan":true},
          {"op":"ask","conversation":"r","text":"Which tasks are not queued?","inspectPlan":true},
          {"op":"ask","conversation":"s","text":"Show task “Jasmine”","inspectPlan":true},
          {"op":"ask","conversation":"t","text":"Next page","inspectPlan":true}
        ]}
        """
        let steps = try await HomeReplay.run(Data(story.utf8)).steps
        #expect(steps[0].plan?.clarification == nil)
        #expect(steps[1].plan?.clarification == .deviceNotMatched && steps[1].plan?.pendingDevice == true)
        #expect(steps[2].plan?.priorAnchor == .pendingDevice && steps[2].plan?.permitsGeneration == false)
        #expect(steps[3].status == 409 && steps[3].plan == nil)
        #expect(steps[4].plan?.clarification == .unsupportedState)
        #expect(steps[5].plan?.clarification == .nameNotMatched)
        #expect(steps[6].plan?.clarification == .noVerifiedScope)
        let report = String(decoding: try JSONEncoder().encode(steps.compactMap(\.plan)), as: UTF8.self)
        for name in ["Cedar", "Quartz", "West", "Jasmine", "Next page"] { #expect(!report.contains(name)) }
    }

    @Test func planningCountersAreOptInAndNeverRevealAnotherDevicesScope() async throws {
        let story = """
        {"id":"plan","fixture":"tasks","tasks":[{"id":"one","title":"Cedar"}],"events":[
          {"op":"ask","conversation":"q","text":"Which tasks are queued?","inspectPlan":true},
          {"op":"ask","conversation":"q","device":"peer","text":"What about the first one?","inspectPlan":true},
          {"op":"ask","conversation":"q","text":"What about the first one?"},
          {"op":"ask","conversation":"r","text":"How many minutes are in an hour?","inspectPlan":true}
        ]}
        """
        let steps = try await HomeReplay.run(Data(story.utf8)).steps
        let plan = try #require(steps[0].plan)
        #expect(plan.totalMatches == 1 && plan.shown == 1 && !plan.permitsGeneration && plan.evidenceCount == 0)
        #expect(steps[1].status == 409 && steps[1].plan == nil && steps[1].snapshot == nil)
        #expect(steps[2].status == 200 && steps[2].plan == nil)
        #expect(steps[3].plan?.permitsGeneration == true && steps[3].calls == 0)
    }

    @Test func pairedSourcePauseCanResumeOnlyUntilTheOriginalChatIsArchived() async throws {
        let story = #"""
        {"id":"pause","fixture":"tasks","tasks":[{"id":"finished","title":"Outline","status":"completed"}],"events":[
          {"op":"ask","conversation":"mine","text":"Which tasks completed?"},
          {"op":"pauseTaskSource","task":"finished","device":"peer"},
          {"op":"restart"},{"op":"ask","conversation":"mine","text":"What about the first one?"},
          {"op":"pauseTaskSource","task":"finished","value":false},{"op":"snapshot"},
          {"op":"pauseTaskSource","task":"finished"},{"op":"archiveTaskChat","task":"finished","device":"peer"},
          {"op":"pauseTaskSource","task":"finished","value":false},{"op":"snapshot"}
        ]}
        """#
        let steps = try await HomeReplay.run(Data(story.utf8)).steps
        let first = try #require(steps[0].snapshot?.conversations.first)
        #expect(first.turns.first?.tasks?.count == 1)
        #expect(steps[1].taskStatus == nil && steps[3].status == 409)
        #expect(steps[4].taskStatus == .completed)
        #expect(steps[5].snapshot?.conversations == [first])
        #expect(steps[7].status == 200 && steps[8].status == 200)
        #expect(steps[9].snapshot?.conversations.isEmpty == true)
    }

    @Test func evidenceAloneNeverAcknowledgesAnUpdatedItemOnAnotherDevice() async throws {
        let story = """
        {"id":"paired","fixture":"calendar","events":[{"op":"link"},
          {"op":"move","seconds":1800},
          {"op":"snapshot","save":"first"},
          {"op":"ask","text":"Why now?","use":"first","conversation":"a"},
          {"op":"snapshot","device":"peer"},
          {"op":"read","device":"peer","use":"first"},
          {"op":"snapshot"},
          {"op":"move","seconds":3600},
          {"op":"snapshot","save":"next"},
          {"op":"ask","conversation":"b","text":"为什么现在提醒我？","language":"zh","use":"next"},
          {"op":"restart"},
          {"op":"snapshot","device":"peer"},
          {"op":"open","device":"peer","use":"next"},
          {"op":"snapshot"}]}
        """
        let steps = try await HomeReplay.run(Data(story.utf8)).steps
        #expect(steps.allSatisfy { $0.status == 200 })
        let original = try #require(steps[2].snapshot?.items.first)
        let changed = try #require(steps[8].snapshot?.items.first)
        #expect(original.version != changed.version)
        for index in [2, 3, 4, 8, 9, 11] {
            #expect(steps[index].snapshot?.items.first?.isRead == false)
        }
        for index in [5, 6, 12, 13] {
            #expect(steps[index].snapshot?.items.first?.isRead == true)
        }
    }

    @Test func handlesStayInOneStoryAndDoNotGrantAccessToAnotherDevice() async throws {
        let story = #"""
        {"id":"bound","fixture":"approval","events":[
          {"op":"propose"},{"op":"snapshot","save":"source"},
          {"op":"ask","conversation":"thread","use":"source","text":"Why now?"},
          {"op":"restart"},{"op":"ask","conversation":"thread","language":"zh","text":"有什么变化？"},
          {"op":"ask","conversation":"thread","device":"peer","text":"Private question"},
          {"op":"deny","device":"peer"},{"op":"ask","conversation":"thread","text":"Why now?"},
          {"op":"snapshot"}
        ]}
        """#
        let steps = try await HomeReplay.run(Data(story.utf8)).steps
        let original = try #require(steps[2].snapshot?.conversations.first)
        let next = try #require(steps[4].snapshot?.conversations.first)
        #expect(original.id == next.id && next.turns.count == 2)
        #expect(next.itemVersion == steps[1].snapshot?.items.first?.version)
        #expect(steps[5].status == 409 && steps[5].snapshot == nil)
        #expect(steps[7].status == 409 && steps[7].snapshot == nil)
        #expect(steps[8].snapshot?.conversations.isEmpty == true)

        let other = #"""
        {"id":"legacy","fixture":"empty","events":[
          {"op":"ask","conversation":"thread","text":"One"},{"op":"ask","text":"Two"},{"op":"ask","text":"Three"}
        ]}
        """#
        let another = try await HomeReplay.run(Data(other.utf8)).steps
        let threads = try #require(another.last?.snapshot?.conversations)
        #expect(threads.count == 3 && threads.allSatisfy { $0.id != original.id && $0.turns.count == 1 })
    }

    @Test func replayRefreshesAnOrderedAnswerAndPurgesItWhenTheSourceIsExcluded() async throws {
        let story = #"""
        {"id":"updated","fixture":"tasks","tasks":[
          {"id":"active","title":"Outline","status":"running","device":"peer"},
          {"id":"other","title":"Shipping"}
        ],"events":[
          {"op":"ask","conversation":"thread","text":"Which tasks are queued or running?"},
          {"op":"completeTask","task":"active","device":"peer"},{"op":"restart"},
          {"op":"snapshot","task":"active"},
          {"op":"ask","conversation":"thread","text":"第二个现在呢？","language":"zh"},
          {"op":"excludeTask","task":"active","device":"peer"},{"op":"snapshot","task":"active"},
          {"op":"excludeTask","task":"active","value":false},{"op":"restart"},{"op":"snapshot"},
          {"op":"ask","conversation":"thread","text":"Which tasks are queued or running?"}
        ]}
        """#
        let result = try await HomeReplay.run(Data(story.utf8))
        let steps = result.steps
        #expect(steps.allSatisfy { $0.status == 200 && $0.chats == 2 && $0.runs == 2 })
        let thread = try #require(steps[0].snapshot?.conversations.first)
        let original = try #require(thread.turns.first)
        let pins = try #require(original.tasks)
        try #require(pins.count == 2)
        #expect(steps[1].taskStatus == .completed && steps[1].calls == 1)
        let updated = try #require(steps[3].snapshot?.conversations.first?.turns.first)
        #expect(updated.updatedTaskIDs == [pins[1].taskID] && updated.answer == original.answer)
        let current = try #require(updated.tasks?.last)
        #expect(current.version == steps[3].taskVersion && current != pins[1])
        let next = try #require(steps[4].snapshot?.conversations.first)
        #expect(next.id == thread.id && next.turns.last?.tasks == [current])
        #expect(steps[5].taskStatus == nil && steps[6].taskVersion == nil)
        #expect(steps[6].snapshot?.conversations.isEmpty == true)
        #expect(steps[9].snapshot?.conversations.isEmpty == true)
        let fresh = try #require(steps[10].snapshot?.conversations.first)
        #expect(fresh.turns.count == 1 && fresh.turns.first?.tasks == [pins[0]])
        let encoded = String(decoding: try AppJSON.encoder().encode(result), as: UTF8.self)
        #expect(!encoded.contains("Private replay") && !encoded.contains("thread"))
    }

    @Test func chineseCompletedQueriesKeepShortTitlesAndExcludedTasksSeparate() async throws {
        let story = #"""
        {"id":"finished","fixture":"tasks","tasks":[
          {"id":"done","title":"桥","device":"peer","status":"completed"},
          {"id":"mine","title":"已","status":"completed"},
          {"id":"hidden","title":"旧稿","status":"queued"}
        ],"events":[
          {"op":"ask","conversation":"order","text":"哪些任务在排队？","language":"zh"},
          {"op":"excludeTask","task":"hidden"},
          {"op":"ask","conversation":"order","text":"有哪些已完成的任务？","language":"zh"},
          {"op":"ask","text":"什么任务已经完成了？","language":"zh"},
          {"op":"ask","text":"已完成的桥任务","language":"zh"},
          {"op":"ask","text":"已完成的“已”任务","language":"zh"},
          {"op":"ask","text":"已完成的楼任务","language":"zh"}
        ]}
        """#
        let steps = try await HomeReplay.run(Data(story.utf8)).steps
        func turn(_ index: Int) throws -> HomeAgentConversation.Turn {
            try #require(steps[index].snapshot?.conversations.first?.turns.last)
        }
        let excluded = try #require(try turn(0).tasks?.first)
        for position in [2, 3] {
            let result = try turn(position)
            #expect(result.tasks?.count == 2 && result.tasks?.contains(excluded) == false)
            #expect(!result.answer.contains("旧稿"))
        }
        let bridge = try turn(4)
        let single = try turn(5)
        #expect(bridge.tasks?.count == 1 && single.tasks?.count == 1 && bridge.tasks != single.tasks)
        #expect(try turn(6).tasks == nil)
    }

    @Test func tasksHonorQueueOrderDeviceFiltersAndRevocation() async throws {
        let story = #"""
        {"id":"devices","fixture":"tasks","tasks":[
          {"id":"remote","title":"演示稿","device":"peer"},{"id":"mine","title":"演示稿","target":"peer"},
          {"id":"untouched","title":"Summary"}
        ],"events":[
          {"op":"ask","conversation":"filtered","language":"zh","text":"来自 MacBook 的“演示稿”任务进度"},
          {"op":"ask","device":"peer","language":"zh","text":"目标设备是 MacBook 的任务有哪些？"},
          {"op":"startTask","task":"mine"},{"op":"startTask","task":"remote"},
          {"op":"waitTask","task":"remote"},{"op":"resumeTask","task":"remote","device":"peer"},
          {"op":"cancelTask","task":"remote","device":"peer"},{"op":"startTask","task":"mine"},
          {"op":"failTask","task":"mine"},{"op":"revoke"},{"op":"snapshot","task":"remote"},
          {"op":"cancelTask","device":"peer","task":"untouched"},{"op":"snapshot","task":"untouched"}
        ]}
        """#
        let steps = try await HomeReplay.run(Data(story.utf8)).steps
        let from = try #require(steps[0].snapshot?.conversations.first?.turns.first?.tasks)
        let to = try #require(steps[1].snapshot?.conversations.first?.turns.first?.tasks)
        #expect(from.count == 1 && to.count == 1 && from.first?.taskID != to.first?.taskID)
        #expect(steps[2].status == 409 && steps[2].taskStatus == nil)
        #expect(steps[3...8].map(\.taskStatus) == [.running, .waiting, .queued, .cancelled, .running, .failed])
        #expect(steps[10].snapshot?.conversations.isEmpty == true && steps[10].taskStatus == nil)
        #expect(steps[11].status == 401 && steps[11].taskVersion == nil)
        #expect(steps[12].taskStatus == .queued)
    }

    @Test(arguments: [
        #"{"id":"x","fixture":"empty","events":[{"op":"ask","conversation":" ","text":"Q"}]}"#,
        #"{"id":"x","fixture":"tasks","tasks":[{"id":"x","title":"A"},{"id":"x","title":"B"}],"events":[{"op":"snapshot"}]}"#,
        #"{"id":"x","fixture":"tasks","tasks":[{"id":"x","title":"A"}],"events":[{"op":"cancelTask","task":"unknown"}]}"#
    ])
    func malformedHandlesFailTheStory(_ story: String) async {
        await #expect(throws: HomeReplay.Invalid.self) { try await HomeReplay.run(Data(story.utf8)) }
    }
}
#endif

#if DEBUG
extension HomeReplayTests {
    @Test func followUpsRecheckTheWholeListOrOneSelectedTaskWithoutGuessingOrRetrying() async throws {
        let queue = (1...10).map { #"{"id":"q\#($0)","title":"Scene \#($0)"}"# }.joined(separator: ",")
        let story = #"""
        {"id":"referents","fixture":"tasks","tasks":[
          {"id":"peer","device":"peer","title":"插图","status":"failed"},
          {"id":"local","title":"插图","status":"completed"},
          {"id":"other","title":"Posters","status":"completed"},\#(queue)
        ],"events":[
          {"op":"ask","conversation":"group","text":"请列出整个工作区的任务","language":"zh","inspectPlan":true},
          {"op":"ask","conversation":"group","text":"继续列完刚才的清单。","language":"zh","inspectPlan":true},
          {"op":"ask","conversation":"group","text":"还有吗？","language":"zh","inspectPlan":true},
          {"op":"restart"},
          {"op":"ask","conversation":"group","text":"这一组是不是都已经有回复了？指出例外。","language":"zh","inspectPlan":true},
          {"op":"ask","conversation":"group","text":"What else?","inspectPlan":true},
          {"op":"ask","conversation":"group","text":"What is four times nine?","inspectPlan":true},
          {"op":"ask","conversation":"group","text":"New topic: tell me about leaves.","inspectPlan":true},
          {"op":"ask","conversation":"one","text":"来自 MacBook 的“插图”目前怎样？","language":"zh","inspectPlan":true},
          {"op":"ask","conversation":"one","text":"它适合重试吗？先不要执行。","language":"zh","inspectPlan":true},
          {"op":"ask","conversation":"one","text":"Is it safe to retry this one? Do not run anything.","inspectPlan":true},
          {"op":"ask","conversation":"one","text":"换个问题，十二除以三是多少？","language":"zh","inspectPlan":true}
        ]}
        """#
        let steps = try await HomeReplay.run(Data(story.utf8)).steps
        #expect(steps.allSatisfy { $0.status == 200 && $0.runs == 13 && $0.calls == 2 })
        #expect(steps[0].plan?.shown == 8 && steps[1].plan?.shown == 5 && steps[2].plan?.shown == 0)
        let summary = try #require(steps[4].snapshot?.conversations.first?.turns.last)
        #expect(summary.answer.contains("13") && summary.answer.contains("11") && !summary.answer.contains("Posters"))
        let second = try #require(steps[5].snapshot?.conversations.first?.turns.last)
        #expect(Set(((summary.tasks ?? []) + (second.tasks ?? [])).map(\.taskID)).count == 11)
        #expect(steps[4].plan?.totalMatches == 13 && steps[4].plan?.shown == 8 && steps[5].plan?.shown == 3)
        for index in [0, 1, 2, 4, 5, 8, 9, 10] {
            #expect(steps[index].plan?.permitsGeneration == false, "Unsafe answer at step \(index)")
        }
        let source = try #require(steps[8].snapshot?.conversations.first?.turns.last?.tasks)
        #expect(source.count == 1)
        for index in [9, 10] {
            #expect(steps[index].snapshot?.conversations.first?.turns.last?.tasks == source)
        }
        for index in [6, 7, 11] {
            #expect(steps[index].plan?.permitsGeneration == true)
            #expect(steps[index].plan?.evidenceCount == 0 && steps[index].plan?.historyCount == 0)
        }
    }
}
#endif

#if DEBUG
extension HomeReplayTests {
    @Test func resumingAfterAnAsideNeverRepeatsAPageAndRefreshDoesNotReuseAnOldOrdinal() async throws {
        let queue = (1...18).map { #"{"id":"q\#($0)","title":"Job \#($0)"}"# }.joined(separator: ",")
        let story = #"""
        {"id":"resume","fixture":"tasks","tasks":[\#(queue)],"events":[
          {"op":"ask","conversation":"c","text":"Which tasks are queued?","inspectPlan":true},
          {"op":"ask","conversation":"c","text":"What is 3 plus 9?","inspectPlan":true},
          {"op":"restart"},
          {"op":"ask","conversation":"c","text":"接着上次的清单往后列。","inspectPlan":true},
          {"op":"ask","conversation":"c","text":"比较第二页的第一项和第三项。","inspectPlan":true},
          {"op":"ask","conversation":"c","text":"Can you give me the total?","inspectPlan":true},
          {"op":"ask","conversation":"c","text":"Continue the list","inspectPlan":true},
          {"op":"ask","conversation":"c","text":"后面还有吗？","inspectPlan":true},
          {"op":"ask","conversation":"c","text":"Show more","inspectPlan":true},
          {"op":"startTask","task":"q1"},{"op":"completeTask","task":"q1"},
          {"op":"ask","conversation":"c","text":"What about the 17th one?","inspectPlan":true},
          {"op":"ask","conversation":"c","text":"请重新列出刚才的清单。","inspectPlan":true},
          {"op":"ask","conversation":"c","text":"Next page","inspectPlan":true}
        ]}
        """#
        let steps = try await HomeReplay.run(Data(story.utf8)).steps
        func refs(_ i: Int) -> [HomeAgentTaskReference] { steps[i].snapshot?.conversations.first?.turns.last?.tasks ?? [] }
        #expect(steps.allSatisfy { $0.status == 200 })
        #expect(steps[1].plan?.permitsGeneration == true && steps[1].plan?.evidenceCount == 0)
        try #require(refs(3).count == 8)
        #expect(refs(4) == [refs(3)[0], refs(3)[2]])
        #expect(steps[5].plan?.totalMatches == 18 && steps[5].plan?.permitsGeneration == false)
        #expect(Set((refs(0) + refs(3) + refs(6)).map(\.taskID)).count == 18)
        #expect(refs(7).isEmpty && refs(8).isEmpty && refs(11).isEmpty)
        for i in [7, 8, 11] { #expect(steps[i].plan?.permitsGeneration == false) }
        #expect(steps[12].plan?.totalMatches == 17 && refs(12).count == 8)
        #expect(steps[13].plan?.continuation == true && refs(13).count == 8)
    }
}
#endif

#if DEBUG
extension HomeReplayTests {
    @Test func fullScopeSelectedTaskAndOriginRefinementHaveDifferentEvidence() async throws {
        let tasks = (0..<17).map { n in
            let name = n == 1 ? "All tasks" : n == 0 || n == 3 ? "Map" : "Session \(n)"
            return #"{"id":"t\#(n)","title":"\#(name)","device":"\#(n % 4 == 0 ? "peer" : "owner")"}"#
        }.joined(separator: ",")
        let story = #"""
        {"id":"ranges","fixture":"tasks","tasks":[\#(tasks)],"events":[
          {"op":"ask","conversation":"range","text":"List all tasks in this workspace, whatever their current status.","inspectPlan":true},
          {"op":"ask","conversation":"range","text":"总共多少项？","language":"zh","inspectPlan":true},
          {"op":"ask","conversation":"range","text":"按发起设备分别有几项？","language":"zh","inspectPlan":true},
          {"op":"ask","conversation":"range","text":"只看其中从 MacBook 发起的。","language":"zh","inspectPlan":true},
          {"op":"restart"},
          {"op":"ask","conversation":"range","text":"How many are there in total?","inspectPlan":true},
          {"op":"ask","conversation":"n","text":"How is the task called “Map”?","inspectPlan":true},
          {"op":"ask","conversation":"n","text":"I mean the one submitted by MacBook.","inspectPlan":true},
          {"op":"ask","conversation":"n","text":"已经开始了吗？","language":"zh","inspectPlan":true},
          {"op":"ask","conversation":"n","text":"那“Session 8”呢？","language":"zh","inspectPlan":true},
          {"op":"ask","conversation":"n","text":"给这一项写一段简报。","language":"zh","inspectPlan":true},
          {"op":"ask","conversation":"n","text":"Draft an update about “Session 7”.","inspectPlan":true},
          {"op":"ask","conversation":"n","text":"“All tasks”","inspectPlan":true},
          {"op":"ask","conversation":"range","device":"peer","text":"Show only those from Studio.","inspectPlan":true},
          {"op":"ask","conversation":"range","text":"More","inspectPlan":true},
          {"op":"pauseTaskSource","device":"peer","task":"t16"},{"op":"restart"},
          {"op":"ask","conversation":"range","text":"How many in total?","inspectPlan":true},
          {"op":"pauseTaskSource","task":"t16","value":false},
          {"op":"ask","conversation":"range","text":"总共几项？","inspectPlan":true},
          {"op":"excludeTask","task":"t16","device":"peer"},{"op":"excludeTask","task":"t16","value":false},{"op":"restart"},
          {"op":"ask","conversation":"range","text":"按发起设备分别有几项？","inspectPlan":true}
        ]}
        """#
        let steps = try await HomeReplay.run(Data(story.utf8)).steps
        func turn(_ i: Int) throws -> HomeAgentConversation.Turn {
            try #require(steps[i].snapshot?.conversations.first?.turns.last)
        }
        for i in [0, 1, 2] { #expect(steps[i].plan?.totalMatches == 17 && steps[i].plan?.permitsGeneration == false) }
        let distribution = try turn(2).answer
        #expect(distribution.contains("MacBook") && distribution.contains("5") && distribution.contains("12"))
        for i in [3, 5] { #expect(steps[i].plan?.totalMatches == 5) }
        #expect(steps[6].plan?.totalMatches == 2 && steps[6].plan?.permitsGeneration == false)
        let map = try #require(try turn(7).tasks)
        #expect(map.count == 1)
        #expect(try turn(7).answer.contains("MacBook"))
        #expect(try turn(8).tasks == map && steps[8].plan?.permitsGeneration == false)
        let changed = try #require(try turn(9).tasks)
        #expect(changed.count == 1 && changed != map)
        #expect(try turn(10).tasks == changed)
        for i in [10, 11] { #expect(steps[i].plan?.permitsGeneration == true && steps[i].plan?.evidenceCount == 1) }
        #expect(try turn(11).tasks != changed)
        #expect(steps[12].plan?.shown == 1)
        #expect(steps[13].status == 409 && steps[13].snapshot == nil)
        #expect(steps[14].plan?.shown == 0 && steps[14].plan?.totalMatches == 5)
        #expect(steps[17].status == 409 && steps[17].plan == nil && steps[17].snapshot == nil)
        #expect(steps[19].plan?.totalMatches == 5 && steps[19].plan?.permitsGeneration == false)
        #expect(steps[23].plan?.totalMatches == nil && steps[23].plan?.permitsGeneration == false)
        #expect(try turn(23).tasks == nil)
    }
}
#endif

#if DEBUG
extension HomeReplayTests {
    @Test(arguments: ["archiveTaskChat", "excludeTask", "pauseTaskSource"])
    func hiddenSourceLossWithdrawsAggregateWithoutAddingHiddenCitations(_ op: String) async throws {
        let records = (0..<10).map { #"{"id":"q\#($0)","title":"Field \#($0)","status":"completed"}"# }.joined(separator: ",")
        let restore = op == "archiveTaskChat" ? "" : #"{"op":"\#(op)","task":"q0","value":false},"#
        let story = #"""
        {"id":"scope","fixture":"tasks","tasks":[\#(records)],"events":[
          {"op":"ask","conversation":"a","text":"How many tasks have been completed?","device":"peer","inspectPlan":true},
          {"op":"ask","conversation":"a","text":"这些任务都有回复吗？","language":"zh","device":"peer","inspectPlan":true},
          {"op":"\#(op)","task":"q0"},
          {"op":"snapshot","device":"peer"},{"op":"restart"},{"op":"snapshot","device":"peer"},
          {"op":"ask","conversation":"b","text":"How many completed tasks are there?","device":"peer","inspectPlan":true},
          \#(restore){"op":"restart"},{"op":"snapshot","device":"peer"}
        ]}
        """#
        let steps = try await HomeReplay.run(Data(story.utf8)).steps
        try #require(steps.allSatisfy { $0.status == 200 })
        let original = try #require(steps[1].snapshot?.conversations.first)
        #expect(steps[0].plan?.totalMatches == 10 && steps[0].plan?.shown == 8)
        #expect(original.turns[0].tasks?.count == 8 && !original.turns[0].answer.contains("Field 0"))
        #expect(original.turns[1].answer.contains("10") && original.turns[1].tasks == nil)
        #expect(steps[6].plan?.totalMatches == 9)
        for index in [3, 5, steps.count - 1] {
            let thread = try #require(steps[index].snapshot?.conversations.first { $0.id == original.id })
            if op == "pauseTaskSource" && index == steps.count - 1 {
                #expect(thread == original)
            } else {
                #expect(thread.turns[0].answer.contains("no longer available"))
                #expect(thread.turns[1].answer.contains("不再可用"))
                #expect(thread.turns[0].tasks == original.turns[0].tasks)
            }
        }
    }
}
#endif

#if DEBUG
extension HomeReplayTests {
    @Test func firstPluralInventoryAndExplicitOriginCannotBecomeAnUnfilteredDetail() async throws {
        let rows = (0..<17).map { i in
            #"{"id":"q\#(i)","device":"\#(i % 4 == 0 ? "peer" : "owner")","title":"River \#(i)","status":"completed"}"#
        }.joined(separator: ",")
        let story = #"""
        {"id":"origin","fixture":"tasks","tasks":[\#(rows)],"events":[
          {"op":"ask","conversation":"a","text":"Which of these tasks have finished?","inspectPlan":true},
          {"op":"ask","conversation":"a","text":"What else?","inspectPlan":true},
          {"op":"ask","conversation":"a","text":"How many of them did MACBOOK start?","inspectPlan":true},
          {"op":"restart"},
          {"op":"ask","conversation":"a","text":"How many in total?","inspectPlan":true},
          {"op":"ask","conversation":"b","text":"Which tasks have been completed? For each item, I'd like its title and status.","inspectPlan":true},
          {"op":"ask","conversation":"b","text":"How many of those were started here?","inspectPlan":true},
          {"op":"ask","conversation":"b","text":"Which came from Studio or MacBook?","inspectPlan":true},
          {"op":"ask","conversation":"b","text":"How many of those did an unknown device launch?","inspectPlan":true}
        ]}
        """#
        let steps = try await HomeReplay.run(Data(story.utf8)).steps
        try #require(steps.allSatisfy { $0.status == 200 })
        for i in [0, 1, 5] { #expect(steps[i].plan?.totalMatches == 17 && steps[i].plan?.shown == 8) }
        for i in [2, 4] {
            #expect(steps[i].plan?.totalMatches == 5 && steps[i].plan?.shown == 5)
            let answer = try #require(steps[i].snapshot?.conversations.first?.turns.last?.answer)
            #expect(answer.contains("MacBook") && !answer.contains("Studio"))
        }
        #expect(steps[6].plan?.totalMatches == 12)
        for i in [7, 8] { #expect(steps[i].plan?.totalMatches == nil && steps[i].plan?.permitsGeneration == false) }
    }
}
#endif
