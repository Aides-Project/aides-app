#if DEBUG
import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct EcosystemGoogleOAuthTests {
    typealias Product = EcosystemGoogleOAuth.Product
    typealias Row = EcosystemGoogleOAuth.Registration

    private func review(_ product: Product = .tasks, agent: Bool = false, project: Int = 88001,
                        environment: TrustedOAuth.Environment = .testing,
                        scopes: Set<String>? = nil, missing: TrustedOAuth.Check? = nil) -> Row {
        var checks: Set<TrustedOAuth.Check> = [
            .publicClient,.loopbackPKCE,.identity,.refresh,.revocation,.distribution,
            .limitedUse,.regionalAccess,.apiPermissions,.scopeMapping,.verifiedDeletion
        ]
        if product.workspace { checks.formUnion([.adminAccess,.standardTier]) }
        if product.file { checks.formUnion([.driveAPI,.picker]) }
        if agent {
            checks.insert(.agentClient)
            if product.workspace { checks.insert(.mcpAPI) }
        }
        else { checks.insert(.humanOnly) }
        if let missing { checks.remove(missing) }
        return Row(product:product,agent:agent,environment:environment,repositoryID:901,
                   clientID:"\(project)-fixture.apps.googleusercontent.com",reference:25,checks:checks,
                   scopes:scopes ?? Set(product.permissions.values).union(["openid"]))
    }

    private func account(_ provider: OAuthProvider, _ scopes: Set<String>) throws -> HostAccount {
        try HostAccount.decode(.object(["id":.id(UUID()),"generation":.id(UUID()),
            "workspace":.id(UUID()),"owner":.id(UUID()),"installation":.id(UUID()),
            "entry":.string(provider.id),"declaration":.string(provider.id),"origin":.string(provider.origin),
            "name":.string("Test"),"subject":.string("oauth"),"method":.string("oauth"),
            "privateNetwork":.bool(false),"permissions":.array(scopes.sorted().map(CJ.string))]))
    }

    @Test func reviewIsolation() throws {
        func profiles(_ rows: [Row]) -> [OAuthProvider] {
            EcosystemGoogleOAuth.profiles(rows,environment:.testing)
        }
        for rejected in [
            review(.googlehealth,agent:true), review(.blogger,agent:true),
            review(.ga4,agent:true,missing:.agentClient),
            review(.books,agent:true), review(.youtube,agent:true), review(.docs,missing:.picker),
            review(.tasks,agent:true,missing:.agentClient), review(.calendar,missing:.humanOnly),
            review(.slides,agent:true,missing:.mcpAPI), review(.tasks,missing:.loopbackPKCE),
            review(.books,missing:.verifiedDeletion), review(.tasks,project:0),
            review(.tasks,scopes:["openid","https://www.googleapis.com/auth/drive.file"]),
            review(.tasks,scopes:["https://www.googleapis.com/auth/tasks.readonly"]),
            review(.youtube,scopes:["openid","https://www.googleapis.com/auth/youtube.force-ssl"])
        ] {
            #expect(profiles([rejected]).isEmpty)
        }
        #expect(profiles([review(),review(.tasks,agent:true)]).isEmpty)
        #expect(profiles([review(),review(.tasks,project:88002)]).isEmpty)
        #expect(profiles([review(),review(.docs,environment:.production)]).isEmpty)
        let readOnly = review(.tasks,scopes:["openid","https://www.googleapis.com/auth/tasks.readonly"])
        #expect(profiles([readOnly]).first?.scopes == ["read"])
    }

    @Test func independentLoginsOnSharedAuthorities() async throws {
        var rows = [Row]()
        for product in Product.allCases {
            rows.append(review(product,project:87000 + rows.count))
            if product.supportsAgent { rows.append(review(product,agent:true,project:87000 + rows.count)) }
        }
        let providers = EcosystemGoogleOAuth.profiles(rows,environment:.testing)
        #expect(Set(providers.map(\.id)).count == 18)
        #expect(Set(providers.map(\.origin)).count == 14)
        #expect(Set(providers.map(\.callbackPath)).count == 18)
        let transport = ServiceTransport(loopbackTestAnchor:Data(),port:0)
        for provider in providers {
            #expect(provider.identityNamespace?.domain == (provider.id == "googlehealth" ? "google-health" : "google"))
            #expect(ComponentOAuthService.matches(entry:provider.id,declaration:provider.id,origin:provider.origin))
            let callback = try OAuthCallback(provider:provider,port:55555,expiry:.now + .seconds(30))
            defer { callback.close() }
            let grant = try account(provider,provider.scopes)
            let (url,_) = try await provider.begin(grant,callback:callback,transport:transport)
            let query = try #require(URLComponents(url:url,resolvingAgainstBaseURL:false)?.queryItems)
            func value(_ key: String) -> String? { query.first { $0.name == key }?.value }
            #expect(url.host == "accounts.google.com" && url.path == "/o/oauth2/v2/auth")
            #expect(value("code_challenge_method") == "S256")
            #expect(value("redirect_uri") == "http://127.0.0.1:55555/oauth/" + provider.id)
            #expect(value("include_granted_scopes") == "false" && value("access_type") == "offline")
            let row = try #require(rows.first { $0.id == provider.id })
            #expect(Set(value("scope")?.components(separatedBy:" ") ?? []) == row.scopes)
            #expect(value("client_id") == row.clientID)
            for invalid: Set<String> in [["write"],["mail.list"],["drive.read"],[]] {
                let request = try account(provider,invalid)
                await #expect(throws:ComponentAdapterError.denied) {
                    try await provider.begin(request,callback:callback,transport:transport)
                }
            }
        }
    }

    @Test func pkceIdentityAndReauthorization() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path:UUID().uuidString)
        try FileManager.default.createDirectory(at:root,withIntermediateDirectories:false)
        defer { try? FileManager.default.removeItem(at:root) }
        let script = URL(filePath:#filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appending(path:"Fixtures/Transport/ecosystem_google.py")
        let server = Process(), pipe = Pipe()
        server.executableURL = URL(filePath:"/usr/bin/python3")
        server.arguments = ["-I",script.path]
        server.currentDirectoryURL = root
        server.standardOutput = pipe
        try server.run()
        defer { stopLoopbackServer(server) }
        let line = String(decoding:pipe.fileHandleForReading.availableData,as:UTF8.self)
        let port = try #require(Int(line.trimmingCharacters(in:.whitespacesAndNewlines)))
        let anchor = try Data(contentsOf:root.appending(path:"ca.der"))
        let transport = ServiceTransport(loopbackTestAnchor:anchor,port:port)
        let provider = try #require(EcosystemGoogleOAuth.profiles([review()],environment:.testing).first)
        let login = try account(provider,["read"])
        let health = try #require(EcosystemGoogleOAuth.profiles([review(.googlehealth)],environment:.testing).first)
        let healthLogin = try account(health,["sleep"])
        func use(_ mode: String) throws {
            try Data(mode.utf8).write(to:root.appending(path:"scenario"))
        }
        func signIn(_ mode: String) async throws -> HostAccountSecret {
            try use(mode)
            let selected = mode.hasPrefix("health") ? health : provider
            let principal = mode.hasPrefix("health") ? healthLogin : login
            let callback = try OAuthCallback(provider:selected,port:55555,expiry:.now + .seconds(30))
            defer { callback.close() }
            let (_,registration) = try await selected.begin(principal,callback:callback,transport:transport)
            let target = selected.callbackPath + "?state=" + callback.state + "&code=" + OAuthProvider.challenge(callback.verifier)
            #expect(throws:ComponentAdapterError.denied) { try callback.consume(target + "&iss=https://other.invalid") }
            let reply = target + "&iss=https://accounts.google.com"
            guard case .code(let code) = try callback.consume(reply) else { throw ComponentAdapterError.denied }
            #expect(throws:ComponentAdapterError.denied) { try callback.consume(reply) }
            return try await selected.exchange(.code(code,callback),account:principal,registration:registration,transport:transport)
        }
        let first = try await signIn("normal")
        let registration = try #require(first.oauth)
        #expect(registration.verifiedSubject == "1099887766")
        var fields = try #require(CJ.encoding(login).objectValue)
        fields["subject"] = .string("1099887766")
        let bound = try HostAccount.decode(.object(fields))
        #expect(provider.accepts(first,for:bound))
        fields["generation"] = .id(UUID())
        let other = try HostAccount.decode(.object(fields))
        #expect(!provider.accepts(first,for:other))
        let refresh = try #require(first.refresh)
        func renew(_ mode: String) async throws -> HostAccountSecret {
            try use(mode)
            return try await provider.exchange(.refresh(refresh),account:bound,registration:registration,transport:transport)
        }
        let renewed = try await renew("renewed")
        #expect(renewed.refresh == refresh && provider.accepts(renewed,for:bound))
        let rotated = try await renew("rotated")
        #expect(rotated.refresh == "new-refresh")
        await #expect(throws:ComponentAdapterError.denied) { try await renew("switch") }
        let rejected = ["other-user","audience","presenter","issuer","expired","future","access","email",
                        "algorithm","signature","duplicate-key","missing-id","missing-refresh","extra","partial","duplicates"]
        for mode in rejected {
            await #expect(throws:ComponentAdapterError.denied) { try await signIn(mode) }
        }
        let log = try String(contentsOf:root.appending(path:"revocations"),encoding:.utf8)
        #expect(log.split(separator:"\n").map(String.init) == ["switch"] + rejected)
        #expect(await provider.withdraw(rotated,for:bound,transport:transport) == "accepted")

        await #expect(throws:EcosystemGoogleIdentity.HealthNotLinked.self) { try await signIn("health-unlinked") }
        let linked = try await signIn("health-linked")
        let pin = try #require(linked.oauth)
        #expect(pin.verifiedSubject == "1099887766:119900")
        var active = try #require(CJ.encoding(healthLogin).objectValue)
        active["subject"] = .string("1099887766:119900")
        let principal = try HostAccount.decode(.object(active))
        #expect(health.accepts(linked,for:principal))
        #expect(!provider.accepts(linked,for:principal))
        try use("health-renew")
        let next = try await health.exchange(.refresh(refresh),account:principal,registration:pin,transport:transport)
        #expect(health.accepts(next,for:principal))
        try use("health-switch")
        await #expect(throws:ComponentAdapterError.denied) {
            try await health.exchange(.refresh(refresh),account:principal,registration:pin,transport:transport)
        }
    }
}
#endif
