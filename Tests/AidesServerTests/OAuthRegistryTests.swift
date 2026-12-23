#if DEBUG
import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct OAuthRegistryTests {
    @Test func reserveOriginsAfterWithdrawalAndRestart() async throws {
        let f = try await ComponentUpdateTests.Fixture()
        defer { f.dispose() }
        let signer = OAuthDeliveryTests.Signer()
        let package = try await OAuthChannelTests.install(signer,service:f.service,device:f.device.id)
        let installation = try #require(package.installation)
        var state = await f.service.store.snapshot()
        let workspace = try #require(state.workspaceID)
        let adapter = try #require(OAuthProvider.standardProfile(installation:installation,entry:"demo",in:state))
        #expect(adapter.profileEpoch == 1)
        #expect(OAuthProvider.standardProfile(installation:UUID(),entry:"demo",in:state) == nil)
        #expect(OAuthProvider.standardProfile(installation:installation,entry:"other",in:state) == nil)
        state.installed?[installation.uuidString]?.github = nil
        #expect(OAuthProvider.standardProfile(installation:installation,entry:"demo",in:state) == nil)

        try await f.service.store.acceptOAuthSnapshot(signer.document(2,fields:[
            "status":.string("withdrawn"),"origin":.string("https://new.example.com")
        ]),keys:signer.keys,workspace:workspace)
        try await OAuthDelivery.$testKeys.withValue(signer.keys) {
            let reopened = try await AidesService(host:f.service.host)
            let current = await reopened.store.snapshot()
            #expect(OAuthProvider.standardProfile(installation:installation,entry:"demo",in:current) == nil)
            for origin in ["https://API.EXAMPLE.COM.:8443/other","https://new.example.com"] {
                #expect(OAuthProvider.requiresStandard(entry:"other",declaration:"main",origin:origin,in:current))
                #expect(OAuthProvider.requiresStandard(entry:"other",declaration:"main",
                    origin:"https://unrelated.test",endpoint:origin,in:current))
            }
            #expect(OAuthProvider.requiresStandard(entry:"other",declaration:"DEMO",
                origin:"https://unrelated.test",in:current))
            #expect(!OAuthProvider.requiresStandard(entry:"other",declaration:"main",
                origin:"https://api.example.com.other.test",in:current))
        }
    }
}
#endif
