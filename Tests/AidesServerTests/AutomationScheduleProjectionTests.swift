import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct AutomationScheduleProjectionTests {
    @Test func scheduledRuleShowsActualStartsAndEnforcesScope() async throws {
        let f = try await AutomationAuthorizationTests.Fixture()
        defer { f.dispose() }
        var state = await f.service.store.snapshot()
        var request = f.request
        request["trigger"] = .string("schedule")
        request["schedule"] = .string("09:00")
        request["budget"] = .int(2)
        try state.editAutomation(.object(request), device: f.creator.id)
        let id = try #require(state.components.rules.keys.first)
        let original = try #require(state.components.rules[id])
        let due = try #require(original["next"]?.intValue)
        for device in [f.host.id, f.creator.id, f.manager.id] {
            #expect(state.automationProjection(original, device: device)?["nextTrigger"] == .int(due))
        }
        #expect(state.automationProjection(original)?["nextTrigger"] == nil)
        #expect(state.automationProjection(original, device: UUID())?["nextTrigger"] == nil)
        let accepted = CJ.object(["action": .string("runRule"), "rule": .id(id), "requestID": .id(UUID())])
        _ = try state.enqueueAutomation(accepted, device: f.manager.id, now: .now)
        let queued = try #require(state.components.rules[id])
        #expect(state.automationProjection(queued, device: f.host.id)?["recentRuns"] == .array([]))
        let now = Date(timeIntervalSince1970: Double(due - 1))
        let event = try #require(try state.claimAutomation(id, now: now)?.current)
        let running = try #require(state.components.rules[id])
        let started = CJ.int(Int(now.timeIntervalSince1970))
        #expect(state.automationProjection(running, device: f.manager.id)?["recentRuns"] ==
            .array([.object(["started": started, "status": .string("running")])]))
        try state.finishAutomation(id, event: event, result: nil)
        let failed = try #require(state.components.rules[id])
        #expect(state.automationProjection(failed, device: f.host.id)?["recentRuns"] ==
            .array([.object(["started": started, "status": .string("failed")])]))
        let scheduled = Date(timeIntervalSince1970: Double(due + 2))
        let second = try #require(try state.claimAutomation(id, now: scheduled)?.current)
        try state.finishAutomation(id, event: second, result: .object([:]), now: scheduled)
        let raw = try #require(state.components.rules[id])
        let result = try #require(state.automationProjection(raw, device: f.creator.id))
        #expect(result["recentRuns"]?.list.count == 2)
        #expect(result["recentRuns"]?.list.first == .object(["started": .int(due + 2), "status": .string("completed")]))
        #expect(result["nextTrigger"] == nil)
        #expect(result["events"] == nil && result["pending"] == nil)
        #expect(state.automationProjection(raw, device: UUID())?["recentRuns"] == nil)
        #expect(state.automationProjection(failed, device: f.host.id)?["recentRuns"] == nil)
        state.components.pausedAreas = [f.binding.area]
        #expect(state.automationProjection(raw, device: f.manager.id)?["recentRuns"] == nil)
    }

    @Test func notificationChecksAreNotReportedAsRunsOrReminderDates() async throws {
        let f = try await AutomationAuthorizationTests.Fixture()
        defer { f.dispose() }
        var state = await f.service.store.snapshot()
        try state.editAutomation(.object(f.record), device: f.creator.id)
        let raw = try #require(state.components.rules.values.first)
        #expect(raw["next"] != nil)
        for device in [f.host.id, f.creator.id, f.manager.id] {
            let row = try #require(state.automationProjection(raw, device: device))
            #expect(row["nextTrigger"] == nil && row["recentRuns"] == nil)
        }
    }
}

extension AutomationScheduleProjectionTests {
    @Test func peerCannotSpendTwoSlotsFromOneBudgetReview() async throws {
        let f = try await AutomationAuthorizationTests.Fixture()
        defer { f.dispose() }
        var state = await f.service.store.snapshot()
        try state.editAutomation(.object(f.request), device: f.creator.id)
        let id = try #require(state.components.rules.keys.first)
        func run(_ spent: Int) -> CJ {
            .object(["action": .string("runRule"), "rule": .id(id), "requestID": .id(UUID()), "reviewedSpent": .int(spent)])
        }
        let first = run(0)
        #expect(try state.enqueueAutomation(first, device: f.creator.id, now: .now)["status"] == .string("queued"))
        #expect(try state.enqueueAutomation(first, device: f.manager.id, now: .now)["status"] == .string("duplicate"))
        #expect(throws: (any Error).self) { try state.enqueueAutomation(run(0), device: f.manager.id, now: .now) }
        let event = try #require(try state.claimAutomation(id, now: .now)?.current)
        try state.finishAutomation(id, event: event, result: nil)
        #expect(throws: (any Error).self) { try state.enqueueAutomation(run(0), device: f.manager.id, now: .now) }
        #expect(try state.enqueueAutomation(first, device: f.manager.id, now: .now)["status"] == .string("duplicate"))
        #expect(try state.enqueueAutomation(run(1), device: f.manager.id, now: .now)["status"] == .string("queued"))
    }
}

extension AutomationScheduleProjectionTests {
    @Test(arguments: [false, true])
    func delayedRunCannotCrossPauseAndResume(componentOnly: Bool) async throws {
        let f = try await AutomationAuthorizationTests.Fixture()
        defer { f.dispose() }
        let gateway = OperationGateway(registry: ComponentRegistry(workspace: f.service.host.directory))
        let id = try await f.service.store.update { state in
            state.migrateComponentMembership()
            try state.editAutomation(.object(f.request), device: f.creator.id)
            return try #require(state.components.rules.keys.first)
        }
        let before = await f.service.store.snapshot()
        let initial = try #require(before.contextRevision)
        let original = try before.automation(#require(before.components.rules[id]))
        func run(_ revision: CJ) -> CJ {
            .object(["action": .string("runRule"), "rule": .id(id), "requestID": .id(UUID()),
                     "workspaceID": .id(f.workspace), "ruleVersion": .int(original.version),
                     "reviewedSpent": .int(original.spent), "revision": revision])
        }
        let delayed = run(.int(initial))
        let accepted = run(.int(initial))
        // Exercise both a completely idle rule and one with a known request
        // whose pending work will be cleared by the Area pause.
        if !componentOnly {
            #expect(try await gateway.manage(accepted, device: f.creator.id, service: f.service)["status"] == .string("queued"))
        }
        var change: [String: CJ] = [
            "action": .string(componentOnly ? "componentEnabled" : "areaEnabled"),
            "workspaceID": .id(f.workspace), "area": .id(f.binding.area),
            "enabled": .bool(false), "revision": .int(initial)
        ]
        if componentOnly {
            change["installation"] = .string(f.binding.component)
            change["generation"] = .id(try #require(before.installed?[f.binding.component]?.generation))
        }
        _ = try await gateway.manage(.object(change), device: f.manager.id, service: f.service)
        let paused = await f.service.store.snapshot()
        change["revision"] = .int(try #require(paused.contextRevision))
        change["enabled"] = .bool(true)
        _ = try await gateway.manage(.object(change), device: f.host.id, service: f.service)
        let resumed = await f.service.store.snapshot()
        let current = try resumed.automation(#require(resumed.components.rules[id]))
        #expect(current.version == original.version && current.spent == 0 && current.pending.isEmpty)
        #expect(resumed.contextRevision != initial)
        if !componentOnly {
            #expect(try await gateway.manage(accepted, device: f.manager.id, service: f.service)["status"] == .string("duplicate"))
        }
        for stale in [delayed, run(.null), run(.string(String(initial)))] {
            await #expect(throws: (any Error).self) {
                try await gateway.manage(stale, device: f.creator.id, service: f.service)
            }
        }
        let checked = await f.service.store.snapshot()
        #expect(checked.components.rules[id] == resumed.components.rules[id])
        let revision = CJ.int(try #require(resumed.contextRevision))
        let fresh = run(revision), competing = run(revision)
        async let left = try? gateway.manage(fresh, device: f.creator.id, service: f.service)
        async let right = try? gateway.manage(competing, device: f.manager.id, service: f.service)
        let replies = await [left, right]
        #expect(replies.compactMap { $0?["status"] } == [.string("queued")])
        let final = await f.service.store.snapshot()
        let rule = try final.automation(#require(final.components.rules[id]))
        #expect(rule.pending.count == 1 && rule.events.count == current.events.count + 1 && rule.spent == 0)
    }
}
