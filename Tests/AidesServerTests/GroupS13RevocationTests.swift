#if DEBUG
import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct GroupS13RevocationTests {
    private func coordinator() throws -> OAuthCoordinator {
        let tools = HubSpotReview.Tool.allCases.map(\.rawValue) + [HubSpotReview.identity]
        let pins = Dictionary(uniqueKeysWithValues: tools.enumerated().map {
            ($0.element, String(repeating: String($0.offset), count: 64))
        })
        let review = HubSpotReview(repositoryID: 42, gateway: "https://relay.example.com", clientID: "workspaceOnly",
            isTest: true, revision: 1, expires: Date.now.addingTimeInterval(120),
            checks: Set(HubSpotReview.Check.allCases), pins: pins)
        let provider = try review.profile(for: review.authorization())
        return OAuthCoordinator(providers: [provider], transport: ServiceTransport(loopbackTestAnchor: Data(), port: 1))
    }

    private func fixture() throws -> (ServerState, HubSpotCounters.Key) {
        let manifest = try JSONDecoder().decode(ComponentManifest.self, from: Data(#"""
        {"id":"hubspot","name":"HubSpot","schemaVersion":1,"version":"1.0.0","minAidesVersion":"0.8.3",
         "connectors":[{"id":"hubspot","name":"Source","entry":"connector/hubspot.json"}]}
        """#.utf8))
        let definition = try JSONDecoder().decode(CJ.self, from: Data(#"""
        {"connections":[{"id":"hubspot","origin":"https://mcp.hubspot.com"}],
         "resources":[{"id":"portal","type":"resource"}],
         "operations":[{"id":"due","name":"Due","effects":["read","outbound"],"availability":["view","widget"],
          "resources":["portal"],"connection":"hubspot","input":{"type":"object"},"output":{"type":"object"},
          "execution":{"adapter":"host","version":1,"capability":"service","action":"read","profile":{"id":"hubspot"}}}]}
        """#.utf8))
        let operation = try #require(definition["operations"]?.list.first)
        let install = UUID(), connection = UUID(), generation = UUID(), workspace = UUID()
        let digest = String(repeating: "a", count: 64)
        let origin = ComponentOrigin(repository: "Aides-Project/comp-hubspot", ownerID: OfficialCatalog.ownerID,
                                     repositoryID: 42, version: "1.0.0", digest: digest)
        let package = InstalledComponent(manifest: manifest, source: digest, hashes: [:], installation: install,
            github: origin, digest: digest, definitions: ["connector/hubspot.json": definition])
        let area = Area(name: "CRM", icon: .book, sortOrder: 0)
        var binding = ComponentBinding(area: area.id, component: package.storageKey, kind: .connector, entry: "hubspot")
        binding.generation = UUID()
        let owner = PairedDevice(name: "Host"), client = PairedDevice(name: "Viewer")
        var state = ServerState()
        state.workspaceID = workspace
        state.app.areas = [area]
        state.app.devices = [owner, client]
        var profile = DeviceProfile(owner.id, alias: "Host")
        profile.verifiedHost = true
        state.devices = DeviceBoard()
        state.devices?.host = owner.id
        state.devices?.profiles = [profile]
        state.installed = [package.storageKey: package]
        state.bindings = [binding]
        state.components.areaMembers = [area.id: [package.storageKey]]
        state.components.settings[binding.id] = .object([
            "operations": .array([.string("due")]), "resources": .array([.string("11")]), "connection": .id(connection)
        ])
        state.components.connections[connection] = .object([
            "id": .id(connection), "generation": .id(generation), "workspace": .id(workspace),
            "owner": .id(owner.id), "installation": .id(install), "entry": .string("hubspot"),
            "declaration": .string("hubspot"), "origin": .string(HubSpotReview.resource), "name": .string("Test"),
            "subject": .string("11:20"), "method": .string("oauth"), "privateNetwork": .bool(false),
            "permissions": .array([.string("read")])
        ])
        let grant = try #require(try DataPurposePolicy.grant(for: operation, binding: binding, state: state, resource: "11"))
        let key = HubSpotCounters.Key(device: client.id, account: connection, generation: generation, binding: binding.id,
            areaEpoch: nil, portal: "11", sources: grant.sources, connectionLease: try state.connectionLease(connection))
        return (state, key)
    }

    @Test func revisionPrunesCountAndInFlightLeaseBeforeReauthorization() throws {
        try OAuthCoordinator.$current.withValue(coordinator()) {
            let (base, key) = try fixture()
            let now = Date.now
            let scope = try HubSpotScope(operation: "due", caller: "view", subject: "11:20", selector: "11",
                input: .object(["resource": .string("11")]), now: now)
            let result = try scope.result([.object(["count": .int(37)])])
            var pending = base
            let id = try pending.beginHubSpotCount(key, deadline: now.addingTimeInterval(60))
            var saved = pending
            try saved.finishHubSpotCount(result, key: key, lease: id, scope: scope)
            let counts = saved.context.hubSpotCounters
            #expect(pending.context.hubSpotCounters.hasSamePublishedCounts(as: base.context.hubSpotCounters))
            #expect(!counts.hasSamePublishedCounts(as: pending.context.hubSpotCounters))
            #expect(saved.publishedComponents(after: pending))
            #expect(!saved.publishedComponents(after: saved))
            #expect(counts.publication(binding: key.binding, device: key.device, portal: "11", state: saved) == id)
            #expect(counts.publication(binding: key.binding, device: UUID(), portal: "11", state: saved) == nil)
            #expect(counts.publication(binding: UUID(), device: key.device, portal: "11", state: saved) == nil)
            #expect(counts.publication(binding: key.binding, device: key.device, portal: "12", state: saved) == nil)
            #expect(counts.publication(binding: key.binding, device: key.device, portal: "11",
                                       state: saved, now: now.addingTimeInterval(60)) == nil)
            saved.revise()
            #expect(saved.context.hubSpotCounters.get(key, now: now) == result)
            #expect(!String(decoding: try saved.workspaceSnapshot(), as: UTF8.self).contains("\"count\":37"))
            #expect(try saved.workspaceRows().values.allSatisfy { !String(decoding: $0, as: UTF8.self).contains("\"count\":37") })

            func checkRevocation(_ change: (inout ServerState) -> Void) throws {
                for original in [pending, saved] {
                    var state = original
                    change(&state)
                    state.revise()
                    #expect(state.context.hubSpotCounters.isEmpty)
                    // Even restoring the exact same authorization cannot revive the old nonce.
                    var restored = base
                    restored.context.hubSpotCounters = state.context.hubSpotCounters
                    #expect(key.valid(in: restored))
                    #expect(throws: ComponentAdapterError.denied) {
                        try restored.finishHubSpotCount(result, key: key, lease: id, scope: scope)
                    }
                    #expect(restored.context.hubSpotCounters.isEmpty)
                }
            }
            try checkRevocation { $0.retireAccount(key.account) }
            try checkRevocation { $0.bindings?[0].enabled = false }
            try checkRevocation { $0.app.devices.removeAll { $0.id == key.device } }
            try checkRevocation { state in
                var settings = state.components.settings[key.binding]?.objectValue ?? [:]
                settings["dataPurposes"] = .array([])
                state.components.settings[key.binding] = .object(settings)
            }
        }
    }
}
#endif
