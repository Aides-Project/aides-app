#if DEBUG
import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct SelectionSourceTests {
    @Test func sourceRevocationBetweenPreviewAndPeerApprovalBlocksDispatch() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path:UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:root) }
        let fixture = try await ModelHostTests.Fixture(root)
        let service = fixture.service
        let model = ModelProfile(name:"Demo",kind:.mock,endpoint:"",model:"translation-fixture")
        let (page, connector, proof) = try await service.store.update { state in
            let registry = ComponentRegistry(workspace:service.host.directory)
            state.app.models.append(model)
            let installation = fixture.page.component
            let generation = try #require(state.installed?[installation]?.generation)
            try state.saveBinding(.object(["installation":.string(installation),"area":.id(fixture.page.area),
                "kind":.string("connector"),"entry":.string("source"),"operations":.array([.string("translate")])]),registry:registry)
            let connector = try #require(state.bindings?.last)
            try state.saveBinding(.object(["installation":.string(installation),"area":.id(fixture.page.area),
                "kind":.string("view"),"entry":.string("panel"),"connector":.id(connector.id)]),registry:registry)
            let page = try #require(state.bindings?.last)
            let workspace = try #require(state.workspaceID)
            let proof = CJ.object(["workspace":.id(workspace),"generation":.id(generation),
                "page":.id(page.id),"version":.int(page.version),
                "connector":.id(connector.id),"connectorVersion":.int(connector.version)])
            return (page,connector,proof)
        }
        #expect(page.id != fixture.page.id)
        let common: [String:CJ] = ["area":.id(fixture.page.area),"binding":.id(fixture.page.id),
            "version":.int(fixture.page.version),"hostCapabilities":HostCapability.advertisement]
        let local: [String:CJ] = ["model":.id(model.id),"destination":.string("local"),
            "source":.string("en"),"target":.string("zh-Hans"),"tone":.string("neutral"),"maxOutputTokens":.int(256),
            "text":.string("Welcome"),"selection":.array([.string("t0")])]
        let key = UUID()
        let payload = common.merging(["action":.string("invoke"),"requestID":.id(key),
            "operation":.string("translate"),"source":.string("translate"),"selectionSource":proof,
            "readOnly":.bool(false),"input":.object(local)]) { _,v in v }
        let state = await service.store.snapshot()
        let original = try #require(state.installed?[connector.component]?.definition(connector))
        let settings = try #require(state.components.settings[connector.id])
        #expect(SelectionSourceGrant.mayRetain(connector,settings:settings,original:original,in:state))
        for profile in ["apple.maps","apple.weather","apple.music"] {
            let apple = CJ.object(["apple":.object(["profile":.string(profile)])])
            #expect(!SelectionSourceGrant.mayRetain(connector,settings:apple,original:original,in:state))
        }
        let mail = CJ.object(["operations":.array([.object(["execution":.object(["profile":.object(["id":.string("gmail")])])])])])
        #expect(!SelectionSourceGrant.mayRetain(connector,settings:settings,original:mail,in:state))
        let sealed = try SelectionSourceGrant.seal(.object(payload),in:state)
        try SelectionSourceGrant.check(sealed,in:state)
        #expect(throws:(any Error).self) { try SelectionSourceGrant.seal(sealed,in:state) }
        #expect(throws:(any Error).self) { try SelectionSourceGrant.check(.object(payload),in:state) }
        var forged = payload
        forged["area"] = .id(UUID())
        #expect(throws:(any Error).self) { try SelectionSourceGrant.seal(.object(forged),in:state) }
        var bad = try #require(proof.objectValue)
        for key in ["page","version","workspace","connector","connectorVersion","generation"] {
            bad[key] = .id(UUID())
            forged = payload
            forged["selectionSource"] = .object(bad)
            #expect(throws:(any Error).self) { try SelectionSourceGrant.seal(.object(forged),in:state) }
            bad[key] = proof[key]
        }
        forged = payload
        forged["input"] = .object(local.merging(["model":.id(fixture.model.id),"destination":.string("cloud")]) { _,v in v })
        #expect(throws:(any Error).self) { try SelectionSourceGrant.seal(.object(forged),in:state) }
        try await PairedDecisionHTTPTests().exchange(service) { left,right,_,_ in
            let endpoint = "components/manage"
            let preview = try await left.send(endpoint,.object(payload))
            #expect(preview["value"]?["status"] == .string("waiting"))
            #expect(preview["value"]?["selectionGrant"] == nil)
            func decide(_ fields:[String:CJ]) -> CJ {
                .object(common.merging(["action":.string("approve"),"approval":.id(key)]) { _,v in v }
                    .merging(fields) { _,v in v })
            }
            let second = try await right.send(endpoint,decide(["inspect":.bool(true)]))
            let digest = try #require(second["value"]?["reviewDigest"])
            try await service.store.update { state in
                var source = connector
                source.enabled = false
                try state.bind(source)
            }
            let stale = try await right.send(endpoint,decide(["allow":.bool(true),"reviewDigest":digest]))
            #expect(stale["value"]?["status"] != .string("ok"))
            #expect(stale["value"]?["data"] == nil)
            let hidden = try await right.send(endpoint,decide(["inspect":.bool(true)]))
            #expect(hidden["value"]?["review"] == nil)
            #expect(await service.store.snapshot().app.metrics.requests == 0)
        }
    }
}
#endif
