#if DEBUG
import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct GroupH01XeroTests {
    private func provider() throws -> OAuthProvider {
        try GroupXeroOAuth.profile(.init(clientID:String(repeating:"A",count:32),
            repositoryID:123,revision:1,testing:true,checks:Set(GroupXeroOAuth.Registration.Check.allCases),
            expires:.now.addingTimeInterval(600)))
    }

    @Test func appLinkOnlyAndOneCallbackAtTheExactReviewedScope() async throws {
        try await XeroAppLink.$fixtureClientID.withValue(String(repeating:"A",count:32)) {
            let client = try provider()
            var launch: [String:CJ] = ["entry":.string("xero"),"declaration":.string("xero"),
                                       "origin":.string(XeroAppLink.origin),"appLink":.bool(true)]
            #expect(try OAuthCoordinator.usesAppLink(.object(launch)))
            launch["port"] = .int(52499)
            #expect(throws:ComponentAdapterError.denied) { try OAuthCoordinator.usesAppLink(.object(launch)) }
            #expect(throws:ComponentAdapterError.invalid) {
                try OAuthCallback(provider:client,port:52499,expiry:.now + .seconds(60))
            }
            await #expect(throws:ComponentAdapterError.denied) {
                try await OAuthCallback(provider:client,expiry:.now + .seconds(60))
            }
            let account = try HostAccount.decode(.object(["id":.id(UUID()),"generation":.id(UUID()),
                "workspace":.id(UUID()),"owner":.id(UUID()),"installation":.id(UUID()),
                "entry":.string("xero"),"declaration":.string("xero"),"origin":.string(client.origin),
                "name":.string("Test"),"subject":.string("oauth"),"method":.string("oauth"),
                "privateNetwork":.bool(false),"permissions":.array([.string("invoices.read")])]))
            let callback = try OAuthCallback(provider:client,appLink:true,expiry:.now + .seconds(60))
            defer { callback.close() }
            let (url,_) = try await client.begin(account,callback:callback,transport:ServiceTransport())
            #expect(url.absoluteString.hasPrefix(XeroAppLink.authorize + "?"))
            #expect(callback.redirect == XeroAppLink.redirect)
            let base = callback.redirect + "?state=" + callback.state
            let target = base + "&code=first"
            let scope = "&scope=accounting.invoices.read+openid%20offline_access"
            for invalid in [target + scope + "+accounting.reports.profitandloss.read",
                            target + "&scope=openid",target + "&issuer=x",target + "&code=second",
                            target + "&session_state=%20",target + "&foo=1",target + "&error=access_denied",
                            target + "#fragment",target.replacingOccurrences(of:"aides.dev",with:"aides.dev.example.org"),
                            base + "&error=other"] {
                #expect(throws:ComponentAdapterError.denied) { try callback.consume(invalid) }
            }
            #expect(try callback.consume(target + scope + "&session_state=X") == .code("first"))
            #expect(throws:ComponentAdapterError.denied) { try callback.consume(target) }
        }
    }
    @Test func accountWideWithdrawalRequiresConsentAndCannotAffectUnselectedConnections() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path:UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:root) }
        let fixture = try await AccountFixture(root)
        let first = try await fixture.connect()
        let second = try await fixture.connect()
        var state = await fixture.service.store.snapshot()
        let identity = try #require(state.accounts.links[first.id]?.account)
        // Only change an in-memory copy. No Xero credentials are created.
        func row(_ id: UUID, subject: String) throws -> CJ {
            var fields = try #require(state.components.connections[id]?.objectValue)
            fields["entry"] = .string("xero")
            fields["declaration"] = .string("xero")
            fields["method"] = .string("oauth")
            fields["origin"] = .string(XeroAppLink.origin)
            fields["subject"] = .string(subject)
            fields["permissions"] = .array([.string("invoices.read")])
            return .object(fields)
        }
        let subject = String(repeating:"b",count:32)
        state.components.connections[first.id] = try row(first.id,subject:subject)
        state.components.connections[second.id] = try row(second.id,subject:subject)
        var request: [String:CJ] = ["action":.string("accountImpact"),"remove":.bool(false),
            "account":.id(identity),"workspaceID":.id(first.workspace),"revision":.int(state.contextRevision ?? 0),
            "connections":.array([.id(first.id)])]
        let device = fixture.remote.id
        let preview = try RetirementScope(.object(request),device:device)
        let blocked = try AccountRetirement(preview,in:state)
        #expect(blocked.impact["xeroCanRevokeAll"] == .bool(false))
        #expect(blocked.impact["xero"]?.list.count == 1)
        #expect(blocked.impact["xero"]?.list.first?["subject"] == nil)
        request["xeroRevokeAll"] = .bool(true)
        // Preview rejects the field at schema validation, before any provider decision.
        #expect(throws:StorageError.self) { _ = try RetirementScope(.object(request),device:device) }
        request["remove"] = nil
        request["action"] = .string("accountDisconnect")
        let id = UUID()
        request["preview"] = .id(id)
        let remote = try RetirementScope(.object(request),device:device)
        #expect(remote.previewScope == preview)
        #expect(throws:ComponentAdapterError.denied) { try AccountRetirement(remote,in:state) }
        request["xeroRevokeAll"] = .bool(false)
        #expect(throws:ComponentAdapterError.invalid) { _ = try RetirementScope(.object(request),device:device) }
        request["xeroRevokeAll"] = nil
        let local = try RetirementScope(.object(request),device:device)
        #expect(local == preview)
        let remoteDigest = try TaskBasis.fingerprint(remote)
        #expect(try TaskBasis.fingerprint(local) != remoteDigest)
        state.components.connections[second.id] = try row(second.id,subject:String(repeating:"a",count:32))
        let plan = try AccountRetirement(remote,in:state)
        #expect(plan.stamp != blocked.stamp)
        #expect(plan.impact["xeroCanRevokeAll"] == .bool(true))
        #expect(try AccountRetirement(local,in:state).stamp == plan.stamp)
        var localState = state
        let (localGrants,_) = try localState.commitRetirement(plan,scope:local,id:id,vault:fixture.vault)
        #expect(localGrants.isEmpty)
        let receipt = try #require(try localState.retirementReceipts().first)
        #expect(receipt.results.first?.provider == "notRequested")
        #expect(receipt.results.first?.xero == true)
        #expect(receipt.scopeDigest != remoteDigest)
        let (remoteGrants,_) = try state.commitRetirement(plan,scope:remote,id:id,vault:fixture.vault)
        #expect(remoteGrants.map { $0.account.id } == [first.id])
        #expect(state.components.connections[second.id] != nil)
        #expect(try state.retirementReceipts().first?.results.first?.provider == "unconfirmed")
    }
}
#endif
