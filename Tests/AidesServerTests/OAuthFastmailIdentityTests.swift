#if DEBUG
import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct OAuthFastmailIdentityTests {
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
