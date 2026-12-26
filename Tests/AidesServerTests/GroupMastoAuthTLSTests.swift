#if DEBUG
import AidesCore
import Foundation
import Testing
@testable import AidesServer

extension GroupMastoAuthTests {
    private static let peer = #"""
    import sys
    from pathlib import Path
    sys.path.insert(0, sys.argv[1])
    import standard_oauth as fixture
    base = "https://api.example.com"
    callback = "http://127.0.0.1:49382/oauth/mastodon"
    scopes = ["profile", "read:statuses"]

    class Site(fixture.Handler):
        def start(self, method):
            fixture.trace(method + " " + self.path)
            assert self.headers["Host"] == "api.example.com"
            assert self.headers["Accept"] == "application/json"
            assert "Cookie" not in self.headers
            if self.path != "/api/v1/accounts/verify_credentials":
                assert "Authorization" not in self.headers
            return Path("mode").read_text()

        def do_GET(self):
            mode = self.start("GET")
            if self.path == "/api/v2/instance":
                if mode == "rateLimited":
                    return self.reply(429, {})
                return self.reply(200, dict(domain="api.example.com",version="4.2.9" if mode=="old" else "4.3.0"))
            if self.path == "/.well-known/oauth-authorization-server":
                if mode == "redirect":
                    self.send_response(302)
                    self.send_header("Location","https://auth.example.com/")
                    self.end_headers()
                    return
                return self.reply(200, dict(issuer=base+"/",authorization_endpoint=base+"/oauth/authorize",
                    revocation_endpoint=base+"/oauth/revoke", app_registration_endpoint=base+"/api/v1/apps",
                    token_endpoint=("https://auth.example.com" if mode=="mix" else base)+"/oauth/token",
                    scopes_supported=["profile"] if mode=="limited" else scopes,
                    grant_types_supported=["authorization_code"],response_types_supported=["code"],
                    token_endpoint_auth_methods_supported=["client_secret_post"],
                    code_challenge_methods_supported=["plain"] if mode=="downgrade" else ["S256"]))
            assert self.path == "/api/v1/accounts/verify_credentials"
            assert self.headers["Authorization"] == "Bearer "+"A"*43
            return self.reply(200, dict(id="93",username="writer",acct="writer",
                url=("https://auth.example.com" if mode=="other" else base)+"/@writer"))

        def do_POST(self):
            mode = self.start("POST")
            assert self.headers["Content-Type"] == "application/x-www-form-urlencoded"
            fields = fixture.parameters(self.rfile.read(int(self.headers["Content-Length"])).decode())
            if self.path == "/api/v1/apps":
                assert fields == dict(client_name="Aides",scopes=" ".join(scopes),redirect_uris=callback)
                return self.reply(200,dict(name="Aides",client_id="I"*43,client_secret="S"*43,
                    scopes=scopes,client_secret_expires_at=0,
                    redirect_uris=[callback,"https://auth.example.com/"] if mode=="extra" else [callback]))
            assert fields.pop("client_id") == "I"*43 and fields.pop("client_secret") == "S"*43
            if self.path == "/oauth/token":
                verifier = fields.pop("code_verifier")
                challenge = fixture.base64.urlsafe_b64encode(fixture.hashlib.sha256(verifier.encode()).digest()).rstrip(b'=')
                assert challenge.decode() == Path("challenge").read_text()
                assert fields == dict(redirect_uri=callback,code="C"*43,grant_type="authorization_code")
                if mode == "cancel":
                    Path("canceled").touch()
                return self.reply(200,dict(token_type="Bearer",access_token="A"*43,
                    scope="profile read:statuses write:statuses" if mode=="scope" else "read:statuses profile"))
            assert self.path == "/oauth/revoke" and fields == dict(token="A"*43)
            return self.reply(200,{} if mode!="badRevoke" else {"error":"not_revoked"})

    fixture.Handler = Site
    fixture.serve()
    """#

    @Test func registerVerifyAndRevokeOnIsolatedTLS() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path:UUID().uuidString)
        try FileManager.default.createDirectory(at:root,withIntermediateDirectories:false)
        defer { try? FileManager.default.removeItem(at:root) }
        let fixtures = URL(filePath:#filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appending(path:"Fixtures/Transport")
        let server = Process(), output = Pipe()
        server.executableURL = URL(filePath:"/usr/bin/python3")
        server.arguments = ["-I","-B","-c",Self.peer,fixtures.path]
        server.currentDirectoryURL = root
        server.standardOutput = output
        try server.run()
        defer { stopLoopbackServer(server) }
        let line = String(decoding:output.fileHandleForReading.availableData,as:UTF8.self)
        let port = try #require(Int(line.trimmingCharacters(in:.whitespacesAndNewlines)))
        let ca = try Data(contentsOf:root.appending(path:"ca.der"))
        let transport = ServiceTransport(loopbackTestAnchor:ca,port:port)
        let account = try Self.account()
        let provider = try Login.profile(account)

        func calls() throws -> [String] {
            try String(contentsOf:root.appending(path:"calls"),encoding:.utf8).split(separator:"\n").map(String.init)
        }
        func mode(_ name: String) throws {
            try name.write(to:root.appending(path:"mode"),atomically:true,encoding:.utf8)
        }
        func listener() throws -> OAuthCallback {
            try OAuthCallback(provider:provider,port:49382,expiry:.now + .seconds(60))
        }
        func start(_ callback: OAuthCallback) async throws -> (URL,OAuthRegistration) {
            try await Login.begin(provider,account:account,callback:callback,transport:transport,check:{})
        }
        for (scenario,reason): (String,Login.Failure) in [
            ("rateLimited",.rateLimited),("old",.version),("mix",.metadata),
            ("downgrade",.metadata),("limited",.scopes),("extra",.registration)
        ] {
            try mode(scenario)
            let callback = try listener()
            defer { callback.close() }
            await #expect(throws:reason) { try await start(callback) }
        }
        try mode("redirect")
        let redirect = try listener()
        defer { redirect.close() }
        await #expect(throws:ServiceTransportError.redirect) { try await start(redirect) }
        #expect(try calls().filter { $0.hasPrefix("POST") } == ["POST /api/v1/apps"])

        let code = String(repeating:"C",count:43)
        for scenario in ["normal","scope","other","cancel"] {
            try mode(scenario)
            let callback = try listener()
            defer { callback.close() }
            let (url,registration) = try await start(callback)
            let items = try #require(URLComponents(url:url,resolvingAgainstBaseURL:false)?.queryItems)
            let challenge = OAuthProvider.challenge(callback.verifier)
            #expect(items.count == 7)
            #expect(items.contains(.init(name:"code_challenge",value:challenge)))
            #expect(items.contains(.init(name:"code_challenge_method",value:"S256")))
            #expect(items.contains(.init(name:"scope",value:"profile read:statuses")))
            #expect(!url.absoluteString.contains(String(repeating:"S",count:43)))
            #expect(!url.absoluteString.contains(callback.verifier))
            try challenge.write(to:root.appending(path:"challenge"),atomically:true,encoding:.utf8)
            let target = "/oauth/mastodon?state=" + callback.state + "&code=" + code
            let other = try listener()
            defer { other.close() }
            #expect(throws:ComponentAdapterError.denied) { try other.consume(target) }
            #expect(try callback.consume(target) == .code(code))
            #expect(throws:ComponentAdapterError.denied) { try callback.consume(target) }
            let before = try calls().count
            func swap(_ grant: OAuthProvider.Grant) async throws -> HostAccountSecret {
                try await Login.exchange(provider,grant:grant,account:account,registration:registration,transport:transport) {
                    if FileManager.default.fileExists(atPath:root.appending(path:"canceled").path) {
                        throw ComponentAdapterError.denied
                    }
                }
            }
            await #expect(throws:ComponentAdapterError.denied) { try await swap(.code(code,other)) }
            await #expect(throws:ComponentAdapterError.denied) { try await swap(.refresh("unsupported")) }
            #expect(try calls().count == before)
            if scenario != "normal" {
                await #expect(throws:ComponentAdapterError.denied) { try await swap(.code(code,callback)) }
                let expected = scenario == "other" ? ["GET /api/v1/accounts/verify_credentials"] : []
                #expect(try Array(calls().dropFirst(before)) == ["POST /oauth/token"] + expected + ["POST /oauth/revoke"])
                continue
            }

            let secret = try await swap(.code(code,callback))
            #expect(secret.oauth?.verifiedSubject == "api.example.com:93")
            #expect(secret.expiresAt == nil && secret.refresh == nil)
            let verified = try Self.account(subject:"api.example.com:93",base:account)
            let host = try Host(environment:["AIDES_DATA_DIR":root.appending(path:"workspace").path])
            let vault = HostAccountVault(host:host)
            try vault.stage(secret,for:verified)
            let restored = try vault.read(verified)
            #expect(Login.accepts(provider,secret:restored,account:verified))
            #expect(!Login.accepts(provider,secret:restored,account:account))
            for invalid in [try Self.account(subject:"api.example.com:94",base:account),
                            try Self.account(subject:"api.example.com:93"),
                            try Self.account(subject:"api.example.com:93",scopes:["profile"],base:account),
                            try Self.account("https://auth.example.com",subject:"auth.example.com:93",base:account)] {
                let otherProvider = try Login.profile(invalid)
                #expect(!Login.accepts(otherProvider,secret:restored,account:invalid))
                #expect(await Login.withdraw(otherProvider,secret:restored,account:invalid,transport:transport) == "unconfirmed")
            }
            #expect(try calls().count == before + 2)
            try mode("badRevoke")
            #expect(await Login.withdraw(provider,secret:restored,account:verified,transport:transport) == "unconfirmed")
            try mode("normal")
            #expect(await Login.withdraw(provider,secret:restored,account:verified,transport:transport) == "accepted")
            try vault.remove(verified.generation)
            #expect(throws:ComponentAdapterError.unavailable) { try vault.read(verified) }
        }
        let trace = try calls()
        #expect(trace.filter { $0 == "POST /oauth/token" }.count == 4)
        #expect(trace.filter { $0 == "POST /oauth/revoke" }.count == 5)
        #expect(!trace.contains("rejected"))
    }
}
#endif
