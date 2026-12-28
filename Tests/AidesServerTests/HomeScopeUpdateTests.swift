#if DEBUG
import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct HomeScopeUpdateTests {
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
        let checks = ["Did those go through?", "这些操作都生效了吗？", "Did the draft get sent?", "那些都交付了没？"]
        let explanations = ["How are parcels delivered?", "换个话题，解释一下包裹如何送达。"]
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
