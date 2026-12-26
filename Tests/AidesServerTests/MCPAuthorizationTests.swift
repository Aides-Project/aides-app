#if DEBUG
import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct MCPAuthorizationTests {
    private let resource = "https://api.example.com/mcp"
    private let issuer = "https://auth.example.com/tenant"
    private let metadata = "https://origin.test/mcp.json"

    private func configuration(_ client: MCPAuthorization.Client, target: String? = nil) throws -> MCPAuthorization {
        try MCPAuthorization(id:"libraryagent",resource:target ?? resource,issuer:issuer,
            authorize:issuer + "/authorize",token:issuer + "/token",client:client,scopes:["search":"highlights:read"])
    }

    private func withTLS(_ run: (URL, ServiceTransport) async throws -> Void) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path:UUID().uuidString)
        try FileManager.default.createDirectory(at:root,withIntermediateDirectories:false)
        defer { try? FileManager.default.removeItem(at:root) }
        let server = Process(), pipe = Pipe()
        let script = URL(filePath:#filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appending(path:"Fixtures/Transport/loopback.py")
        server.executableURL = URL(filePath:"/usr/bin/python3")
        server.arguments = ["-I",script.path,"oauth-mcp"]
        server.currentDirectoryURL = root
        server.standardOutput = pipe
        server.standardError = FileHandle.nullDevice
        try server.run()
        defer { stopLoopbackServer(server) }
        let line = String(decoding:pipe.fileHandleForReading.availableData,as:UTF8.self)
        let port = try #require(Int(line.trimmingCharacters(in:.whitespacesAndNewlines)))
        try await run(root,ServiceTransport(loopbackTestAnchor:Data(contentsOf:root.appending(path:"ca.der")),port:port))
    }

    @Test func resourceAndClientDiscoveryOnlyUseReviewedLocations() throws {
        let review = try configuration(.registered("fixed"))
        #expect(try review.metadataURLs(protectedResource:true) == [
            "https://api.example.com/.well-known/oauth-protected-resource/mcp",
            "https://api.example.com/.well-known/oauth-protected-resource"
        ])
        #expect(try review.metadataURLs(protectedResource:false) == [
            "https://auth.example.com/.well-known/oauth-authorization-server/tenant",
            "https://auth.example.com/.well-known/openid-configuration/tenant",
            "https://auth.example.com/tenant/.well-known/openid-configuration"
        ])
        for address in ["http://api.example.com/mcp",resource + "#x",resource + "?x",
                        resource + "/../mcp",resource + "/%2e", "https://gmailmcp.googleapis.com/mcp/v1",
                        "https://account@api.example.com/mcp","https://127.0.0.1/mcp"] {
            #expect(throws:(any Error).self) { try configuration(.registered("fixed"),target:address) }
        }
        #expect(throws:(any Error).self) { try configuration(.metadata("https://origin.test")) }
        #expect(throws:(any Error).self) { try configuration(.dynamic("http://auth.example.com/register")) }
        #expect(throws:(any Error).self) { try review.endpoint(resource + "/another") }
        try review.validateChallenge("Bearer resource_metadata=\"https://api.example.com/.well-known/oauth-protected-resource/mcp\", scope=\"highlights:read\"",allowed:["highlights:read"])
        for field in ["scope=\"highlights:write\"","scope=\"highlights:read\", scope=\"highlights:read\"",
                      "resource_metadata=\"https://download.test\"","resource_metadata=\"https://api.example.com/other\""] {
            #expect(throws:ComponentAdapterError.denied) {
                try review.validateChallenge("Bearer " + field,allowed:["highlights:read"])
            }
        }
    }

    @Test func tokenEndpointMustProveTheWholeGrant() throws {
        let review = try configuration(.registered("fixed"))
        let fields: [String:CJ] = [
            "iss":.string(issuer),"aud":.array([.string(resource)]),"scope":.string("highlights:read"),
            "access_token":.string("isolated"),"refresh_token":.string("rotation")
        ]
        func validate(_ changes: [String:CJ]) throws {
            try review.validateGrant(.object(fields.merging(changes) { _,new in new }),requested:["highlights:read"])
        }
        try validate([:])
        let missingAudience = fields.filter { $0.key != "aud" }
        #expect(throws:ComponentAdapterError.denied) {
            try review.validateGrant(.object(missingAudience),requested:["highlights:read"])
        }
        for change: [String:CJ] in [
            ["iss":.string(issuer + "/wrong")],
            ["aud":.array([.string(resource),.string("https://origin.test")])],
            ["resource":.string(resource + "/elsewhere")],
            ["scope":.string("highlights:read highlights:read")],
            ["scope":.string("highlights:read highlights:write")],
            ["scope":.null],["access_token":.string("rotation")],["access_token":.string("bad value")]
        ] {
            #expect(throws:ComponentAdapterError.denied) { try validate(change) }
        }
    }

    @Test func instanceBindsTenantPortPrivateNetworkAndDeviceControl() throws {
        func bound(_ base: String, _ target: String, _ local: Bool) throws -> MCPAuthorization {
            try MCPAuthorization(id:"homeassistant",resource:target,issuer:base,
                authorize:base + "/auth/authorize",token:base + "/auth/token",
                client:.metadata(metadata),scopes:["assist.read":"read"],instance:.init(base:base,privateNetwork:local))
        }
        let base = "https://192.168.2.44:8123/home"
        let target = base + "/api/mcp/assist"
        let review = try bound(base,target,true)
        #expect(try review.endpoint(target).privateNetwork)
        #expect(try review.profile().origin == "https://homeassistant.invalid")
        #expect(throws:(any Error).self) { try bound(base,target,false) }
        for address in [base + "/api/mcp", target + "/other",target.replacingOccurrences(of:":8123",with:":8124"),
                        target.replacingOccurrences(of:"/home",with:"/office")] {
            #expect(throws:(any Error).self) { try bound(base,address,true) }
        }
    }

    @Test func discoveryStopsBeforeCredentialsOrCrossOriginRegistration() async throws {
        try await withTLS { root,transport in
            for mode in ["resource","as","issuer","token","redirect","plain","register","secret","broader","callback","unsupported"] {
                try Data(mode.utf8).write(to:root.appending(path:"scenario"))
                let review = try configuration(["callback","unsupported"].contains(mode) ?
                    .metadata(metadata) : .dynamic(issuer + "/register"))
                await #expect(throws:(any Error).self) {
                    try await review.register("http://127.0.0.1:48123/oauth/libraryagent",transport,["highlights:read"],check:{})
                }
            }
            let calls = try String(contentsOf:root.appending(path:"calls"),encoding:.utf8)
            #expect(!calls.contains("download.test"))
            #expect(!calls.contains("/untrusted"))
            #expect(!calls.contains("/token"))
            #expect(calls.components(separatedBy:"POST ").count == 3)
        }
    }

    @Test func publicClientsPinPKCECallbackIssuerResourceAndRefreshSubject() async throws {
        try await withTLS { root,transport in
            let workspace = UUID(), owner = UUID(), installation = UUID(), generation = UUID(), id = UUID()
            func account(_ subject: String, lease: UUID? = nil) throws -> HostAccount {
                try HostAccount.decode(.object([
                    "id":.id(id),"generation":.id(lease ?? generation),"workspace":.id(workspace),
                    "owner":.id(owner),"installation":.id(installation),"entry":.string("libraryagent"),
                    "declaration":.string("libraryagent"),"origin":.string("https://api.example.com"),
                    "name":.string("Library"),"subject":.string(subject),"method":.string("oauth"),
                    "privateNetwork":.bool(false),"permissions":.array([.string("search")])
                ]))
            }
            let clients: [MCPAuthorization.Client] = [.registered("fixed"),.metadata(metadata),.dynamic(issuer + "/register")]
            for client in clients {
                try Data("fallback".utf8).write(to:root.appending(path:"scenario"))
                let provider = try configuration(client).profile()
                let callback = try OAuthCallback(provider:provider,port:48123,expiry:.now + .seconds(60))
                defer { callback.close() }
                let (url,registration) = try await provider.begin(account("oauth"),callback:callback,transport:transport)
                let query = try #require(URLComponents(url:url,resolvingAgainstBaseURL:false)?.queryItems)
                func value(_ key: String) -> String? { query.first(where:{ $0.name == key })?.value }
                #expect(value("resource") == resource)
                #expect(value("code_challenge_method") == "S256")
                #expect(value("code_verifier") == nil)
                #expect(value("redirect_uri") == callback.redirect)
                #expect(value("scope") == "highlights:read")
                #expect(value("client_id") == registration.client)
                let challenge = try #require(value("code_challenge"))
                try Data(challenge.utf8).write(to:root.appending(path:"pkce"))
                let target = "/oauth/libraryagent?code=sample%2B%3D&state=" + callback.state + "&iss=" + issuer
                #expect(throws:ComponentAdapterError.denied) { try callback.consume(target + "2") }
                #expect(throws:ComponentAdapterError.denied) { try callback.consume(target + "&state=duplicate") }
                #expect(try callback.consume(target) == .code("sample+="))
                #expect(throws:ComponentAdapterError.denied) { try callback.consume(target) }
                let grant = try await provider.exchange(.code("sample+=",callback),account:account("oauth"),
                                                        registration:registration,transport:transport)
                let verified = try #require(grant.oauth)
                let subject = try account("reader-42")
                #expect(provider.accepts(grant,for:subject))
                #expect(try !provider.accepts(grant,for:account("reader-42",lease:UUID())))
                #expect(try !configuration(client,target:resource + "/other").profile().accepts(grant,for:subject))
                let next = try await provider.exchange(.refresh("first"),account:subject,registration:verified,transport:transport)
                #expect(next.refresh == "next")
                for mode in ["aud","identity","scope"] {
                    try Data(mode.utf8).write(to:root.appending(path:"scenario"))
                    await #expect(throws:ComponentAdapterError.denied) {
                        try await provider.exchange(.refresh("first"),account:subject,registration:verified,transport:transport)
                    }
                }
            }
        }
    }
}
#endif
