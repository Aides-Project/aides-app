#if DEBUG
import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct GroupH04tileHostTests {
    @Test(arguments: ["discord", "telegram"])
    func onlyPairedDisplaysWithLiveInboxAndWidgetGrantsCanRead(_ profile: String) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let fixture = try await AccountFixture(root)
        let host = fixture.service.host, store = fixture.service.store
        let source = try #require(ComponentServiceSource.source(profile))
        let installation = UUID(), connection = UUID()
        let manifest = try JSONDecoder().decode(ComponentManifest.self, from: Data("""
        {"id":"bot-channels","name":"Fixture","schemaVersion":1,"minAidesVersion":"0.8.3","version":"1.0.0",
         "connectors":[{"id":"\(profile)","name":"Source","entry":"connector/source.json"}]}
        """.utf8))
        let execution = CJ.object(["adapter": .string("host"), "version": .int(1),
                                   "capability": .string("service"), "action": .string("read"),
                                   "profile": .object(["id": .string(profile)])])
        func read(_ name: String, _ caller: String) -> CJ {
            .object(["id": .string(name), "name": .string(name), "execution": execution,
                     "effects": .array([.string("read"), .string("outbound")]),
                     "resources": .array([.string("bot")]), "availability": .array([.string(caller)]),
                     "connection": .string(profile), "input": .object(["type": .string("object")]),
                     "output": .object(["type": .string("object")])])
        }
        let status = read("status", "widget")
        let definition = CJ.object([
            "connections": .array([.object(["id": .string(profile), "origin": .string(source.origin)])]),
            "resources": .array([.object(["id": .string("bot"), "type": .string("resource")])]),
            "operations": .array([read("inbox", "view"), status])
        ])
        // The source catalog must reject even a trusted-adapter regression
        // that accidentally exposes an extra Widget capability.
        let inbox = BotChannel.routes(profile: profile, origin: source.origin)
        func checkCatalog(_ route: ServiceRoute) throws {
            _ = try ServiceSourceGrant(source: source, component: "bot-channels", definition: definition,
                                       catalog: inbox + [route])
        }
        var route = BotChannel.statusRoute(profile: profile, origin: source.origin)
        try checkCatalog(route)
        route.scopes.insert("bot.send")
        #expect(throws: ComponentAdapterError.denied) { try checkCatalog(route) }
        route.scopes.remove("bot.send")
        route.uses.insert(.localModel)
        #expect(throws: ComponentAdapterError.denied) { try checkCatalog(route) }
        route.uses.remove(.localModel)
        route.optionalScopes.insert("bot.send")
        #expect(throws: ComponentAdapterError.denied) { try checkCatalog(route) }
        let package = InstalledComponent(manifest: manifest, source: "sample", hashes: [:],
            installation: installation, definitions: ["connector/source.json": definition])
        let settings = CJ.object(["operations": .array([.string("inbox"), .string("status")]),
                                  "resources": .array([.string(profile)]), "connection": .id(connection)])
        let binding = try await store.update { state in
            let area = fixture.area.id
            var binding = ComponentBinding(area: area, component: package.storageKey, kind: .connector, entry: profile)
            binding.generation = UUID()
            state.installed?[package.storageKey] = package
            state.bindings = [binding]
            state.components.areaMembers?[area, default: []].append(package.storageKey)
            state.components.connections[connection] = .object([
                "id": .id(connection), "generation": .id(UUID()), "workspace": .id(try #require(state.workspaceID)),
                "owner": .id(try HostAccount.custodian(in: state)), "installation": .id(installation),
                "entry": .string(profile), "declaration": .string(profile), "origin": .string(source.origin),
                "name": .string("Fixture"), "subject": .string("1000000000001"), "method": .string("token"),
                "privateNetwork": .bool(false), "permissions": .array([.string("bot.receive")])
            ])
            state.components.settings[binding.id] = settings
            return binding
        }
        let state = await store.snapshot()
        let (scope, account) = try BotScope.resolve(binding.id, in: state)
        let grant = try #require(try DataPurposePolicy.grant(for: status, binding: binding, state: state, resource: profile))
        #expect(grant.allowed == [.display])
        let target = try #require(state.devices?.host)
        let input = CJ.object(["resource": .string(profile)])
        let transport = ServiceTransport(loopbackTestAnchor: Data(), port: 1)
        @Sendable func invoke(_ device: UUID, caller: String = "widget", operation: CJ? = nil,
                              fields: CJ? = nil, authority: DataPurposeGrant? = nil) async throws -> CJ {
            let request = HostRequest(input: fields ?? input, operation: operation ?? status, execution: execution,
                settings: settings, action: "read", capability: "service", caller: caller, profile: profile,
                binding: binding, device: device, id: UUID(), target: target, directory: nil, host: host, store: store,
                selector: profile, localModel: nil, conditional: nil, check: {}, credential: {
                    Issue.record("Widget tried to read credentials")
                    throw ComponentAdapterError.denied
                }, purposeGrant: authority ?? grant)
            return try await ServiceHost.execute(request, transport: transport)
        }
        let local = fixture.owner.id, remote = fixture.remote.id
        let empty = try await invoke(local)
        #expect(empty == .object(["status": .string("offline"), "updated": .int(0), "gap": .bool(false),
                                  "pending": .int(0), "unknown": .int(0)]))
        #expect(await store.snapshot().botInboxDigest == nil)
        let peer = BotPeer(sender: "71", chat: "71", guild: nil)
        let now = Date.now
        try await BotChannel.update(host: host, store: store) { ledger, _ in
            let id = UUID()
            ledger.bindings[id] = .init(id: id, scope: scope, peer: peer, since: now.addingTimeInterval(-5),
                                        muted: false, consent: false)
            ledger.streams[scope.key] = .init(key: scope.key, connection: connection, generation: scope.generation,
                                              status: "offline", updated: now.addingTimeInterval(-90_000))
        }
        try await BotChannel.consume(host: host, store: store, account: account) { receiver in
            try await receiver.status("connecting")
            let reconnect = try await invoke(local)
            #expect(reconnect["gap"] == .bool(true))
            #expect((reconnect["updated"]?.intValue ?? 0) >= Int(now.timeIntervalSince1970))
            let item = BotEvent(id: "11", peer: peer, sentAt: now, command: .deliver("sensitive"))
            _ = try await receiver.commit([item], checkpoint: .init(value: "12", gap: false))
            try await receiver.status("ready")
            let digest = await store.snapshot().botInboxDigest
            let result = try await invoke(remote)
            #expect(result["status"] == .string("ready") && result["pending"] == .int(1))
            #expect(try await invoke(local) == result)
            #expect(await store.snapshot().botInboxDigest == digest)
        }
        let disconnected = try await invoke(remote)
        #expect(disconnected["status"] == .string("offline") && disconnected["gap"] == .bool(true))
        for caller in ["agent", "view", "automation"] {
            await #expect(throws: (any Error).self) { try await invoke(local, caller: caller) }
        }
        for name in ["inbox", "outbox", "bindcode", "notify", "reply"] {
            let forged = read(name, "widget")
            await #expect(throws: (any Error).self) { try await invoke(local, operation: forged) }
        }
        let extra = CJ.object(["resource": .string(profile), "binding": .id(UUID())])
        await #expect(throws: (any Error).self) { try await invoke(local, fields: extra) }
        await #expect(throws: (any Error).self) { try await invoke(UUID()) }
        await #expect(throws: (any Error).self) { try await invoke(remote, authority: grant.restricted(to: [])) }
        let forged = DataPurposeGrant(source: "foreign", expiresAt: .distantFuture, platform: [.display],
                                      user: [.display], resource: [.display], selection: [.display], sensitivity: [.display])
        await #expect(throws: (any Error).self) { try await invoke(remote, authority: forged) }
        try await store.update { state in state.retireAccount(connection) }
        await #expect(throws: (any Error).self) { try await invoke(local) }
        await #expect(throws: (any Error).self) { try await invoke(remote) }
    }
}
#endif
