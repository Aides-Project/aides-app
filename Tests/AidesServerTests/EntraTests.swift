#if DEBUG
import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct EntraTests {
    private static let mailID = UUID(uuidString:"33333333-3333-4333-8333-333333333333")!

    @Test func graphResponsesRejectAmbiguousIDsAndPagePointers() throws {
        for text in [#"{"id":"A","\u0069d":"B"}"#,
                     #"{"value":[{"id":"A","id":"B"}]}"#,
                     #"{"@odata.nextLink":"a","@odata.nextLink":"b"}"#] {
            let response = ServiceResponse(status:200,headers:["content-type":"application/json"],body:Data(text.utf8))
            #expect(throws:ComponentAdapterError.invalid) { try OutlookOAuth.json(response) }
        }
    }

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

    @Test(arguments:["lost","tenantdeny","personal","account"])
    func rejectedRenewalRetiresTheGrant(_ scenario: String) async throws {
        try await OutlookTests().loopback { peer in
            try peer.scenario("shortGrant")
            let provider = try OutlookOAuth.profile(OutlookTests.client)
            let host = OAuthCoordinator(providers:[provider],transport:peer.transport)
            try await OAuthCoordinator.$current.withValue(host) {
                let x = try await OAuthIdentityChoiceTests.Fixture(.init(root:peer.root,transport:peer.transport))
                let initial = try await x.request("oauthPoll",x.begin("outlook"))
                let id = try initial.identifier("connection")
                let store = x.f.service.store
                let saved = try HostAccount.decode(#require(await store.snapshot().components.connections[id]))
                try peer.scenario(scenario)
                await #expect(throws:ComponentAdapterError.denied) {
                    try await host.credential(saved,host:x.f.service.host,store:store,check:{})
                }
                let state = await store.snapshot()
                #expect(state.accountState(id) == .reauthorizationRequired)
                #expect(state.components.connections[id] == nil)
                #expect(throws:ComponentAdapterError.self) { try x.f.vault.read(saved) }
            }
        }
    }

    @Test(arguments:["outlook","onedrive"])
    func disconnectDoesNotWithdrawSibling(_ retiring: String) async throws {
        try await OneDriveTests().loopback { peer in
            let drive = try OneDriveOAuth.profile(OneDriveTests.client)
            let mail = try OutlookOAuth.profile(Self.mailID)
            let host = OAuthCoordinator(providers:[drive,mail],transport:peer.transport)
            try await OAuthCoordinator.$current.withValue(host) {
                let x = try await OAuthIdentityChoiceTests.Fixture(peer)
                let first = try await x.request("oauthPoll",x.begin("outlook",local:true),local:true)
                let mailID = try first.identifier("connection")
                let identity = try #require(await x.f.service.store.snapshot().accounts.links[mailID]?.account)
                let second = try await x.request("oauthPoll",x.begin("onedrive",identity:identity))
                let driveID = try second.identifier("connection")
                let before = await x.f.service.store.snapshot()
                let retiredID = retiring == "outlook" ? mailID : driveID
                let activeID = retiring == "outlook" ? driveID : mailID
                let retired = try HostAccount.decode(#require(before.components.connections[retiredID]))
                let active = try HostAccount.decode(#require(before.components.connections[activeID]))
                let version = try x.f.vault.read(active).version
                let receipt = try await host.disconnect(retired,device:x.f.remote.id,service:x.f.service,
                                                        revision:before.contextRevision ?? 0)
                #expect(receipt == .object(["local":.string("disconnected"),"provider":.string("unsupported")]))
                #expect(throws:ComponentAdapterError.self) { try x.f.vault.read(retired) }
                let state = await x.f.service.store.snapshot()
                #expect(state.components.connections[retiredID] == nil)
                #expect(state.components.connections[activeID] == before.components.connections[activeID])
                let current = try await host.credential(active,host:x.f.service.host,store:x.f.service.store,check:{})
                #expect(current.version == version)
            }
        }
    }

    private func account(_ provider: OAuthProvider, scopes: Set<String>) throws -> HostAccount {
        try HostAccount.decode(.object(["id":.id(UUID()),"generation":.id(UUID()),
            "workspace":.id(UUID()),"owner":.id(UUID()),"installation":.id(UUID()),
            "entry":.string(provider.id),"declaration":.string(provider.id),"origin":.string(provider.origin),
            "name":.string("Test"),"subject":.string(OutlookTests.subject),"method":.string("oauth"),
            "privateNetwork":.bool(false),"permissions":.array(scopes.map(CJ.string))]))
    }

    @Test func twoSimultaneousLoopbackPortsPerClient() async throws {
        try await OneDriveTests().loopback { peer in
            let drive = try OneDriveOAuth.profile(OneDriveTests.client)
            let mail = try OutlookOAuth.profile(Self.mailID)
            var callbacks = [OAuthCallback]()
            defer { callbacks.forEach { $0.close() } }
            let http = URLSession(configuration:.ephemeral)
            defer { http.invalidateAndCancel() }
            func status(_ target: String) async throws -> Int {
                let (_,result) = try await http.data(from:#require(URL(string:target)))
                return try #require((result as? HTTPURLResponse)?.statusCode)
            }
            for provider in [mail,drive,mail,drive] {
                callbacks.append(try await OAuthCallback(provider:provider,expiry:.now + .seconds(60)))
            }
            let ports = try callbacks.map { try #require(URL(string:$0.redirect)?.port) }
            #expect(Set(ports).count == 4)
            for (index,callback) in callbacks.enumerated() {
                let isMail = index.isMultiple(of:2)
                let provider = isMail ? mail : drive, alternate = isMail ? drive : mail
                let identity = try account(provider,scopes:[isMail ? "mail.list" : "drive.read"])
                let (url,pin) = try await provider.begin(identity,callback:callback,transport:peer.transport)
                let items = try #require(URLComponents(url:url,resolvingAgainstBaseURL:false)?.queryItems)
                let base = "http://127.0.0.1:\(ports[index])"
                #expect(callback.redirect == base + provider.callbackPath)
                #expect(items.contains(URLQueryItem(name:"redirect_uri",value:callback.redirect)))
                #expect(items.contains(URLQueryItem(name:"code_challenge",value:OAuthProvider.challenge(callback.verifier))))
                let query = "?code=approved&state=" + callback.state
                #expect(try await status(base + alternate.callbackPath + query) == 400)
                #expect(try await status(callback.redirect + "?code=approved&state=" + callbacks[(index + 2) % 4].state) == 400)
                #expect(try await status(callback.redirect + query) == 200)
                guard case .code(let code) = try callback.consume() else {
                    Issue.record("Expected validated loopback response")
                    return
                }
                #expect(throws:ComponentAdapterError.denied) { try callback.consume() }
                let secret = try await provider.exchange(.code(code,callback),account:identity,
                                                         registration:pin,transport:peer.transport)
                #expect(provider.accepts(secret,for:identity))
                #expect(!alternate.accepts(secret,for:identity))
                #expect(await provider.withdraw(secret,for:identity,transport:peer.transport) == "unsupported")
            }
        }
    }

    @Test func mailGrantsAreExactAndDraftDoesNotImplySend() async throws {
        let baseline: Set<String> = ["openid","offline_access","User.Read"]
        let cases: [(Set<String>,Set<String>,String)] = [
            (["mail.list"],["Mail.ReadBasic"],"normal"),
            (["mail.list","mail.attachment"],["Mail.Read"],"body"),
            (["mail.body"],["Mail.Read"],"body"),
            (["mail.organize"],["Mail.ReadWrite"],"writeOnly"),
            (["mail.trash"],["Mail.ReadWrite"],"writeOnly"),
            (["mail.draft"],["Mail.ReadWrite"],"writeOnly"),
            (["mail.draft","mail.send"],["Mail.ReadWrite","Mail.Send"],"send")
        ]
        #expect(throws:ComponentAdapterError.denied) { try OutlookOAuth.requested(["drive.read","mail.list"]) }
        for selected in [["mail.send"], ["mail.send","mail.list"], ["mail.send","mail.organize"]] {
            #expect(throws:ComponentAdapterError.denied) { try OutlookOAuth.requested(Set(selected)) }
        }
        #expect(throws:ComponentAdapterError.denied) {
            try OutlookOAuth.delegated(Self.mailID,service:"onedrive",permissions:OutlookOAuth.permissions,
                                       requested:OutlookOAuth.requested)
        }
        let send = try #require(OutlookService.routes.first { $0.operation == "send" })
        #expect(send.scopes == ["mail.send","mail.draft"])
        #expect(send.callers == ["view"])
        try await OutlookTests().loopback { peer in
            let provider = try OutlookOAuth.profile(OutlookTests.client)
            for (local,business,scenario) in cases {
                let identity = try account(provider,scopes:local)
                let callback = try OAuthCallback(provider:provider,port:51234,expiry:.now + .seconds(20))
                defer { callback.close() }
                let (url,pin) = try await provider.begin(identity,callback:callback,transport:peer.transport)
                let items = try #require(URLComponents(url:url,resolvingAgainstBaseURL:false)?.queryItems)
                let scopes = try #require(items.first { $0.name == "scope" }?.value)
                #expect(scopes == baseline.union(business).sorted().joined(separator:" "))
                try peer.scenario(scenario)
                let secret = try await provider.exchange(.code("approved",callback),account:identity,
                                                         registration:pin,transport:peer.transport)
                #expect(provider.accepts(secret,for:identity))
                try peer.scenario(scenario == "send" ? "writeOnly" : "send")
                await #expect(throws:ComponentAdapterError.denied) {
                    try await provider.exchange(.code("synthetic",callback),account:identity,
                                                registration:pin,transport:peer.transport)
                }
            }
        }
    }
}
#endif
