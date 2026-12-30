#if DEBUG
import AidesCore
import Foundation
import Testing
@testable import AidesServer

extension HomeReplayTests {
    @Test func approvedSourceControlsDoNotComeFromQuestionsOrThePreviousTurn() async throws {
        let story = """
        {"id":"devices","fixture":"tasks","tasks":[
          {"id":"red","title":"Elm","status":"completed","device":"peer"},
          {"id":"blue","title":"Elm","target":"peer"}],"events":[
          {"op":"ask","conversation":"q","text":"Show all completed tasks from MacBook","inspectPlan":true},
          {"op":"ask","conversation":"q","text":"Next page","inspectPlan":true},
          {"op":"restart"},
          {"op":"ask","conversation":"q","text":"目标换成 Studio，只查 Elm。","language":"zh","inspectPlan":true},
          {"op":"ask","conversation":"q","text":"改写为两句","language":"zh","inspectPlan":true},
          {"op":"ask","device":"peer","conversation":"q","text":"My copy","inspectPlan":true}
        ]}
        """
        let steps = try await HomeReplay.run(Data(story.utf8)).steps
        for i in [0, 1, 3, 4] {
            let plan = try #require(steps[i].plan)
            #expect(steps[i].status == 200 && plan.permitsGeneration && plan.operation == "general")
            #expect(plan.totalMatches == nil && plan.shown == 0 && plan.statusFilterCount == 0)
            #expect(!plan.checksEarlierList && plan.evidenceCount == 0 && plan.historyCount == 0)
            let answer = try #require(steps[i].snapshot?.conversations.first?.turns.last)
            #expect(answer.tasks == nil && answer.itemVersions == nil)
        }
        #expect(steps[5].status == 409 && steps[5].plan == nil)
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
        for step in steps.prefix(2) {
            #expect(step.snapshot?.conversations.first?.turns.first?.tasks == nil)
        }
        #expect(steps[2].status == 409 && steps[2].taskStatus == nil)
        #expect(steps[3...8].map(\.taskStatus) == [.running, .waiting, .queued, .cancelled, .running, .failed])
        #expect(steps[10].snapshot?.conversations.first?.turns.first?.tasks == nil && steps[10].taskStatus == nil)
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
