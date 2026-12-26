#if DEBUG
import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct ComponentOAuthGateTests {
    private struct BrowserRoute: Hashable, Sendable {
        let name: String
        let origin: String
    }

    // Exercise each declaration / origin pair once through the full gateway,
    // even if the adapter exposes several operations with different scopes.
    private static let browserRoutes: [BrowserRoute] = {
        let builtins = ComponentOAuthService.allCases.map { BrowserRoute(name:$0.rawValue,origin:$0.origin) }
        let routes = ServiceHost.adapters.flatMap { $0.routes }.filter { $0.methods == ["oauth"] }
        return Set(builtins + routes.map { BrowserRoute(name:$0.profile,origin:$0.origin) })
            .sorted { $0.name < $1.name }
    }()

    @Test func policyCoversAllBrowserOnlyRoutesWithoutBlockingMixedServices() {
        let origins: [ComponentOAuthService:String] = [
            .googledrive:GoogleDriveOAuth.origin, .googledriveagent:GoogleDriveAgentOAuth.origin,
            .gmail:GmailOAuth.origin, .gmailagent:GmailAgentOAuth.origin, .fastmail:JMAPSession.origin,
            .outlook:OutlookOAuth.origin, .onedrive:OutlookOAuth.origin, .vercel:VercelService.origin
        ]
        #expect(Set(origins.keys) == Set(ComponentOAuthService.allCases))
        for (service,origin) in origins {
            #expect(ComponentOAuthService.matches(entry:service.rawValue,declaration:service.rawValue,origin:origin))
            #expect(ComponentOAuthService.required(entry:"other",declaration:"alias",origin:origin.uppercased() + "."))
            #expect(ComponentOAuthService.required(entry:"other",declaration:"alias",origin:"https://other.example",
                                                   endpoint:origin + ":443/path"))
            #expect(!ComponentOAuthService.required(entry:"other",declaration:"alias",origin:origin + ".example"))
        }
        for route in ServiceHost.adapters.flatMap({ $0.routes }) where route.methods == ["oauth"] {
            let name = route.profile, origin = route.origin, other = "https://other.example"
            #expect(ComponentOAuthService.matches(entry:name,declaration:name,origin:origin))
            #expect(!ComponentOAuthService.matches(entry:name,declaration:"alias",origin:origin))
            #expect(!ComponentOAuthService.matches(entry:"alias",declaration:name,origin:origin))
            #expect(!ComponentOAuthService.matches(entry:name,declaration:name,origin:other))
            #expect(!ComponentOAuthService.matches(entry:name,declaration:name,origin:origin + ":443"))
            #expect(ComponentOAuthService.required(entry:name,declaration:name,origin:origin))
            #expect(ComponentOAuthService.required(entry:name.uppercased(),declaration:"alias",origin:other))
            #expect(ComponentOAuthService.required(entry:"alias",declaration:name.uppercased(),origin:other))
            #expect(ComponentOAuthService.required(entry:"alias",declaration:"alias",origin:origin.uppercased() + "."))
            #expect(ComponentOAuthService.required(entry:"alias",declaration:"alias",origin:other,
                                                   endpoint:origin.uppercased() + ".:8443/subdirectory"))
            #expect(!ComponentOAuthService.required(entry:"alias",declaration:"alias",origin:origin + ".example"))
        }
        #expect(!ComponentOAuthService.required(entry:"cloudflare",declaration:"cloudflare",origin:CloudflareService.origin))
        #expect(!ComponentOAuthService.matches(entry:"gmailagent",declaration:"gmail",origin:GmailOAuth.origin))
        #expect(!ComponentOAuthService.matches(entry:"outlook",declaration:"onedrive",origin:OutlookOAuth.origin))
    }

    @Test func sharedPublicAuthoritiesRequireTheExactManualSource() {
        for (name,privateID,host) in [("googlebooks","googlebookslibrary","books.googleapis.com"),
                                     ("youtubepublic","youtube","youtube.googleapis.com")] {
            let origin = "https://" + host
            #expect(!ComponentOAuthService.required(entry:name,declaration:name,origin:origin))
            #expect(!ComponentOAuthService.matches(entry:name,declaration:name,origin:origin))
            #expect(ComponentOAuthService.matches(entry:privateID,declaration:privateID,origin:origin))
            #expect(ComponentOAuthService.required(entry:privateID,declaration:privateID,origin:origin))
            #expect(ComponentOAuthService.required(entry:name,declaration:"alias",origin:origin))
            #expect(ComponentOAuthService.required(entry:"alias",declaration:name,origin:origin))
            #expect(ComponentOAuthService.required(entry:name,declaration:name,origin:origin,endpoint:origin))
            #expect(ComponentOAuthService.required(entry:name,declaration:name,origin:origin + "."))
            #expect(HostAccount.reservedService(entry:name,declaration:name,origin:origin))
        }
    }

    @Test func mcpCannotClaimADifferentService() throws {
        func registration(_ id: String, _ resource: String) throws -> MCPAuthorization {
            let issuer = "https://auth.example.org"
            return try MCPAuthorization(id:id,resource:resource,issuer:issuer,authorize:issuer + "/authorize",
                                        token:issuer + "/token",client:.registered("test"),scopes:["read":"read"])
        }
        for (id,resource) in [("linearagent","https://mcp.linear.app/mcp/readonly"),
                              ("airtableagent","https://mcp.airtable.com/mcp"),
                              ("canva","https://api.canva.com/connect/v1/mcp"),
                              ("zoomagent","https://mcp.zoom.us/mcp/meeting/streamable"),
                              ("readwiseagent","https://mcp2.readwise.io/mcp")] {
            #expect(try registration(id,resource).resource == resource)
            #expect(throws:ComponentAdapterError.invalid) { try registration("alias",resource) }
            #expect(throws:ComponentAdapterError.invalid) { try registration(id,"https://other.example.org/mcp") }
        }
        #expect(throws:ComponentAdapterError.invalid) {
            try registration("zoomagent","https://zoom.us/mcp/meeting/streamable")
        }
        #expect(throws:ComponentAdapterError.invalid) { try registration("linear","https://api.linear.app/mcp") }
        #expect(throws:ComponentAdapterError.invalid) { try registration("gmailagent","https://gmailmcp.googleapis.com/mcp") }
    }

    @Test(arguments:browserRoutes)
    private func noTypedRegistrationOrRotation(_ service: BrowserRoute) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path:UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:root) }
        let f = try await AccountFixture(root)
        let name = service.name, origin = service.origin
        let manifest = #"""
        {"id":"testgate","name":"Gate","schemaVersion":1,"minAidesVersion":"0.8.0","version":"1.0.0",
         "connectors":[{"id":"\#(name)","name":"Service","entry":"connector/service.json"}]}
        """#
        let body = #"""
        {"connections":[{"id":"\#(name)","origin":"\#(origin)"}],
         "operations":[{"id":"status","name":"Status","effects":["read"],"availability":["view"],"connection":"\#(name)",
            "input":{"type":"object"},"output":{"type":"object"},
            "execution":{"adapter":"host","capability":"account","action":"status","version":1}}]}
        """#
        let archive = LocalImport(source:"test",files:["component.json":Data(manifest.utf8),
            "connector/service.json":Data(body.utf8)])
        let registry = ComponentRegistry(workspace:f.service.host.directory)
        if GoogleDriveContract.reserves(origin) {
            // Drive and Calendar require dedicated versioned connectors.
            #expect(throws:StorageError.self) { try PackageContract(files:archive.files).validate() }
            return
        }
        let installation = try await f.service.store.update { state in
            try registry.install(archive,state:&state)
            return try #require(state.installed?.values.first { $0.manifest.id == "testgate" }?.installation)
        }
        let state = await f.service.store.snapshot()
        let workspace = try #require(state.workspaceID)
        let permissions = name == "onedrive" ? ["drive.read"] : ["mail.list"]
        let scopes = CJ.array(permissions.map(CJ.string))
        var fields: [String:CJ] = ["installation":.id(installation),"entry":.string(name),"origin":.string(origin),
            "declaration":.string(name),"name":.string("Test"),"subject":.string("test-user"),"scopes":scopes,
            "secret":.string("synthetic"),"workspaceID":.id(workspace)]
        for method in ["token","appPassword","oauth"] {
            fields["method"] = .string(method)
            await #expect(throws:ComponentAdapterError.denied) { try await f.manage("connect",fields) }
        }
        fields["secret"] = nil
        // Simulate a host with no reviewed profiles, including no dynamic Fastmail client.
        await OAuthCoordinator.$current.withValue(OAuthCoordinator(providers:[])) {
            await #expect(throws:ComponentAdapterError.denied) { try await f.manage("oauthBegin",fields) }
        }
        let gateway = OperationGateway(registry:registry)
        fields["revision"] = .int(state.contextRevision ?? 0)
        fields["hostCapabilities"] = HostCapability.advertisement
        await #expect(throws:ComponentAdapterError.denied) {
            try await gateway.registerHostAccount(.object(fields),device:f.owner.id,service:f.service,
                                                  oauth:HostAccountSecret(access:"unverified"))
        }
        let now = await f.service.store.snapshot()
        #expect(now.components.connections.isEmpty)
        #expect(now.contextRevision == state.contextRevision)

        // A pre-existing manual row cannot be renewed. It remains disconnectable.
        let id = UUID()
        let row = CJ.object(["id":.id(id),"generation":.id(UUID()),"workspace":.id(workspace),
            "owner":.id(f.owner.id),"installation":.id(installation),"entry":.string(name),
            "declaration":.string(name),"origin":.string(origin),"name":.string("Test"),
            "subject":.string("test-user"),"method":.string("token"),"privateNetwork":.bool(false),"permissions":scopes])
        let old = try HostAccount.decode(row)
        #expect(throws:ComponentAdapterError.denied) { try old.validateAuthorization(in:state) }
        // A decoded row can predate the current policy. Changing its method
        // must not be enough to restore an unreviewed grant.
        var forged = try #require(row.objectValue)
        forged["method"] = .string("oauth")
        let unreviewed = try HostAccount.decode(.object(forged))
        OAuthCoordinator.$current.withValue(OAuthCoordinator(providers:[])) {
            #expect(throws:ComponentAdapterError.denied) { try unreviewed.validateAuthorization(in:state) }
        }
        forged["origin"] = .string("https://other.example")
        let wrongOrigin = try HostAccount.decode(.object(forged))
        #expect(throws:ComponentAdapterError.denied) { try wrongOrigin.validateAuthorization(in:state) }
        try f.vault.stage(HostAccountSecret(access:"old"),for:old)
        try await f.service.store.update { $0.components.connections[id] = row }
        await #expect(throws:ComponentAdapterError.denied) {
            try await f.manage("rotateAccount",["connection":.id(id),"scopes":scopes,"secret":.string("replacement")])
        }
        #expect(await f.service.store.snapshot().components.connections[id] == row)
        #expect(try f.vault.read(old).access == "old")
        _ = try await f.manage("disconnect",["connection":.id(id)])
        #expect(throws:ComponentAdapterError.self) { try f.vault.read(old) }
        #expect(await f.service.store.snapshot().components.connections.isEmpty)
    }

    @Test func legacyAndAliasedEndpointsCannotProvideRawCredentials() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path:UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:root) }
        let f = try await AccountFixture(root)
        for origin in Set(Self.browserRoutes.map(\.origin)).sorted() {
            await #expect(throws:ComponentAdapterError.denied) {
                try await f.connect(["endpoint":.string(origin + ":443/api")])
            }
            await #expect(throws:ComponentAdapterError.denied) {
                try await f.manage("connect",["installation":.id(f.installation),"entry":.string("source"),
                    "name":.string("Legacy"),"origin":.string(origin),"secret":.string("synthetic")])
            }
            let state = await f.service.store.snapshot()
            let op = CJ.object(["connection":.string("main"),"execution":.object(["adapter":.string("http")])])
            let row = CJ.object(["entry":.string("source"),"origin":.string(origin)])
            #expect(throws:ComponentAdapterError.denied) {
                try state.checkConnection(row,id:UUID(),operation:op,definition:.object([:]))
            }
        }
        #expect(await f.service.store.snapshot().components.connections.isEmpty)
        _ = try await f.connect(["endpoint":.string("https://gmail.googleapis.com.example/root")])
    }
}
#endif
