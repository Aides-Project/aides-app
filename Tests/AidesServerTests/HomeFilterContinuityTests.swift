#if DEBUG
import Foundation
import Testing
@testable import AidesServer

struct HomeFilterContinuityTests {
    // The same origin can target either device. A correct count alone
    // cannot distinguish which side of an exclusion reached the user.
    private func story(_ questions: [String], extra: Int = 0) async throws -> [HomeReplay.Step] {
        var tasks = [
            ["id":"one", "title":"Orchid", "status":"failed", "device":"owner", "target":"peer"],
            ["id":"two", "title":"Jasper", "status":"failed", "device":"owner", "target":"owner"],
            ["id":"three", "title":"Robin", "status":"queued", "device":"owner", "target":"peer"],
            ["id":"four", "title":"Laurel", "status":"failed", "device":"peer", "target":"owner"],
            ["id":"five", "title":"Bamboo", "status":"queued", "device":"peer", "target":"peer"]
        ]
        for n in 0..<extra {
            tasks.append(["id":"p\(n)", "title":"Trellis \(n)", "status":"failed", "device":"owner", "target":"owner"])
        }
        let events: [[String:Any]] = questions.map { text in
            if text.isEmpty { return ["op":"restart"] }
            return ["op":"ask", "conversation":"q", "text":text, "inspectPlan":true]
        }
        let input = try JSONSerialization.data(withJSONObject: ["id":"filter", "fixture":"tasks", "tasks":tasks, "events":events])
        return try await HomeReplay.run(input).steps
    }

    private func check(_ step: HomeReplay.Step, _ expected: [String], _ note: String) throws {
        let plan = try #require(step.plan)
        #expect(!plan.permitsGeneration && plan.totalMatches == expected.count, "\(note): \(plan.clarification?.rawValue ?? "-")")
        let answer = try #require(step.snapshot?.conversations.first?.turns.last?.answer)
        for title in ["Orchid", "Jasper", "Robin", "Laurel", "Bamboo"] {
            #expect(answer.contains(title) == expected.contains(title), "\(note) \(title) \(answer)")
        }
    }

    @Test(arguments: [false, true])
    func targetSubtractionIsNotPositiveSelection(_ chinese: Bool) async throws {
        let omit = chinese ? "排除分配给 MacBook 的任务。" : "Exclude tasks assigned to MacBook."
        let steps = try await story(["List failed tasks from Studio", omit, "", "How many in total?",
                                     chinese ? "取消排除条件。" : "Remove the exclusion.", "", "一共多少？"])
        try check(steps[1], ["Jasper"], omit)
        #expect(steps[3].plan?.totalMatches == 1)
        try check(steps[4], ["Jasper", "Orchid"], "restore")
        #expect(steps[6].plan?.totalMatches == 2)
    }

    @Test(arguments: [false, true])
    func editingOnlyStatusRetainsBothDeviceRoles(_ chinese: Bool) async throws {
        let edit = chinese ? "状态改为排队。" : "Change the status filter to queued."
        let clear = chinese ? "取消状态限制。" : "Remove the status filter."
        let steps = try await story(["List failed tasks from Studio assigned to MacBook", edit, "",
                                     "How many in total?", clear, "", "How many in total?",
                                     "Target device Studio", "Drop the origin filter.", "", "一共多少？"])
        try check(steps[0], ["Orchid"], "before edit")
        try check(steps[1], ["Robin"], edit)
        #expect(steps[3].plan?.totalMatches == 1)
        try check(steps[4], ["Orchid", "Robin"], clear)
        #expect(steps[6].plan?.totalMatches == 2)
        try check(steps[7], ["Jasper"], "target")
        try check(steps[8], ["Jasper", "Laurel"], "origin")
        #expect(steps[10].plan?.totalMatches == 2)
    }

    @Test func excludedTargetSurvivesPagingAndAnEmptyIntersection() async throws {
        let steps = try await story(["List failed tasks from Studio", "Exclude tasks assigned to MacBook",
                                     "", "Show the next page", "How many in total?", "目标设备为 MacBook", "",
                                     "How many in total?"], extra: HomeOverviewPage.limit)
        let more = try #require(steps[3].plan)
        #expect(more.continuation && more.shown == 1 && more.totalMatches == HomeOverviewPage.limit + 1)
        for i in [1, 3] {
            let answer = try #require(steps[i].snapshot?.conversations.first?.turns.last?.answer)
            #expect(!answer.contains("Orchid") && !answer.contains("Laurel"))
        }
        #expect(steps[4].plan?.totalMatches == HomeOverviewPage.limit + 1)
        try check(steps[5], [], "excluded target")
        #expect(steps[7].plan?.totalMatches == 0)
    }

    @Test(arguments: [false, true])
    func replacingAnExclusionNeedsAnExplicitEdit(_ chinese: Bool) async throws {
        let edit = chinese ? "改为排除分配给 Studio 的任务。" : "Instead, exclude tasks assigned to Studio."
        let second = chinese ? "还要排除失败的任务。" : "Also exclude failed tasks."
        let steps = try await story(["List failed tasks from Studio", "Exclude tasks assigned to MacBook",
                                     edit, "", "How many in total?", second, "", "How many in total?"])
        try check(steps[2], ["Orchid"], edit)
        #expect(steps[4].plan?.totalMatches == 1)
        for index in [5, 7] {
            let plan = try #require(steps[index].plan)
            #expect(!plan.permitsGeneration && plan.shown == 0 && plan.totalMatches == nil)
        }
    }

    @Test(arguments: ["Of those tasks, show the queued ones.", "这批任务里哪些正在排队？"])
    func disjointStatesCannotFallBackToTheOldTotal(_ subset: String) async throws {
        let steps = try await story(["List failed tasks from Studio", subset, "", "How many in total?"])
        try check(steps[0], ["Orchid", "Jasper"], "initial")
        for index in [1, 3] {
            let plan = try #require(steps[index].plan)
            #expect(!plan.permitsGeneration && plan.shown == 0)
            #expect(plan.totalMatches == 0 || (plan.totalMatches == nil && plan.clarification != nil))
        }
    }

    @Test func losingTheExcludedDeviceDoesNotRecoverAPreviousLargerList() async throws {
        let input = """
        {"id":"unpair","fixture":"tasks","tasks":[
          {"id":"a","title":"Orchid","target":"peer"},
          {"id":"b","title":"Jasper","target":"owner"}],"events":[
          {"op":"ask","conversation":"q","text":"List queued tasks","inspectPlan":true},
          {"op":"ask","conversation":"q","text":"Exclude tasks assigned to MacBook","inspectPlan":true},
          {"op":"revoke"},{"op":"restart"},
          {"op":"ask","conversation":"q","text":"How many in total?","inspectPlan":true}]}
        """
        let steps = try await HomeReplay.run(Data(input.utf8)).steps
        try check(steps[1], ["Jasper"], "before revocation")
        #expect(steps[2].status == 200)
        let after = try #require(steps.last)
        #expect(after.plan?.totalMatches == nil && (after.plan?.shown ?? 0) == 0 &&
                after.snapshot?.conversations.first?.turns.last?.tasks?.isEmpty != false)
    }

    @Test func aNewConditionDoesNotUseAnUnknownDeviceOrAnInstructionInAQuote() async throws {
        let steps = try await story(["List all tasks", "Of those tasks, show the failed ones.",
                                     "Translate “Exclude tasks assigned to MacBook” into French.",
                                     "Back to the task list, how many in total?",
                                     "Exclude tasks assigned to MacBook South", "", "How many in total?"])
        try check(steps[1], ["Orchid", "Jasper", "Laurel"], "status")
        #expect(steps[2].plan?.shown == 0 && steps[2].plan?.evidenceCount == 0)
        #expect(steps[3].plan?.totalMatches == 3)
        for i in [4, 6] {
            let plan = try #require(steps[i].plan)
            #expect(!plan.permitsGeneration && plan.shown == 0 && plan.totalMatches == nil)
        }
    }
}
#endif
