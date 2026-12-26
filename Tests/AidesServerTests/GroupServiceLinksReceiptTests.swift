#if DEBUG
import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct GroupServiceLinksReceiptTests {
    private func payments() async throws -> CJ {
        let plan = try StripeSample.query("payments")
        let api = StripeAPI(query: plan) { path, _ in
            let wire: String
            switch path {
            case ["v1", "account"]:
                wire = #"{"object":"account","id":"acct_Sandbox42"}"#
            case ["v1", "payment_intents"]:
                wire = #"""
                {"object":"list","url":"/v1/payment_intents","has_more":false,
                 "data":[{"object":"payment_intent","id":"pi_Test","livemode":false,
                  "status":"succeeded","amount":100,"amount_received":100,"created":1736900000,"currency":"jpy"}]}
                """#
            default: throw ComponentAdapterError.denied
            }
            return ServiceResponse(status: 200, headers: ["content-type": "application/json"], body: Data(wire.utf8))
        }
        return try await api.execute()
    }

    @Test func onlyTheInitiatingDeviceMayOpenTheCurrentAccountOnceAfterApproval() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let fixture = try await AccountFixture(root)
        let area = fixture.area.id, store = fixture.service.store
        let installation = UUID(), connection = UUID(), resource = StripeSample.account
        let manifest = try JSONDecoder().decode(ComponentManifest.self, from: Data(#"""
        {"id":"stripe","name":"Stripe","schemaVersion":1,"minAidesVersion":"0.8.3","version":"1.0.0",
         "connectors":[{"id":"stripe","name":"Source","entry":"connector/stripe.json"}],
         "views":[{"id":"stripe","name":"Report","entry":"views/stripe.json","requires":["connector:stripe"]}]}
        """#.utf8))
        let definition = try JSONDecoder().decode(CJ.self, from: Data(#"""
        {"connections":[{"id":"stripe","origin":"https://api.stripe.com"}],"resources":[{"id":"account","type":"resource"}],
         "operations":[{"id":"payments","name":"Payments","effects":["read","outbound"],"availability":["view"],
          "resources":["account"],"connection":"stripe","input":{"type":"object"},"output":{"type":"object"},
          "execution":{"adapter":"host","capability":"service","action":"read","version":1,"profile":{"id":"stripe"}}}]}
        """#.utf8))
        let package = InstalledComponent(manifest: manifest, source: "fixture", hashes: [:], installation: installation,
            definitions: ["connector/stripe.json": definition, "views/stripe.json": .object([:])])
        let op = try #require(definition["operations"]?.arrayValue?.first)
        let result = try await payments()
        let link = "https://dashboard.stripe.com/acct_Sandbox42/test/payments/pi_Test"
        let digest = LocalImport.digest(Data(link.utf8))
        var source = ComponentBinding(area: area, component: package.storageKey, kind: .connector, entry: "stripe")
        var view = ComponentBinding(area: area, component: package.storageKey, kind: .view, entry: "stripe")
        source.generation = UUID()
        view.generation = UUID()
        let binding = source, page = view
        try await store.update { state in
            state.installed?[package.storageKey] = package
            state.components.areaMembers?[area, default: []].append(package.storageKey)
            state.bindings = [binding, page]
            state.components.connections[connection] = .object([
                "id": .id(connection), "generation": .id(UUID()), "workspace": .id(try #require(state.workspaceID)),
                "owner": .id(try HostAccount.custodian(in: state)), "installation": .id(installation),
                "entry": .string("stripe"), "declaration": .string("stripe"), "origin": .string(StripeQuery.origin),
                "name": .string("Example"), "subject": .string(resource), "method": .string("token"),
                "privateNetwork": .bool(false), "permissions": .array([.string("payments.read")])
            ])
            state.components.settings[binding.id] = .object(["connection": .id(connection),
                "operations": .array([.string("payments")]), "resources": .array([.string(resource)])])
            state.components.settings[page.id] = .object(["connector": .id(binding.id), "connectorVersion": .int(binding.version)])
        }
        let host = fixture.owner.id, remote = fixture.remote.id
        for (origin, actor) in [(host, host), (remote, host), (host, remote)] {
            let id = UUID()
            let request = CJ.object(["binding": .id(page.id), "version": .int(page.version), "area": .id(area),
                "serviceLink": .object(["approval": .id(id), "digest": .string(digest)])])
            try await store.update { state in
                let grant = try state.pageGrant(page, binding)
                state.components.receipts[id] = .object([
                    "status": .string("ok"), "serviceView": .bool(true), "source": .string("view"),
                    "operation": .string("payments"), "device": .id(origin), "approver": .id(actor),
                    "area": .id(area), "page": .id(page.id), "pageGeneration": page.generation.map(CJ.id) ?? .null,
                    "pageVersion": .int(page.version), "binding": .id(binding.id), "version": .int(binding.version),
                    "generation": binding.generation.map(CJ.id) ?? .null, "pageGrant": .string(grant)])
                let display = try ServiceDisplayUse(op, binding: binding,
                    input: .object(["resource": .string(resource)]), in: state)
                state.keepPageResult(result, id: id, serviceView: display)
            }
            if origin != actor {
                let waiting = await store.snapshot()
                #expect(waiting.context.serviceLinks[id] == nil)
                let picked = try await fixture.service.pickupPageResult(id, payload: request, device: origin)
                #expect(picked["data"] == result)
            }
            var state = await store.snapshot()
            let permit = try #require(state.context.serviceLinks[id])
            #expect(permit.remaining == Set([digest]))
            let saved = String(decoding: try state.workspaceSnapshot(), as: UTF8.self)
            #expect(!saved.contains(link) && !saved.contains(digest))
            #expect(throws: (any Error).self) {
                try state.authorizeServiceLink(request, device: origin == host ? remote : host)
            }
            var revoked = state
            revoked.components.connections[connection] = nil
            #expect(throws: (any Error).self) { try revoked.authorizeServiceLink(request, device: origin) }
            let authorized = try state.authorizeServiceLink(request, device: origin)
            #expect(authorized["serviceLink"] == request["serviceLink"])
            #expect(throws: (any Error).self) { try state.authorizeServiceLink(request, device: origin) }
        }
    }
}
#endif
