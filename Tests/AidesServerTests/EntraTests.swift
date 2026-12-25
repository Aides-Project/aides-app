#if DEBUG
import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct EntraTests {
    private static let mailID = UUID(uuidString:"33333333-3333-4333-8333-333333333333")!

    @Test func refusalIsAdvisoryRedactedAndOnlyForMicrosoft() async throws {
        try await OneDriveTests().loopback { peer in
            let drive = try OneDriveOAuth.profile(OneDriveTests.client)
            let mail = try OutlookOAuth.profile(Self.mailID)
            let host = OAuthCoordinator(providers:[drive,mail],transport:peer.transport)
            try await OAuthCoordinator.$current.withValue(host) {
                let x = try await OAuthIdentityChoiceTests.Fixture(peer)
                for entry in ["outlook","onedrive"] {
                    for (code,hint) in [(90094,"adminConsentRequired"),(53003,"organizationPolicy"),
                                        (65004,""),(65001,""),(900941,"")] {
                        var input = try await x.begin(entry)
                        let target = try #require(input["response"]?.stringValue)
                        input["response"] = .string(target.replacingOccurrences(of:"code=approved",
                            with:"error=access_denied&error_description=AADSTS\(code)%3A+private"))
                        var fields: [String:CJ] = ["denied":.bool(true)]
                        if !hint.isEmpty { fields["entraRefusal"] = .string(hint) }
                        #expect(try await x.request("oauthPoll",input) == .object(fields))
                        await #expect(throws:(any Error).self) { try await x.request("oauthPoll",input) }
                    }
                }
                #expect(await x.f.service.store.snapshot().components.connections.isEmpty)
            }
        }
        let fields = ["error":"access_denied","error_description":"AADSTS90094: private"]
        #expect(EntraRefusal.callback(path:"/oauth/fastmail",fields:fields) == nil)
        #expect(EntraRefusal.callback(path:"/oauth/outlook",fields:fields.merging(["code":"bad"]){ $1 }) == nil)
    }

    @Test func codeExchangeRefusalDoesNotPublishAccount() async throws {
        try await OutlookTests().loopback { peer in
            try peer.scenario("policy")
            let provider = try OutlookOAuth.profile(OutlookTests.client)
            let host = OAuthCoordinator(providers:[provider],transport:peer.transport)
            try await OAuthCoordinator.$current.withValue(host) {
                let x = try await OAuthIdentityChoiceTests.Fixture(.init(root:peer.root,transport:peer.transport))
                let response = try await x.request("oauthPoll",x.begin("outlook"))
                #expect(response == .object(["denied":.bool(true),"entraRefusal":.string("organizationPolicy")]))
                #expect(await x.f.service.store.snapshot().components.connections.isEmpty)
            }
        }
    }
}
#endif
