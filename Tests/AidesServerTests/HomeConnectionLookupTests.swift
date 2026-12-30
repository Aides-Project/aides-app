#if DEBUG
import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct HomeConnectionLookupTests {
    /// Create real independent grants and schedules in memory. Number their
    /// labels after sorting host-issued IDs so 07 and 51 are always off-card.
    static func fixture(root: URL, extraConnection: Bool = false) async throws
        -> (state: ServerState, device: UUID, connection: UUID, now: Date, host: AccountFixture) {
        let f = try await AccountFixture(root.appending(path: "host"))
        let main = try await f.connect()
        let extra = extraConnection ? try await f.connect() : nil
        let registry = ComponentRegistry(workspace: f.service.host.directory)
        var state = await f.service.store.snapshot()
        let now = Date.now
        func schedule(_ connection: UUID, area: UUID, name: String) throws {
            let binding = try state.saveBinding(.object([
                "installation": .id(f.installation), "area": .id(area), "kind": .string("connector"),
                "entry": .string("source"), "connection": .id(connection),
                "operations": .array([.string("refresh")])
            ]), registry: registry, device: f.remote.id)
            try state.editAutomation(.object([
                "action": .string("automate"), "binding": .id(binding), "name": .string(name),
                "operation": .string("refresh"), "network": .bool(true), "budget": .int(8),
                "trigger": .string("schedule"), "schedule": .string("14:00"),
                "input": .object([:]), "timeZone": .string("UTC")
            ]), device: f.remote.id, now: now)
        }
        for index in 1...51 {
            try schedule(main.id, area: index.isMultiple(of: 2) ? f.area.id : f.second.id, name: "Archive")
        }
        for (index, id) in state.components.rules.keys.sorted().enumerated() {
            try rename(id, to: String(format: "Archive %02d", index + 1), in: &state)
        }
        if let extra {
            try schedule(extra.id, area: f.area.id, name: "Separate")
            _ = try state.requireReauthorization(extra.id, retired: false)
        }
        _ = try state.requireReauthorization(main.id, retired: false)
        state.revise()
        state.reconcileHome(now: now, force: true)
        let prepared = state
        try await f.service.store.update { $0 = prepared }
        let saved = await f.service.store.snapshot()
        try #require(saved.homeAutomationFacts(now: now).contains { $0.connectionID == main.id && $0.count == 51 })
        return (saved, f.owner.id, main.id, now, f)
    }

    private static func rename(_ id: UUID, to name: String, in state: inout ServerState) throws {
        var fields = try #require(state.components.rules[id]?.objectValue)
        fields["name"] = .string(name)
        state.components.rules[id] = .object(fields)
    }

    @Test func questionsCannotPromoteHiddenLabelsOrSelectAnotherAccount() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let (state, device, connection, now, host) = try await Self.fixture(root: root, extraConnection: true)
        defer { withExtendedLifetime(host) {} }
        let snapshot = try state.homeSnapshot(for: device, now: now)
        let main = try #require(snapshot.items.first { $0.connectionID == connection })
        let other = try #require(snapshot.items.first { $0.connectionID != connection })
        #expect(main.count == 51 && main.sourceNames.count == 6)
        for source in [nil, main] {
            for name in ["Archive 07", "Archive 51", "Separate"] {
                #expect(!main.sourceNames.contains(name))
                var action = HomeAgentAction(workspaceID: snapshot.workspaceID, action: .ask, item: source)
                action.question = "Find the automation named " + name
                action.conversationID = UUID()
                let plan = try HomeReplyPlan(action, in: state, device: device, now: now)
                #expect(plan.items == (source == nil ? [] : [main.version]))
                #expect(!plan.items.contains(other.version))
                let material = plan.page.lines(chinese: false, forModel: true).joined()
                #expect(!material.contains("Archive") && !material.contains("Separate"))
                #expect(!plan.answer(interpretation: nil).contains(name))
            }
        }
        let encoded = try AppJSON.encoder().encode(snapshot)
        let saved = try AppJSON.encoder().encode(state.homeAgent)
        #expect(!String(decoding: encoded, as: UTF8.self).contains("Archive 51"))
        #expect(!String(decoding: saved, as: UTF8.self).contains("Archive"))
        // The same host-generated card is rebuilt from live permissions.
        let reopened = try await AidesService(host: host.service.host)
        let loaded = await reopened.store.snapshot()
        let restored = try loaded.homeSnapshot(for: device, now: now)
        let refreshed = try #require(restored.items.first { $0.connectionID == connection })
        #expect(refreshed.version == main.version && refreshed.sourceNames == main.sourceNames)
        let facts = state.homeAutomationFacts(now: now)
        #expect(!facts.flatMap(\.evidence).joined().contains("Archive"))
    }

    @Test func completeLabelStillNeedsCurrentPermissionAndAVisibleVersion() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let (initial, device, connection, now, host) = try await Self.fixture(root: root)
        defer { withExtendedLifetime(host) {} }
        var state = initial
        let ids = state.components.rules.keys.sorted()
        try #require(ids.count == 51)
        let long = String(repeating: "Weekly ", count: 8) + "North"
        try Self.rename(ids[6], to: long, in: &state)
        try Self.rename(ids[7], to: "Password: hidden-secret", in: &state)
        try Self.rename(ids[8], to: "hidden@example.org", in: &state)
        try Self.rename(ids[9], to: "Archive 51", in: &state)
        state.reconcileHome(now: now, force: true)
        let snapshot = try state.homeSnapshot(for: device, now: now)
        let item = try #require(snapshot.items.first)
        let shortened = try #require(HomeRuleSource(ids[6], raw: try #require(state.components.rules[ids[6]]),
                                                     in: state, now: now)?.name)
        #expect(shortened.count == 48 && shortened.hasSuffix("…"))
        for id in [ids[7], ids[8]] {
            let rule = try #require(state.components.rules[id])
            #expect(HomeRuleSource(id, raw: rule, in: state, now: now)?.name == nil)
        }
        var selection = HomeAgentAction(workspaceID: snapshot.workspaceID, action: .ask, item: item)
        selection.question = "Check Archive 51"
        selection.conversationID = UUID()
        let selected = try HomeReplyPlan(selection, in: state, device: device, now: now)
        #expect(selected.items == [item.version])
        func denied(_ current: ServerState, caller: UUID) {
            #expect(throws: (any Error).self) {
                try HomeReplyPlan(selection, in: current, device: caller, now: now)
            }
        }
        denied(state, caller: UUID())
        for scenario in 0..<8 {
            var changed = state
            switch scenario {
            case 0: changed.accounts.links[connection]?.paused = true
            case 1: changed.homeAgent?.settings.enabled = false
            case 2: changed.homeAgent?.settings.muted.insert(.connection)
            case 3: changed.homeAgent?.entries[item.version]?.dismissed = true
            case 4: changed.homeAgent?.entries[item.version]?.snoozedUntil = now.addingTimeInterval(30)
            case 5: changed.components.pausedAreas = [try #require(changed.app.areas.first?.id)]
            case 6: changed.workspaceID = UUID()
            default:
                // The visible abbreviation is unchanged. The full label is not.
                try Self.rename(ids[6], to: String(repeating: "Weekly ", count: 8) + "South", in: &changed)
            }
            denied(changed, caller: device)
        }
    }
}
#endif
