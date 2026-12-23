#if DEBUG
import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct AccountReauthorizationTests {
    private struct SignedSession {
        let root: URL
        let f: AccountFixture
        let workspace: UUID
        let selection: [String:CJ]

        init(root: URL, signer: OAuthDeliveryTests.Signer) async throws {
            self.root = root
            f = try await AccountFixture(root.appending(path:"workspace"))
            workspace = try #require(await f.service.store.snapshot().workspaceID)
            let package = try await OAuthChannelTests.install(signer,service:f.service,device:f.owner.id)
            let key = try #require(package.installation)
            let generation = try #require(package.generation)
            let gateway = OperationGateway(registry:ComponentRegistry(workspace:f.service.host.directory))
            for area in [f.area,f.second] {
                let revision = await f.service.store.snapshot().contextRevision ?? 0
                let join = CJ.object(["action":.string("join"),"workspaceID":.id(workspace),"revision":.int(revision),
                    "area":.id(area.id),"installation":.id(key),"generation":.id(generation)])
                _ = try await gateway.manage(join,device:f.owner.id,service:f.service)
            }
            selection = ["entry":.string("demo"),"installation":.id(key),"workspaceID":.id(workspace)]
        }

        func manage(_ action: String, _ fields: [String:CJ]) async throws -> CJ {
            var payload = fields
            payload["workspaceID"] = .id(workspace)
            payload["action"] = .string(action)
            let gateway = OperationGateway(registry:ComponentRegistry(workspace:f.service.host.directory))
            return try await gateway.manage(.object(payload),device:f.remote.id,service:f.service)
        }

        func begin(_ id: UUID? = nil) async throws -> CJ {
            let list = try await manage("oauthProfiles",selection)
            let profile = try #require(list["profiles"]?.list.first { $0["standard"] == .bool(true) })
            var fields = selection
            for key in ["origin","declaration","scopes","profileEpoch","semanticDigest"] { fields[key] = profile[key] }
            fields["name"] = .string("school@example.test")
            fields["subject"] = .string("oauth")
            fields["method"] = .string("oauth")
            fields["port"] = .int(51123)
            fields["reauthorizeConnection"] = id.map(CJ.id)
            return try await f.manage("oauthBegin",fields,as:f.remote.id)
        }

        func finish(_ started: CJ, foreign: Bool = false) async throws -> UUID {
            let url = try #require(URLComponents(string:started.field("authorization")))
            let query = Dictionary(uniqueKeysWithValues:(url.queryItems ?? []).map { ($0.name,$0.value ?? "") })
            let challenge = try #require(query["code_challenge"])
            let redirect = try #require(query["redirect_uri"])
            let state = try #require(query["state"])
            try Data((challenge + "\n" + redirect).utf8).write(to:root.appending(path:"challenge"))
            try Data((foreign ? "standard-foreign" : "standard-normal").utf8).write(to:root.appending(path:"scenario"))
            let target = "/oauth/demo?state=" + state + "&iss=https://auth.example.com&code=code%2B%3D%26"
            let result = try await manage("oauthPoll",["flow":try #require(started["flow"]),"response":.string(target)])
            return try result.identifier("connection")
        }

        func bind(_ id: UUID, in area: Area) async throws -> (ComponentBinding,ComponentBinding) {
            let raw: CJ = .object(["kind":.string("connector"),"entry":.string("demo"),
                "installation":try #require(selection["installation"]),"area":.id(area.id),"connection":.id(id),
                "resources":.array([.string("demo")]),"operations":.array([.string("items")])])
            _ = try await f.manage("bind",["binding":raw],as:f.remote.id)
            let connector = try #require(await f.service.store.snapshot().bindings?.last)
            let page = CJ.object(["kind":.string("view"),"entry":.string("panel"),
                "installation":try #require(selection["installation"]),"area":.id(area.id),"connector":.id(connector.id)])
            _ = try await f.manage("bind",["binding":page],as:f.remote.id)
            return (connector,try #require(await f.service.store.snapshot().bindings?.last))
        }
    }

    @Test(arguments:["live","expired","disconnected"])
    func signedRecoveryAcrossAreas(_ mode: String) async throws {
        try await OAuthGrantTests().fixture { root, transport in
            let signer = OAuthDeliveryTests.Signer()
            try await OAuthDelivery.$testKeys.withValue(signer.keys) {
                try await OAuthCoordinator.$current.withValue(OAuthCoordinator(transport:transport)) {
                    let session = try await SignedSession(root:root,signer:signer)
                    let id = try await session.finish(session.begin())
                    let f = session.f
                    let (first,page) = try await session.bind(id,in:f.area)
                    let (second,_) = try await session.bind(id,in:f.second)
                    let store = f.service.store
                    let old = try HostAccount.decode(#require(await store.snapshot().components.connections[id]))
                    let fields = ["workspaceID":CJ.id(session.workspace),"connection":.id(id)]
                    let formerly = try #require(await store.snapshot().accounts.links[id])
                    let wrong = try await session.begin(id)
                    await #expect(throws:(any Error).self) { try await session.finish(wrong,foreign:true) }
                    #expect(try f.vault.read(old).oauth != nil)
                    #expect(try await store.snapshot().activeBinding(first.id).enabled)
                    if mode == "live" {
                        let pending = try await session.begin(id)
                        // A fresh root selection is not covered by the prior login.
                        try await store.update { state in
                            var settings = state.components.settings[second.id]?.objectValue ?? [:]
                            settings["resources"] = .array([.string("new-root")])
                            state.components.settings[second.id] = .object(settings)
                        }
                        await #expect(throws:(any Error).self) { try await session.finish(pending) }
                        #expect(try f.vault.read(old).oauth != nil)
                        try await store.update { state in
                            var settings = state.components.settings[second.id]?.objectValue ?? [:]
                            settings["resources"] = .array([.string("demo")])
                            state.components.settings[second.id] = .object(settings)
                        }
                    }
                    let obsolete = try await session.begin(id)
                    if mode == "expired" {
                        try Data("standard-foreign".utf8).write(to:root.appending(path:"scenario"))
                        await #expect(throws:(any Error).self) {
                            try await OAuthCoordinator.current.credential(old,host:f.service.host,store:store,check:{})
                        }
                        #expect(await store.snapshot().accountState(id) == .reauthorizationRequired)
                    } else if mode == "disconnected" {
                        _ = try await f.manage("disconnect",fields,as:f.remote.id)
                        #expect(await store.snapshot().accountState(id) == .disconnected)
                    }
                    let cancelled = try await session.begin(id)
                    _ = try await session.manage("oauthCancel",["flow":try #require(cancelled["flow"])])
                    await #expect(throws:(any Error).self) { try await session.finish(cancelled) }
                    let fresh = try await session.finish(session.begin(id))
                    #expect(fresh == id)
                    await #expect(throws:(any Error).self) { try await session.finish(obsolete) }
                    let latest = await store.snapshot()
                    let replacement = try HostAccount.decode(#require(latest.components.connections[id]))
                    #expect(replacement.generation != old.generation)
                    #expect(latest.accounts.links[id]?.account == formerly.account)
                    #expect(latest.accounts.links[id]?.generation != formerly.generation)
                    #expect(throws:(any Error).self) { try f.vault.read(old) }
                    #expect(throws:(any Error).self) { try latest.activeBinding(first.id) }
                    let reopened = try await AidesService(host:f.service.host)
                    let gateway = OperationGateway(registry:ComponentRegistry(workspace:f.service.host.directory))
                    func review(_ selected: [UUID]?) async throws -> CJ {
                        var payload = fields
                        payload["action"] = .string(selected == nil ? "recoveryPreview" : "restoreBindings")
                        payload["bindings"] = selected.map { .array($0.map(CJ.id)) }
                        payload["revision"] = .int(await reopened.store.snapshot().contextRevision ?? 0)
                        payload["hostCapabilities"] = HostCapability.advertisement
                        return try await gateway.manage(.object(payload),device:f.remote.id,service:reopened)
                    }
                    let preview = try await review(nil)
                    #expect(preview["choices"]?.list.filter { $0["reason"] == .string("available") }.count == 2)
                    await #expect(throws:(any Error).self) { try await review([first.id,first.id]) }
                    await #expect(throws:(any Error).self) { try await review([UUID()]) }
                    #expect(try await review([first.id])["restored"] == .int(1))
                    let done = await reopened.store.snapshot()
                    #expect(try done.activeBinding(first.id).generation != first.generation)
                    #expect(try done.pageConnector(done.activeBinding(page.id)).id == first.id)
                    #expect(throws:(any Error).self) { try done.activeBinding(second.id) }
                    await #expect(throws:(any Error).self) { try await review([second.id]) }
                }
            }
        }
    }
}
#endif
