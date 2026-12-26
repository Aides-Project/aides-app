#if DEBUG
import AidesCore
import Foundation
import NIOHTTP1
import Testing
@testable import AidesServer

struct OAuthGrantPolicyTests {
    private func adapter(_ sample: OAuthGrantTests.Example, policy: String) throws -> OAuthProvider {
        let fixture = URL(filePath:#filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appending(path:"Fixtures/OAuthService/payload.json")
        let document = try ComponentJSONDocument.decode(Data(contentsOf:fixture),path:"profile")
        var profile = try #require(document["profiles"]?.list.first?.objectValue)
        profile["read"] = nil
        profile["minimumCapability"] = .int(2)
        profile["refreshPolicy"] = .string(policy)
        profile["actions"] = .array([.object([
            "operation":.string("items"), "action":.string("read"), "method":.string("GET"),
            "path":.string("/v1/items"), "parameters":.object([:]), "pagination":.null, "result":.null,
            "fields":.array([.string("title")]), "maxBytes":.int(65536), "scopes":.array([.string("read")]),
            "callers":.array([.string("view")]), "uses":.array([.string("display")])
        ])])
        return try OAuthProvider.standardAdapter(OAuthServiceProfile(.object(profile)),epoch:1,
            workspace:sample.workspace,installation:sample.installation)
    }

    private func grant(_ root: URL, _ transport: ServiceTransport, provider: OAuthProvider,
                       account: HostAccount, mode: String) async throws -> HostAccountSecret {
        let callback = try OAuthCallback(provider:provider,port:52400,expiry:.now + .seconds(30))
        defer { callback.close() }
        let (_,registration) = try await provider.begin(account,callback:callback,transport:transport)
        let challenge = OAuthProvider.challenge(callback.verifier) + "\n" + callback.redirect
        try Data(challenge.utf8).write(to:root.appending(path:"challenge"))
        try Data(mode.utf8).write(to:root.appending(path:"scenario"))
        let target = "/oauth/demo?state=" + callback.state + "&code=code%2B%3D%26&iss=https://auth.example.com"
        guard case .code(let code) = try callback.consume(target) else { throw ComponentAdapterError.denied }
        #expect(throws:ComponentAdapterError.denied) { try callback.consume(target) }
        return try await provider.exchange(.code(code,callback),account:account,registration:registration,transport:transport)
    }

    @Test(arguments:["rotate","retainIfOmitted"])
    func signedPolicyRequiresInitialRefreshAndPinsTheConnection(_ policy: String) async throws {
        try await OAuthGrantTests().fixture { root, transport in
            let sample = OAuthGrantTests.Example()
            let provider = try adapter(sample,policy:policy)
            let login = try sample.account("oauth")
            var fields = try #require(CJ.encoding(login).objectValue)
            fields["subject"] = .string("trusted-user")
            let account = try HostAccount.decode(.object(fields))
            await #expect(throws:ComponentAdapterError.denied) {
                try await grant(root,transport,provider:provider,account:login,mode:"standard-no-refresh")
            }
            let initial = try await grant(root,transport,provider:provider,account:login,mode:"standard-normal")
            let registration = try #require(initial.oauth)
            let refresh = try #require(initial.refresh)
            #expect(provider.accepts(initial,for:account))
            let otherConnection = try sample.account("trusted-user")
            #expect(!provider.accepts(initial,for:otherConnection))
            let other = try adapter(sample,policy:policy == "rotate" ? "retainIfOmitted" : "rotate")
            #expect(!other.accepts(initial,for:account))
            #expect(!provider.sameAuthorization(as:other))
            func renew(_ mode: String) async throws -> HostAccountSecret {
                try Data(mode.utf8).write(to:root.appending(path:"scenario"))
                return try await provider.exchange(.refresh(refresh),account:account,
                    registration:registration,transport:transport)
            }
            if policy == "rotate" {
                await #expect(throws:ComponentAdapterError.denied) { try await renew("standard-no-refresh") }
            } else {
                let next = try await renew("standard-no-refresh")
                #expect(next.refresh == refresh && next.access != initial.access && next.version != initial.version)
                #expect(provider.accepts(next,for:account))
            }
            let rotated = try await renew("standard-normal")
            #expect(rotated.refresh != nil && rotated.refresh != refresh)
            for mode in ["standard-extra", "standard-omitted", "standard-foreign"] {
                await #expect(throws:ComponentAdapterError.denied) { try await renew(mode) }
            }
            await #expect(throws:ComponentAdapterError.invalid) { try await renew("standard-blank-refresh") }
        }
    }

    @Test func v2RequiresUnambiguousWithdrawalEvidence() throws {
        let provider = try adapter(OAuthGrantTests.Example(),policy:"retainIfOmitted")
        func accepts(_ body: String, type: String = "application/json") -> Bool {
            provider.acceptsWithdrawal(ServiceResponse(status:200,headers:["content-type":type],
                                                       body:Data(body.utf8)),usedAccess:false)
        }
        #expect(accepts(""))
        #expect(accepts("{}"))
        #expect(!accepts("<html>login</html>",type:"text/html"))
        #expect(!accepts(#"{"success":true,"error":"denied"}"#))
    }

    @Test func callbackComparesIssuerAndStateByBytes() throws {
        func parse(_ query: String) -> OAuthCallback.Response? {
            let head = HTTPRequestHead(version:.http1_1,method:.GET,uri:"/oauth/demo?" + query,
                                       headers:HTTPHeaders([("Host","127.0.0.1:52000")]))
            return OAuthCallback.response(head,authority:"127.0.0.1:52000",path:"/oauth/demo",
                                          state:"K",issuer:"https://auth.example.com/K")
        }
        #expect(parse("state=K&code=ok&iss=https://auth.example.com/K") == .code("ok"))
        // Swift String equality treats K and U+212A as canonical equivalents.
        #expect(parse("state=%E2%84%AA&code=ok&iss=https://auth.example.com/K") == nil)
        #expect(parse("state=K&code=ok&iss=https://auth.example.com/%E2%84%AA") == nil)
    }

    @Test func callbackCannotMoveBetweenRegistrations() async throws {
        let sample = OAuthGrantTests.Example()
        let provider = try adapter(sample,policy:"rotate")
        let other = try adapter(sample,policy:"retainIfOmitted")
        let callback = try OAuthCallback(provider:provider,port:52000,expiry:.now + .seconds(30))
        let account = try sample.account("oauth")
        await #expect(throws:ComponentAdapterError.denied) {
            try await other.begin(account,callback:callback,transport:ServiceTransport())
        }
        callback.close()
        await #expect(throws:ComponentAdapterError.denied) {
            try await provider.begin(account,callback:callback,transport:ServiceTransport())
        }
    }
}
#endif
