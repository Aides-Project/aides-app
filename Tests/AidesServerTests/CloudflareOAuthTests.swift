#if DEBUG
import AidesCore
import AidesExecution
import Foundation
import Testing
@testable import AidesServer

struct CloudflareOAuthTests {
    private static let tenant = String(repeating:"a",count:32)
    private static let selected = ["account.read","zone.read"]
    private static let scopes = selected + ["dns.read"]

    private static func external(_ local: [String]) -> [String] {
        local.map { $0 == "account.read" ? "account-settings.read" : $0 }
    }

    private static func registration(_ local: [String] = scopes) -> TrustedOAuth.Registration {
        let review = TrustedOAuth.Review(environment:.testing, service:.cloudflare, reference:"cloudflare.testing.1",
            checks:[.publicClient,.identity,.refresh,.revocation,.distribution,.loopbackPKCE,.scopeMapping],
            scopes:Set(external(local)).union(["offline_access"]))
        return .init(review:review, clientID:String(repeating:"e", count:32),
                     remoteScopes:Dictionary(uniqueKeysWithValues:local.map { ($0,Set(Self.external([$0]))) }))
    }

    @Test func oauthDoesNotAdvertiseTokenOnlyRoutes() {
        let routes = CloudflareService.routes
        #expect(routes.allSatisfy { $0.methods.contains("token") })
        let reads = routes.filter { $0.methods.contains("oauth") }
        #expect(reads.map(\.operation).sorted() == ["dns","zone","zones"])
        #expect(reads.allSatisfy { $0.action == "read" && $0.origin == CloudflareService.origin })
        #expect(reads.filter { $0.callers.contains("widget") }.map(\.operation) == ["zone"])
        #expect(CloudflareService.route("dns", ["dns.read"], action:"update").methods == ["token"])
    }

    @Test func onlyReviewedReadScopes() throws {
        #expect(try CloudflareOAuth.profile(nil) == nil)
        #expect(try CloudflareOAuth.profile(Self.registration(Self.selected))?.scopes == Set(Self.selected))
        for invalid in [["account.read"],["zone.read"],Self.scopes + ["dns.write"],Self.scopes + ["cache.purge"]] {
            #expect(throws:ComponentAdapterError.invalid) { try CloudflareOAuth.profile(Self.registration(invalid)) }
        }
        var switched = Self.registration()
        switched.remoteScopes["account.read"] = ["account.read"]
        #expect(throws:ComponentAdapterError.invalid) { try CloudflareOAuth.profile(switched) }
        switched = Self.registration()
        switched.remoteScopes["zone.read"] = ["account-settings.read"]
        #expect(throws:ComponentAdapterError.invalid) { try CloudflareOAuth.profile(switched) }
        switched.remoteScopes["zone.read"] = ["zone.read","dns.write"]
        #expect(throws:ComponentAdapterError.invalid) { try CloudflareOAuth.profile(switched) }
    }

    private struct Client {
        let root: URL
        let f: AccountFixture
        let registry: ComponentRegistry
        let id: UUID
        let workspace: UUID
        let packaged: Bool

        init(_ root: URL, trusted: Bool = true) async throws {
            self.root = root
            f = try await AccountFixture(root.appending(path:"workspace"))
            registry = ComponentRegistry(workspace:f.service.host.directory)
            let manifest = #"""
            {"id":"cloudflare","name":"Cloudflare","schemaVersion":1,"minAidesVersion":"0.8.0","version":"1.0.0",
             "connectors":[{"id":"cloudflare","name":"Cloudflare","entry":"connector/cloudflare.json"}],
             "views":[{"id":"panel","name":"Panel","entry":"views/panel.json","requires":["connector:cloudflare"]}]}
            """#
            let operations = ["zone","dns"].map { operation in
                #"""
                {"id":"\#(operation)","name":"Test","effects":["read","outbound"],"availability":["view"],
                 "connection":"cloudflare","resources":["target"],"input":{"type":"object","additionalProperties":true},
                 "output":{"type":"object","additionalProperties":true},
                 "execution":{"adapter":"host","capability":"service","action":"read","version":1,"profile":{"id":"cloudflare"}}}
                """#
            }
            let body = #"""
            {"connections":[{"id":"cloudflare","origin":"https://api.cloudflare.com"}],"resources":[{"id":"target"}],
             "operations":[\#(operations.joined(separator:","))]}
            """#
            let view = #"""
            {"title":"Panel","dataSources":[{"id":"zone","operation":"zone"},{"id":"dns","operation":"dns"}],
             "layout":[{"type":"text","text":"Cloudflare"}]}
            """#
            let files = ["component.json":Data(manifest.utf8),"connector/cloudflare.json":Data(body.utf8),
                         "views/panel.json":Data(view.utf8)]
            let archive: LocalImport
            if let path = ProcessInfo.processInfo.environment["AIDES_TEST_CLOUDFLARE_ARCHIVE"] {
                archive = try ComponentArchive.unpack(Data(contentsOf:URL(filePath:path)))
                packaged = true
            } else {
                archive = LocalImport(source:try TaskBasis.fingerprint(files),files:files)
                packaged = false
            }
            id = try await f.service.store.update { [registry, f] state in
                try registry.install(archive,state:&state)
                var package = try #require(state.installed?.values.first { $0.manifest.id == "cloudflare" })
                if trusted {
                    package.github = .init(repository:"Aides-Project/comp-cloudflare",ownerID:368857922,
                        repositoryID:1507975324,version:"1.0.0",digest:package.source)
                    package.digest = package.source
                    state.installed?[package.storageKey] = package
                }
                let installation = try #require(package.installation)
                state.components.areaMembers?[f.area.id,default:[]].append(installation.uuidString)
                return installation
            }
            workspace = try #require(await f.service.store.snapshot().workspaceID)
        }

        func mode(_ value: String) throws {
            try Data(value.utf8).write(to:root.appending(path:"oauth-mode"))
        }

        func events() throws -> [String] {
            try String(contentsOf:root.appending(path:"oauth-events"),encoding:.utf8).split(separator:"\n").map(String.init)
        }

        func call(_ action: String, _ extra: [String:CJ], other: Bool = false) async throws -> CJ {
            var fields = extra
            fields["action"] = .string(action)
            fields["workspaceID"] = .id(workspace)
            return try await OperationGateway(registry:registry).manage(.object(fields),
                device:other ? f.owner.id : f.remote.id, service:f.service)
        }

        func discover() async throws -> CJ {
            try await call("oauthProfiles",["installation":.id(id),"entry":.string("cloudflare")])
        }

        func login(_ permissions: [String] = selected, account: String = tenant) async throws -> HostAccount {
            let started = try await call("oauthBegin",[
                "installation":.id(id),"entry":.string("cloudflare"),"declaration":.string("cloudflare"),
                "origin":.string(CloudflareService.origin),"name":.string("Synthetic"),"method":.string("oauth"),
                "hostCapabilities":HostCapability.advertisement,"subject":.string(account),
                "scopes":.array(permissions.map(CJ.string)),"port":.int(50123),
                "revision":.int(await f.service.store.snapshot().contextRevision ?? 0)])
            let url = try #require(URLComponents(string:started.field("authorization")))
            let fields = Dictionary(uniqueKeysWithValues:(url.queryItems ?? []).map { ($0.name,$0.value ?? "") })
            #expect(url.scheme == "https" && url.host == "dash.cloudflare.com" && url.path == "/oauth2/auth")
            #expect(fields["scope"] == (CloudflareOAuthTests.external(permissions) + ["offline_access"]).sorted().joined(separator:" "))
            #expect(fields["redirect_uri"] == "http://127.0.0.1:50123/oauth/cloudflare")
            #expect(fields["response_type"] == "code" && fields["code_challenge_method"] == "S256")
            #expect(fields["client_secret"] == nil && fields["code_verifier"] == nil)
            let challenge = try #require(fields["code_challenge"])
            try Data(challenge.utf8).write(to:root.appending(path:"challenge"))
            let response = "/oauth/cloudflare?state=" + (try #require(fields["state"])) + "&code=synthetic"
            let poll: [String:CJ] = ["response":.string(response),"flow":try #require(started["flow"])]
            await #expect(throws:ComponentAdapterError.denied) { try await call("oauthPoll",poll,other:true) }
            let connection = try await call("oauthPoll",poll).identifier("connection")
            await #expect(throws:ComponentAdapterError.denied) { try await call("oauthPoll",poll) }
            let state = await f.service.store.snapshot()
            return try HostAccount.decode(#require(state.components.connections[connection]))
        }

        func read(_ grant: HostAccount, transport: ServiceTransport, dns: Bool) async throws {
            let zone = tenant + "/" + String(repeating:"b",count:32)
            let wrong = tenant + "/" + String(repeating:"c",count:32)
            let pages = try await f.service.store.update { state -> [String:ComponentBinding] in
                try state.saveBinding(.object(["installation":.id(id),"area":.id(f.area.id),"kind":.string("connector"),
                    "entry":.string("cloudflare"),"resources":.array([.string(zone),.string(wrong)]),
                    "connection":.id(grant.id),"operations":.array([.string("zone"),.string("dns")])]),registry:registry)
                let connector = try #require(state.bindings?.last)
                var result = [String:ComponentBinding]()
                for entry in packaged ? ["overview","records"] : ["panel"] {
                    try state.saveBinding(.object(["installation":.id(id),"area":.id(f.area.id),"kind":.string("view"),
                        "entry":.string(entry),"connector":.id(connector.id)]),registry:registry)
                    result[entry] = try #require(state.bindings?.last)
                }
                return result
            }
            let delivery = ComponentDelivery(testHostHandler:{ try await ServiceHost.execute($0,transport:transport) })
            func invoke(_ operation: String, _ resource: String) async throws -> CJ {
                let entry = packaged ? (operation == "zone" ? "overview" : "records") : "panel"
                let page = try #require(pages[entry])
                let request = UUID()
                func perform(_ action: String) async throws -> CJ {
                    try await f.service.invokePage(.object(["action":.string(action),"binding":.id(page.id),
                        "area":.id(page.area),"version":.int(page.version),"operation":.string(operation),
                        "requestID":.id(request),"approval":.id(request),"allow":.bool(true),
                        "input":.object(["resource":.string(resource)]),"hostCapabilities":HostCapability.advertisement,
                        "presentationVersion":.int(4),"readOnly":.bool(entry != "overview")]),
                        device:f.remote.id,delivery:delivery)
                }
                let reply = try await perform("invoke")
                if reply["status"] == .string("waiting") { return try await perform("approve") }
                return reply
            }
            #expect(try await invoke("zone",zone)["data"]?["zone"] == .string("test.example"))
            await #expect(throws:ComponentAdapterError.denied) { try await invoke("zone",wrong) }
            if dns {
                #expect(try await invoke("dns",zone)["data"]?["status"] == .string("empty"))
                await #expect(throws:ComponentAdapterError.denied) { try await invoke("dns",wrong) }
            } else {
                await #expect(throws:ComponentAdapterError.denied) { try await invoke("dns",zone) }
            }
            #expect(try events().count(where:{ $0 == "dns" }) == (dns ? 1 : 0))
            try mode("restricted")
            #expect(try await invoke("zone",zone)["data"]?["status"] == .string("restricted"))
            #expect(await f.service.store.snapshot().accountState(grant.id) == .active)
        }
    }

    @Test func registrationAndAccountBoundaries() async throws {
        try await CloudflareTests().loopback { root, transport in
            let client = try await Client(root)
            let disabled = OAuthCoordinator(providers:[],transport:transport)
            try await OAuthCoordinator.$current.withValue(disabled) {
                let discovery = try await client.discover()
                #expect(discovery["availability"] == .string("missingReview"))
                await #expect(throws:ComponentAdapterError.denied) { try await client.login() }
            }
            let provider = try #require(try CloudflareOAuth.profile(Self.registration()))
            let auth = OAuthCoordinator(providers:[provider],transport:transport)
            try await OAuthCoordinator.$current.withValue(auth) {
                let foreign = try await Client(root.appending(path:"untrusted"),trusted:false)
                #expect(try await foreign.discover()["availability"] == .string("untrustedComponent"))
                #expect(try await foreign.discover()["profiles"] == .array([]))
                await #expect(throws:ComponentAdapterError.denied) { try await foreign.login() }
                await #expect(throws:ComponentAdapterError.denied) { try await client.login(account:"oauth") }
                await #expect(throws:ComponentAdapterError.denied) { try await client.login(["zone.read"]) }
                await #expect(throws:ComponentAdapterError.denied) { try await client.login(Self.scopes + ["dns.write"]) }
                #expect(!FileManager.default.fileExists(atPath:root.appending(path:"oauth-events").path))
                await #expect(throws:ComponentAdapterError.unavailable) {
                    try await client.login(account:String(repeating:"d",count:32))
                }
                let invalid = ["missing","extra","wrong-name","duplicate","no-scope","no-refresh","errors","forbidden"]
                for mode in invalid {
                    try client.mode(mode)
                    await #expect(throws:ComponentAdapterError.unavailable) { try await client.login() }
                    #expect(await client.f.service.store.snapshot().components.connections.isEmpty)
                }
                #expect(try client.events().count(where:{ $0 == "revoke-initial" }) == invalid.count + 1)
                #expect(try client.events().count(where:{ $0 == "identity" }) == 3)
            }
        }
    }

    @Test(arguments:[true,false])
    func pairedLoginRefreshScopedReadsAndRevoke(dns: Bool) async throws {
        try await CloudflareTests().loopback { root, transport in
            let client = try await Client(root)
            try client.mode(dns ? "dns" : "normal")
            let provider = try #require(try CloudflareOAuth.profile(Self.registration()))
            let auth = OAuthCoordinator(providers:[provider],transport:transport)
            try await OAuthCoordinator.$current.withValue(auth) {
                let profile = try await client.discover()
                #expect(profile["availability"] == .string("available"))
                #expect(profile["profiles"]?.list.first?["verifiesIdentity"] == .bool(false))
                #expect(profile["profiles"]?.list.first?["externalScopes"]?.strings ==
                    ["account-settings.read","dns.read","offline_access","zone.read"])
                let grant = try await client.login(dns ? Self.scopes : Self.selected)
                let f = client.f
                #expect(grant.authorizedBy == f.remote.id && grant.owner == f.owner.id)
                #expect(grant.subject == Self.tenant && grant.method == "oauth")
                let first = try f.vault.read(grant)
                let store = f.service.store, host = f.service.host
                async let one = auth.credential(grant,host:host,store:store,check:{})
                async let two = auth.credential(grant,host:host,store:store,check:{})
                let (a,b) = try await (one,two)
                #expect(a.version == b.version && a.version != first.version)
                #expect(try client.events() == ["exchange","identity","rotate","identity"])
                try await client.read(grant,transport:transport,dns:dns)
                try client.mode(dns ? "normal" : "revoke-fails")
                let result = try await f.manage("disconnect",["connection":.id(grant.id),"workspaceID":.id(client.workspace)])
                #expect(result["provider"] == .string(dns ? "accepted" : "unconfirmed"))
                #expect(result["local"] == .string("disconnected"))
                #expect(try client.events().last == "revoke-rotated")
                #expect(throws:ComponentAdapterError.self) { try f.vault.read(grant) }
            }
        }
    }

    @Test(arguments:["changed","missing","reuse"])
    func refreshCannotChangeAccountOrScopesOrReplay(_ mode: String) async throws {
        try await CloudflareTests().loopback { root, transport in
            let client = try await Client(root)
            let provider = try #require(try CloudflareOAuth.profile(Self.registration()))
            let auth = OAuthCoordinator(providers:[provider],transport:transport)
            try await OAuthCoordinator.$current.withValue(auth) {
                let grant = try await client.login()
                try client.mode(mode)
                let f = client.f
                await #expect(throws:ComponentAdapterError.denied) {
                    try await auth.credential(grant,host:f.service.host,store:f.service.store,check:{})
                }
                #expect(await f.service.store.snapshot().accountState(grant.id) == .reauthorizationRequired)
                #expect(throws:ComponentAdapterError.self) { try f.vault.read(grant) }
                #expect(try client.events().last == (mode == "reuse" ? "revoke-initial" : "revoke-rotated"))
            }
        }
    }

    @Test func changedReceiptBlocksDiscoveryAndRefreshBeforeAnyRequest() async throws {
        try await CloudflareTests().loopback { root, transport in
            let client = try await Client(root)
            let provider = try #require(try CloudflareOAuth.profile(Self.registration()))
            let auth = OAuthCoordinator(providers:[provider],transport:transport)
            try await OAuthCoordinator.$current.withValue(auth) {
                let grant = try await client.login()
                let store = client.f.service.store
                try await store.update { state in
                    state.installed?[client.id.uuidString]?.digest = String(repeating:"0",count:64)
                }
                #expect(try await client.discover()["availability"] == .string("untrustedComponent"))
                await #expect(throws:ComponentAdapterError.denied) {
                    try await auth.credential(grant,host:client.f.service.host,store:store,check:{})
                }
                #expect(try client.events() == ["exchange","identity"])
            }
        }
    }

    @Test func withdrawnReviewStillAllowsCleanupOnlyForTheOriginalAccount() async throws {
        try await CloudflareTests().loopback { root, transport in
            let client = try await Client(root)
            let provider = try #require(try CloudflareOAuth.profile(Self.registration()))
            let auth = OAuthCoordinator(providers:[provider],transport:transport)
            let account = try await OAuthCoordinator.$current.withValue(auth) { try await client.login() }
            let f = client.f
            let secret = try f.vault.read(account)
            let disabled = OAuthCoordinator(providers:[],transport:transport)
            try await OAuthCoordinator.$current.withValue(disabled) {
                await #expect(throws:ComponentAdapterError.unavailable) {
                    try await disabled.credential(account,host:f.service.host,store:f.service.store,check:{})
                }
                for key in ["subject","generation","workspace","installation","owner"] {
                    var row = try #require(try CJ.encoding(account).objectValue)
                    row[key] = key == "subject" ? .string(String(repeating:"d",count:32)) : .id(UUID())
                    let changed = try HostAccount.decode(.object(row))
                    #expect(!provider.accepts(secret,for:changed))
                    #expect(await CloudflareOAuth.withdrawRetired(secret,for:changed,transport:transport) == "unconfirmed")
                }
                #expect(try client.events() == ["exchange","identity"])
                let result = try await f.manage("disconnect",["connection":.id(account.id),
                    "workspaceID":.id(client.workspace)],as:f.remote.id)
                #expect(result["provider"] == .string("accepted"))
                #expect(result["local"] == .string("disconnected"))
                #expect(throws:ComponentAdapterError.self) { try f.vault.read(account) }
                #expect(try client.events() == ["exchange","identity","revoke-initial"])
            }
        }
    }
}
#endif
