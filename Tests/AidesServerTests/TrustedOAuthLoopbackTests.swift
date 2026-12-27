#if DEBUG && !AIDES_RELEASE_BUILD && !AIDES_OAUTH_TESTING
import AidesCore
import Foundation
import Testing
@testable import AidesServer

/// No registration is injected into the host. Only the existing loopback TLS
/// peers receive synthetic codes. Never open a browser or log the request URL.
struct TrustedOAuthLoopbackTests {
    typealias Client = TrustedOAuth.TestClient

    private func account(_ provider: OAuthProvider, _ permissions: Set<String>, _ subject: String) throws -> HostAccount {
        try HostAccount.decode(.object(["id":.id(UUID()),"generation":.id(UUID()),
            "workspace":.id(UUID()),"owner":.id(UUID()),"installation":.id(UUID()),
            "entry":.string(provider.id),"declaration":.string(provider.id),"origin":.string(provider.origin),
            "name":.string("Synthetic"),"subject":.string(subject),"method":.string("oauth"),
            "privateNetwork":.bool(false),"permissions":.array(permissions.sorted().map(CJ.string))]))
    }

    private func verify(_ client: Client, _ provider: OAuthProvider, _ callback: OAuthCallback,
                        subject: String, root: URL, transport: ServiceTransport) async throws {
        let expected = client.external.sorted().joined(separator:" ")
        let user = try account(provider,client.local,subject)
        #expect(provider.offeredScopes == client.local)
        for extra in provider.scopes.subtracting(client.local) {
            let wider = try account(provider,client.local.union([extra]),subject)
            await #expect(throws:ComponentAdapterError.denied) {
                try await provider.begin(wider,callback:callback,transport:transport)
            }
        }
        let (url,record) = try await provider.begin(user,callback:callback,transport:transport)
        let pairs = try #require(URLComponents(url:url,resolvingAgainstBaseURL:false)?.queryItems)
        let query = Dictionary(pairs.map { ($0.name,$0.value ?? "") },uniquingKeysWith:{ _,_ in "" })
        let redirect = try #require(URLComponents(string:callback.redirect))
        let port = try #require(redirect.port)
        #expect(redirect.scheme == "http" && redirect.host == "127.0.0.1")
        #expect(redirect.path == "/oauth/" + client.service.rawValue)
        #expect(query.count == pairs.count && query["client_id"] == client.clientID)
        #expect(query["scope"] == expected && query["redirect_uri"] == callback.redirect)
        #expect(query["response_type"] == "code" && query["code_challenge_method"] == "S256")
        #expect(query["client_secret"] == nil && query["code_verifier"] == nil)
        let challenge = try #require(query["code_challenge"])
        let state = try #require(query["state"])
        try JSONEncoder().encode(["client":client.clientID,"service":provider.id,"redirect":callback.redirect,
                                  "challenge":challenge,"scopes":expected]).write(to:root.appending(path:"pilot.json"))
        let session = URLSession(configuration:.ephemeral)
        defer { session.invalidateAndCancel() }
        func status(_ path: String, _ value: String) async throws -> Int? {
            let issuer = provider.issuer == nil ? "" : "&iss=https%3A%2F%2Faccounts.google.com"
            let address = "http://127.0.0.1:\(port)" + path + "?code=approved&state=" + value + issuer
            let (_,reply) = try await session.data(from:URL(string:address)!)
            return (reply as? HTTPURLResponse)?.statusCode
        }
        #expect(try await status("/oauth/other",state) == 400)
        #expect(try await status(redirect.path,"wrong") == 400)
        #expect(try await status(redirect.path,state) == 200)
        #expect(try callback.consume() == .code("approved"))
        #expect(throws:ComponentAdapterError.denied) { try callback.consume() }
        let fresh = try await provider.exchange(.code("approved",callback),account:user,
                                                registration:record,transport:transport)
        #expect(provider.accepts(fresh,for:user))
        let original = try #require(fresh.oauth)
        let refresh = try #require(fresh.refresh)
        let renewed = try await provider.exchange(.refresh(refresh),account:user,registration:original,transport:transport)
        #expect(provider.accepts(renewed,for:user))
        if client.service == .gmail {
            let expiry = try #require(original.refreshExpiresAt)
            let remaining = expiry - Int(Date.now.timeIntervalSince1970)
            #expect((604740...604800).contains(remaining))
            #expect(renewed.oauth?.refreshExpiresAt == expiry)
            try Data("short-consent".utf8).write(to:root.appending(path:"scenario"))
            let shortened = try await provider.exchange(.refresh(refresh),account:user,
                                                         registration:original,transport:transport)
            let earlier = try #require(shortened.oauth?.refreshExpiresAt)
            #expect(earlier <= Int(Date.now.timeIntervalSince1970) + 120)
            var expired = original
            expired.refreshExpiresAt = Int(Date.now.timeIntervalSince1970) - 1
            await #expect(throws:ComponentAdapterError.denied) {
                try await provider.exchange(.refresh(refresh),account:user,registration:expired,transport:transport)
            }
            #expect(await provider.withdraw(renewed,for:user,transport:transport) == "accepted")
        } else {
            #expect(renewed.refresh != fresh.refresh)
            #expect(renewed.oauth?.refreshExpiresAt == nil)
        }
        print("Loopback verified \(redirect.path) port \(port)")
    }

    @Test func gmailTestConsent() async throws {
        let client = try #require(Client.reserved.first { $0.service == .gmail })
        let provider = try GmailOAuth.profile(client.clientID,ceiling:client.external)
        try await GmailTests().loopback { peer in
            let callback = try await OAuthCallback(provider:provider,expiry:.now + .seconds(30))
            defer { callback.close() }
            try await verify(client,provider,callback,subject:GmailTests.subject,root:peer.root,transport:peer.transport)
        }
    }

    @Test(arguments:[TrustedOAuth.Service.outlook,.onedrive])
    func independentEntraRedirects(_ service: TrustedOAuth.Service) async throws {
        let client = try #require(Client.reserved.first { $0.service == service })
        let id = try #require(UUID(uuidString:client.clientID))
        let provider = try service == .outlook ? OutlookOAuth.profile(id) : OneDriveOAuth.profile(id)
        try await OneDriveTests().loopback { peer in
            let org = try await OAuthCallback(provider:provider,expiry:.now + .seconds(30))
            defer { org.close() }
            let personal = try await OAuthCallback(provider:provider,expiry:.now + .seconds(30))
            defer { personal.close() }
            #expect(org.redirect != personal.redirect)
            try peer.scenario("normal")
            try await verify(client,provider,org,subject:OutlookTests.subject,root:peer.root,transport:peer.transport)
            try peer.scenario("personal")
            try await verify(client,provider,personal,subject:"9188040d-6c67-4c5b-b112-36a304b66dad:A",
                             root:peer.root,transport:peer.transport)
        }
    }
}
#endif
