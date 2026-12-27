#if DEBUG
import AidesCore
import AidesExecution
import Foundation
import Testing
@testable import AidesServer

struct ComponentPauseDeliveryTests {
    private actor Probe {
        private(set) var sources: [UUID] = []

        func dispatch(_ source: UUID) { sources.append(source) }
    }

    /// A counted response alone does not authorize publication. The real
    /// sync path needs a complete draft pinned to the current rule lock.
    private enum FixtureAdapter: ServiceAdapter {
        static let routes = [
            ServiceRoute(profile: "demo", operation: "refresh", action: "refresh", origin: "https://example.org",
                         endpoint: .official("https://example.org"), methods: ["token"], scopes: ["list"],
                         callers: ["automation"], inputs: [], requiresResource: false)
        ]

        static func execute(_ session: ServiceSession) async throws -> CJ {
            try await session.sync(queryVersion: "v1", mode: .delta) { _ in
                .page([.upsert("one", .string("synthetic"))], next: nil, baseline: "v1")
            } project: { rows in
                .object(["count": .int(rows.count)])
            }
        }
    }

    /// Count calls at the service adapter boundary. A matching, unaffected
    /// grant in a second Area proves that the scheduler and probe are live.
    @Test(arguments: ["area", "member", "both"])
    func pendingSyncCannotEscapeDuringRecovery(_ scope: String) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let fixture = try await AccountFixture(root)
        let account = try await fixture.connect()
        let (source, _) = try await fixture.bind(account, in: fixture.area)
        let (control, _) = try await fixture.bind(account, in: fixture.second)
        for binding in [source, control] {
            _ = try await fixture.manage("automate", ["binding": .id(binding.id), "name": .string("Sync"),
                "operation": .string("refresh"), "network": .bool(true), "budget": .int(3),
                "trigger": .string("schedule"), "schedule": .string("14:00"),
                "input": .object([:]), "timeZone": .string("UTC")], as: fixture.remote.id)
        }
        let state = await fixture.service.store.snapshot()
        let target = try #require(state.components.rules.first { $0.value["binding"] == .id(source.id) }?.key)
        let live = try #require(state.components.rules.first { $0.value["binding"] == .id(control.id) }?.key)
        for id in [target, live] {
            _ = try await fixture.service.triggerAutomation(.object(["action": .string("runRule"),
                "requestID": .id(UUID()), "rule": .id(id)]), device: fixture.remote.id)
        }

        let registry = ComponentRegistry(workspace: fixture.service.host.directory)
        try await fixture.service.store.update { current in
            // Inject a legacy snapshot only inside the migration transaction.
            // New hosts must never persist an old switch.
            if scope != "member" { current.components.pausedAreas = [source.area] }
            if scope != "area" {
                current.components.memberPauses = [source.area: [source.component: .init(paused: true, epoch: UUID())]]
            }
            try current.migratePausedComponents(registry: registry)
        }
        let probe = Probe()
        let delivery = ComponentDelivery(testHostHandler: { request in
            await probe.dispatch(request.binding.id)
            #expect(request.capability == "sync" && request.action == "refresh")
            return try await SyncHost.execute(request, adapters: [FixtureAdapter.self])
        })
        let restarted = try await AidesService(host: fixture.service.host)
        let gateway = ModelGateway(host: restarted.host, store: restarted.store, chatGPT: restarted.chatGPT,
                                   localModels: restarted.localModels, client: ModelClient())
        for _ in 0..<3 {
            try await restarted.automationTick(gateway: gateway, delivery: delivery)
        }
        let final = await restarted.store.snapshot()
        let paused = try final.automation(#require(final.components.rules[target]))
        let allowed = try final.automation(#require(final.components.rules[live]))
        #expect(!paused.enabled && paused.pending.isEmpty && paused.spent == 0 && paused.current == nil)
        #expect(paused.events.count == 1 && paused.events.first?.started == nil)
        #expect(allowed.enabled && allowed.spent == 1)
        #expect(allowed.status == .completed && allowed.result?["count"] == .int(1))
        #expect(try final.components.checkpoint(live)?.committed?.rows["one"] == .string("synthetic"))
        #expect(final.components.sync?[target] == nil)
        #expect(await probe.sources == [control.id])
        #expect(final.components.connections == state.components.connections)
    }
}
#endif
