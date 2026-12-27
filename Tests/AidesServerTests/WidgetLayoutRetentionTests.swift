#if DEBUG
import AidesCore
import AidesExecution
import Foundation
import Testing
@testable import AidesServer

struct WidgetLayoutRetentionTests {
    private typealias Fixture = WidgetLayoutGridTests.Fixture

    /// Pin an actual scheduled rule to a synthetic, local-only route. Only the
    /// retained deadline changes, so the schedule itself remains authorized.
    private func expiredRule(_ f: Fixture, state: inout ServerState) throws -> UUID {
        let registry = ComponentRegistry(workspace: f.host.directory)
        let manifest = #"""
        {"id":"shelf","name":"Shelf","schemaVersion":1,"minAidesVersion":"\#(HostCapability.widgetsAndConnectorsMinimum)","version":"1.0.0",
         "connectors":[{"id":"source","name":"Source","entry":"connectors/source.json"}]}
        """#
        let connector = #"""
        {"resources":[{"id":"shelf","type":"resource"}],"operations":[
         {"id":"refresh","name":"Refresh","effects":["read","outbound"],"availability":["automation"],
          "resources":["shelf"],"input":{"type":"object","properties":{"resource":{"type":"string"}}},
          "output":{"type":"object","properties":{"count":{"type":"integer"}}},
          "execution":{"adapter":"host","capability":"sync","version":1,"action":"refresh","profile":{"id":"fixture.shelf"}}}]}
        """#
        try registry.install(LocalImport(source: "test", files: [
            "component.json": Data(manifest.utf8), "connectors/source.json": Data(connector.utf8)
        ]), state: &state)
        let key = try #require(state.installed?.first { $0.value.manifest.id == "shelf" }?.key)
        state.components.areaMembers?[f.other.id, default: []].append(key)
        let uses = CJ.array(DataPurpose.allCases.map { .string($0.rawValue) })
        let binding = try state.saveBinding(.object([
            "installation": .string(key), "area": .id(f.other.id), "kind": .string("connector"),
            "entry": .string("source"), "resources": .array([.string("selected")]), "dataPurposes": uses,
            "resourcePurposes": .object(["selected": uses]), "operations": .array([.string("refresh")])
        ]), registry: registry, device: f.local.id)
        var rule = try AutomationRule(.object([
            "binding": .id(binding), "name": .string("Refresh"), "network": .bool(true),
            "operation": .string("refresh"), "input": .object(["resource": .string("selected")]), "budget": .int(3),
            "trigger": .string("schedule"), "schedule": .string("14:00"), "timeZone": .string("UTC")
        ]), device: f.local.id, state: state, now: .now)
        let live = try #require(try rule.validate(state).grant)
        rule.purposeGrant = live
        try rule.enqueue(key: "pending", now: 1)
        rule.result = .object(["count": .int(3)])
        #expect(rule.visibleResult(in: state, to: f.local.id) == rule.result)
        let deadline = Date.now.addingTimeInterval(-1)
        rule.purposeGrant = .init(source: try #require(live.sources.first), expiresAt: deadline,
                                  platform: live.allowed, user: live.allowed, resource: live.allowed,
                                  selection: live.allowed, sensitivity: live.allowed)
        state.components.rules[rule.id] = try .encoding(rule)
        try rule.validate(state, now: deadline.addingTimeInterval(-1))
        #expect(throws: ComponentAdapterError.denied) { try rule.validate(state, now: deadline) }
        return rule.id
    }

    private func payload(_ state: ServerState, area: UUID, legacy: Bool, row: Int) throws -> CJ {
        let members = try state.widgetLayoutMembers(area: area)
        let rows = members.enumerated().map { column, member -> CJ in
            var fields: [String:CJ] = ["id": .id(member.id), "version": .int(member.version),
                "name": .string("Test"), "size": .string("small"), "hidden": .bool(false)]
            if !legacy {
                fields["generation"] = .id(member.generation)
                fields["row"] = .int(row)
                fields["column"] = .int(column)
            }
            return .object(fields)
        }
        var fields: [String:CJ] = ["action": .string("widgetLayout"), "area": .id(area), "items": .array(rows),
            "revision": .int(state.contextRevision ?? 0), "widgetRevision": .int(state.components.widgetRevision ?? 0)]
        if !legacy {
            fields["layoutVersion"] = .int(2)
            fields["columns"] = .int(4)
            fields["requestID"] = .id(UUID())
            fields["workspaceID"] = .id(try #require(state.workspaceID))
            fields["areaRevision"] = .int(state.components.widgetAreaRevisions?[area] ?? 0)
        }
        return .object(fields)
    }

    @Test(arguments: [true, false])
    func otherAreaExpiryCannotMutateLayoutCommit(legacy: Bool) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let f = try await Fixture(root)
        let route = ServiceRoute(profile: "fixture.shelf", operation: "refresh", action: "refresh", origin: "",
            endpoint: .anonymous, methods: [], scopes: [], callers: ["automation"], inputs: ["resource"],
            uses: [.storage, .automation, .display])
        try await DataPurposePolicy.$fixtureRoutes.withValue([route]) {
            var setup = f.state
            let id = try expiredRule(f, state: &setup)
            try await f.service.store.update { [setup] in $0 = setup }
            let initial = await f.service.store.snapshot()
            try #require(initial.hasExpiredAutomationData(now: .now))
            let action = try payload(initial, area: f.first.id, legacy: legacy, row: 0)
            let receipt = try await f.gateway.manage(action, device: f.peer.id, service: f.service)
            let saved = await f.service.store.snapshot()
            #expect(saved.contextRevision == initial.contextRevision)
            #expect(saved.app.revision == initial.app.revision + 1)
            #expect(saved.components.widgetRevision == (initial.components.widgetRevision ?? 0) + 1)
            #expect(saved.components.rules == initial.components.rules)
            let rule = try saved.automation(#require(saved.components.rules[id]))
            #expect(rule.pending.count == 1 && rule.result != nil)
            #expect(rule.visibleResult(in: saved, to: f.local.id) == nil)
            #expect(saved.automationProjection(saved.components.rules[id] ?? .null, device: f.peer.id)?["result"] == nil)
            if !legacy {
                #expect(receipt["requestID"] == action["requestID"])
                #expect(receipt["areaRevision"] == saved.widgetGridCatalog(area: f.first.id)?["areaRevision"])
            }

            // Keep the original context revision, like an already queued edit.
            var next = try #require(payload(saved, area: f.first.id, legacy: false, row: 1).objectValue)
            next["revision"] = action["revision"]
            _ = try await f.gateway.manage(.object(next), device: f.peer.id, service: f.service)
            let latest = await f.service.store.snapshot()
            #expect(latest.contextRevision == initial.contextRevision)
            #expect(try latest.widgetLayoutMembers(area: f.first.id).map { $0.position?.row } == [1, 1, 1])

            let cleaned: ServerState
            if legacy {
                let reopened = try await AidesService(host: f.host)
                cleaned = await reopened.store.snapshot()
            } else {
                let service = f.service
                let gateway = ModelGateway(host: f.host, store: service.store, chatGPT: service.chatGPT,
                                           localModels: service.localModels, client: ModelClient())
                // Use a time before the next scheduled refresh, even if the
                // clock crosses 14:00 during this test. No service call is due.
                let nextRun = try #require(rule.next)
                let tick = Date(timeIntervalSince1970: Double(nextRun - 1))
                try await service.automationTick(gateway: gateway, now: tick)
                cleaned = await service.store.snapshot()
            }
            let retired = try cleaned.automation(#require(cleaned.components.rules[id]))
            #expect(retired.version == rule.version + 1 && retired.enabled)
            #expect(retired.pending.isEmpty && retired.result == nil && retired.purposeGrant == nil)
            #expect(cleaned.contextRevision == (initial.contextRevision ?? 0) + 1)
            #expect(cleaned.components.widgetLayout == latest.components.widgetLayout)
        }
    }

    @Test func previewRetentionRunsOutsideTheLayoutTransaction() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let f = try await Fixture(root)
        var state = f.state
        var orphan = ComponentDataset(area: f.other.id, name: "Orphan", definition: .object([:]))
        orphan.favoriteBinding = UUID()
        state.components.datasets[orphan.id] = orphan
        let request = try payload(state, area: f.first.id, legacy: false, row: 0)
        try state.saveWidgetLayout(request, device: f.local.id)
        #expect(state.contextRevision == f.state.contextRevision)
        #expect(state.components.datasets[orphan.id]?.favoriteBinding == orphan.favoriteBinding)
        state.revise()
        #expect(state.components.datasets[orphan.id]?.favoriteBinding == nil)
        #expect(state.contextRevision == (f.state.contextRevision ?? 0) + 1)
    }
}
#endif
