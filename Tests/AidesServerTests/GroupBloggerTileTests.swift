#if DEBUG
import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct GroupBloggerTileTests {
    private func json(_ value: String) throws -> CJ {
        try JSONDecoder().decode(CJ.self, from: Data(value.utf8))
    }

    private func data(at time: Date) -> CJ {
        .object(["source": .string("blogger"), "status": .string("partial"), "resource": .string("14"),
                 "drafts": .int(0), "scheduled": .int(200), "asOf": .string(time.ISO8601Format())])
    }

    @Test func countProjectionCannotCarryPostsOrRenewExpiredSamples() throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let sample = data(at: now)
        #expect(BloggerTile.Counts(sample, resource: "14", now: now.addingTimeInterval(299))?.data == sample)
        #expect(BloggerTile.Counts(sample, resource: "14", now: now.addingTimeInterval(300)) == nil)
        #expect(BloggerTile.Counts(sample, resource: "14", now: now.addingTimeInterval(-1)) == nil)
        #expect(BloggerTile.Counts(sample, resource: "15", now: now) == nil)
        let fields = try #require(sample.objectValue)
        for (key, value): (String, CJ) in [("status", .string("unknown")), ("drafts", .int(-1)),
            ("scheduled", .int(201)), ("items", .array([])), ("body", .string("hidden")), ("asOf", .null)] {
            var bad = fields
            bad[key] = value
            #expect(BloggerTile.Counts(.object(bad), resource: "14", now: now) == nil)
        }
    }

    @Test func onlyManualViewAndConfiguredWidgetPaths() throws {
        let area = UUID()
        let view = ComponentBinding(area: area, component: "install", kind: .view, entry: "blogger")
        let card = ComponentBinding(area: area, component: "install", kind: .widget, entry: "blogger")
        let manual = try json(#"{"actions":[{"id":"queue","operation":"queue"}]}"#)
        let widget = try json(#"{"target":"blogger","dataSources":[{"id":"queue","operation":"queue","input":{"resource":"$state.resource"}}]}"#)
        let settings = try json(#"{"configuration":{"resource":"14"}}"#)
        let read = try json(#"{"readOnly":true,"source":"queue","operation":"queue","input":{"resource":"14"}}"#)
        let action = try json(#"{"readOnly":false,"source":"queue","operation":"queue","input":{"resource":"14"}}"#)
        func permits(_ body: CJ, _ page: ComponentBinding, _ definition: CJ) -> Bool {
            BloggerTile.permits(body, page: page, definition: definition, settings: settings, operation: "queue")
        }
        #expect(permits(read, card, widget))
        #expect(permits(action, view, manual))
        #expect(!permits(read, view, manual))
        #expect(!permits(action, card, widget))
        #expect(!permits(read, card, manual))
        #expect(!permits(action, view, widget))
        for key in ["chatGesture", "selectionGrant", "selectionSource", "source", "operation"] {
            var body = try #require(action.objectValue)
            body[key] = .id(UUID())
            #expect(!permits(.object(body), view, manual))
        }
        var redirected = try #require(read.objectValue)
        redirected["input"] = .object(["resource": .string("15")])
        #expect(!permits(.object(redirected), card, widget))
    }

    private func coordinator() throws -> OAuthCoordinator {
        let registration = EcosystemGoogleOAuth.Registration(product: .blogger, agent: false, environment: .testing,
            repositoryID: 901, clientID: "88001-fixture.apps.googleusercontent.com", reference: 25,
            checks: [.publicClient, .loopbackPKCE, .identity, .refresh, .revocation, .distribution, .limitedUse,
                     .regionalAccess, .apiPermissions, .scopeMapping, .verifiedDeletion, .humanOnly],
            scopes: ["openid", "https://www.googleapis.com/auth/blogger.readonly"])
        let provider = try #require(EcosystemGoogleOAuth.profiles([registration], environment: .testing).first)
        let transport = ServiceTransport(loopbackTestAnchor: Data(), port: 1)
        return OAuthCoordinator(providers: [provider], transport: transport)
    }

    @Test func widgetNeedsSameDeviceAndLiveGrantWithNoVaultOrNetwork() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let fixture = try await AccountFixture(root)
        let store = fixture.service.store
        let authority = try coordinator()
        let transport = await authority.transport
        let manifest = try JSONDecoder().decode(ComponentManifest.self, from: Data(#"""
          {"id":"blogger","name":"Blogger","schemaVersion":1,"version":"1.0.0","minAidesVersion":"0.8.3",
           "connectors":[{"id":"blogger","name":"Source","entry":"connector/blogger.json"}],
           "views":[{"id":"blogger","name":"Blog","entry":"views/blogger.json","requires":["connector:blogger"]}]}
          """#.utf8))
        let definition = try json(#"""
          {"connections":[{"id":"blogger","origin":"https://www.googleapis.com"}],
           "resources":[{"id":"blog","type":"resource"}],
           "operations":[{"id":"queue","name":"Queue","effects":["read","outbound"],"availability":["view","widget"],
           "resources":["blog"],"connection":"blogger","input":{"type":"object"},"output":{"type":"object"},
           "execution":{"adapter":"host","version":1,"capability":"service","action":"read","profile":{"id":"blogger"}}}]}
          """#)
        let op = try #require(definition["operations"]?.list.first)
        let execution = try #require(op["execution"])
        let installation = UUID(), connection = UUID(), receipt = UUID()
        let digest = String(repeating: "a", count: 64)
        let origin = ComponentOrigin(repository: "Aides-Project/comp-blogger", ownerID: OfficialCatalog.ownerID,
                                     repositoryID: 901, version: "1.0.0", digest: digest)
        let page = try json(#"{"actions":[{"id":"queue","operation":"queue"}]}"#)
        let package = InstalledComponent(manifest: manifest, source: digest, hashes: [:], installation: installation,
            github: origin, digest: digest, definitions: ["connector/blogger.json": definition, "views/blogger.json": page])
        let binding = ComponentBinding(area: fixture.area.id, component: package.storageKey, kind: .connector, entry: "blogger")
        let view = ComponentBinding(area: fixture.area.id, component: package.storageKey, kind: .view, entry: "blogger")
        let settings = CJ.object(["operations": .array([.string("queue")]), "resources": .array([.string("14"), .string("15")]),
                                  "connection": .id(connection)])
        let input = CJ.object(["resource": .string("14")])
        let sample = data(at: .now)
        let device = fixture.remote.id
        try await OAuthCoordinator.$current.withValue(authority) {
            try await store.update { state in
                state.installed?[package.storageKey] = package
                state.bindings = [binding, view]
                state.components.areaMembers?[binding.area, default: []].append(package.storageKey)
                state.components.connections[connection] = .object([
                    "id": .id(connection), "generation": .id(UUID()), "workspace": .id(try #require(state.workspaceID)),
                    "owner": .id(try HostAccount.custodian(in: state)), "installation": .id(installation),
                    "entry": .string("blogger"), "declaration": .string("blogger"), "origin": .string(BloggerIntent.origin),
                    "name": .string("Fixture"), "subject": .string("123456789"), "method": .string("oauth"),
                    "privateNetwork": .bool(false), "permissions": .array([.string("read")])
                ])
                state.components.settings[binding.id] = settings
                state.components.settings[view.id] = .object(["connector": .id(binding.id), "connectorVersion": .int(binding.version)])
            }
            // Commit the initial account graph before minting the page lease.
            let display = try await store.update { state in
                state.components.receipts[receipt] = .object([
                    "area": .id(view.area), "pageVersion": .int(view.version), "version": .int(binding.version),
                    "page": .id(view.id), "binding": .id(binding.id), "device": .id(device), "approver": .id(fixture.owner.id),
                    "source": .string("view"), "serviceView": .bool(true), "status": .string("ok"),
                    "operation": .string("queue"), "pageGrant": .string(try state.pageGrant(view, binding))])
                return try ServiceDisplayUse(op, binding: binding, input: input, in: state)
            }
            @Sendable func invoke(_ actor: UUID, caller: String = "widget", resource: String = "14",
                                  grant: DataPurposeGrant? = nil) async throws -> CJ {
                let request = HostRequest(input: .object(["resource": .string(resource)]), operation: op, execution: execution,
                    settings: settings, action: "read", capability: "service", caller: caller, profile: "blogger",
                    binding: binding, device: actor, id: UUID(), target: fixture.owner.id, directory: nil,
                    host: fixture.service.host, store: store, selector: resource, localModel: nil, conditional: nil,
                    check: {}, credential: { Issue.record("No credential is needed for a local tile")
                        throw ComponentAdapterError.denied }, purposeGrant: grant ?? display.grant)
                return try await ServiceHost.execute(request, adapters: [GroupS08.self], transport: transport)
            }
            await #expect(throws: ComponentAdapterError.unavailable) { try await invoke(device) }
            let initial = await store.snapshot()
            #expect(display.valid(in: initial))
            let current = try initial.activeBinding(view.id)
            #expect(try initial.pageConnector(current).id == binding.id)
            #expect(initial.components.receipts[receipt]?["pageGrant"] == .string(try initial.pageGrant(current, binding)))
            _ = try BloggerTile.accountPin(binding: binding.id, in: initial)
            try await store.update { state in state.keepPageResult(sample, id: receipt, serviceView: display) }
            await #expect(throws: ComponentAdapterError.unavailable) { try await invoke(device) }
            let collected = try await fixture.service.pickupPageResult(receipt, payload: .object([
                "binding": .id(view.id), "area": .id(view.area), "version": .int(view.version)]), device: device)
            #expect(collected["data"] == sample)
            let saved = await store.snapshot()
            let tile = try #require(saved.context.bloggerTiles[receipt])
            #expect(try await invoke(device) == sample)
            #expect(!tile.valid(receipt, in: saved, now: tile.expires))
            #expect(!String(decoding: try saved.workspaceSnapshot(), as: UTF8.self).contains("scheduled\":200"))
            #expect(try saved.workspaceRows().values.allSatisfy { !String(decoding: $0, as: UTF8.self).contains("scheduled\":200") })
            await #expect(throws: ComponentAdapterError.unavailable) { try await invoke(fixture.owner.id) }
            await #expect(throws: ComponentAdapterError.unavailable) { try await invoke(device, resource: "15") }
            for caller in ["view", "agent", "automation", "script"] {
                await #expect(throws: ComponentAdapterError.denied) { try await invoke(device, caller: caller) }
            }
            await #expect(throws: ComponentAdapterError.denied) { try await invoke(device, grant: display.grant.restricted(to: [])) }
            func revoked(_ mutate: (inout ServerState) throws -> Void) rethrows {
                var state = saved
                try mutate(&state)
                #expect(!tile.valid(receipt, in: state))
                state.pruneServicePreviews()
                #expect(state.context.bloggerTiles.isEmpty)
            }
            revoked { $0.components.receipts[receipt] = nil }
            revoked { $0.components.settings[binding.id] = nil }
            revoked { $0.bindings?[1].enabled = false }
            revoked { $0.app.devices.removeAll { $0.id == device } }
            revoked { $0.components.connections[connection] = nil }
            for field in ["generation", "subject"] {
                try revoked { state in
                    var row = try #require(state.components.connections[connection]?.objectValue)
                    row[field] = field == "generation" ? .id(UUID()) : .string("987654321")
                    state.components.connections[connection] = .object(row)
                }
            }
            try await store.update { state in
                state.components.connections[connection] = nil
                state.revise()
            }
            await #expect(throws: (any Error).self) { try await invoke(device) }
            #expect(await store.snapshot().context.bloggerTiles.isEmpty)
        }
    }
}
#endif

#if DEBUG
extension GroupBloggerTileTests {
    /// Import the packaged component and exercise page approval, projection,
    /// Widget RPC and resource fencing. Only the provider reply is synthetic.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_TEST_BLOGGER_WIDGET"] != nil))
    func approvedQueueReachesOnlyItsOwnPackagedWidget() async throws {
        let directory = try #require(ProcessInfo.processInfo.environment["AIDES_TEST_BLOGGER_WIDGET"])
        let archive = try LocalImport(at: URL(filePath: directory))
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let fixture = try await AccountFixture(root)
        let service = fixture.service, store = service.store, device = fixture.remote.id
        let registry = ComponentRegistry(workspace: service.host.directory, testImports: true)
        let authority = try coordinator()
        try await OAuthCoordinator.$current.withValue(authority) {
            let token = UUID(), connection = UUID()
            try archive.stage(in: service.host.directory, id: token)
            let before = await store.snapshot()
            let result = try await OperationGateway(registry: registry).manage(.object([
                "action": .string("install"), "token": .id(token), "revision": .int(before.contextRevision ?? 0),
                "hostCapabilities": HostCapability.advertisement]), device: fixture.owner.id, service: service)
            let id = try result.identifier("installation")
            try await store.update { state in
                var package = try #require(state.installed?[id.uuidString])
                // Trust metadata and account are scoped to this test store only.
                package.github = ComponentOrigin(repository: "Aides-Project/comp-blogger", ownerID: OfficialCatalog.ownerID,
                    repositoryID: 901, version: package.manifest.version, digest: package.source)
                package.digest = package.source
                state.installed?[id.uuidString] = package
                state.components.areaMembers = [fixture.area.id: [id.uuidString]]
                state.components.connections[connection] = .object([
                    "id": .id(connection), "generation": .id(UUID()), "workspace": .id(try #require(state.workspaceID)),
                    "owner": .id(try HostAccount.custodian(in: state)), "installation": .id(id),
                    "entry": .string("blogger"), "declaration": .string("blogger"), "origin": .string(BloggerIntent.origin),
                    "name": .string("Fixture"), "subject": .string("123456789"), "method": .string("oauth"),
                    "privateNetwork": .bool(false), "permissions": .array([.string("read")])])
            }
            let (view, widget) = try await store.update { state in
                func bind(_ kind: String, _ fields: [String:CJ]) throws -> ComponentBinding {
                    var body = fields
                    body["installation"] = .id(id)
                    body["area"] = .id(fixture.area.id)
                    body["kind"] = .string(kind)
                    body["entry"] = .string("blogger")
                    try state.saveBinding(.object(body), registry: registry, device: device)
                    return try #require(state.bindings?.last)
                }
                let connector = try bind("connector", ["operations": .array([.string("queue")]),
                    "connection": .id(connection), "dataPurposes": .array([.string("display")]),
                    "resources": .array([.string("14"), .string("15")])])
                let page = try bind("view", ["connector": .id(connector.id)])
                let card = try bind("widget", ["connector": .id(connector.id),
                    "configuration": .object(["resource": .string("14")])])
                return (page, card)
            }
            let sample = data(at: .now)
            let delivery = ComponentDelivery(testHostHandler: { request in
                if request.caller == "view" {
                    try await request.check()
                    let state = await request.store.snapshot()
                    try #require(state.components.receipts[request.id]?["status"] == .string("dispatching"))
                    try #require(request.input == .object(["resource": .string("14")]))
                    return sample
                }
                return try await ServiceHost.execute(request, transport: authority.transport)
            })
            func payload(_ page: ComponentBinding, _ resource: String = "14") -> [String:CJ] {
                ["action": .string("invoke"), "binding": .id(page.id), "version": .int(page.version),
                 "area": .id(page.area), "operation": .string("queue"), "source": .string("queue"),
                 "readOnly": .bool(page.kind == .widget), "input": .object(["resource": .string(resource)]),
                 "requestID": .id(UUID()), "presentationVersion": .int(4), "hostCapabilities": HostCapability.advertisement]
            }
            func read(_ actor: UUID, _ resource: String = "14") async throws -> CJ {
                try await service.invokePage(.object(payload(widget, resource)), device: actor, delivery: delivery)
            }
            await #expect(throws: (any Error).self) { try await read(device) }
            var approval = payload(view)
            let waiting = try await service.invokePage(.object(approval), device: device, delivery: delivery)
            try #require(waiting["status"] == .string("waiting"))
            await #expect(throws: (any Error).self) { try await read(device) }
            approval["action"] = .string("approve")
            approval["allow"] = .bool(true)
            approval["approval"] = waiting["approval"]
            let approved = try await service.invokePage(.object(approval), device: device, delivery: delivery)
            #expect(approved["data"] == sample)
            let response = try await read(device)
            #expect(response["data"] == sample)
            #expect((response["displayUntil"]?.intValue ?? 0) > Int(Date.now.timeIntervalSince1970))
            await #expect(throws: (any Error).self) { try await read(device, "15") }
            await #expect(throws: (any Error).self) { try await read(fixture.owner.id) }
            try await store.update { state in
                state.components.connections[connection] = nil
                state.revise()
            }
            await #expect(throws: (any Error).self) { try await read(device) }
            #expect(await store.snapshot().context.bloggerTiles.isEmpty)
        }
    }
}
#endif
