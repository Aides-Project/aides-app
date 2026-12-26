#if DEBUG
import AidesCore
import AidesExecution
import Foundation
import Synchronization
import Testing
@testable import AidesServer

/// The fixture replaces only the remote source. Installation, permissions,
/// scheduling, checkpointing, cache queries and delivery run on the host.
private enum Q08Source: ServiceAdapter {
    static let routes = [
        ServiceRoute(profile: "fixture.shelf", operation: "refresh", action: "refresh", origin: "",
            endpoint: .anonymous, methods: [], scopes: [], callers: ["automation"], inputs: ["resource"],
            uses: [.storage, .automation, .display, .index, .vector]),
        ServiceRoute(profile: "fixture.shelf", operation: "lookup", action: "read", origin: "",
            endpoint: .anonymous, methods: [], scopes: [], callers: ["view"], inputs: [],
            uses: [.display, .index, .vector])
    ]
    static let selection: CJ = .object(["resource": .string("selected")])
    @TaskLocal static var audit: (@Sendable (String) -> Void)?
    static let delivery = ComponentDelivery(testHostHandler: { request in
        if request.capability == "sync" { return try await SyncHost.execute(request, adapters: [Self.self]) }
        return try await ServiceHost.execute(request, adapters: [Self.self])
    })

    static func execute(_ session: ServiceSession) async throws -> CJ {
        let request = session.request
        #expect(request.selector == "selected")
        if session.route.action == "refresh" {
            #expect(request.input == selection)
            return try await session.sync(queryVersion: "q08", mode: .delta) { cursor in
                try await request.check()
                audit?("fetch")
                #expect(cursor == ServiceSyncCursor(baseline: nil, next: nil))
                return .page([.upsert("a", .string("library unrelated words")),
                              .upsert("b", .string("library"))], next: nil, baseline: "q08-1")
            } project: { rows in .object(["count": .int(rows.count)]) }
        }
        let cache = try await session.searchCachedSync(operation: "refresh", input: selection,
            queryVersion: "q08", query: "library", limit: 1, text: { row in
                audit?("index")
                return row.stringValue
            }, project: { matches in .array(matches) })
        return .object(["matches": cache?.result ?? .array([])])
    }

    static var archive: LocalImport {
        let manifest = #"""
        {"id":"shelf","name":"Shelf","schemaVersion":1,"minAidesVersion":"0.8.0","version":"1.0.0",
         "connectors":[{"id":"source","name":"Source","entry":"connector/source.json"}],
         "views":[{"id":"panel","name":"Panel","entry":"views/panel.json","requires":["connector:source"]}]}
        """#
        let connector = #"""
        {"resources":[{"id":"shelf","type":"resource"}],"operations":[
         {"id":"lookup","name":"Lookup","effects":["read","outbound"],"availability":["view"],
          "resources":["shelf"],"input":{"type":"object"},
          "output":{"type":"object","properties":{"matches":{"type":"array","items":{"type":"string"}}}},
          "execution":{"adapter":"host","capability":"service","version":1,"action":"read","profile":{"id":"fixture.shelf"}}},
         {"id":"refresh","name":"Refresh","effects":["read","outbound"],"availability":["automation"],
          "resources":["shelf"],"input":{"type":"object","properties":{"resource":{"type":"string"}}},
          "output":{"type":"object","properties":{"count":{"type":"integer"}}},
          "execution":{"adapter":"host","capability":"sync","version":1,"action":"refresh","profile":{"id":"fixture.shelf"}}}]}
        """#
        let panel = #"""
        {"title":"Shelf","dataSources":[{"id":"lookup","operation":"lookup"}],"layout":[{"type":"text","text":"Shelf"}]}
        """#
        return LocalImport(source: "test", files: ["component.json": Data(manifest.utf8),
            "connector/source.json": Data(connector.utf8), "views/panel.json": Data(panel.utf8)])
    }
}

struct EcoQ08Tests {
    @Test(arguments: DataPurpose.allCases)
    func independentDenialsAndQueuedRevocation(_ disabled: DataPurpose) async throws {
        try await DataPurposePolicy.$fixtureRoutes.withValue(Q08Source.routes) {
            let events = Mutex<[String]>([])
            try await Q08Source.$audit.withValue({ event in events.withLock { $0.append(event) } }) {
                try await exercise(disabled, events: { events.withLock { $0 } })
            }
        }
    }

    private func exercise(_ disabled: DataPurpose, events: () -> [String]) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let fixture = try await AccountFixture(root)
        let service = fixture.service
        let registry = ComponentRegistry(workspace: service.host.directory)
        let choices = DataPurpose.allCases.filter { $0 != disabled }.map { CJ.string($0.rawValue) }
        let (binding, page) = try await service.store.update { state -> (ComponentBinding, ComponentBinding) in
            try registry.install(Q08Source.archive, state: &state)
            let key = try #require(state.installed?.first { $0.value.manifest.id == "shelf" }?.key)
            state.components.areaMembers?[fixture.area.id] = [key]
            try state.saveBinding(.object(["installation": .string(key), "area": .id(fixture.area.id),
                "kind": .string("connector"), "entry": .string("source"), "resources": .array([.string("selected")]),
                "dataPurposes": .array(DataPurpose.allCases.map { .string($0.rawValue) }),
                "resourcePurposes": .object(["selected": .array(choices)]),
                "operations": .array([.string("refresh"), .string("lookup")])]), registry: registry)
            let binding = try #require(state.bindings?.last)
            try state.saveBinding(.object(["installation": .string(key), "area": .id(fixture.area.id),
                "kind": .string("view"), "entry": .string("panel"), "connector": .id(binding.id)]), registry: registry)
            state.revise()
            return (binding, try #require(state.bindings?.last))
        }
        let payload: [String:CJ] = ["binding": .id(binding.id), "name": .string("Refresh"), "network": .bool(true),
            "operation": .string("refresh"), "input": Q08Source.selection, "budget": .int(3),
            "trigger": .string("schedule"), "schedule": .string("14:00"), "timeZone": .string("UTC")]
        if disabled == .storage || disabled == .automation {
            await #expect(throws: (any Error).self) { try await fixture.manage("automate", payload, as: fixture.remote.id) }
            #expect(await service.store.snapshot().components.rules.isEmpty)
            #expect(events().isEmpty)
            return
        }
        _ = try await fixture.manage("automate", payload, as: fixture.remote.id)
        let rule = try #require(await service.store.snapshot().components.rules.keys.first)
        func queue(_ id: UUID, on server: AidesService) async throws -> CJ {
            try await server.triggerAutomation(.object(["action": .string("runRule"), "requestID": .id(id),
                "rule": .id(rule)]), device: fixture.remote.id)
        }
        func run(_ server: AidesService) async throws {
            let gateway = ModelGateway(host: server.host, store: server.store, chatGPT: server.chatGPT,
                                       localModels: server.localModels, client: ModelClient())
            try await server.automationTick(gateway: gateway, now: .now, delivery: Q08Source.delivery)
        }
        let first = UUID()
        #expect(try await queue(first, on: service)["status"] == .string("queued"))
        try await run(service)
        #expect(events() == ["fetch"])
        let reopened = try await AidesService(host: service.host)
        let saved = await reopened.store.snapshot()
        let checkpoint = try #require(saved.components.checkpoint(rule)?.committed)
        #expect(checkpoint.token == "q08-1" && checkpoint.rows.count == 2)
        #expect(try await queue(first, on: reopened)["status"] == .string("duplicate"))
        if disabled == .display || disabled == .index {
            await #expect(throws: (any Error).self) {
                try await fixture.call(page, "lookup", using: Q08Source.delivery, on: reopened)
            }
            #expect(events() == ["fetch"])
        } else {
            let response = try await fixture.call(page, "lookup", using: Q08Source.delivery, on: reopened)
            let expected = disabled == .vector ? "library unrelated words" : "library"
            #expect(response["data"]?["matches"] == .array([.string(expected)]))
            #expect(events() == ["fetch", "index", "index"])
        }
        let pending = UUID()
        #expect(try await queue(pending, on: reopened)["status"] == .string("queued"))
        for _ in 0..<2 {
            try await reopened.store.update { state in
                var fields = try #require(state.components.settings[binding.id]?.objectValue)
                fields["resourcePurposes"] = .object(["selected": .array([.string("display")])])
                state.components.settings[binding.id] = .object(fields)
                state.revise()
            }
        }
        let restored = try await AidesService(host: service.host)
        let before = events()
        await #expect(throws: (any Error).self) { try await queue(pending, on: restored) }
        try await run(restored)
        let final = await restored.store.snapshot()
        #expect(final.components.sync?[rule] == nil)
        let revoked = try final.automation(#require(final.components.rules[rule]))
        #expect(!revoked.enabled && revoked.status == .revoked && revoked.spent == 1)
        #expect(revoked.result == nil && revoked.pending.isEmpty && revoked.purposeGrant == nil)
        #expect(events() == before)
    }
}
#endif
