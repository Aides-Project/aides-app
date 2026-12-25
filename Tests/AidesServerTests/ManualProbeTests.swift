#if DEBUG
import AidesCore
import Foundation
import Testing
@testable import AidesServer

extension AccountProbeTests {
    @Test func manualChecksDoNotReuseAPreviousSuccessfulAuthentication() async throws {
        try await isolated { peer in
            for profile in ["notion", "webdav", "imap", "smtp", "icloud", "icloudsmtp"] {
                let account = try await Registered(profile, peer:peer)
                for (mode, status) in [(profile, "verified"), (profile + "-deny", "rejected")] {
                    try peer.mode(mode)
                    #expect(try await account.run() == .object(["status":.string(status)]), "\(mode)")
                }
                let state = await account.fixture.service.store.snapshot()
                #expect(state.components.mail?.submissions.isEmpty != false)
                #expect(state.components.connections[account.id] != nil)
            }
            try await peer.wait { peer.events.count == 24 }
            #expect(peer.events.filter { $0 == "login-only" }.count == 8)
            #expect(peer.events.filter { $0 == "request" }.count == 4)
        }
    }

    @Test func webDAVChecksRequireTheBoundCollectionItself() async throws {
        try await isolated { peer in
            let account = try await Registered("webdav", peer:peer)
            for mode in ["webdav-file", "webdav-child", "webdav-unrelated", "webdav-forbidden"] {
                try peer.mode(mode)
                #expect(try await account.run() == .object(["status":.string("failed")]), "\(mode)")
            }
            #expect(peer.events.filter { $0 == "request" }.count == 4)
        }
    }

    @Test func smtpChecksWithholdAuthenticationWithoutTLSUpgrade() async throws {
        try await isolated { peer in
            for profile in ["smtp", "icloudsmtp"] {
                let overrides: [String:CJ] = profile == "smtp" ? ["endpoint":.string("smtp+starttls://origin.test:587")] : [:]
                let account = try await Registered(profile, peer:peer, overrides:overrides)
                try peer.mode(profile + "-no-tls")
                #expect(try await account.run() == .object(["status":.string("failed")]))
            }
            try await peer.wait { peer.events.filter { $0 == "withheld" }.count == 2 }
            #expect(peer.events.filter { $0 == "connect" }.count == 2)
        }
    }
}
#endif
