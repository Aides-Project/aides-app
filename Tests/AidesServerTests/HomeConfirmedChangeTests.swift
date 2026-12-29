#if DEBUG
import AidesCore
import Foundation
import Testing
import Vapor
@testable import AidesServer

/// The host test supplies a confirmed enum and UUID, never a model proposal.
/// The real page scanner is local to homeOverviewPage. Until it accepts an
/// edit directly, compare its fixed text transport with the typed mutation
/// and require identical cursor positions, scope, rows and persisted pins.
struct HomeConfirmedChangeTests {
    private func fixture() async throws -> HomeReplayHost {
        var tasks = [[String: String]]()
        for status in ["failed", "queued"] {
            for (from, origin) in ["owner", "peer"].enumerated() {
                for (to, target) in ["owner", "peer"].enumerated() {
                    tasks.append(["id": "\(status.prefix(1))\(from)\(to)", "title": "Parcel",
                                  "status": status, "device": origin, "target": target])
                }
            }
        }
        let data = try JSONSerialization.data(withJSONObject: [
            "id": "confirmed-field", "fixture": "tasks", "tasks": tasks, "events": []
        ])
        return try await HomeReplayHost(JSONDecoder().decode(HomeReplay.Story.self, from: data))
    }

    private func members(_ plan: HomeReplyPlan, _ ids: [String], _ host: HomeReplayHost) throws {
        let expected = try Set(ids.map { try host.taskID($0) })
        try #require(!plan.supportsGeneration && plan.page.issue == nil && plan.page.scope != nil,
                     "turn \(plan.conversation.turns.count), expected \(ids), got \(plan.page.focus)")
        #expect(plan.page.totalMatches == expected.count && plan.tasks.count == expected.count)
        #expect(Set(plan.tasks.map(\.taskID)) == expected)
        #expect(Set(plan.page.aggregateTasks.keys) == expected)
    }

    @Test func newRevisionOfTheOriginalListBlocksRoleConfirmation() async throws {
        let host = try await fixture()
        defer { host.cleanup() }
        let state = await host.service.store.snapshot()
        let id = UUID()
        var ask = HomeAgentAction(workspaceID: try #require(state.workspaceID), action: .ask)
        ask.conversationID = id
        ask.question = "List queued tasks from Studio assigned to Studio"
        _ = try await host.service.homeAction(ask, device: host.owner)
        ask.question = "Switch to MacBook."
        let pending = try await host.service.homeAction(ask, device: host.owner)
        var edit = try #require(pending.scopeCorrections?[id]?.initial)
        edit.origin = .device(host.peer)
        try await HomeReplayTasks.change("cancelTask", task: host.taskID("q00"), on: host.service,
                                         device: host.owner, value: nil)
        let now = await host.service.store.snapshot()
        ask.question = "Origin"
        let changed = try HomeReplyPlan(ask, in: now, device: host.owner, now: .now)
        #expect(!changed.supportsGeneration && changed.tasks.isEmpty && changed.page.issue == .changed)
        ask.question = nil
        ask.scopeEdit = edit
        await #expect(throws: (any Error).self) { try await host.service.homeAction(ask, device: host.owner) }
        let after = try await host.service.homeSnapshot(host.owner)
        #expect(after.conversations.first?.turns.count == 2)
        #expect(after.scopeCorrections == nil)
    }

    @Test func incompleteRoleChangesNeverFallBackToAnAnswerOrUnrelatedTasks() async throws {
        let host = try await fixture()
        defer { host.cleanup() }
        let initial = await host.service.store.snapshot()
        var ask = HomeAgentAction(workspaceID: try #require(initial.workspaceID), action: .ask)
        ask.conversationID = UUID()
        ask.question = "List queued jobs sent from MacBook to Studio"
        _ = try await host.service.homeAction(ask, device: host.owner)
        let state = await host.service.store.snapshot()
        for text in ["Change the target to Studio or MacBook.", "Make MacBook the target unless it failed.",
                     "Switch the source to MacBook Air.", "换成 Studio 或 MacBook。", "把目标改为 MacBook，再把状态改为已完成。"] {
            ask.question = text
            let plan = try HomeReplyPlan(ask, in: state, device: host.owner, now: .now)
            #expect(!plan.supportsGeneration && plan.tasks.isEmpty && plan.page.totalMatches == nil, "\(text)")
        }
        for text in ["What is a queue?", "Explain what a target device means.", "什么是发起端？"] {
            ask.question = text
            let general = try HomeReplyPlan(ask, in: state, device: host.owner, now: .now)
            #expect(general.tasks.isEmpty && general.page.devicePrompt == nil && general.page.focus == .general, "\(text)")
        }
    }

    @Test func anIncompleteEditCannotReuseAMatchingCountOrPage() async throws {
        let host = try await fixture()
        defer { host.cleanup() }
        let initial = await host.service.store.snapshot()
        var ask = HomeAgentAction(workspaceID: try #require(initial.workspaceID), action: .ask)
        ask.conversationID = UUID()
        ask.question = "Which queued jobs were sent from Studio to Studio?"
        _ = try await host.service.homeAction(ask, device: host.owner)
        let state = await host.service.store.snapshot()
        for text in ["How many of those if we change the target to MacBook or Studio?",
                     "Show the next page, but change the source to MacBook Air.",
                     "How many of those if we switch the status to failed or complete?",
                     "按刚才的结果，改成由 Studio 或 MacBook 发起，一共有多少？",
                     "下一页，目标换成 MacBook 或 Studio。"] {
            ask.question = text
            let plan = try HomeReplyPlan(ask, in: state, device: host.owner, now: .now)
            #expect(plan.tasks.isEmpty && plan.page.totalMatches == nil && !plan.supportsGeneration, "\(text)")
        }
        // Counts coincide but membership differs. Check each identity.
        for (query, ids) in [("Can I get a count?", ["q00"]),
                             ("Make MacBook the target.", ["q01"]),
                             ("Switch the origin to MacBook.", ["q10"])] {
            ask.question = query
            try members(HomeReplyPlan(ask, in: state, device: host.owner, now: .now), ids, host)
        }
    }

    @Test(arguments: [false, true])
    func restatingStatusCountsThePinnedRouteAfterOneEndpointIsRemoved(_ origin: Bool) async throws {
        let host = try await fixture()
        defer { host.cleanup() }
        let initial = await host.service.store.snapshot()
        var ask = HomeAgentAction(workspaceID: try #require(initial.workspaceID), action: .ask)
        ask.conversationID = UUID()
        ask.question = "List failed jobs sent from MacBook to Studio."
        _ = try await host.service.homeAction(ask, device: host.owner)
        ask.question = origin ? "Remove the restriction on the origin." : "Remove the restriction on the target."
        let expected = origin ? ["f00", "f10"] : ["f10", "f11"]
        let changed = await host.service.store.snapshot()
        try members(HomeReplyPlan(ask, in: changed, device: host.owner, now: .now), expected, host)
        _ = try await host.service.homeAction(ask, device: host.owner)
        let state = await host.service.store.snapshot()
        for count in ["How many failed jobs still match?", "现在还有几项失败任务符合条件？"] {
            ask.question = count
            let result = try HomeReplyPlan(ask, in: state, device: host.owner, now: .now)
            try members(result, expected, host)
            #expect(result.page.countOnly)
        }
        ask.question = "How many queued jobs still match?"
        let other = try HomeReplyPlan(ask, in: state, device: host.owner, now: .now)
        #expect(!other.supportsGeneration && other.tasks.isEmpty && other.page.totalMatches == nil)
        ask.question = "List all queued jobs in the workspace."
        let separate = try HomeReplyPlan(ask, in: state, device: host.owner, now: .now)
        try members(separate, ["q00", "q01", "q10", "q11"], host)
    }

    @Test func aSharedDeviceMustGovernTwoDifferentRoles() async throws {
        let host = try await fixture()
        defer { host.cleanup() }
        let state = await host.service.store.snapshot()
        var ask = HomeAgentAction(workspaceID: try #require(state.workspaceID), action:.ask)
        for query in ["List queued tasks with MacBook as both the originating device and the execution target.",
                      "Show queued tasks with MacBook as both target and the originating device."] {
            ask.conversationID = UUID()
            ask.question = query
            try members(HomeReplyPlan(ask, in:state, device:host.owner, now:.now), ["q11"], host)
        }
        for query in ["Show queued tasks with MacBook as both origin and the originating device.",
                      "Show queued tasks with MacBook Air as both target and origin.",
                      "Show failed tasks with MacBook as both source and target except today."] {
            #expect(HomeTaskRoute(query.lowercased().trimmingCharacters(in:.punctuationCharacters),
                                  devices: [(host.peer, "MacBook")]) == nil)
        }
    }

    @Test func aBareReplacementIsNotFreeTextAfterAnUnresolvedRoute() async throws {
        let host = try await fixture()
        defer { host.cleanup() }
        let initial = await host.service.store.snapshot()
        var ask = HomeAgentAction(workspaceID: try #require(initial.workspaceID), action:.ask)
        ask.conversationID = UUID()
        ask.question = "列出从 Studio 发起、交给 Unknown 处理的失败任务。"
        _ = try await host.service.homeAction(ask, device:host.owner)
        let state = await host.service.store.snapshot()
        for change in ["改查 MacBook 的。","Switch to Studio."] {
            ask.question = change
            let blocked = try HomeReplyPlan(ask, in:state, device:host.owner, now:.now)
            #expect(!blocked.supportsGeneration && blocked.tasks.isEmpty && blocked.page.totalMatches == nil)
        }
    }

    @Test(arguments: [false, true])
    func roleEditorRechecksThePriorListAndOnlyActsOnExplicitSubmission(_ origin: Bool) async throws {
        let host = try await fixture()
        defer { host.cleanup() }
        let state = await host.service.store.snapshot()
        let workspace = try #require(state.workspaceID)
        let thread = UUID()
        var ask = HomeAgentAction(workspaceID: workspace, action: .ask)
        ask.conversationID = thread
        ask.question = "List failed tasks from Studio assigned to Studio"
        _ = try await host.service.homeAction(ask, device: host.owner)
        ask.question = "Change the device to MacBook."
        let pending = try await host.service.homeAction(ask, device: host.owner)
        #expect(pending.conversations.first?.turns.last?.tasks == nil)
        let service = try await AidesService(host: host.service.host)
        let reopened = try await service.homeSnapshot(host.owner)
        let offered = try #require(reopened.scopeCorrections?[thread])
        #expect(offered.initial.origin == .device(host.owner) && offered.initial.target == .device(host.owner))
        #expect(offered.statuses == [.failed])
        let foreign = try await service.homeSnapshot(host.peer)
        #expect(foreign.scopeCorrections == nil)
        var edit = offered.initial
        if origin { edit.origin = .device(host.peer) }
        else { edit.target = .device(host.peer) }
        var submit = HomeAgentAction(workspaceID: workspace, action: .ask)
        submit.language = origin ? "zh" : "en"
        submit.conversationID = thread
        submit.scopeEdit = edit
        await #expect(throws: (any Error).self) { try await service.homeAction(submit, device: host.peer) }
        let saved = try await service.homeAction(submit, device: host.owner)
        let result = try #require(saved.conversations.first?.turns.last)
        let matching = try host.taskID(origin ? "f10" : "f01")
        #expect(result.tasks?.map(\.taskID) == [matching] && saved.scopeCorrections == nil)
        #expect(result.question == offered.question(for: edit, chinese: origin))
        await #expect(throws: (any Error).self) { try await service.homeAction(submit, device: host.owner) }
        ask.question = "How many in total?"
        let counted = try await service.homeAction(ask, device: host.owner)
        #expect(counted.conversations.first?.turns.last?.tasks?.map(\.taskID) == [matching])
    }

    @Test func aLostDeviceCannotBecomeAnUnrestrictedEditor() async throws {
        let host = try await fixture()
        defer { host.cleanup() }
        let state = await host.service.store.snapshot()
        let id = UUID()
        var ask = HomeAgentAction(workspaceID: try #require(state.workspaceID), action: .ask)
        ask.conversationID = id
        ask.question = "List failed tasks from Studio assigned to Studio"
        _ = try await host.service.homeAction(ask, device: host.owner)
        ask.question = "Change the device to MacBook."
        let pending = try await host.service.homeAction(ask, device: host.owner)
        var edit = try #require(pending.scopeCorrections?[id]?.initial)
        edit.target = .device(host.peer)
        _ = try await host.service.revoke(host.peer, deviceID: host.owner)
        let after = try await host.service.homeSnapshot(host.owner)
        #expect(after.scopeCorrections == nil)
        ask.question = nil
        ask.scopeEdit = edit
        await #expect(throws: (any Error).self) { try await host.service.homeAction(ask, device: host.owner) }
    }

    @Test(arguments: [false, true])
    func aRouteBindsTwoRolesAndSurvivesAShortCorrection(_ chinese: Bool) async throws {
        let host = try await fixture()
        defer { host.cleanup() }
        var service = host.service
        let start = await service.store.snapshot()
        let caller = chinese ? host.peer : host.owner
        var ask = HomeAgentAction(workspaceID: try #require(start.workspaceID), action: .ask)
        ask.conversationID = UUID()
        ask.question = chinese ? "从 Studio 发给 Studio 执行的任务哪些失败了？" :
            "Which failed jobs were sent from Studio to Studio?"
        let route = try HomeReplyPlan(ask, in: start, device: caller, now: .now)
        try members(route, ["f00"], host)
        _ = try await service.homeAction(ask, device: caller)
        let state = await service.store.snapshot()
        for question in ["What about MacBook?", "Switch to MacBook.", "MacBook 呢？", "那改成 MacBook 看看。"] {
            ask.question = question
            let pending = try HomeReplyPlan(ask, in: state, device: caller, now: .now)
            #expect(!pending.supportsGeneration && pending.tasks.isEmpty && pending.page.totalMatches == nil)
            #expect(pending.page.pendingOrigin?.awaitingRole?.id == host.peer)
        }
        ask.question = chinese ? "换成 MacBook 呢？" : "And MacBook?"
        _ = try await service.homeAction(ask, device: caller)
        for (question, ids) in [
            (chinese ? "我说的是发起设备。" : "I meant the target device.", [chinese ? "f10" : "f01"]),
            (chinese ? "其他条件照旧，列出排队的。" : "Show the queued ones instead.", [chinese ? "q10" : "q01"]),
            (chinese ? "解除发起端限制。" : "Clear the target filter.", chinese ? ["q00", "q10"] : ["q00", "q01"]),
            ("How many in total?", chinese ? ["q00", "q10"] : ["q00", "q01"])
        ] {
            service = try await AidesService(host: service.host)
            try await service.homeTick(now: .now)
            ask.question = question
            let state = await service.store.snapshot()
            let plan = try HomeReplyPlan(ask, in: state, device: caller, now: .now)
            try members(plan, ids, host)
            _ = try await service.homeAction(ask, device: caller)
        }
    }

    @Test func independentRouteFiltersDoNotInferActualExecution() async throws {
        let host = try await fixture()
        defer { host.cleanup() }
        let state = await host.service.store.snapshot()
        for (question, ids) in [
            ("List the failed tasks submitted from MacBook to run on Studio.", ["f10"]),
            ("Which tasks are queued from Studio for execution on MacBook?", ["q01"]),
            ("请列出从 MacBook 提交到 Studio 的排队任务。", ["q10"]),
            ("列出从 Studio 发起、交给 MacBook 跑的失败任务。", ["f01"])
        ] {
            var ask = HomeAgentAction(workspaceID: try #require(state.workspaceID), action: .ask)
            ask.conversationID = UUID()
            ask.question = question
            let plan = try HomeReplyPlan(ask, in: state, device: host.owner, now: .now)
            try members(plan, ids, host)
        }
        for question in ["List failed jobs sent from Studio or MacBook to Studio.",
                         "List failed tasks sent from Studio to MacBook Air.",
                         "List failed tasks sent from Studio and executed on MacBook.",
                         "从 Studio 发起、没有交给 MacBook 的失败任务。",
                         "从 MacBook 提交到 Studio 或 MacBook 的排队任务。"] {
            let turn = state.homeTurn(question, initial: true)
            #expect(turn.query.assignedTarget == nil, "\(question)")
        }
    }

    @Test(arguments: [false, true])
    func aDeviceChangeWithoutARoleIsNotAnAnswerOrAQuery(_ chinese: Bool) async throws {
        let host = try await fixture()
        defer { host.cleanup() }
        var service = host.service
        let start = await service.store.snapshot()
        var ask = HomeAgentAction(workspaceID: try #require(start.workspaceID), action: .ask)
        ask.conversationID = UUID()
        ask.question = "List failed tasks from Studio assigned to Studio"
        _ = try await service.homeAction(ask, device: host.owner)
        let current = await service.store.snapshot()
        for question in ["What is a target device?", "什么是目标设备？", "什么是发起端？"] {
            ask.question = question
            let ordinary = try HomeReplyPlan(ask, in: current, device: host.owner, now: .now)
            #expect(ordinary.page.focus == .general && ordinary.page.devicePrompt == nil && ordinary.tasks.isEmpty, "\(question)")
            #expect(ordinary.standaloneExplanation && ordinary.generalIndices.isEmpty, "\(question)")
        }
        for question in ["Which tasks were assigned to Studio?", "从 Studio 发起的任务有哪些？",
                         "Change the device to MacBook or Studio.", "把设备改为 MacBook 或 Studio。"] {
            ask.question = question
            let work = try HomeReplyPlan(ask, in: current, device: host.owner, now: .now)
            #expect(!work.supportsGeneration && !work.standaloneExplanation, "\(question)")
            if question.contains(" or ") || question.contains("或") {
                #expect(work.tasks.isEmpty && work.page.totalMatches == nil)
            }
        }
        ask.question = chinese ? "把设备改为 MacBook。" : "Change the device to MacBook."
        let waiting = try HomeReplyPlan(ask, in: current, device: host.owner, now: .now)
        #expect(!waiting.supportsGeneration && waiting.tasks.isEmpty && waiting.page.totalMatches == nil)
        try #require(waiting.page.devicePrompt != nil)
        _ = try await service.homeAction(ask, device: host.owner)
        for (question, ids) in [
            (chinese ? "发起端" : "target", [chinese ? "f10" : "f01"]),
            (chinese ? "把状态改为排队。" : "Change the status to queued.", [chinese ? "q10" : "q01"]),
            (chinese ? "把目标设备改为 MacBook。" : "Switch the origin device to MacBook.", ["q11"]),
            (chinese ? "解除发起端限制。" : "Clear the origin filter.", ["q01", "q11"]),
            ("How many in total?", ["q01", "q11"])
        ] {
            service = try await AidesService(host: service.host)
            try await service.homeTick(now: .now)
            ask.question = question
            let state = await service.store.snapshot()
            let plan = try HomeReplyPlan(ask, in: state, device: host.owner, now: .now)
            try members(plan, ids, host)
            _ = try await service.homeAction(ask, device: host.owner)
        }
    }

    @Test(arguments: [false, true])
    func confirmedEditsKeepTheOtherFieldsAfterReopen(_ asPeer: Bool) async throws {
        let host = try await fixture()
        defer { host.cleanup() }
        let caller = asPeer ? host.peer : host.owner
        let other = asPeer ? host.owner : host.peer
        var service = host.service
        let initial = await service.store.snapshot()
        var ask = HomeAgentAction(workspaceID: try #require(initial.workspaceID), action: .ask)
        let thread = UUID()
        ask.conversationID = thread
        ask.question = "List failed tasks from Studio assigned to Studio"
        let start = try HomeReplyPlan(ask, in: initial, device: caller, now: .now)
        try members(start, ["f00"], host)
        _ = try await service.homeAction(ask, device: caller)

        // Excluding a device has its own production path. Seed that
        // predicate independently and prove later edits keep it, even
        // when it contradicts the sole selected target and produces zero.
        let exclusion: HomeExclusion? = asPeer ? .target(host.peer) : nil
        if asPeer {
            ask.question = "Except those assigned to MacBook."
            let state = await service.store.snapshot()
            let omit = try HomeReplyPlan(ask, in: state, device: caller, now: .now)
            try members(omit, ["f00"], host)
            try #require(omit.page.restrictions?.exclusion == exclusion)
            _ = try await service.homeAction(ask, device: caller)
        }
        let edits: [(HomeListAmendment, String, [String])] = [
            (.replace(.target, host.peer), "Keep everything else, change the target to MacBook.", ["f01"]),
            (.replace(.origin, host.peer), "Keep the other filters, switch the origin device to MacBook.", ["f11"]),
            (.status(.queued), "重新查询，把状态改为排队。", ["q11"]),
            (.remove(.origin), "其余条件不变，解除发起端限制。", ["q01", "q11"]),
            (.remove(.target), "Clear the target filter, keep the other filters.", ["q00", "q01", "q10", "q11"])
        ]
        for (edit, command, unrestricted) in edits {
            let state = await service.store.snapshot()
            ask.question = command
            let probe = try #require(try HomeControlReplay(ask, id: "edit", state: state, device: caller, now: .now))
            let foreign = try HomeControlReplay(ask, id: "edit", state: state, device: other, now: .now)
            #expect(foreign == nil)
            let changed = try #require(edit.applying(to: probe.base, in: state, caller: caller))
            let expected = HomeSearchRestrictions(query: changed, selected: changed.resolveDevice(in: state, caller: caller))
            #expect(expected.exclusion == exclusion)
            try #require(HomeListAmendment(command, in: state) == edit)
            let plan = try HomeReplyPlan(ask, in: state, device: caller, now: .now)
            let next = plan.conversation.turns.count
            try #require(plan.page.refreshedSearch == probe.cursor.search && plan.page.restrictions == expected)
            #expect(plan.page.originFilter == (edit.role == .origin ? next : probe.cursor.originFilter))
            #expect(plan.page.targetFilter == (edit.role == .target ? next : probe.cursor.targetFilter))
            #expect(plan.page.statusFilter == (edit.role == nil ? next : probe.cursor.statusFilter))
            let ids = asPeer ? unrestricted.filter { $0.hasSuffix("0") } : unrestricted
            try members(plan, ids, host)
            try #require(probe.stillValid(plan, in: state, now: .now))
            let saved = try await service.homeAction(ask, device: caller)
            let turn = try #require(saved.conversations.first(where: { $0.id == thread })?.turns.last)
            #expect((turn.tasks ?? []) == plan.tasks)

            service = try await AidesService(host: service.host)
            try await service.homeTick(now: .now)
            let reopened = await service.store.snapshot()
            ask.question = "How many in total?"
            let count = try HomeReplyPlan(ask, in: reopened, device: caller, now: .now)
            #expect(count.page.countOnly && count.page.scope == plan.page.scope && count.page.restrictions == expected)
            try members(count, ids, host)
        }
    }

    @Test(arguments: [false, true])
    func losingTheOriginalProofStopsADisjointChange(_ revokeDevice: Bool) async throws {
        let host = try await fixture()
        defer { host.cleanup() }
        let service = host.service
        let initial = await service.store.snapshot()
        var ask = HomeAgentAction(workspaceID: try #require(initial.workspaceID), action: .ask)
        ask.conversationID = UUID()
        ask.question = "List failed tasks from Studio assigned to MacBook"
        _ = try await service.homeAction(ask, device: host.owner)
        ask.question = "Keep everything else, change the target to Studio."
        let state = await service.store.snapshot()
        let offer = try #require(try HomeControlReplay(ask, id: "offer", state: state, device: host.owner, now: .now))
        let plan = try HomeReplyPlan(ask, in: state, device: host.owner, now: .now)
        try members(plan, ["f00"], host)
        try #require(offer.stillValid(plan, in: state, now: .now))
        if revokeDevice {
            _ = try await service.revoke(host.peer, deviceID: host.owner)
        } else {
            try await HomeReplayTasks.change("pauseTaskSource", task: host.taskID("f01"), on: service,
                                             device: host.owner, value: true)
        }
        let current = await service.store.snapshot()
        #expect(!offer.stillValid(plan, in: current, now: .now))
        let renewed = try HomeControlReplay(ask, id: "renew", state: current, device: host.owner, now: .now)
        #expect(renewed == nil)
        if revokeDevice {
            let blocked = try HomeReplyPlan(ask, in: current, device: host.owner, now: .now)
            #expect(blocked.tasks.isEmpty && blocked.page.totalMatches == nil && !blocked.supportsGeneration)
        } else {
            // Pausing the only source hides this entire conversation. No draft,
            // fresh search or substitute conversation may replace the missing one.
            let id = try #require(ask.conversationID)
            let snapshot = try current.homeSnapshot(for: host.owner, now: .now, conversationID: id)
            try #require(!snapshot.conversations.contains { $0.id == id })
            do {
                _ = try HomeReplyPlan(ask, in: current, device: host.owner, now: .now)
                Issue.record("A hidden conversation unexpectedly produced a plan")
            } catch let error as AbortError {
                #expect(error.status == .conflict)
            }
            do {
                _ = try await service.homeAction(ask, device: host.owner)
                Issue.record("A hidden conversation unexpectedly accepted an edit")
            } catch let error as AbortError {
                #expect(error.status == .conflict)
            }
            let final = await service.store.snapshot()
            let before = current.homeAgent?.conversations.first { $0.value.id == id }
            let after = final.homeAgent?.conversations.first { $0.value.id == id }
            #expect(before?.value.turns.count == 1 && after?.value.turns.count == 1)
            #expect(before?.overviewCursor == after?.overviewCursor)
            #expect(current.homeAgent?.conversations.count == final.homeAgent?.conversations.count)
        }
    }
}
#endif
