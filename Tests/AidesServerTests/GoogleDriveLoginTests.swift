#if DEBUG
import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct GoogleDriveLoginTests {
    struct Client {
        let f: AccountFixture
        let gateway: OperationGateway
        let installation: UUID
        let workspace: UUID

        init(_ root: URL, official: Bool = true, archive: LocalImport? = nil) async throws {
            f = try await AccountFixture(root.appending(path:"workspace"))
            gateway = OperationGateway(registry:ComponentRegistry(workspace:f.service.host.directory))
            installation = try await GoogleDriveContractTests.install(f,trusted:official,override:archive)
            workspace = try #require(await f.service.store.snapshot().workspaceID)
        }

        func call(_ action: String, _ extra: [String:CJ]) async throws -> CJ {
            var fields = extra
            fields["action"] = .string(action)
            fields["workspaceID"] = .id(workspace)
            return try await gateway.manage(.object(fields),device:f.remote.id,service:f.service)
        }

        func discover(_ purpose: GoogleDrivePurpose) async throws -> CJ {
            try await call("oauthProfiles",["installation":.id(installation),"entry":.string(purpose.rawValue)])
        }

        func connect(_ purpose: GoogleDrivePurpose, to identity: UUID? = nil) async throws -> CJ {
            let id = purpose.rawValue
            let discovery = try await discover(purpose)
            #expect(discovery["availability"] == .string("available"))
            let profile = try #require(discovery["profiles"]?.list.first { $0["id"] == .string(id) })
            #expect(profile["drivePurpose"] == .string(id))
            #expect(profile["externalScopes"]?.strings == GoogleDrivePurpose.providerScopes)
            if let identity { #expect(profile["identities"]?.list.first?["id"] == .id(identity)) }
            var fields: [String:CJ] = [
                "installation":.id(installation),"entry":.string(id),"declaration":.string(id),
                "origin":.string(purpose.origin),"name":.string("Synthetic"),"method":.string("oauth"),
                "hostCapabilities":HostCapability.advertisement,"subject":.string("oauth"),
                "scopes":.array(purpose.scopes.sorted().map(CJ.string)),"port":.int(50123),
                "revision":.int(await f.service.store.snapshot().contextRevision ?? 0)]
            fields["identity"] = identity.map(CJ.id)
            await #expect(throws:ComponentAdapterError.denied) { try await call("oauthBegin",fields) }
            fields["drivePurpose"] = .string(id)
            let result = try await call("oauthBegin",fields)
            let url = try #require(URLComponents(string:result.field("authorization")))
            let params = Dictionary(uniqueKeysWithValues:(url.queryItems ?? []).map { ($0.name,$0.value ?? "") })
            #expect(params["scope"] == GoogleDrivePurpose.providerScopes.joined(separator:" "))
            #expect(params["redirect_uri"] == "http://127.0.0.1:50123/oauth/" + id)
            #expect(params["include_granted_scopes"] == "false" && params["code_challenge_method"] == "S256")
            #expect(params["client_secret"] == nil && params["code_verifier"] == nil)
            let response = "/oauth/" + id + "?state=" + (try #require(params["state"])) +
                "&iss=https%3A%2F%2Faccounts.google.com&code=" + id
            return try await call("oauthPoll",["response":.string(response),"flow":try #require(result["flow"])])
        }
    }

    @Test(arguments:[true,false])
    func unavailableWithoutOfficialReview(_ trusted: Bool) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path:UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:root) }
        let client = try await Client(root,official:trusted)
        for purpose in GoogleDrivePurpose.allCases {
            let row = try await client.discover(purpose)
            #expect(row["availability"] == .string(trusted ? "missingReview" : "untrustedComponent"))
            #expect(row["profiles"]?.list.contains { $0["id"] == .string(purpose.rawValue) } == false)
        }
    }

    @Test func authenticDeclarationsStillRejectTypedOrOverbroadGrants() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path:UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:root) }
        let client = try await Client(root)
        let coordinator = try OAuthCoordinator(providers:[GoogleDriveOAuth.profile(GoogleDriveOAuthTests.human),
            GoogleDriveAgentOAuth.profile(GoogleDriveOAuthTests.agent())])
        await OAuthCoordinator.$current.withValue(coordinator) {
            for purpose in GoogleDrivePurpose.allCases {
                var fields: [String:CJ] = ["workspaceID":.id(client.workspace),"installation":.id(client.installation),
                    "name":.string("Synthetic"),"entry":.string(purpose.rawValue),"declaration":.string(purpose.rawValue),
                    "subject":.string("oauth"),"origin":.string(purpose.origin),
                    "scopes":.array(purpose.required.sorted().map(CJ.string)),"secret":.string("fixture")]
                for method in ["token","appPassword","oauth"] {
                    fields["method"] = .string(method)
                    await #expect(throws:ComponentAdapterError.denied) {
                        try await client.f.manage("connect",fields,as:client.f.remote.id)
                    }
                }
                fields["secret"] = nil
                fields["port"] = .int(50123)
                fields["drivePurpose"] = .string(purpose == .view ? "googledriveagent" : "googledrive")
                await #expect(throws:ComponentAdapterError.denied) {
                    try await client.f.manage("oauthBegin",fields,as:client.f.remote.id)
                }
                fields["drivePurpose"] = .string(purpose.rawValue)
                fields["scopes"] = .array(purpose.required.union(["drive.cloud"]).sorted().map(CJ.string))
                await #expect(throws:ComponentAdapterError.denied) {
                    try await client.f.manage("oauthBegin",fields,as:client.f.remote.id)
                }
            }
            #expect(await client.f.service.store.snapshot().components.connections.isEmpty)
        }
    }

    @Test func sameIdentitySeparateGrants() async throws {
        try await GmailTests().loopback { peer in
            let client = try await Client(peer.root)
            let human = try GoogleDriveOAuth.profile(GoogleDriveOAuthTests.human)
            let agent = try GoogleDriveAgentOAuth.profile(GoogleDriveOAuthTests.agent())
            let auth = OAuthCoordinator(providers:[human,agent],transport:peer.transport)
            try await OAuthCoordinator.$current.withValue(auth) {
                for mode in ["drive-extra","drive-missing","drive-duplicate","drive-denied"] {
                    try peer.scenario(mode)
                    await #expect(throws:ComponentAdapterError.unavailable) { try await client.connect(.view) }
                    #expect(await client.f.service.store.snapshot().components.connections.isEmpty)
                }
                try peer.scenario("drive")
                let first = try await client.connect(.view).identifier("connection")
                let identity = try #require(await client.f.service.store.snapshot().accounts.links[first]?.account)
                try peer.scenario("drive-other")
                #expect(try await client.connect(.agent,to:identity)["identityMismatch"] == .bool(true))
                try peer.scenario("drive")
                let second = try await client.connect(.agent,to:identity).identifier("connection")
                let state = await client.f.service.store.snapshot()
                #expect(first != second && state.accounts.links[second]?.account == identity)
                let view = try HostAccount.decode(#require(state.components.connections[first]))
                let chat = try HostAccount.decode(#require(state.components.connections[second]))
                #expect(view.subject == chat.subject && view.authorizedBy == client.f.remote.id && chat.owner == client.f.owner.id)
                for (account,other) in [(view,agent),(chat,human)] {
                    let fresh = try await auth.credential(account,host:client.f.service.host,store:client.f.service.store,check:{})
                    #expect(fresh.refresh == account.entry + "-refresh")
                    #expect(!other.accepts(fresh,for:account))
                    #expect(FileManager.default.fileExists(atPath:peer.root.appending(path:account.entry + ".refreshed").path))
                    try? FileManager.default.removeItem(at:peer.root.appending(path:account.entry + ".revoked"))
                }
                let revoked = try await client.f.manage("disconnect",["connection":.id(second),"workspaceID":.id(client.workspace)])
                #expect(revoked["provider"] == .string("accepted"))
                #expect(FileManager.default.fileExists(atPath:peer.root.appending(path:"googledriveagent.revoked").path))
                #expect(!FileManager.default.fileExists(atPath:peer.root.appending(path:"googledrive.revoked").path))
                #expect(throws:ComponentAdapterError.self) { try client.f.vault.read(chat) }
                #expect(try human.accepts(client.f.vault.read(view),for:view))
                // Once review is withdrawn, no sign-in or refresh may be
                // attempted. The original grant must remain revocable.
                let disabled = OAuthCoordinator(providers:[],transport:peer.transport)
                try await OAuthCoordinator.$current.withValue(disabled) {
                    #expect(try await client.discover(.view)["availability"] == .string("missingReview"))
                    let secret = try client.f.vault.read(view)
                    for (field,value) in ["subject":CJ.string("another"),"workspace":.id(UUID()),
                                          "generation":.id(UUID()),"installation":.id(UUID())] {
                        var altered = try #require(state.components.connections[first]?.objectValue)
                        altered[field] = value
                        let foreign = try HostAccount.decode(.object(altered))
                        #expect(await GoogleDriveOAuth.withdrawRetired(secret,for:foreign,transport:peer.transport) == "unconfirmed")
                    }
                    #expect(!FileManager.default.fileExists(atPath:peer.root.appending(path:"googledrive.revoked").path))
                    let outcome = try await client.f.manage("disconnect",["connection":.id(first),"workspaceID":.id(client.workspace)])
                    #expect(outcome["provider"] == .string("accepted"))
                    #expect(FileManager.default.fileExists(atPath:peer.root.appending(path:"googledrive.revoked").path))
                    #expect(throws:ComponentAdapterError.self) { try client.f.vault.read(view) }
                }
            }
        }
    }
}
#endif
