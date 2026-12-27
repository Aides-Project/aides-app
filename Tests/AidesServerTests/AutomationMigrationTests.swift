import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct AutomationMigrationTests {
    typealias Fixture = AutomationAuthorizationTests.Fixture

    @Test(arguments: [false, true])
    func restoredFeatureRequiresIndependentApprovalAndCurrentData(memberOnly: Bool) async throws {
        let f = try await Fixture()
        defer { f.dispose() }
        let registry = ComponentRegistry(workspace: f.service.host.directory)
        var state = await f.service.store.snapshot()
        let original = f.binding
        var request = f.request
        request["trigger"] = .string("data")
        try state.editAutomation(.object(request), device: f.creator.id)
        let id = try #require(state.components.rules.keys.first)
        try state.editAutomation(.object(f.request), device: f.creator.id)
        let other = try #require(state.components.rules.keys.first { $0 != id })
        let stale = CJ.object(["action": .string("runRule"), "rule": .id(id), "requestID": .id(UUID()),
                              "ruleVersion": .int(1)])
        _ = try state.enqueueAutomation(stale, device: f.host.id, now: .now)
        let event = try #require(try state.claimAutomation(id, now: .now)?.current)
        if memberOnly {
            state.components.memberPauses = [original.area: [original.component: .init(paused: true, epoch: UUID())]]
        } else {
            state.components.pausedAreas = [original.area]
        }
        try state.migratePausedComponents(registry: registry)
        let paused = try state.automation(#require(state.components.rules[id]))
        #expect(paused.version == 2 && !paused.enabled && paused.status == .paused)
        #expect(paused.current == nil && paused.spent == 1 && paused.events.first?.id == event)
        #expect(paused.approvedBy == f.creator.id && paused.editedBy == f.creator.id)
        let resume = CJ.object(["action": .string("pauseRule"), "enabled": .bool(true),
                                "rule": .id(id), "ruleVersion": .int(paused.version)])
        #expect(throws: (any Error).self) { try state.editAutomation(resume, device: f.manager.id) }
        try state.recoverAutomations()
        let disabled = try #require(state.bindings?.first { $0.id == original.id })
        #expect(!disabled.enabled && disabled.version > original.version)
        try state.saveBinding(.object(["id": .id(original.id), "installation": .string(original.component),
            "kind": .string("connector"), "entry": .string(original.entry), "area": .id(original.area),
            "version": .int(disabled.version), "dataset": .id(f.dataset), "operations": .array([.string("list")])]),
            registry: registry, device: f.host.id)
        let active = try state.activeBinding(original.id)
        #expect(active.generation != original.generation)
        state.components.datasets[f.dataset]?.revision += 1
        let migratedRule = try #require(state.components.rules[id])
        let row = try #require(state.automationProjection(migratedRule, device: f.manager.id))
        #expect(row["bindingVersion"] == .int(active.version) && row["enabled"] == .bool(false))
        #expect(row["previousSelection"] == nil && row["lock"] == nil)
        #expect(try state.claimAutomation(id, now: .now) == nil)
        var changed = state
        var settings = try #require(changed.components.settings[original.id]?.objectValue)
        settings["resources"] = .array([.string("different")])
        changed.components.settings[original.id] = .object(settings)
        #expect(throws: (any Error).self) { try changed.editAutomation(resume, device: f.manager.id) }
        try state.editAutomation(resume, device: f.manager.id)
        let restored = try state.automation(#require(state.components.rules[id]))
        #expect(restored.enabled && restored.bindingVersion == active.version && restored.previousSelection == nil)
        #expect(restored.approvedBy == f.manager.id && restored.device == f.creator.id && restored.spent == 1)
        #expect(restored.dataRevision == state.components.datasets[f.dataset]?.revision)
        #expect(state.components.rules[other]?["enabled"] == .bool(false))
        #expect(throws: (any Error).self) { try state.enqueueAutomation(stale, device: f.host.id, now: .now) }
        try state.finishAutomation(id, event: event, result: .string("late"))
        #expect(try state.claimAutomation(id, now: .now) == nil)
        #expect(state.components.rules[id]?["result"] == nil)
        state.components.datasets[f.dataset]?.revision += 1
        let fresh = try #require(try state.claimAutomation(id, now: .now))
        #expect(fresh.spent == 2 && fresh.current != event)
    }

    @Test func lostBindingMissingPackageAndStricterStatesCannotRecover() async throws {
        let f = try await Fixture()
        defer { f.dispose() }
        let registry = ComponentRegistry(workspace: f.service.host.directory)
        var state = await f.service.store.snapshot()
        try state.editAutomation(.object(f.request), device: f.creator.id)
        let id = try #require(state.components.rules.keys.first)
        let original = try #require(state.components.rules[id])
        var unaffected = state
        try unaffected.disablePausedRules(in: f.binding.area, installations: [UUID().uuidString], now: .now)
        try unaffected.disablePausedRules(in: UUID(), installations: nil, now: .now)
        #expect(unaffected.components.rules[id] == original)
        for status in [AutomationRule.Status.ready, .paused, .revoked] {
            for orphan in [false, true] {
                var legacy = state
                var rule = try legacy.automation(original)
                rule.enabled = status == .ready
                rule.status = status
                legacy.components.rules[id] = try .encoding(rule)
                legacy.installed = [:]
                if orphan { legacy.bindings = [] }
                legacy.components.memberPauses = [f.binding.area: [f.binding.component: .init(paused: true, epoch: UUID())]]
                try legacy.migratePausedComponents(registry: registry)
                try legacy.recoverAutomations()
                let saved = try #require(legacy.components.rules[id])
                let migrated = try legacy.automation(saved)
                #expect(!migrated.enabled && migrated.status == (status == .revoked ? .revoked : .paused))
                #expect(migrated.version == (status == .ready ? 2 : 1))
                let repeated = try legacy.migratePausedComponents(registry: registry)
                #expect(!repeated)
                #expect(legacy.components.rules[id] == saved)
                #expect(throws: (any Error).self) {
                    try legacy.editAutomation(.object(["action": .string("pauseRule"), "rule": .id(id),
                        "enabled": .bool(true)]), device: f.host.id)
                }
            }
        }
    }

    @Test func interruptedSummaryRemainsUnknownAndCannotSpendAnotherSlotOnRecovery() async throws {
        let f = try await Fixture()
        defer { f.dispose() }
        var state = await f.service.store.snapshot()
        let model = ModelProfile(name: "Summary", kind: .mock, endpoint: "", model: "context-fixture")
        state.app.models.append(model)
        var request = f.request
        request["model"] = .id(model.id)
        try state.editAutomation(.object(request), device: f.creator.id)
        let id = try #require(state.components.rules.keys.first)
        _ = try state.enqueueAutomation(.object(["action": .string("runRule"), "rule": .id(id),
            "requestID": .id(UUID())]), device: f.host.id, now: .now)
        var claimed = try #require(try state.claimAutomation(id, now: .now))
        let event = try #require(claimed.current)
        let call = UUID()
        claimed.call = call
        claimed.modelCalls = 1
        state.components.rules[id] = try .encoding(claimed)
        state.components.receipts[call] = .object(["source": .string("automationSummary"), "event": .id(event),
            "model": .id(model.id), "rule": .id(id), "status": .string("dispatching")])
        try state.disablePausedRules(in: f.binding.area, installations: nil, now: .now)
        try state.recoverAutomations()
        try state.finishAutomation(id, event: event, result: .string("late"))
        let stopped = try state.automation(#require(state.components.rules[id]))
        #expect(!stopped.enabled && stopped.current == nil && stopped.result == nil)
        #expect(stopped.call == call && stopped.spent == 1 && stopped.modelCalls == 1)
        #expect(state.components.receipts[call]?["status"] == .string("unknown"))
        #expect(state.components.receipts[call]?["event"] == .id(event))
    }

    @Test func oldNotificationCannotBeClaimedOrRecreatedInResumeSecond() async throws {
        let f = try await Fixture()
        defer { f.dispose() }
        var state = await f.service.store.snapshot()
        try state.editAutomation(.object(f.record), device: f.creator.id)
        let id = try #require(state.components.rules.keys.first)
        let due = try #require(NoticePlan.date(day: "2040-01-02", time: "09:00", zone: "UTC"))
        try state.advanceNotices(id, now: due)
        let queued = try state.automation(#require(state.components.rules[id]))
        #expect(queued.notification?.items.count == 1 && queued.spent == 1)
        let time = Date(timeIntervalSince1970: Double(due))
        try state.disablePausedRules(in: f.binding.area, installations: nil, now: time)
        try state.editAutomation(.object(["action": .string("pauseRule"), "rule": .id(id),
            "ruleVersion": .int(2), "enabled": .bool(true)]), device: f.host.id, now: time)
        try state.advanceNotices(id, now: due + 10)
        let reply = try state.notices(.object(["workspace": .id(f.workspace), "action": .string("notices"),
            "permission": .string("authorized")]), device: f.manager.id, now: due + 10)
        #expect(reply["items"] == .array([]) && reply["active"] == .array([]))
        let current = try state.automation(#require(state.components.rules[id]))
        #expect(current.notification?.since == due + 1 && current.spent == 1)
    }
}

#if DEBUG
extension AutomationMigrationTests {
    @Test func startupNeverReclaimsNetworkReadOrMovesThrottleToAnotherSource() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let f = try await AccountFixture(root)
        let account = try await f.connect()
        let (source, _) = try await f.bind(account, in: f.area)
        let (other, _) = try await f.bind(account, in: f.second)
        for item in [source, other] {
            _ = try await f.manage("automate", ["binding": .id(item.id), "name": .string("Sync"),
                "operation": .string("refresh"), "network": .bool(true), "budget": .int(5),
                "trigger": .string("schedule"), "schedule": .string("14:00"),
                "input": .object([:]), "timeZone": .string("UTC")], as: f.remote.id)
        }
        var state = await f.service.store.snapshot()
        let id = try #require(state.components.rules.first { $0.value["binding"] == .id(source.id) }?.key)
        let sibling = try #require(state.components.rules.first { $0.value["binding"] == .id(other.id) })
        let now = Date.now
        let request = CJ.object(["action": .string("runRule"), "requestID": .id(UUID()), "rule": .id(id)])
        _ = try state.enqueueAutomation(request, device: f.remote.id, now: now)
        var claimed = try #require(try state.claimAutomation(id, now: now))
        let event = try #require(claimed.current)
        let limit = Int(now.timeIntervalSince1970) + 3600
        claimed.syncIssue = .throttled(3600)
        claimed.retryAfter = limit
        claimed.etag = "stale"
        claimed.purposeGrant = .init(source: "synthetic", expiresAt: .distantFuture,
            platform: [.automation], user: [.automation], resource: [.automation],
            selection: [.automation], sensitivity: [.automation])
        state.components.rules[id] = try .encoding(claimed)
        state.components.sync = [id: Data("old cursor".utf8)]
        state.components.syncThrottle = [account.id: limit]
        state.components.receipts[event] = .object(["binding": .id(source.id), "rule": .id(id),
            "status": .string("dispatching")])
        state.components.memberPauses = [source.area: [source.component: .init(paused: true, epoch: UUID())]]
        let registry = ComponentRegistry(workspace: f.service.host.directory)
        try state.migratePausedComponents(registry: registry, now: now)
        try state.recoverAutomations()
        let stopped = try state.automation(#require(state.components.rules[id]))
        #expect(stopped.status == .paused && !stopped.enabled && stopped.pending.isEmpty && stopped.current == nil)
        #expect(stopped.spent == 1 && stopped.events.first?.id == event && stopped.purposeGrant == nil)
        #expect(state.components.sync?[id] == nil && stopped.etag == nil && stopped.next == nil)
        #expect(state.components.syncThrottle?[account.id] == limit && stopped.retryAfter == limit)
        #expect(state.components.receipts[event]?["status"] == .string("unknown"))
        #expect(state.components.rules[sibling.key] == sibling.value)
        let disabled = try #require(state.bindings?.first { $0.id == source.id })
        try state.saveBinding(.object(["id": .id(source.id), "installation": .string(source.component),
            "kind": .string("connector"), "entry": .string(source.entry), "area": .id(source.area),
            "version": .int(disabled.version), "connection": .id(account.id),
            "operations": .array([.string("refresh")])]), registry: registry, device: f.remote.id)
        let later = now.addingTimeInterval(3 * 86400)
        let afterEdit = try state.automation(#require(state.components.rules[id]))
        #expect(afterEdit.status == .paused && !afterEdit.due(in: state, now: Int(later.timeIntervalSince1970)))
        var revoked = state
        revoked.retireSyncs(binding: source.id)
        #expect(revoked.components.rules[id]?["status"] == .string("revoked"))
        try state.editAutomation(.object(["action": .string("pauseRule"), "rule": .id(id),
            "enabled": .bool(true), "ruleVersion": .int(stopped.version)]), device: f.owner.id, now: later)
        let resumed = try state.automation(#require(state.components.rules[id]))
        #expect(resumed.enabled && resumed.spent == 1 && resumed.current == nil)
        #expect((resumed.next ?? 0) > Int(later.timeIntervalSince1970))
        #expect(!resumed.due(in: state, now: Int(later.timeIntervalSince1970)))
        #expect(state.components.receipts[event]?["status"] == .string("unknown"))
    }
}
#endif
