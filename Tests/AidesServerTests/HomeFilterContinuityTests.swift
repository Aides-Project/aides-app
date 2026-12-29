#if DEBUG
import Foundation
import Testing
@testable import AidesServer

struct HomeFilterContinuityTests {
    // The same origin can target either device. A correct count alone
    // cannot distinguish which side of an exclusion reached the user.
    private func story(_ questions: [String], extra: Int = 0, waiting: Bool = false) async throws -> [HomeReplay.Step] {
        var tasks = [
            ["id":"one", "title":"Orchid", "status":"failed", "device":"owner", "target":"peer"],
            ["id":"two", "title":"Jasper", "status":"failed", "device":"owner", "target":"owner"],
            ["id":"three", "title":"Robin", "status":"queued", "device":"owner", "target":"peer"],
            ["id":"four", "title":"Laurel", "status":"failed", "device":"peer", "target":"owner"],
            ["id":"five", "title":"Bamboo", "status":"queued", "device":"peer", "target":"peer"]
        ]
        if waiting {
            tasks.append(["id":"wait", "title":"Mallow", "status":"waiting", "device":"owner", "target":"owner"])
        }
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

    // Equal counts are intentionally insufficient. Change one end of
    // the request and re-verify the same member after restoring the cursor.
    @Test(arguments: [false, true])
    func aSingleEditWithRetainedConstraints(_ zh: Bool) async throws {
        let base = "List failed tasks from Studio assigned to MacBook"
        let replacements: [(String, [String])] = zh ? [
            ("其他条件不变，目标改为 Studio。", ["Jasper"]),
            ("把状态改成排队，其他条件不变。", ["Robin"]),
            ("其余条件不变，解除目标限制。", ["Orchid", "Jasper"])
        ] : [
            ("Switch the target device to Studio; keep the other filters.", ["Jasper"]),
            ("Keep the other filters, change the status filter to queued.", ["Robin"]),
            ("Clear the target filter, leave everything else unchanged.", ["Orchid", "Jasper"])
        ]
        for (question, expected) in replacements {
            let steps = try await story([base, question, "", "How many in total?"])
            try check(steps[1], expected, question)
            #expect(steps[3].plan?.totalMatches == expected.count)
            let original = steps[1].snapshot?.conversations.first?.turns.last?.tasks
            let later = steps[3].snapshot?.conversations.first?.turns.last?.tasks
            #expect(original?.map(\.version) == later?.map(\.version))
        }
    }

    @Test func aRolelessCorrectionDoesNotPickTheOriginOfADualQuery() async throws {
        for fragment in ["I meant the MacBook.", "I meant the Studio."] {
            let steps = try await story(["List failed tasks from Studio assigned to MacBook", fragment])
            #expect(steps[1].plan?.totalMatches == nil)
            #expect(steps[1].snapshot?.conversations.first?.turns.last?.tasks?.isEmpty != false)
        }
    }

    // A negative predicate and a positive predicate can temporarily
    // describe an empty set. Clearing only the negative must expose the
    // specific positive intersection, not the old list or the workspace.
    private func zero(_ steps: [HomeReplay.Step], at indices: [Int], for query: String) throws {
        for i in indices {
            let plan = try #require(steps[i].plan)
            #expect(!plan.permitsGeneration && plan.totalMatches == 0 && plan.shown == 0 && !plan.hasMore,
                    "\(query) step \(i), total \(plan.totalMatches ?? -1), \(plan.clarification?.rawValue ?? "-")")
            #expect(steps[i].snapshot?.conversations.first?.turns.last?.tasks?.isEmpty != false)
        }
    }

    @Test(arguments: [false, true], [false, true])
    func aStatusIntersectionKeepsThePriorOriginAndTarget(_ chinese: Bool, _ explicit: Bool) async throws {
        let only = chinese ? (explicit ? "这批任务只看失败的。" : "只看失败的任务。") :
            (explicit ? "Of those tasks, show only the failed ones." : "Only failed tasks.")
        let steps = try await story(["List all tasks", "Only from Studio", "Target device MacBook",
            chinese ? "排除失败的任务。" : "Exclude failed tasks.", only, "", "How many in total?",
            "Show the next page", chinese ? "解除排除条件。" : "Remove the exclusion.",
            "Change the status filter to queued.", "", "How many in total?"])
        try check(steps[2], ["Orchid", "Robin"], "two roles")
        try check(steps[3], ["Robin"], "exclude failed")
        try zero(steps, at: [4, 6, 7], for: only)
        try check(steps[8], ["Orchid"], "release exception after \(only)")
        try check(steps[9], ["Robin"], "change state while retaining roles")
        #expect(steps[11].plan?.totalMatches == 1)
    }

    @Test(arguments: [false, true], [false, true])
    func aTargetIntersectionAfterPagingDoesNotStartOver(_ chinese: Bool, _ explicit: Bool) async throws {
        let only = chinese ? (explicit ? "这批任务只看分配给 MacBook 的。" : "只看分配给 MacBook 的任务。") :
            (explicit ? "Of those tasks, show only those assigned to MacBook." : "Only tasks assigned to MacBook.")
        let steps = try await story(["List failed tasks from Studio",
            chinese ? "分配给 MacBook 的除外。" : "Except those assigned to MacBook.", "", "Show the next page",
            only, "", "How many in total?", "Show the next page", "Remove the exclusion.",
            "Drop the target filter.", "", "Show the next page"], extra: HomeOverviewPage.limit)
        let total = HomeOverviewPage.limit + 1
        #expect(steps[1].plan?.totalMatches == total && steps[1].plan?.hasMore == true)
        #expect(steps[3].plan?.totalMatches == total && steps[3].plan?.shown == 1 && steps[3].plan?.continuation == true)
        try zero(steps, at: [4, 6, 7], for: only)
        try check(steps[8], ["Orchid"], "release exception after \(only)")
        #expect(steps[9].plan?.totalMatches == total + 1 && steps[9].plan?.hasMore == true)
        #expect(steps[11].plan?.totalMatches == total + 1 && steps[11].plan?.shown == 2 && steps[11].plan?.continuation == true)
    }

    @Test(arguments: [false, true])
    func anExplicitSubsetCannotReplaceTheAlreadyBoundRole(_ chinese: Bool) async throws {
        let subset = chinese ? "这批任务只看分配给 Studio 的。" : "Of those tasks, show only those assigned to Studio."
        let original = chinese ? "只看分配给 MacBook 的任务。" : "Only tasks assigned to MacBook."
        let steps = try await story(["List failed tasks from Studio assigned to MacBook", subset, "",
                                     "How many in total?", "Show the next page", original, "", "How many in total?"])
        try check(steps[0], ["Orchid"], "original target")
        for i in [1, 3, 4, 5, 7] {
            let plan = try #require(steps[i].plan)
            // A repeated restriction to the first target cannot undo
            // the second. Ask again if both conditions cannot be proved.
            #expect(!plan.permitsGeneration && plan.shown == 0 &&
                    (plan.totalMatches == 0 || plan.totalMatches == nil && plan.clarification != nil),
                    "\(subset) step \(i), total \(plan.totalMatches ?? -1)")
            #expect(steps[i].snapshot?.conversations.first?.turns.last?.tasks?.isEmpty != false)
        }
    }

    @Test(arguments: ["Only tasks from Studio.", "只看由 Studio 发起的任务。"])
    func originDifferenceAlsoKeepsTheTargetAndState(_ only: String) async throws {
        let steps = try await story(["List failed tasks assigned to Studio", "Exclude tasks from Studio.",
                                     only, "", "How many in total?", "Remove the exclusion.", "The origin is MacBook."])
        try check(steps[0], ["Jasper", "Laurel"], "original")
        try check(steps[1], ["Laurel"], "difference")
        try zero(steps, at: [2, 4], for: only)
        try check(steps[5], ["Jasper"], "release exception after \(only)")
        try check(steps[6], ["Laurel"], "replace only origin")
    }

    @Test(arguments: ["其中目标是 Studio 的。", "其中目标是 Studio 的任务。", "改看目标是 Studio 的。"])
    func anExplicitRetargetAloneCanLeaveTheOriginalSet(_ edit: String) async throws {
        // Studio -> MacBook has one failure. MacBook -> MacBook has
        // none. Both senders have a different failed task on Studio.
        for (sender, prior, replacement) in [("Studio", ["Orchid"], "Jasper"), ("MacBook", [], "Laurel")] {
            let initial = "List failed tasks from \(sender) assigned to MacBook"
            let steps = try await story([initial, edit, "", "How many in total?", "Show the next page"])
            try check(steps[0], prior, initial)
            if edit.hasPrefix("改看") {
                try check(steps[1], [replacement], edit)
                #expect(steps[3].plan?.totalMatches == 1 && steps[4].plan?.shown == 0)
            } else {
                try zero(steps, at: [1, 3, 4], for: initial + edit)
            }
        }
    }

    @Test(arguments: ["排除从 Studio 发起的。", "别看从 Studio 发起的。"])
    func anOmittedOriginDoesNotBecomeAnAffirmativeSource(_ omit: String) async throws {
        let steps = try await story(["List failed tasks", omit, "", "How many in total?", "Remove the exclusion."])
        try check(steps[1], ["Laurel"], omit)
        #expect(steps[3].plan?.totalMatches == 1)
        try check(steps[4], ["Orchid", "Jasper", "Laurel"], "remove exclusion after \(omit)")
    }

    @Test(arguments: [false, true])
    func changeOneConditionAtATimeAfterTheLastPage(_ chinese: Bool) async throws {
        let steps = try await story(["List failed tasks from Studio assigned to Studio", "Show the next page", "",
            chinese ? "目标设备为 MacBook。" : "Target device MacBook.",
            chinese ? "状态改为排队。" : "Change the status filter to queued.",
            chinese ? "发起端改成 MacBook。" : "The origin is MacBook.", "", "How many in total?"],
            extra: HomeOverviewPage.limit)
        #expect(steps[0].plan?.totalMatches == HomeOverviewPage.limit + 1)
        #expect(steps[1].plan?.continuation == true && steps[1].plan?.shown == 1)
        try check(steps[3], ["Orchid"], "replace target")
        try check(steps[4], ["Robin"], "replace state")
        try check(steps[5], ["Bamboo"], "replace origin")
        #expect(steps[7].plan?.totalMatches == 1 && steps[7].plan?.permitsGeneration == false)
    }

    @Test(arguments: [false, true])
    func shortExceptionsSubtractOnlyTheNamedPredicate(_ chinese: Bool) async throws {
        for (base, edit, keep, before) in [
            ("List tasks from Studio assigned to MacBook", chinese ? "排队的除外。" : "Except the queued ones.",
             "Orchid", ["Orchid", "Robin"]),
            ("List failed tasks assigned to Studio", chinese ? "由 MacBook 发起的除外。" : "Except those from MacBook.",
             "Jasper", ["Jasper", "Laurel"]),
            ("List failed tasks from Studio", chinese ? "分配给 MacBook 的除外。" : "Except those assigned to MacBook.",
             "Jasper", ["Jasper", "Orchid"])
        ] {
            let steps = try await story([base, edit, "", "How many in total?",
                                         chinese ? "解除排除条件。" : "Remove the exclusion."])
            try check(steps[0], before, base)
            try check(steps[1], [keep], edit)
            #expect(steps[3].plan?.totalMatches == 1 && steps[3].plan?.permitsGeneration == false, "\(edit)")
            try check(steps[4], before, "restore after \(edit)")
        }
    }

    @Test(arguments: [false, true])
    func aFreshExclusionDoesNotConsumeAnUnreadItem(_ chinese: Bool) async throws {
        let query = chinese ? "列出失败任务，分配给 MacBook 的除外。" :
            "List failed tasks, except those assigned to MacBook."
        let steps = try await story(["", query, "", "How many in total?", "Remove the exclusion."], waiting: true)
        let waiting = try #require(steps[0].derived.first { $0.kind == .waiting })
        for step in steps {
            #expect(step.receipts[waiting.version]?.read == false && step.receipts[waiting.version]?.dismissed == false)
        }
        try check(steps[1], ["Jasper", "Laurel"], query)
        #expect(steps[3].plan?.totalMatches == 2 && steps[3].plan?.permitsGeneration == false)
        try check(steps[4], ["Jasper", "Laurel", "Orchid"], "remove only the exclusion")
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

/// Same titles, same counts, opposite flows. Expected pins come only
/// from the fixture's post-event observations, never from another query.
struct HomeRoleIntersectionTests {
    private func grid(_ prompts: [String], peer: Bool, control: String? = nil,
                      afterFirst: [[String:String]] = []) async throws -> [HomeReplay.Step] {
        let devices = ["owner", "peer"]
        var tasks = [[String:String]]()
        var events = [[String:Any]]()
        let client = peer ? "peer" : "owner"
        for from in devices {
            for to in devices {
                let id = "\(from)-\(to)"
                tasks.append(["id":id, "title":"Cuttings", "status":"failed", "device":from, "target":to])
                events.append(["op":"snapshot", "task":id, "device":client])
            }
        }
        tasks.append(["id":"extra", "title":"Cuttings", "status":"queued", "device":"owner", "target":"peer"])
        for (index, text) in prompts.enumerated() {
            if index == 1 { for action in afterFirst { events.append(action) } }
            if text.isEmpty { events.append(["op":"restart"]) }
            else {
                events.append(["op":"ask", "device":client, "language":peer ? "zh" : "en",
                               "conversation":"q", "text":text, "inspectPlan":true])
            }
        }
        if let control {
            events.append(["op":"ask", "device":client, "language":peer ? "zh" : "en",
                           "conversation":"separate", "text":control, "inspectPlan":true])
        }
        let data = try JSONSerialization.data(withJSONObject: ["id":"pin", "fixture":"tasks", "tasks":tasks, "events":events])
        return try await HomeReplay.run(data).steps
    }

    private func members(_ steps: [HomeReplay.Step], _ index: Int, _ ids: [Int], _ label: String) throws {
        let step = steps[index + 4]
        let plan = try #require(step.plan)
        let expected = try ids.map { i in try #require(steps[i].taskVersion) }
        let turn = try #require(step.snapshot?.conversations.first?.turns.last)
        let pins = turn.tasks?.map(\.version) ?? []
        #expect(!plan.permitsGeneration && plan.clarification == nil && plan.totalMatches == ids.count,
                "\(label) step \(index), \(plan.clarification?.rawValue ?? "-") result \(plan.totalMatches ?? -1)")
        #expect(Set(pins) == Set(expected) && pins.count == ids.count, "\(label) step \(index)")
        #expect(step.calls == 0)
    }

    enum Edit: CaseIterable, Sendable {
        case change, subset, clear, omit

        func phrase(_ zh: Bool) -> String {
            switch self {
            case .change: zh ? "把目标设备改为 MacBook。" : "Change the target filter to MacBook."
            case .subset: zh ? "刚才的清单里，哪些目标是 MacBook？" : "Among those tasks, which were assigned to MacBook?"
            case .clear: zh ? "解除目标设备限制。" : "Drop the target filter."
            case .omit: zh ? "不要列出从 Studio 发起的任务。" : "Don't show tasks from Studio."
            }
        }
    }

    @Test(arguments: Edit.allCases, [false, true])
    func sameTitleKeepsTheRightEndOfThePair(_ edit: Edit, _ peer: Bool) async throws {
        let first = edit == .omit ? "List failed tasks assigned to Studio" :
            "List failed tasks from Studio assigned to Studio"
        let expected: [Int] = switch edit {
        case .change: [1]
        case .subset: []
        case .clear: [0, 1]
        case .omit: [2]
        }
        let text = edit.phrase(peer)
        let steps = try await grid([first, text, "", "How many in total?", "Show the next page"], peer: peer)
        try members(steps, 0, edit == .omit ? [0, 2] : [0], first)
        #expect(steps[5].plan?.priorAnchor == .list)
        try members(steps, 1, expected, text)
        try members(steps, 3, expected, text)
        #expect(steps[8].plan?.totalMatches == expected.count && steps[8].plan?.shown == 0)
    }

    @Test(arguments: [false, true])
    func combinedAndEditedSearchesHaveTheSameMembers(_ zh: Bool) async throws {
        let original = "List failed tasks from Studio assigned to Studio"
        let toPeer = "List failed tasks from Studio assigned to MacBook"
        let fromPeer = "List failed tasks from MacBook assigned to Studio"
        let cases: [(String, String, String, [Int])] = [
            (original, zh ? "把目标设备改成 MacBook，列出失败的任务。" :
                "Change the target filter to MacBook, list failed tasks.", toPeer, [1]),
            (original, zh ? "把发起端改成 MacBook。" : "Change the origin filter to MacBook.", fromPeer, [2]),
            (original, zh ? "将发起设备换成 MacBook，列出失败的任务。" :
                "Switch the origin device to MacBook, list failed tasks.", fromPeer, [2]),
            ("List tasks assigned to Studio", zh ? "这批任务里只看从 MacBook 发起的失败任务。" :
                "Of those tasks, list failed tasks from MacBook.", fromPeer, [2]),
            ("List tasks from Studio", zh ? "这批任务里只看分配给 MacBook 的失败任务。" :
                "Of those tasks, list failed tasks assigned to MacBook.", toPeer, [1]),
            ("List tasks from MacBook", zh ? "这批任务里只看分配给 Studio 的排队任务。" :
                "Of those tasks, list queued tasks assigned to Studio.", "List queued tasks from MacBook assigned to Studio", []),
            ("List failed tasks assigned to Studio", zh ? "其中，不要列出从 Studio 发起的任务。" :
                "Of those tasks, don't show the ones from Studio.", fromPeer, [2])
        ]
        for (first, change, direct, expected) in cases {
            let steps = try await grid([first, change, "", "How many in total?"], peer: zh, control: direct)
            let reference = try #require(steps[8].snapshot?.conversations.first { $0.turns.first?.question == direct })
            let versions = try expected.map { id in try #require(steps[id].taskVersion) }
            #expect(steps[8].plan?.totalMatches == expected.count && steps[8].plan?.permitsGeneration == false, "\(direct)")
            #expect(Set(reference.turns.last?.tasks?.map(\.version) ?? []) == Set(versions), "\(direct)")
            #expect(steps[5].plan?.priorAnchor == .list)
            try members(steps, 1, expected, change)
            try members(steps, 3, expected, change)
        }
    }

    @Test(arguments: [false, true], [false, true])
    func twoExplicitReplacementsComposeLikeSeparateTurns(_ zh: Bool, _ target: Bool) async throws {
        let start = target ? "List failed tasks from Studio assigned to Studio" :
            "List failed tasks from MacBook assigned to MacBook"
        let device = target ? (zh ? "把目标改为 MacBook" : "Change the target filter to MacBook") :
            (zh ? "将发起端改为 Studio" : "Change the origin filter to Studio")
        let state = zh ? "状态改为排队" : "Set the status filter to queued"
        let replacements = target ? [state, device] : [device, state]
        for edits in [replacements, [replacements.joined(separator: zh ? "，" : ", ")]] {
            // The sole queued row is owner -> peer. The other four have
            // identical titles. Replacing only status later must keep
            // both ends, and replay must not reapply the old status.
            let from = ["op":"snapshot", "task":"extra", "device":zh ? "peer" : "owner"]
            let steps = try await grid([start] + edits + ["", "How many in total?",
                "Change the status filter to failed.", "", "How many in total?"], peer: zh, afterFirst: [from])
            let i = edits.count + 1
            try members(steps, 0, [target ? 0 : 3], start)
            for j in [i, i + 2] { try members(steps, j, [5], edits.joined(separator: " / ")) }
            for j in [i + 3, i + 5] { try members(steps, j, [1], "later status change") }
        }
    }

    @Test(arguments: [false, true])
    func anUnclearSecondEditNeverAppliesJustTheFirst(_ zh: Bool) async throws {
        let edit = zh ? "状态改为排队，发起端改为 Studio Annex。" :
            "Change the origin filter to Studio, set the status filter to failed or queued."
        let steps = try await grid(["List failed tasks from MacBook assigned to MacBook", edit,
                                    "", "How many in total?"], peer: zh)
        for i in [5, 7] {
            let plan = try #require(steps[i].plan)
            #expect(plan.shown == 0 && plan.totalMatches == nil && !plan.permitsGeneration && steps[i].calls == 0)
        }
    }

    @Test(arguments: [false, true])
    func anUnresolvedEditCannotReuseTheOtherEnd(_ zh: Bool) async throws {
        let edits = zh ? ["把发起端改成 MacBook Annex，列出失败任务。", "把目标设备改成 MacBook Annex，列出失败任务。"] :
            ["Change the origin filter to MacBook Annex, list failed tasks.",
             "Change the target filter to MacBook Annex, list failed tasks."]
        for edit in edits {
            let steps = try await grid(["List failed tasks from Studio assigned to Studio", edit,
                                        "", "How many in total?"], peer: zh)
            for i in [5, 7] {
                let plan = try #require(steps[i].plan)
                #expect(plan.clarification != nil && !plan.permitsGeneration && plan.totalMatches == nil &&
                        plan.shown == 0 && steps[i].calls == 0, "\(edit) step \(i)")
            }
        }
    }

    @Test(arguments: [false, true])
    func aReplacementRechecksTheOldGroupEvenWithoutAnExplicitKeepClause(_ zh: Bool) async throws {
        let initial = "List failed tasks from Studio assigned to MacBook"
        // A queued job becomes a second member of the *original* list.
        // A disjoint replacement could otherwise return a perfectly valid
        // new match even though its only anchor has changed.
        let changes = [["op":"startTask", "task":"extra"], ["op":"failTask", "task":"extra"]]
        let edits = zh ? ["把发起端改为 MacBook。", "状态改为排队。"] :
            ["Change the target filter to Studio.", "Remove the origin filter."]
        for edit in edits {
            let steps = try await grid([initial, edit], peer: zh, afterFirst: changes)
            try members(steps, 0, [1], initial)
            #expect(steps[5].status == 200 && steps[6].status == 200)
            let plan = try #require(steps[7].plan)
            #expect(plan.clarification == .scopeChanged && plan.shown == 0 &&
                    plan.totalMatches == nil && !plan.permitsGeneration, "\(edit)")
            #expect(steps[7].snapshot?.conversations.first?.turns.last?.tasks?.isEmpty != false)
        }
    }

    @Test func shorthandAndRoleAnswersStillDependOnTheOriginalGroup() async throws {
        let initial = "List failed tasks from Studio assigned to MacBook"
        let direct = "List failed tasks from Studio assigned to Studio"
        let changes = [["op":"startTask", "task":"extra"], ["op":"failTask", "task":"extra"]]
        let name = ["op":"ask", "conversation":"q", "text":"我指的是 Studio。", "language":"zh", "device":"peer"]
        for (follow, before) in [("Same device, queued instead.", changes),
                                 ("Across both devices, how many?", changes),
                                 ("目标设备", [name] + changes)] {
            let steps = try await grid([initial, follow], peer: true, control: direct, afterFirst: before)
            try members(steps, 0, [1], initial)
            let i = 1 + before.count
            let result = try #require(steps[4 + i].plan)
            #expect(result.clarification == .scopeChanged && result.shown == 0 &&
                    result.totalMatches == nil && !result.permitsGeneration, "\(follow)")
            // Losing the earlier proof never forbids a separate fresh search.
            try members(steps, i + 1, [0], direct)
        }
    }

    @Test(arguments: [false, true])
    func aReplacementKeepsTheExclusionUntilItIsExplicitlyLifted(_ zh: Bool) async throws {
        let omit = zh ? "分配给 MacBook 的除外。" : "Except those assigned to MacBook."
        let replace = zh ? "其他条件不变，目标改为 MacBook。" : "Keep everything else, change the target to MacBook."
        let clear = zh ? "其余条件不变，解除发起端限制。" : "Clear the origin filter, keep the other filters."
        let steps = try await grid(["List failed tasks from Studio assigned to Studio", omit, replace,
                                    "", "How many in total?", clear, "", "一共多少？",
                                    "Remove the exclusion.", "", "How many in total?"], peer: zh)
        for i in [0, 1] { try members(steps, i, [0], omit) }
        for i in [2, 4, 5, 7] { try members(steps, i, [], replace) }
        for i in [8, 10] { try members(steps, i, [1, 3], clear) }
    }

    @Test(arguments: [false, true])
    func aRoleAddedAfterTheInitialListSurvivesReplacingItsCursorSlot(_ zh: Bool) async throws {
        let replace = zh ? "其余条件照旧，目标改为 MacBook。" : "Change the origin to MacBook, keep everything else."
        let steps = try await grid(["List failed tasks", "Only from Studio", "Target device Studio",
                                    replace, "", "How many in total?"], peer: zh)
        try members(steps, 2, [0], "two added roles")
        for i in [3, 5] { try members(steps, i, [zh ? 1 : 2], replace) }
    }

    @Test(arguments: [false, true])
    func aNewMemberInvalidatesTheParentEvenWhenTheIntersectionIsEmpty(_ zh: Bool) async throws {
        // The queued owner -> peer row joins the failed list. It would
        // still be excluded by the requested target. The old scope must
        // be checked in full before reporting a zero.
        let edit = zh ? "这批任务里只看分配给 Studio 的失败任务。" :
            "Of those tasks, list failed tasks assigned to Studio."
        let steps = try await grid(["List failed tasks assigned to MacBook", edit], peer: zh,
            afterFirst: [["op":"startTask", "task":"extra"], ["op":"failTask", "task":"extra"]])
        try members(steps, 0, [1, 3], "prior")
        #expect(steps[5].status == 200 && steps[6].status == 200)
        let plan = try #require(steps[7].plan)
        #expect(plan.priorAnchor == .list && plan.clarification == .scopeChanged &&
                plan.shown == 0 && plan.totalMatches == nil && !plan.permitsGeneration)
    }

    @Test func aRevokedOriginalTargetIsNotAnInvitationToRebind() async throws {
        let events = try await grid(["List failed tasks from Studio assigned to MacBook",
            "Of those tasks, list failed tasks assigned to Studio.", "", "How many in total?"], peer: false,
            afterFirst: [["op":"revoke"]])
        try members(events, 0, [1], "prior")
        #expect(events[5].status == 200)
        for index in [6, 8] {
            #expect(events[index].plan?.totalMatches == nil && events[index].plan?.permitsGeneration != true)
            #expect(events[index].snapshot?.conversations.first?.turns.last?.tasks?.isEmpty != false)
        }
    }

    @Test(arguments: [false, true], [false, true])
    func anUnqualifiedCorrectionNeedsOnlyTheRole(_ target: Bool, _ peer: Bool) async throws {
        let name = peer ? "我指的是 MacBook。" : "I meant MacBook."
        let role = peer ? (target ? "目标设备" : "发起端") : (target ? "Target" : "Origin")
        let steps = try await grid(["List failed tasks from Studio assigned to Studio", name, "", role,
                                    "", "How many in total?"], peer: peer)
        let plan = try #require(steps[5].plan)
        #expect(plan.priorAnchor == .list && plan.clarification == .roleUnresolved && plan.pendingDevice &&
                plan.totalMatches == nil && plan.shown == 0 && !plan.permitsGeneration, "\(name)")
        try members(steps, 3, [target ? 1 : 2], name + role)
        try members(steps, 5, [target ? 1 : 2], name + role)
    }

    @Test(arguments: [false, true])
    func preservedFieldsAreNotSecondDeviceOperands(_ zh: Bool) async throws {
        let first = "List failed tasks from Studio assigned to MacBook"
        let edits: [(String, [Int])] = [
            (zh ? "发起设备不变，目标端换成 Studio。" :
                "Keep the origin, switch the target to Studio.", [0]),
            (zh ? "把发起设备改成 MacBook，目标端不变。" :
                "Set the origin to MacBook, keep the target unchanged.", [3]),
            (zh ? "不再限定目标设备，保留发起设备。" :
                "Remove the target filter, keep the origin device.", [0, 1]),
            (zh ? "目标端不变，不再限制发起设备。" :
                "Keep the target unchanged, clear the origin filter.", [1, 3]),
            (zh ? "在上次列出的结果中筛选目标为 Studio 的任务。" :
                "From the previous results, show tasks assigned to Studio.", []),
            (zh ? "在上次列出的结果中筛选目标为 MacBook 的任务。" :
                "From the previous results, show tasks assigned to MacBook.", [1])
        ]
        for (edit, ids) in edits {
            let steps = try await grid([first, edit, "", "How many in total?", "重新列出刚才的清单。"], peer: zh)
            try members(steps, 0, [1], first)
            for i in [1, 3, 4] { try members(steps, i, ids, edit) }
        }
        let except = zh ? "排除从 Studio 发起的这一部分。" : "Exclude the subset from Studio."
        let steps = try await grid(["List failed tasks assigned to MacBook", except, "", "How many in total?"], peer: zh)
        for i in [1, 3] { try members(steps, i, [3], except) }
    }

    @Test(arguments: [false, true])
    func aRoleConflictCannotRemoveEitherFilter(_ zh: Bool) async throws {
        let first = "List failed tasks from Studio assigned to MacBook"
        let edit = zh ? "保留目标设备，解除目标设备限制。" : "Keep the target, remove the target filter."
        let steps = try await grid([first, edit], peer: zh)
        let plan = try #require(steps[5].plan)
        #expect(plan.totalMatches == nil && plan.clarification != nil && plan.shown == 0 && !plan.permitsGeneration)
    }

    @Test(arguments: [false, true])
    func anUnnamedDeviceEditAsksForTheMissingRoleBeforeSearching(_ zh: Bool) async throws {
        let first = "List failed tasks from Studio assigned to MacBook"
        let unsure = zh ? "我需要换一个设备条件。" : "I need to change one of the device filters."
        let change = zh ? "把目标设备改为 Studio。" : "Change the target filter to Studio."
        let steps = try await grid([first, unsure, "", change], peer: zh)
        let plan = try #require(steps[5].plan)
        #expect(plan.totalMatches == nil && plan.clarification != nil && plan.shown == 0 && !plan.permitsGeneration)
        let message = try #require(steps[5].snapshot?.conversations.first?.turns.last?.answer.lowercased())
        #expect(message.contains(zh ? "发起" : "origin") && message.contains(zh ? "目标" : "target"))
        try members(steps, 3, [0], change)
        let pending = try await grid([first, unsure, "", "How many in total?"], peer: zh)
        let count = try #require(pending[7].plan)
        #expect(count.totalMatches == nil && count.shown == 0 && !count.permitsGeneration)
    }

    @Test func choosingARoleCannotReauthorizeTheSuppliedDevice() async throws {
        let input = """
        {"id":"loss","fixture":"tasks","tasks":[
          {"id":"a","title":"North","status":"failed","device":"owner","target":"owner"},
          {"id":"b","title":"South","status":"failed","device":"owner","target":"peer"}],"events":[
          {"op":"ask","conversation":"q","text":"List failed tasks from Studio assigned to Studio","inspectPlan":true},
          {"op":"ask","conversation":"q","text":"I meant MacBook.","inspectPlan":true},
          {"op":"revoke"},{"op":"restart"},
          {"op":"ask","conversation":"q","text":"Target","inspectPlan":true},
          {"op":"ask","conversation":"q","text":"How many in total?","inspectPlan":true}]}
        """
        let steps = try await HomeReplay.run(Data(input.utf8)).steps
        #expect(steps[1].plan?.clarification == .roleUnresolved && steps[2].status == 200)
        for step in steps.suffix(2) {
            #expect(step.plan?.totalMatches == nil && step.plan?.permitsGeneration != true)
            #expect(step.snapshot?.conversations.first?.turns.last?.tasks?.isEmpty != false)
        }
    }

    @Test(arguments: [false, true])
    func typedTargetConditionsWorkIndependentlyOfPhrasing(_ peer: Bool) throws {
        let a = UUID(), b = UUID()
        let labels = [(a, "Studio"), (b, "MacBook")]
        let first = HomeTurnIntent("List failed tasks from Studio assigned to Studio", initial: true, devices: labels)
        for subset in [false, true] {
            let simple = subset ? "Of those tasks, show only those assigned to MacBook." : "Target device MacBook."
            let direct = HomeTurnIntent(simple, initial: false, devices: labels)
            let expected = try #require(direct.addingTarget(to: first.query))
            #expect(expected.assignedTarget == (subset ? a : b))
            #expect(expected.intersectingTarget == (subset ? b : nil))
            let natural = HomeTurnIntent((subset ? Edit.subset : Edit.change).phrase(peer), initial: false, devices: labels)
            let actual = try #require(natural.addingTarget(to: first.query))
            #expect(actual.assignedTarget == expected.assignedTarget && actual.intersectingTarget == expected.intersectingTarget)
        }
    }
}
#endif
