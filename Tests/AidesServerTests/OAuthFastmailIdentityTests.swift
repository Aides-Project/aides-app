#if DEBUG
import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct OAuthFastmailIdentityTests {
    @Test(arguments:["locked","retired"])
    func refreshRefusalSurvivesRestartWithoutReplay(_ mode: String) async throws {
        let fixture = FastmailTests()
        try await fixture.loopback { peer in
            let coordinator = OAuthCoordinator(transport:peer.transport)
            try await OAuthCoordinator.$current.withValue(coordinator) {
                try await fixture.exercise(peer) { inbox in
                    let store = inbox.service.store, host = inbox.service.host
                    let initial = await store.snapshot()
                    let id = try #require(initial.components.settings[inbox.source.id]?["connection"]?.uuid)
                    let account = try HostAccount.decode(#require(initial.components.connections[id]))
                    let vault = HostAccountVault(host:host)
                    let current = try vault.read(account)
                    let expiring = try HostAccountSecret(access:current.access, refresh:current.refresh,
                        expiresAt:Int(Date.now.timeIntervalSince1970) + 45, oauth:current.oauth)
                    try await vault.replace(expiring,for:account,expected:current.version,store:store)
                    try peer.scenario(mode)
                    await #expect(throws:(any Error).self) {
                        try await coordinator.credential(account,host:host,store:store,check:{})
                    }
                    let reopened = try await AidesService(host:host)
                    let fresh = OAuthCoordinator(transport:peer.transport)
                    let latest = await reopened.store.snapshot()
                    #expect(latest.accountState(id) == .reauthorizationRequired)
                    await #expect(throws:(any Error).self) {
                        try await fresh.credential(account,host:host,store:reopened.store,check:{})
                    }
                    if mode == "locked" {
                        #expect(try vault.read(account).refreshPending == true)
                        let result = try await fresh.disconnect(account,device:inbox.device,service:reopened,
                                                                revision:latest.contextRevision ?? 0)
                        #expect(result["local"] == .string("disconnected"))
                        #expect(result["provider"] == .string("unconfirmed"))
                        #expect(try String(contentsOf:peer.root.appending(path:"withdrawals"),encoding:.utf8) == "1")
                    } else {
                        #expect(latest.components.connections[id] == nil)
                    }
                    #expect(throws:ComponentAdapterError.self) { try vault.read(account) }
                    #expect(try String(contentsOf:peer.root.appending(path:"renewals"),encoding:.utf8) == "11")
                }
            }
        }
    }

    @Test func withdrawnLeaseStopsIdentityBeforeWritingCredentials() async throws {
        try await FastmailTests().loopback { peer in
            try peer.scenario("compose")
            await #expect(throws:(any Error).self) {
                try await JMAPClient.verify(access:"fixture",transport:peer.transport,submission:false) {
                    throw ComponentAdapterError.denied
                }
            }
            #expect(!FileManager.default.fileExists(atPath:peer.root.appending(path:"calls").path))
            let mailbox = try await JMAPClient.verify(access:"fixture",transport:peer.transport,submission:false)
            #expect(mailbox == "A")
            #expect(try String(contentsOf:peer.root.appending(path:"calls"),encoding:.utf8) == "GET\n")
        }
    }

    @Test func discoverOnceAndRequireTheSamePersonalMailbox() async throws {
        try await FastmailTests().loopback { peer in
            let provider = try FastmailOAuth.profile()
            #expect(provider.verifiesIdentity)
            let callback = try await OAuthCallback(provider:provider,expiry:.now + .seconds(30))
            defer { callback.close() }
            let initial = try HostAccount.decode(.object(["id":.id(UUID()),"generation":.id(UUID()),
                "workspace":.id(UUID()),"owner":.id(UUID()),"installation":.id(UUID()),
                "entry":.string("fastmail"),"declaration":.string("fastmail"),"origin":.string(JMAPSession.origin),
                "name":.string("Mail"),"subject":.string("oauth"),"method":.string("oauth"),
                "privateNetwork":.bool(false),"permissions":.array([.string("mail.list")])]))
            func account(_ subject: String) throws -> HostAccount {
                var fields = try #require(CJ.encoding(initial).objectValue)
                fields["subject"] = .string(subject)
                return try HostAccount.decode(.object(fields))
            }
            let (_,registration) = try await provider.begin(initial,callback:callback,transport:peer.transport)
            let grant = try await provider.exchange(.code("approved",callback),account:initial,
                                                     registration:registration,transport:peer.transport)
            let stored = try #require(grant.oauth)
            #expect(stored.verifiedSubject == "A")
            let mailbox = try account("A")
            #expect(provider.accepts(grant,for:mailbox))
            #expect(!provider.accepts(grant,for:initial))
            let wrong = try account("B")
            #expect(!provider.accepts(grant,for:wrong))
            let token = try #require(grant.refresh)
            await #expect(throws:ComponentAdapterError.denied) {
                try await provider.exchange(.refresh(token),account:wrong,registration:stored,transport:peer.transport)
            }
            let fresh = try await provider.exchange(.refresh(token),account:mailbox,
                                                    registration:stored,transport:peer.transport)
            #expect(provider.accepts(fresh,for:mailbox))
            #expect(try String(contentsOf:peer.root.appending(path:"renewals"),encoding:.utf8) == "1")
            #expect(await provider.withdraw(fresh,for:mailbox,transport:peer.transport) == "accepted")
        }
    }
}
#endif
