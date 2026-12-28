#if DEBUG
import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct HomeScopeUpdateTests {
    @Test func aDeviceNameWithoutARoleCannotChangeTheWrongEndOfAPair() async throws {
        let input = """
        {"id":"roles","fixture":"tasks","tasks":[
          {"id":"a","title":"Oak","status":"failed","device":"owner","target":"peer"},
          {"id":"b","title":"Birch","status":"failed","device":"owner","target":"owner"},
          {"id":"c","title":"Cedar","status":"failed","device":"peer","target":"peer"}],"events":[
          {"op":"ask","conversation":"q","text":"List failed tasks from Studio assigned to MacBook","inspectPlan":true},
          {"op":"ask","conversation":"q","text":"Studio","inspectPlan":true},
          {"op":"restart"},
          {"op":"ask","conversation":"q","text":"target","inspectPlan":true},
          {"op":"restart"},
          {"op":"ask","conversation":"q","text":"How many in total?","inspectPlan":true},
          {"op":"ask","conversation":"q","text":"Do not remove the origin.","inspectPlan":true}
        ]}
        """
        let s = try await HomeReplay.run(Data(input.utf8)).steps
        #expect(s[1].plan?.shown == 0 && s[1].plan?.permitsGeneration == false)
        for i in [3,5] {
            let answer = try #require(s[i].snapshot?.conversations.first?.turns.last?.answer)
            #expect(s[i].plan?.totalMatches == 1 && answer.contains("Birch"), "\(i)")
        }
        #expect(s[6].plan?.permitsGeneration == false && s[6].plan?.shown == 0)
    }

    @Test func aReleasedRolePreservesTheOtherConditionsAndRestartsFromTheSameSearch() async throws {
        for (edit, expected) in [
            ("Drop the target filter.", "Birch"),
            ("Ignore the origin.", "Cedar"),
            ("取消目标设备限制，列出所有失败任务", "Birch"),
            ("Remove the target. List failed tasks from Studio.", "Birch"),
            ("Ignore the origin. List failed tasks assigned to MacBook.", "Cedar")
        ] {
            let input = """
            {"id":"remove","fixture":"tasks","tasks":[
              {"id":"a","title":"Oak","status":"failed","device":"owner","target":"peer"},
              {"id":"b","title":"Birch","status":"failed","device":"owner","target":"owner"},
              {"id":"c","title":"Cedar","status":"failed","device":"peer","target":"peer"},
              {"id":"d","title":"Lime","status":"queued","device":"owner","target":"peer"}],"events":[
              {"op":"ask","conversation":"q","text":"List failed tasks from Studio assigned to MacBook","inspectPlan":true},
              {"op":"ask","conversation":"q","text":"\(edit)","inspectPlan":true},
              {"op":"restart"},
              {"op":"ask","conversation":"q","text":"How many in total?","inspectPlan":true}
            ]}
            """
            let s = try await HomeReplay.run(Data(input.utf8)).steps
            #expect(s[0].plan?.totalMatches == 1)
            for i in [1,3] {
                let answer = try #require(s[i].snapshot?.conversations.first?.turns.last?.answer)
                #expect(s[i].plan?.totalMatches == 2 && answer.contains(expected) && answer.contains("Oak"), "\(edit) \(i)")
                #expect(!answer.contains("Lime") && s[i].plan?.permitsGeneration == false)
            }
        }
    }

    @Test func receivingAnExternalOrderRequiresEvidenceEvenAfterAnAssistantReply() async throws {
        for changed in ["completeTask", "failTask"] {
            let input = """
            {"id":"delivery","fixture":"tasks","tasks":[
              {"id":"o","title":"夏令营申请","status":"running","device":"owner"}],"events":[
              {"op":"ask","conversation":"a","text":"“夏令营申请”的任务状态如何？","language":"zh","inspectPlan":true},
              {"op":"\(changed)","task":"o","device":"owner"},
              {"op":"restart"},
              {"op":"ask","conversation":"a","text":"那项现在呢？","language":"zh","inspectPlan":true},
              {"op":"ask","conversation":"a","text":"助手给我们回复了吗？","language":"zh","inspectPlan":true},
              {"op":"ask","conversation":"a","text":"营地收到了申请表吗？","language":"zh","inspectPlan":true},
              {"op":"ask","conversation":"a","text":"请翻译“已收到申请”","language":"zh","inspectPlan":true}
            ]}
            """
            let s = try await HomeReplay.run(Data(input.utf8)).steps
            let reply = try #require(s[4].snapshot?.conversations.first?.turns.last)
            #expect(reply.answer.contains("回复") && reply.tasks?.count == 1)
            #expect(s[5].plan?.receiptOnly == true && s[5].plan?.permitsGeneration == false)
            #expect(s[6].plan?.permitsGeneration == true && s[6].plan?.evidenceCount == 0)
        }
    }

    @Test func anUnexplainedDeviceCannotBeDroppedFromANamedTaskOrForwardedAsChat() async throws {
        for prompt in ["Which failed task “Stone” has my laptop as the execution target?",
                       "我的另一台电脑收到的「Stone」任务有几条失败了？",
                       "Which failed tasks were assigned to my laptop, excluding “Lilac”?"] {
            let story = """
            {"id":"direction","fixture":"tasks","tasks":[
              {"id":"a","title":"Stone","status":"failed","device":"peer","target":"owner"},
              {"id":"b","title":"Stone","status":"failed","device":"owner","target":"peer"}],"events":[
              {"op":"ask","conversation":"q","text":"\(prompt)","inspectPlan":true},
              {"op":"restart"},
              {"op":"ask","conversation":"q","text":"East Bay?","inspectPlan":true},
              {"op":"ask","conversation":"q","text":"New question. Which cities have canals?","inspectPlan":true}
            ]}
            """
            let steps = try await HomeReplay.run(Data(story.utf8)).steps
            for i in [0,2] {
                let plan = try #require(steps[i].plan)
                #expect(plan.shown == 0 && !plan.permitsGeneration && plan.totalMatches == nil, "\(prompt) \(i)")
            }
            #expect(steps[3].plan?.permitsGeneration == true)
        }
    }

    @Test func anUnknownTargetCannotWidenTheQuestionOrTriggerAGuess() async throws {
        let input = """
        {"id":"clarify-target","fixture":"tasks","tasks":[
          {"id":"a","title":"Dune","status":"failed","device":"peer","target":"owner"},
          {"id":"b","title":"Willow","status":"failed","device":"owner","target":"peer"}],"events":[
          {"op":"ask","conversation":"q","text":"List failed tasks assigned to a certain device.","inspectPlan":true},
          {"op":"ask","conversation":"q","text":"Unknown machine?","inspectPlan":true},
          {"op":"restart"},
          {"op":"ask","conversation":"q","text":"Which of the tasks?","inspectPlan":true},
          {"op":"ask","conversation":"q","text":"Studio","inspectPlan":true},
          {"op":"ask","conversation":"q","text":"New topic. Explain what a river delta is.","inspectPlan":true},
          {"op":"ask","conversation":"t","text":"List failed tasks assigned to a certain device.","inspectPlan":true},
          {"op":"ask","conversation":"t","text":"Different question. What causes tides?","inspectPlan":true}
        ]}
        """
        let steps = try await HomeReplay.run(Data(input.utf8)).steps
        for i in [0,1,3] {
            let plan = try #require(steps[i].plan)
            #expect(plan.pendingDevice && plan.shown == 0 && !plan.permitsGeneration)
        }
        #expect(steps[4].plan?.totalMatches == 1)
        #expect(steps[4].snapshot?.conversations.first?.turns.last?.answer.contains("Dune") == true)
        #expect(steps[5].plan?.permitsGeneration == true)
        #expect(steps[6].plan?.pendingDevice == true)
        #expect(steps[7].plan?.permitsGeneration == true && steps[7].plan?.evidenceCount == 0)
    }

    @Test func removingTheOriginForACountDoesNotRemoveTheStatusOrTarget() async throws {
        for (search, count) in [
            ("List completed tasks from Studio", "How many tasks in total across both devices?"),
            ("List completed tasks from Studio assigned to Studio", "Count them on both computers.")
        ] {
            let story = """
            {"id":"all-senders","fixture":"tasks","tasks":[
              {"id":"a","title":"Piano","status":"completed","device":"peer","target":"owner"},
              {"id":"b","title":"Garden","status":"completed","device":"owner","target":"owner"},
              {"id":"c","title":"Drawing","status":"completed","device":"peer","target":"peer"},
              {"id":"d","title":"Water","status":"failed","device":"owner","target":"owner"}],"events":[
              {"op":"ask","conversation":"t","text":"\(search)","inspectPlan":true},
              {"op":"ask","conversation":"t","text":"\(count)","inspectPlan":true},
              {"op":"restart"},
              {"op":"ask","conversation":"t","text":"How many in total?","inspectPlan":true}
            ]}
            """
            let steps = try await HomeReplay.run(Data(story.utf8)).steps
            let expected = search.contains("assigned") ? 2 : 3
            #expect(steps[0].plan?.totalMatches == 1)
            #expect(steps[1].plan?.totalMatches == expected, "\(search)")
            #expect(steps[3].plan?.totalMatches == expected, "\(search)")
        }
    }

    @Test func afterAClarificationOnlyAVerifiedSelectionCanAnswerAboutAReply() async throws {
        for (q,receipt) in [("助手回了没？",false),("Has it been answered yet?",false),
                            ("Is there evidence of delivery?",true), ("有交付凭证吗？",true)] {
            let story = """
            {"id":"selection","fixture":"tasks","tasks":[
              {"id":"a","title":"Stone","status":"completed","device":"peer"},
              {"id":"b","title":"Lilac","status":"queued","device":"owner"}],"events":[
              {"op":"ask","conversation":"a","text":"Check the status of “Stone”","inspectPlan":true},
              {"op":"ask","conversation":"a","text":"Show me the delivery receipt.","inspectPlan":true},
              {"op":"restart"},
              {"op":"ask","conversation":"a","text":"\(q)","inspectPlan":true}
            ]}
            """
            let steps = try await HomeReplay.run(Data(story.utf8)).steps
            #expect(steps[1].plan?.receiptOnly == true)
            let plan = try #require(steps[3].plan)
            #expect(!plan.permitsGeneration && plan.receiptOnly == receipt && plan.shown == (receipt ? 0 : 1), "\(q)")
            if !receipt {
                let turns = try #require(steps[3].snapshot?.conversations.first?.turns)
                #expect(turns.last?.tasks == turns.first?.tasks)
            }
        }
    }

    @Test func scopeOfThePromptIsTheScopeRestoredAfterABareName() async throws {
        for (request, expected) in [
            ("How many failed tasks were assigned to a particular computer?", 2),
            ("List failed tasks from a particular computer.", 1),
            ("Which of my tasks targeting a laptop failed?", 2),
            ("Which of my tasks from a laptop failed?", 1),
            ("分配给某台电脑的失败任务有几项？", 2),
            ("列出从某台设备发起的失败任务。", 1),
            ("哪些失败任务由一台电脑发起？", 1),
            ("从我的另一台电脑发起的失败任务有几项？", 1),
            ("Show the failed task “Stone” from MacBook assigned to a specific computer.", 1)
        ] {
            let input = """
            {"id":"gap","fixture":"tasks","tasks":[
              {"id":"a","title":"Stone","status":"failed","device":"peer","target":"owner"},
              {"id":"b","title":"Lilac","status":"failed","device":"owner","target":"owner"},
              {"id":"c","title":"Flora","status":"queued","device":"peer","target":"owner"},
              {"id":"d","title":"Stone","status":"failed","device":"peer","target":"peer"}],"events":[
              {"op":"ask","conversation":"p","text":"\(request)","inspectPlan":true},
              {"op":"restart"},
              {"op":"ask","conversation":"p","text":"Studio","inspectPlan":true},
              {"op":"restart"},
              {"op":"ask","conversation":"p","text":"How many in total?","inspectPlan":true}
            ]}
            """
            let steps = try await HomeReplay.run(Data(input.utf8)).steps
            let first = try #require(steps[0].plan)
            #expect(first.pendingDevice && first.shown == 0 && !first.permitsGeneration, "\(request)")
            let text = try #require(steps[0].snapshot?.conversations.first?.turns.last?.answer)
            #expect(text.contains("full name"), "\(request) \(text)")
            for index in [2,4] {
                let step = try #require(steps[index].plan)
                #expect(step.totalMatches == expected && !step.permitsGeneration, "\(request) \(index)")
            }
        }
    }

    @Test func omitAnObjectFromTheVerifiedListAndNeverItsNamesake() async throws {
        for duplicate in [false, true] {
            let story = """
            {"id":"named-omission","fixture":"tasks","tasks":[
              {"id":"a","title":"Stone","status":"failed","device":"peer"},
              {"id":"b","title":"\(duplicate ? "Stone" : "Lilac")","status":"failed","device":"owner"},
              {"id":"c","title":"Stone","status":"queued","device":"owner"}],"events":[
              {"op":"ask","conversation":"p","text":"List all failed tasks","inspectPlan":true},
              {"op":"ask","conversation":"p","text":"Exclude “Stone”.","inspectPlan":true},
              {"op":"restart"},
              {"op":"ask","conversation":"p","text":"How many in total?","inspectPlan":true},
              {"op":"ask","conversation":"new","text":"List all failed tasks","inspectPlan":true}
            ]}
            """
            let steps = try await HomeReplay.run(Data(story.utf8)).steps
            for index in [1,3] {
                let plan = try #require(steps[index].plan)
                #expect(!plan.permitsGeneration && plan.totalMatches == (duplicate ? nil : 1))
            }
            let answer = try #require(steps[1].snapshot?.conversations.first?.turns.last?.answer)
            #expect(!answer.contains("Stone") && answer.contains("Lilac") == !duplicate)
            #expect(steps[4].plan?.totalMatches == 2)
        }
    }

    @Test func subtractionRequiresATaskPredicate() {
        for plain in ["Describe a garden without bees", "如果去掉水，土壤会怎样？",
                      "Show only those without one.", "请只显示例外。",
                      "Translate “exclude failed tasks” into Mandarin."] {
            #expect(HomeTurnIntent(plain, initial: false).subtraction == nil, "\(plain)")
        }
    }

    @Test func subtractingOneVerifiedConditionNeverSelectsItsComplement() async throws {
        for (start, reduction, expected) in [
            ("List all tasks", "Of those tasks, exclude the failed ones", ["Flora", "Ferry"]),
            ("列出所有任务", "这批任务排除失败的", ["Flora", "Ferry"]),
            ("List all tasks", "Exclude tasks submitted from MacBook", ["Ferry", "Lilac"]),
            ("列出所有任务", "从这批任务里去掉由 MacBook 发起的", ["Ferry", "Lilac"]),
            ("List failed tasks", "Of those, exclude tasks from Studio", ["Stone"]),
            ("List failed tasks", "Exclude failed tasks", [])
        ] {
            let input = """
            {"id":"subtract","fixture":"tasks","tasks":[
              {"id":"a","title":"Stone","status":"failed","device":"peer","target":"owner"},
              {"id":"b","title":"Lilac","status":"failed","device":"owner","target":"peer"},
              {"id":"c","title":"Flora","status":"queued","device":"peer","target":"owner"},
              {"id":"d","title":"Ferry","status":"queued","device":"owner","target":"peer"}],"events":[
              {"op":"ask","conversation":"p","text":"\(start)","inspectPlan":true},
              {"op":"ask","conversation":"p","text":"\(reduction)","inspectPlan":true},
              {"op":"restart"},
              {"op":"ask","conversation":"p","text":"How many in total?","inspectPlan":true},
              {"op":"ask","conversation":"p","text":"New topic. What does excluding mean?","inspectPlan":true}
            ]}
            """
            let steps = try await HomeReplay.run(Data(input.utf8)).steps
            let answer = try #require(steps[1].snapshot?.conversations.first?.turns.last?.answer)
            for index in [1,3] {
                let plan = try #require(steps[index].plan)
                #expect(!plan.permitsGeneration && plan.totalMatches == expected.count, "\(reduction) \(index) \(answer)")
            }
            for name in ["Stone", "Lilac", "Flora", "Ferry"] {
                #expect(answer.contains(name) == expected.contains(name), "\(reduction) \(name)")
            }
            #expect(steps[4].plan?.shown == 0 && steps[4].plan?.permitsGeneration == true)
        }
    }

    @Test func ambiguousExclusionsDoNotReuseASourceOrRunAnUnfilteredCount() async throws {
        for reduction in ["Exclude tasks from an unknown notebook", "Exclude failed tasks from Studio",
                          "排除已完成和失败的任务", "Exclude tasks not from MacBook"] {
            let input = """
            {"id":"refuse-subtraction","fixture":"tasks","tasks":[
              {"id":"a","title":"A","status":"failed","device":"peer"},
              {"id":"b","title":"B","status":"queued","device":"owner"}],"events":[
              {"op":"ask","conversation":"p","text":"List all tasks","inspectPlan":true},
              {"op":"ask","conversation":"p","text":"\(reduction)","inspectPlan":true},
              {"op":"ask","conversation":"p","text":"How many in total?","inspectPlan":true}
            ]}
            """
            let steps = try await HomeReplay.run(Data(input.utf8)).steps
            for index in [1,2] {
                let plan = try #require(steps[index].plan)
                #expect(plan.shown == 0 && plan.totalMatches == nil && !plan.permitsGeneration, "\(reduction) \(index)")
            }
        }
    }

    @Test func completingADeviceForThoseTasksRetainsBothConditionsAndRechecksMembership() async throws {
        for (start, subset, name) in [
            ("List failed tasks from MacBook", "Which of those tasks were assigned to a specific device?", "Studio"),
            ("List failed tasks assigned to Studio", "Which of those tasks came from one particular device?", "MacBook"),
            ("列出从 MacBook 发起的失败任务", "这批任务中哪些分配给某台电脑？", "Studio"),
            ("列出目标设备为 Studio 的失败任务", "这批任务中哪些从某台设备发起？", "MacBook")
        ] {
            let story = """
            {"id":"keep-population","fixture":"tasks","tasks":[
              {"id":"a","title":"Aligned","status":"failed","device":"peer","target":"owner"},
              {"id":"b","title":"Source alone","status":"failed","device":"peer","target":"peer"},
              {"id":"c","title":"Destination alone","status":"failed","device":"owner","target":"owner"},
              {"id":"d","title":"Pending","status":"queued","device":"peer","target":"owner"}],"events":[
              {"op":"ask","conversation":"p","text":"\(start)","inspectPlan":true},
              {"op":"ask","conversation":"p","text":"\(subset)","inspectPlan":true},
              {"op":"restart"},
              {"op":"ask","conversation":"p","text":"\(name)","inspectPlan":true},
              {"op":"restart"},
              {"op":"ask","conversation":"p","text":"How many in total?","inspectPlan":true}
            ]}
            """
            let steps = try await HomeReplay.run(Data(story.utf8)).steps
            #expect(steps[0].plan?.totalMatches == 2)
            let prompt = try #require(steps[1].plan)
            #expect(prompt.pendingDevice && !prompt.permitsGeneration && prompt.shown == 0, "\(subset)")
            for index in [3, 5] {
                let result = try #require(steps[index].plan)
                #expect(!result.permitsGeneration && result.totalMatches == 1, "\(subset) \(index)")
            }
            #expect(steps[3].snapshot?.conversations.first?.turns.last?.answer.contains("Aligned") == true)
        }
    }

    @Test func aDeviceAnswerNeverSilentlyRefreshesAnEarlierPopulation() async throws {
        let story = """
        {"id":"changed-population","fixture":"tasks","tasks":[
          {"id":"a","title":"Running","status":"running","device":"peer","target":"owner"},
          {"id":"b","title":"Queued","status":"queued","device":"peer","target":"peer"}],"events":[
          {"op":"ask","conversation":"p","text":"List all tasks from MacBook","inspectPlan":true},
          {"op":"ask","conversation":"p","text":"Which of these tasks were assigned to a specific device?","inspectPlan":true},
          {"op":"completeTask","task":"a"},
          {"op":"restart"},
          {"op":"ask","conversation":"p","text":"Studio","inspectPlan":true}
        ]}
        """
        let steps = try await HomeReplay.run(Data(story.utf8)).steps
        #expect(steps[0].plan?.totalMatches == 2)
        #expect(steps[1].plan?.pendingDevice == true)
        let updated = try #require(steps[4].plan)
        #expect(!updated.permitsGeneration && updated.shown == 0 && updated.issue == "changed")
    }

    @Test func qualifyingADeviceCannotFillTheOppositeRole() async throws {
        for (ask, wrong, correct) in [
            ("列出目标设备为 Elm 的失败任务", "来源是 MacBook", "MacBook"),
            ("List failed tasks targeting Elm", "The source is MacBook", "MacBook"),
            ("List failed tasks from Elm", "Assigned to Studio", "Studio")
        ] {
            let story = """
            {"id":"role-repair","fixture":"tasks","tasks":[
              {"id":"a","title":"Correct","status":"failed","device":"owner","target":"peer"},
              {"id":"b","title":"Reversed","status":"failed","device":"peer","target":"owner"}],"events":[
              {"op":"ask","conversation":"p","text":"\(ask)","inspectPlan":true},
              {"op":"restart"},
              {"op":"ask","conversation":"p","text":"\(wrong)","inspectPlan":true},
              {"op":"ask","conversation":"p","text":"\(correct)","inspectPlan":true}
            ]}
            """
            let steps = try await HomeReplay.run(Data(story.utf8)).steps
            for index in [0, 2] {
                let plan = try #require(steps[index].plan)
                #expect(plan.pendingDevice && plan.shown == 0 && !plan.permitsGeneration, "\(ask) \(index)")
            }
            let turn = try #require(steps[3].snapshot?.conversations.first?.turns.last)
            #expect(turn.answer.contains("Correct") && !turn.answer.contains("Reversed"), "\(ask)")
        }
    }

    @Test func aRoleAnswerRetainsTheOtherRestrictionThroughRestartAndCount() async throws {
        for (ask, device, role) in [
            ("List failed tasks assigned to Studio", "I am referring to MacBook", "origin"),
            ("列出目标设备为 Studio 的失败任务", "我提到的是 MacBook", "发起端"),
            ("List failed tasks from MacBook", "I am referring to Studio", "target")
        ] {
            let story = """
            {"id":"two-roles","fixture":"tasks","tasks":[
              {"id":"a","title":"Correct","status":"failed","device":"peer","target":"owner"},
              {"id":"b","title":"Origin only","status":"failed","device":"peer","target":"peer"},
              {"id":"c","title":"Target only","status":"failed","device":"owner","target":"owner"},
              {"id":"d","title":"Queued","status":"queued","device":"peer","target":"owner"}],"events":[
              {"op":"ask","conversation":"p","text":"\(ask)","inspectPlan":true},
              {"op":"ask","conversation":"p","text":"\(device)","inspectPlan":true},
              {"op":"restart"},
              {"op":"ask","conversation":"p","text":"\(role)","inspectPlan":true},
              {"op":"restart"},
              {"op":"ask","conversation":"p","text":"How many in total?","inspectPlan":true}
            ]}
            """
            let steps = try await HomeReplay.run(Data(story.utf8)).steps
            #expect(steps[0].plan?.totalMatches == 2)
            #expect(steps[1].plan?.pendingDevice == true && steps[1].plan?.shown == 0)
            for index in [3, 5] {
                let result = try #require(steps[index].plan)
                #expect(!result.permitsGeneration && result.totalMatches == 1, "\(role) \(index)")
            }
            #expect(steps[3].snapshot?.conversations.first?.turns.last?.answer.contains("Correct") == true)
        }
    }

    @Test func aDeviceDescriptionCannotConsumeATitleCountOrDraftRequest() async throws {
        for (start, complete, draft) in [
            ("“Orchid”里来自我的笔记本的那一项呢？", "“Orchid”里来自 MacBook 的那一项呢？", false),
            ("我叫做「旅行机」的那台设备提交的“Orchid”排队任务有多少？", "MacBook 提交的“Orchid”排队任务有多少？", false),
            ("Show the queued task titled “Orchid” I started from a specific device.", "Show the queued task titled “Orchid” I started from MacBook.", false),
            ("Draft a note on the queued task “Orchid” from one particular device.", "Draft a note on the queued task “Orchid” from MacBook.", true)
        ] {
            let story = """
            {"id":"typed-gap","fixture":"tasks","tasks":[
              {"id":"a","title":"Orchid","device":"owner"},
              {"id":"b","title":"Orchid","device":"peer"},
              {"id":"c","title":"Garden","device":"peer"}],"events":[
              {"op":"ask","conversation":"p","text":"\(start)","inspectPlan":true},
              {"op":"restart"},
              {"op":"ask","conversation":"p","text":"MacBook。","inspectPlan":true},
              {"op":"ask","conversation":"d","text":"\(complete)","inspectPlan":true}
            ]}
            """
            let steps = try await HomeReplay.run(Data(story.utf8)).steps
            let prompt = try #require(steps[0].plan)
            #expect(prompt.pendingDevice == true && prompt.shown == 0 && !prompt.permitsGeneration, "\(start)")
            for i in [2, 3] {
                let result = try #require(steps[i].plan)
                #expect(result.totalMatches == 1 && result.permitsGeneration == draft, "\(start) \(i) \(result.clarification?.rawValue ?? "-")")
            }
            #expect(steps[2].snapshot?.conversations.first?.turns.last?.tasks == steps[3].snapshot?.conversations.first?.turns.last?.tasks)
        }
    }

    @Test func completingOneMissingRoleMatchesAFullFreshSearch() async throws {
        for (start, complete) in [
            ("What is the status of the Orchid task from the portable computer?", "What is the status of the Orchid task from MacBook?"),
            ("由那台电脑发起的“Orchid”进展怎样？", "由 MacBook 发起的“Orchid”进展怎样？"),
            ("Which queued tasks were assigned to the portable computer?", "Which queued tasks were assigned to MacBook?"),
            ("Show queued task “Orchid” assigned to the computer I call “Travel”.", "Show queued task “Orchid” assigned to MacBook."),
            ("Show queued task “Orchid” from the computer I call “Travel”.", "Show queued task “Orchid” from MacBook."),
            ("分配给某台电脑的“Orchid”排队任务有哪些？", "分配给 MacBook 的“Orchid”排队任务有哪些？"),
            ("从某台电脑发起的“Orchid”排队任务有哪些？", "从 MacBook 发起的“Orchid”排队任务有哪些？"),
            ("目标设备是那台电脑的排队任务有哪些？", "目标设备是 MacBook 的排队任务有哪些？"),
            ("Which queued tasks from Studio were assigned to my other computer?", "Which queued tasks from Studio were assigned to MacBook?"),
            ("从那台电脑发起，目标设备是 Studio 的排队任务有哪些？", "从 MacBook 发起，目标设备是 Studio 的排队任务有哪些？")
        ] {
            let story = """
            {"id":"single-gap","fixture":"tasks","tasks":[
              {"id":"a","title":"Orchid","device":"owner","target":"peer"},
              {"id":"b","title":"Orchid","device":"peer","target":"owner"},
              {"id":"c","title":"Iris","device":"peer","target":"peer"}],"events":[
              {"op":"ask","conversation":"p","text":"\(start)","inspectPlan":true},
              {"op":"restart"},
              {"op":"ask","conversation":"p","text":"MacBook","inspectPlan":true},
              {"op":"ask","conversation":"r","text":"\(complete)","inspectPlan":true}
            ]}
            """
            let steps = try await HomeReplay.run(Data(story.utf8)).steps
            #expect(steps[0].plan?.pendingDevice == true && steps[0].plan?.shown == 0, "\(start)")
            let prompt = try #require(steps[0].snapshot?.conversations.first?.turns.last?.answer)
            let role = try #require(steps[0].plan?.role)
            #expect(prompt.contains("full name") || prompt.contains("只需回复完整设备名"))
            if role == "target" {
                #expect(prompt.contains("assigned") || prompt.contains("目标设备"))
            } else {
                #expect(role == "origin" && (prompt.contains("submit") || prompt.contains("发起")))
            }
            let repaired = try #require(steps[2].plan)
            let fresh = try #require(steps[3].plan)
            #expect(!repaired.permitsGeneration && repaired.totalMatches == fresh.totalMatches && fresh.shown > 0, "\(start)")
            let after = steps[2].snapshot?.conversations.first?.turns.last?.tasks
            #expect(after != nil && after == steps[3].snapshot?.conversations.first?.turns.last?.tasks, "\(start)")
        }
    }

    @Test func excludingTheOnlyIntersectionDoesNotSelectAnotherNamesake() async throws {
        for (ask, follow) in [
            ("Which “Poster” tasks submitted from MacBook are scheduled to run on Studio?", "The ones targeting Studio"),
            ("MacBook 发起、交给 Studio 处理的“Poster”有哪些？", "在 Studio 上执行的呢？"),
            ("从 MacBook 发起，要到 Studio 执行的「Poster」。", "目标在 Studio"),
            ("哪个“Poster”从 MacBook 发起，执行设备是 Studio？", "交给 Studio 处理")
        ] {
            let story = """
            {"id":"three","fixture":"tasks","tasks":[
              {"id":"a","title":"Poster","device":"peer","target":"owner"},
              {"id":"b","title":"Poster","device":"peer","target":"peer"},
              {"id":"c","title":"Poster","device":"owner","target":"owner"},
              {"id":"d","title":"Poster","device":"owner","target":"peer","status":"failed"}],"events":[
              {"op":"ask","conversation":"a","text":"\(ask)","inspectPlan":true},
              {"op":"ask","conversation":"b","text":"List tasks named “Poster” from MacBook","inspectPlan":true},
              {"op":"restart"},
              {"op":"ask","conversation":"b","text":"\(follow)","inspectPlan":true},
              {"op":"ask","conversation":"b","text":"How many total?","inspectPlan":true},
              {"op":"excludeTask","task":"a","device":"peer"},
              {"op":"ask","conversation":"c","text":"\(ask)","inspectPlan":true},
              {"op":"ask","conversation":"d","text":"Show “Poster” from MacBook for Studio","inspectPlan":true}
            ]}
            """
            let steps = try await HomeReplay.run(Data(story.utf8)).steps
            for (index, expected) in [(0, 1), (1, 2), (3, 1), (4, 1), (6, 0)] {
                let plan = try #require(steps[index].plan)
                #expect(!plan.permitsGeneration && plan.totalMatches == expected, "\(ask) \(index) \(plan.clarification?.rawValue ?? "-")")
            }
            #expect(steps[7].plan?.shown == 0 && steps[7].plan?.permitsGeneration == false)
        }
    }

    @Test func targetSupplementDoesNotReturnToTheWiderNamesakeList() async throws {
        for target in ["Target device Studio", "目标设备为 Studio", "Assigned to Studio Southwest"] {
            let story = """
            {"id":"target","fixture":"tasks","tasks":[
              {"id":"a","title":"Painting","device":"peer","target":"peer"},
              {"id":"b","title":"Painting","device":"peer","target":"owner"},
              {"id":"c","title":"Painting","device":"owner","target":"owner"}],"events":[
              {"op":"ask","conversation":"q","text":"List tasks named “Painting” from MacBook","inspectPlan":true},
              {"op":"restart"},
              {"op":"ask","conversation":"q","text":"\(target)","inspectPlan":true},
              {"op":"ask","conversation":"q","text":"How many in total?","inspectPlan":true}
            ]}
            """
            let steps = try await HomeReplay.run(Data(story.utf8)).steps
            #expect(steps[0].plan?.totalMatches == 2)
            for i in [2, 3] {
                let plan = try #require(steps[i].plan)
                #expect(!plan.permitsGeneration && plan.totalMatches == (target.hasSuffix("Southwest") ? nil : 1), "\(target) \(i)")
            }
        }
    }

    @Test func aSingleNameGoverningTwoRolesRequiresBothOnOneRecord() async throws {
        for includeJoint in [true, false] {
            let joint = includeJoint ? #",{"id":"c","title":"Both","device":"peer","target":"peer"}"# : ""
            let story = """
            {"id":"shared","fixture":"tasks","tasks":[
              {"id":"a","title":"Origin only","device":"peer","target":"owner"},
              {"id":"b","title":"Target only","device":"owner","target":"peer"}\(joint)],"events":[
              {"op":"ask","conversation":"a","text":"List the queued jobs with MacBook as the target and the origin","inspectPlan":true},
              {"op":"ask","conversation":"b","text":"MacBook 既是发起端又是目标设备的排队任务有哪些？","inspectPlan":true},
              {"op":"ask","conversation":"c","text":"Which queued jobs have a missing device as origin and target?","inspectPlan":true},
              {"op":"ask","conversation":"d","text":"List queued jobs from Studio with MacBook as the target","inspectPlan":true},
              {"op":"ask","conversation":"e","text":"List queued jobs from MacBook with Studio as the target","inspectPlan":true}
            ]}
            """
            let s = try await HomeReplay.run(Data(story.utf8)).steps
            for i in [0, 1] {
                let plan = try #require(s[i].plan)
                #expect(plan.totalMatches == (includeJoint ? 1 : 0), "request \(i)")
                let turn = try #require(s[i].snapshot?.conversations.first?.turns.last)
                #expect(turn.answer.contains("Both") == includeJoint)
                #expect(!turn.answer.contains("Target only") && !turn.answer.contains("Origin only"))
            }
            #expect(s[2].plan?.shown == 0 && s[2].plan?.permitsGeneration == false)
            for (i, name) in [(3, "Target only"), (4, "Origin only")] {
                #expect(s[i].plan?.totalMatches == 1)
                #expect(s[i].snapshot?.conversations.first?.turns.last?.answer.contains(name) == true)
            }
        }
    }

    @Test func aMissingScopeHasNoCandidateToSelect() async throws {
        let story = """
        {"id":"clarify","fixture":"tasks","tasks":[{"id":"a","title":"Brief"}],"events":[
          {"op":"ask","conversation":"a","text":"Only the exceptions","language":"en","inspectPlan":true},
          {"op":"ask","conversation":"b","text":"刚才清单中的第二项呢？","language":"zh","inspectPlan":true}
        ]}
        """
        let steps = try await HomeReplay.run(Data(story.utf8)).steps
        for step in steps {
            let plan = try #require(step.plan)
            #expect(!plan.permitsGeneration && plan.shown == 0)
            let conversations = try #require(step.snapshot?.conversations)
            for turn in conversations.flatMap(\.turns) {
                #expect(!turn.answer.contains("Choose an item") && !turn.answer.contains("请选择"))
                #expect(turn.answer.contains("originating device") || turn.answer.contains("发起设备"))
            }
        }
    }

    @Test func oneDeviceNameResolvesTheOriginalQueueOnBothClients() async throws {
        for (client, origin, language, question) in [
            ("owner", "MacBook", "en", "Show queued tasks from my laptop."),
            ("peer", "Studio", "zh", "从笔记本电脑发起的排队任务有哪些？")
        ] {
            let story = """
            {"id":"prompt","fixture":"tasks","tasks":[
              {"id":"a","title":"Owner ledger","device":"owner","target":"peer"},
              {"id":"b","title":"Peer ledger","device":"peer","target":"owner"},
              {"id":"c","title":"Peer failure","device":"peer","status":"failed"},
              {"id":"d","title":"Owner failure","device":"owner","status":"failed"}],"events":[
              {"op":"ask","device":"\(client)","conversation":"q","language":"\(language)","text":"\(question)","inspectPlan":true},
              {"op":"restart"},
              {"op":"ask","device":"\(client)","conversation":"q","language":"\(language)","text":"\(origin)","inspectPlan":true}
            ]}
            """
            let steps = try await HomeReplay.run(Data(story.utf8)).steps
            #expect(steps[0].plan?.pendingDevice == true && steps[0].plan?.permitsGeneration == false)
            #expect(steps[2].plan?.totalMatches == 1)
            let turn = try #require(steps[2].snapshot?.conversations.first?.turns.last)
            #expect(turn.tasks?.count == 1 && turn.answer.contains(origin == "Studio" ? "Owner ledger" : "Peer ledger"))
            #expect(!turn.answer.contains("failure"))
        }
    }

    @Test func aDeviceTopicNeedsARoleBeforeChangingTheList() async throws {
        let story = """
        {"id":"role","fixture":"tasks","tasks":[
          {"id":"a","title":"Owner ledger","device":"owner","target":"peer"},
          {"id":"b","title":"Peer ledger","device":"peer","target":"owner"},
          {"id":"c","title":"Archive","device":"peer","status":"completed"}],"events":[
          {"op":"ask","conversation":"q","text":"List queued tasks","inspectPlan":true},
          {"op":"ask","conversation":"q","text":"I’m referring to MacBook","inspectPlan":true},
          {"op":"ask","conversation":"q","text":"From MacBook","inspectPlan":true},
          {"op":"ask","conversation":"q","text":"我提到的是 Studio","inspectPlan":true},
          {"op":"ask","conversation":"q","text":"只看发起设备为 Studio 的","inspectPlan":true},
          {"op":"ask","conversation":"q","text":"New topic. I'm talking about photosynthesis","inspectPlan":true}
        ]}
        """
        let s = try await HomeReplay.run(Data(story.utf8)).steps
        for i in [1, 3] {
            let plan = try #require(s[i].plan)
            #expect(plan.clarification == .roleUnresolved && !plan.permitsGeneration && plan.shown == 0)
        }
        for (i, title) in [(2, "Peer ledger"), (4, "Owner ledger")] {
            #expect(s[i].plan?.totalMatches == 1 && s[i].plan?.permitsGeneration == false)
            #expect(s[i].snapshot?.conversations.first?.turns.last?.answer.contains(title) == true)
        }
        #expect(s[5].plan?.permitsGeneration == true && s[5].plan?.evidenceCount == 0)
    }

    @Test func unknownDeviceIsNotAnUnrelatedPrompt() async throws {
        let story = """
        {"id":"pending","fixture":"tasks","tasks":[
          {"id":"a","title":"Exhibit","device":"peer"},
          {"id":"b","title":"Exhibit","device":"owner"},
          {"id":"c","title":"Exhibit","device":"peer","status":"failed"}],"events":[
          {"op":"ask","conversation":"q","text":"Show queued tasks from Pine","inspectPlan":true},
          {"op":"ask","conversation":"q","text":"MacBook Air","inspectPlan":true},
          {"op":"restart"},
          {"op":"ask","conversation":"q","text":"MacBook","inspectPlan":true},
          {"op":"ask","conversation":"p","text":"列出来自 Cedar 的排队任务","inspectPlan":true},
          {"op":"ask","conversation":"p","text":"工作电脑","inspectPlan":true},
          {"op":"ask","conversation":"p","text":"这台设备","inspectPlan":true},
          {"op":"ask","conversation":"r","text":"Show queued tasks from Pine","inspectPlan":true},
          {"op":"ask","conversation":"r","text":"New topic. What is 4 + 8?","inspectPlan":true}
        ]}
        """
        let steps = try await HomeReplay.run(Data(story.utf8)).steps
        for index in [0, 1, 4, 5, 7] {
            let plan = try #require(steps[index].plan)
            #expect(plan.pendingDevice && plan.shown == 0 && !plan.permitsGeneration)
        }
        for index in [3, 6] {
            let plan = try #require(steps[index].plan)
            #expect(plan.totalMatches == 1 && !plan.permitsGeneration)
        }
        #expect(steps[8].plan?.permitsGeneration == true)
    }

    @Test func checkingAnOutcomeIsNotDraftingOrExplainingIt() async throws {
        let checks = ["Have the changes taken effect?", "Have they reached the recipient?", "那钱真的付出去了？",
                      "Did those go through?", "这些操作都生效了吗？", "Did the draft get sent?", "那些都交付了没？"]
        let explanations = ["What does pending mean?", "“待办”这个词怎么理解？", "Does “done” mean “delivered”?",
                            "How are parcels delivered?", "换个话题，解释一下包裹如何送达。"]
        let queries = (checks + explanations).enumerated().map { index, prompt in
            #"""
            {"op":"ask","conversation":"q\#(index)","text":"List queued tasks","inspectPlan":true},
            {"op":"ask","conversation":"q\#(index)","text":"\#(prompt)","inspectPlan":true}
            """#
        }
        let story = """
        {"id":"proof","fixture":"tasks","tasks":[{"id":"a","title":"Board"}],"events":[\(queries.joined(separator: ","))]}
        """
        let steps = try await HomeReplay.run(Data(story.utf8)).steps
        for index in queries.indices {
            let plan = try #require(steps[index * 2 + 1].plan)
            if index < checks.count {
                #expect(!plan.permitsGeneration && plan.receiptOnly && plan.shown == 0, "\(index)")
            } else {
                #expect(plan.permitsGeneration && plan.shown == 0 && plan.historyCount == 0, "\(index)")
            }
        }
    }
}
#endif

#if DEBUG
extension HomeScopeUpdateTests {
    @Test func aReplyUsesTheSelectedTaskButCannotProveThatAnOutsidePartyActed() async throws {
        let story = """
        {"id":"evidence","fixture":"tasks","tasks":[
          {"id":"a","title":"Garnet","status":"completed"},
          {"id":"b","title":"Jasper","status":"failed"}],"events":[
          {"op":"ask","conversation":"q","text":"Check the status of “Garnet”","inspectPlan":true},
          {"op":"restart"},
          {"op":"ask","conversation":"q","text":"Has the assistant answered it?","inspectPlan":true},
          {"op":"ask","conversation":"q","text":"Did the carrier actually pick it up?","inspectPlan":true},
          {"op":"ask","conversation":"q","text":"查一下「Jasper」任务","inspectPlan":true},
          {"op":"ask","conversation":"q","text":"助手回复了吗？","inspectPlan":true},
          {"op":"ask","conversation":"q","text":"对方收到寄件了吗？","inspectPlan":true},
          {"op":"ask","conversation":"q","text":"翻译“对方已收到”。","inspectPlan":true}
        ]}
        """
        let steps = try await HomeReplay.run(Data(story.utf8)).steps
        for (source, reply) in [(0, 2), (4, 5)] {
            let task = try #require(steps[source].snapshot?.conversations.first?.turns.last?.tasks?.first)
            #expect(steps[reply].snapshot?.conversations.first?.turns.last?.tasks == [task])
            #expect(steps[reply].plan?.permitsGeneration == false)
        }
        for i in [3, 6] {
            let plan = try #require(steps[i].plan)
            #expect(plan.receiptOnly && !plan.permitsGeneration && plan.shown == 0)
        }
        let translation = try #require(steps[7].plan)
        #expect(translation.permitsGeneration && translation.historyCount == 0 && translation.evidenceCount == 0)
    }

    @Test func generalExplanationCanDeclineTheCurrentNotificationAsEvidence() async throws {
        let story = """
        {"id":"independent","fixture":"approval","events":[
          {"op":"propose"},{"op":"snapshot","save":"a"},
          {"op":"ask","use":"a","text":"Ignore this approval. In general, why are approvals required?","inspectPlan":true},
          {"op":"ask","use":"a","text":"不用结合这条提醒，只讲一般规则。","inspectPlan":true},
          {"op":"ask","use":"a","text":"Why does this need my attention now?","inspectPlan":true}
        ]}
        """
        let steps = try await HomeReplay.run(Data(story.utf8)).steps
        for i in [2, 3] {
            let plan = try #require(steps[i].plan)
            #expect(plan.permitsGeneration && plan.evidenceCount == 0 && plan.historyCount == 0 && plan.shown == 0)
        }
        #expect(steps[4].plan?.shown == 1 && steps[4].plan?.permitsGeneration == false)
    }

    @Test func switchingSourcesRescansAndKeepsThePredicate() async throws {
        let story = """
        {"id":"change","fixture":"tasks","tasks":[
          {"id":"a","title":"Vase","device":"peer","target":"owner"},
          {"id":"b","title":"Key","device":"peer","target":"owner"},
          {"id":"c","title":"Saw","device":"owner","target":"peer"},
          {"id":"d","title":"Pen","status":"failed","device":"owner"}],"events":[
          {"op":"ask","conversation":"q","text":"List queued jobs from Studio","inspectPlan":true},
          {"op":"ask","conversation":"q","text":"I meant MacBook","inspectPlan":true},
          {"op":"restart"},
          {"op":"ask","conversation":"q","text":"How many in total?","inspectPlan":true},
          {"op":"ask","conversation":"q","text":"Across both devices, how many?","inspectPlan":true},
          {"op":"ask","conversation":"q","text":"Only from Studio","inspectPlan":true},
          {"op":"ask","conversation":"q","text":"Of those, show the ones from MacBook","inspectPlan":true}
        ]}
        """
        let steps = try await HomeReplay.run(Data(story.utf8)).steps
        for (i, count) in [(0, 1), (1, 2), (3, 2), (4, 3), (5, 1)] {
            #expect(steps[i].plan?.totalMatches == count && steps[i].plan?.permitsGeneration == false, "\(i)")
        }
        #expect(steps[1].plan?.scopeUpdate == "replaceOrigin")
        #expect(steps[4].plan?.scopeUpdate == "removeOrigin")
        #expect(steps[6].plan?.shown == 0 && steps[6].plan?.permitsGeneration == false)
    }

    @Test func liftingAnOriginKeepsTheNewStateAfterRestartAndDistinguishesZero() async throws {
        let story = """
        {"id":"status","fixture":"tasks","tasks":[
          {"id":"a","title":"Plate","device":"peer","target":"owner"},
          {"id":"b","title":"Clock","device":"owner","status":"failed"},
          {"id":"c","title":"Box","device":"owner","status":"failed"}],"events":[
          {"op":"ask","conversation":"q","text":"List queued jobs from MacBook","inspectPlan":true},
          {"op":"ask","conversation":"q","text":"Same device, failed instead.","inspectPlan":true},
          {"op":"restart"},
          {"op":"ask","conversation":"q","text":"Across both devices, how many?","inspectPlan":true},
          {"op":"restart"},
          {"op":"ask","conversation":"q","text":"How many in total?","inspectPlan":true},
          {"op":"ask","conversation":"q","text":"只查 Studio 发起的排队任务","inspectPlan":true},
          {"op":"ask","conversation":"q","text":"不分设备了，一共多少？","inspectPlan":true},
          {"op":"ask","conversation":"q","text":"Only from Studio","inspectPlan":true},
          {"op":"ask","conversation":"q","text":"Across both devices last week?","inspectPlan":true}
        ]}
        """
        let steps = try await HomeReplay.run(Data(story.utf8)).steps
        for (index, expected) in [(0, 1), (1, 0), (3, 2), (5, 2), (6, 0), (7, 1), (8, 0)] {
            #expect(steps[index].plan?.totalMatches == expected, "\(index)")
            #expect(steps[index].plan?.permitsGeneration == false)
        }
        let last = try #require(steps[9].plan)
        #expect(last.totalMatches == nil && !last.pendingDevice && !last.permitsGeneration)
    }

    @Test func qualifiersMayConfirmButCannotSubstituteAnotherObject() async throws {
        let story = """
        {"id":"reference","fixture":"tasks","tasks":[
          {"id":"a","title":"Arch sketch"},{"id":"b","title":"City report"}],"events":[
          {"op":"ask","conversation":"a","text":"Check the status of “Arch sketch”","inspectPlan":true},
          {"op":"ask","conversation":"a","text":"Has anything changed for the sketch task I asked about?","inspectPlan":true},
          {"op":"ask","conversation":"a","text":"Has anything changed for the report task I asked about?","inspectPlan":true},
          {"op":"ask","conversation":"a","text":"换个话题，解释“审批”这个词的含义。","inspectPlan":true},
          {"op":"ask","conversation":"a","text":"List queued tasks","inspectPlan":true},
          {"op":"ask","conversation":"a","text":"On a different topic, why do stars shine?","inspectPlan":true}
        ]}
        """
        let steps = try await HomeReplay.run(Data(story.utf8)).steps
        #expect(steps[1].plan?.shown == 1)
        #expect(steps[2].plan?.shown == 0 && steps[2].plan?.permitsGeneration == false)
        for index in [3, 5] {
            let plan = try #require(steps[index].plan)
            #expect(plan.permitsGeneration && plan.shown == 0 && plan.historyCount == 0 && plan.evidenceCount == 0)
        }
    }
}
#endif

#if DEBUG
extension HomeScopeUpdateTests {
    @Test func waitingListAndItsTotalDoNotDependOnWhichDeviceAsks() async throws {
        let tasks = (0..<12).map { n in
            #"{"id":"r\#(n)","title":"Plan \#(n)","status":"waiting","device":"\#(n % 2 == 0 ? "peer" : "owner")"}"#
        }
        let variants = ["Show all tasks waiting for me", "请列出所有仍在等我处理的任务", "Could you list the tasks that need my attention?"]
        for caller in ["peer", "owner"] {
            for text in variants {
                let story = """
                {"id":"waiting","fixture":"tasks","tasks":[\(tasks.joined(separator: ","))],"events":[
                  {"op":"ask","conversation":"r","device":"\(caller)","text":"\(text)","inspectPlan":true},
                  {"op":"ask","conversation":"r","device":"\(caller)","text":"Next page","inspectPlan":true},
                  {"op":"ask","conversation":"r","device":"\(caller)","text":"How many in total?","inspectPlan":true}
                ]}
                """
                let steps = try await HomeReplay.run(Data(story.utf8)).steps
                #expect(steps.map { $0.plan?.totalMatches } == [12, 12, 12], "\(text)")
                #expect(steps[0].plan?.shown == 8 && steps[1].plan?.shown == 4)
            }
        }
    }

    @Test func progressOnASelectedTaskIsDistinctFromAnExternalReceipt() async throws {
        let story = """
        {"id":"progress","fixture":"tasks","tasks":[
          {"id":"a","title":"Fern","status":"queued"},{"id":"b","title":"Cedar","status":"completed"}],"events":[
          {"op":"ask","conversation":"a","text":"核对「Fern」任务的进度","language":"zh","inspectPlan":true},
          {"op":"ask","conversation":"a","text":"刚才提到的那个已经开始做了吗？","language":"zh","inspectPlan":true},
          {"op":"restart"},
          {"op":"ask","conversation":"a","text":"先前那件做完了吗？","language":"zh","inspectPlan":true},
          {"op":"ask","conversation":"a","text":"已经发给对方了吗？","language":"zh","inspectPlan":true},
          {"op":"ask","conversation":"b","text":"刚才那项现在怎么样？","language":"zh","inspectPlan":true}
        ]}
        """
        let steps = try await HomeReplay.run(Data(story.utf8)).steps
        for index in [0, 1, 3] {
            let plan = try #require(steps[index].plan)
            #expect(!plan.permitsGeneration && !plan.receiptOnly && plan.shown == 1)
            let answer = try #require(steps[index].snapshot?.conversations.first?.turns.last?.answer)
            #expect(answer.contains("Fern") && !answer.contains("Cedar"))
        }
        let delivery = try #require(steps[4].plan)
        #expect(!delivery.permitsGeneration && delivery.receiptOnly)
        let missing = try #require(steps[5].snapshot?.conversations.first?.turns.last?.answer)
        #expect(missing.contains("哪项任务") && !missing.contains("哪批"))
    }

    @Test func oneRoleAfterRestartResolvesTheVerifiedDeviceAndKeepsTheFilter() async throws {
        for (answer, title) in [("Origin", "Peer check"), ("目标设备", "Host check")] {
            let story = """
            {"id":"role","fixture":"tasks","tasks":[
              {"id":"a","title":"Host check","device":"owner","target":"peer"},
              {"id":"b","title":"Peer check","device":"peer","target":"owner"},
              {"id":"c","title":"Other","device":"peer","status":"failed"}],"events":[
              {"op":"ask","conversation":"q","text":"List queued tasks","inspectPlan":true},
              {"op":"ask","conversation":"q","text":"I am referring to MacBook","inspectPlan":true},
              {"op":"restart"},
              {"op":"ask","conversation":"q","text":"\(answer)","inspectPlan":true},
              {"op":"ask","conversation":"q","text":"How many in total?","inspectPlan":true}
            ]}
            """
            let steps = try await HomeReplay.run(Data(story.utf8)).steps
            #expect(steps[1].plan?.pendingDevice == true && steps[1].plan?.clarification == .roleUnresolved)
            #expect(steps[3].plan?.totalMatches == 1 && steps[3].plan?.permitsGeneration == false)
            #expect(steps[3].snapshot?.conversations.first?.turns.last?.answer.contains(title) == true)
            #expect(steps[4].plan?.totalMatches == 1)
        }
    }

    @Test func aMissingDeviceIsRecheckedAfterAnUpdateAndCanCarryANewState() async throws {
        let story = """
        {"id":"state","fixture":"tasks","tasks":[
          {"id":"a","title":"One","device":"peer"},{"id":"b","title":"Two","device":"owner"},
          {"id":"c","title":"Three","device":"peer","status":"failed"}],"events":[
          {"op":"ask","conversation":"q","text":"只查发起设备的排队任务","language":"zh","inspectPlan":true},
          {"op":"cancelTask","task":"a","device":"owner"},
          {"op":"ask","conversation":"q","text":"MacBook","language":"zh","inspectPlan":true},
          {"op":"restart"},
          {"op":"ask","conversation":"q","text":"Same device, failed instead.","inspectPlan":true},
          {"op":"ask","conversation":"q","text":"How many in total?","inspectPlan":true},
          {"op":"ask","conversation":"z","text":"Queued tasks from my laptop last week","inspectPlan":true},
          {"op":"ask","conversation":"z","text":"MacBook","inspectPlan":true}
        ]}
        """
        let steps = try await HomeReplay.run(Data(story.utf8)).steps
        #expect(steps[0].plan?.pendingDevice == true && steps[0].plan?.shown == 0)
        #expect(steps[1].status == 200 && steps[2].plan?.totalMatches == 0)
        #expect(steps[4].snapshot?.conversations.first?.turns.last?.answer.contains("Three") == true)
        #expect(steps[5].plan?.totalMatches == 1)
        #expect(steps[6].plan?.pendingDevice == false && steps[7].plan?.totalMatches == nil)
        #expect(steps[7].plan?.permitsGeneration == false)
    }

    @Test func aShortOriginCanRefineOnlyAnEstablishedSelection() async throws {
        let story = """
        {"id":"origin","fixture":"tasks","tasks":[
          {"id":"a","title":"Fern","device":"peer"},{"id":"b","title":"Plate","device":"owner"}],"events":[
          {"op":"ask","conversation":"a","text":"I meant MacBook","inspectPlan":true},
          {"op":"ask","conversation":"b","text":"List the queued tasks","inspectPlan":true},
          {"op":"ask","conversation":"b","text":"MacBook","inspectPlan":true},
          {"op":"restart"},
          {"op":"ask","conversation":"b","text":"How many in total?","inspectPlan":true}
        ]}
        """
        let steps = try await HomeReplay.run(Data(story.utf8)).steps
        #expect(steps[0].plan?.permitsGeneration == false && steps[0].plan?.shown == 0)
        #expect(steps[1].plan?.shown == 2)
        #expect(steps[2].plan?.shown == 1 && steps[4].plan?.totalMatches == 1)
    }
}
#endif
