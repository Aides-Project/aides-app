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

#if DEBUG
extension GroupH01XeroTests {
    // A synthetic installer snapshot and credential. Only the account gateway
    // can move the token from the vault to the isolated TLS revocation peer.
    private func stagedAccount(_ f: AccountFixture, client: OAuthProvider) async throws -> HostAccount {
        let manifest = try JSONDecoder().decode(ComponentManifest.self,from:Data(#"""
        {"id":"xero","name":"Xero","schemaVersion":1,"minAidesVersion":"0.8.3","version":"1.0.0",
         "connectors":[{"id":"xero","name":"Xero","entry":"connector/xero.json"}]}
        """#.utf8))
        let body = try JSONDecoder().decode(CJ.self,from:Data(#"""
        {"connections":[{"id":"xero","origin":"https://api.xero.com"}],
         "operations":[{"id":"organisations","connection":"xero",
         "execution":{"adapter":"host","capability":"service","action":"read","profile":{"id":"xero"}}}]}
        """#.utf8))
        let digest = try TaskBasis.fingerprint(body)
        let installation = UUID()
        let package = InstalledComponent(manifest:manifest,source:digest,hashes:[:],installation:installation,
            github:.init(repository:"Aides-Project/comp-xero",ownerID:OfficialCatalog.ownerID,
                         repositoryID:123,version:"1.0.0",digest:digest),
            digest:digest,definitions:["connector/xero.json":body])
        let workspace = try #require(await f.service.store.snapshot().workspaceID)
        var fields: [String:CJ] = ["id":.id(UUID()),"generation":.id(UUID()),
            "workspace":.id(workspace),"owner":.id(f.owner.id),"installation":.id(installation),
            "entry":.string("xero"),"declaration":.string("xero"),"origin":.string(client.origin),
            "name":.string("Test"),"subject":.string("oauth"),"method":.string("oauth"),
            "privateNetwork":.bool(false),"permissions":.array([.string("invoices.read")])]
        let pending = try HostAccount.decode(.object(fields))
        let callback = try OAuthCallback(provider:client,appLink:true,expiry:.now + .seconds(60))
        defer { callback.close() }
        let (_,pin) = try await client.begin(pending,callback:callback,transport:ServiceTransport())
        let user = String(repeating:"b",count:32)
        var registration = pin
        registration.verifiedSubject = user
        registration.refreshExpiresAt = Int(Date.now.timeIntervalSince1970) + 86400
        fields["subject"] = .string(user)
        let account = try HostAccount.decode(.object(fields))
        let secret = try HostAccountSecret(access:"synthetic",refresh:"rotated+refresh",
            expiresAt:Int(Date.now.timeIntervalSince1970) + 600,oauth:registration)
        try #require(client.accepts(secret,for:account))
        try await f.service.store.update { state in
            state.installed?[package.storageKey] = package
            try client.requireCurrent(for:account,in:state)
            try f.vault.stage(secret,for:account)
            state.components.connections[account.id] = try .encoding(account)
        }
        return account
    }

    @Test(arguments:[false,true])
    func pairedConsentControlsExactlyOneTLSWithdrawal(_ revoke: Bool) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path:UUID().uuidString)
        try FileManager.default.createDirectory(at:root,withIntermediateDirectories:false)
        defer { try? FileManager.default.removeItem(at:root) }
        let worker = Process(), pipe = Pipe()
        worker.currentDirectoryURL = root
        worker.executableURL = URL(filePath:"/usr/bin/python3")
        worker.arguments = ["-I","-c",GroupXeroAuthFlowTests.fixture]
        worker.standardOutput = pipe
        try worker.run()
        defer { stopLoopbackServer(worker) }
        let line = String(decoding:pipe.fileHandleForReading.availableData,as:UTF8.self)
        let port = try #require(Int(line.trimmingCharacters(in:.whitespacesAndNewlines)))
        let transport = try ServiceTransport(loopbackTestAnchor:Data(contentsOf:root.appending(path:"ca.der")),port:port)
        try "normal".write(to:root.appending(path:"mode"),atomically:true,encoding:.utf8)
        let marker = root.appending(path:"withdraw")
        let f = try await AccountFixture(root.appending(path:"workspace"))
        try await XeroAppLink.$fixtureClientID.withValue(String(repeating:"A",count:32)) {
            let client = try provider()
            let coordinator = OAuthCoordinator(providers:[client],transport:transport)
            try await OAuthCoordinator.$current.withValue(coordinator) {
                let account = try await stagedAccount(f,client:client)
                let state = await f.service.store.snapshot()
                let identity = try #require(state.accounts.links[account.id]?.account)
                let preview = try await f.manage("accountImpact",["workspaceID":.id(account.workspace),
                    "account":.id(identity),"remove":.bool(revoke)],as:f.remote.id)
                #expect(preview["xeroCanRevokeAll"] == .bool(true))
                #expect(!FileManager.default.fileExists(atPath:marker.path))
                let ticket = try #require(preview["preview"])
                var fields: [String:CJ] = ["action":.string(revoke ? "accountRemove" : "accountDisconnect"),
                    "workspaceID":.id(account.workspace),"revision":.int(state.contextRevision ?? 0),
                    "account":.id(identity),"preview":ticket]
                if revoke { fields["xeroRevokeAll"] = .bool(true) }
                let gateway = OperationGateway(registry:ComponentRegistry(workspace:f.service.host.directory))
                let action = CJ.object(fields)
                let receipt = try await gateway.manage(action,device:f.remote.id,service:f.service)
                let outcome = try #require(receipt["results"]?.list.first)
                #expect(outcome["xero"] == .bool(true))
                #expect(outcome["provider"] == .string(revoke ? "accepted" : "notRequested"))
                #expect(try await gateway.manage(action,device:f.remote.id,service:f.service) == receipt)
                fields["xeroRevokeAll"] = revoke ? nil : .bool(true)
                let altered = CJ.object(fields)
                await #expect(throws:ComponentAdapterError.conflict) {
                    try await gateway.manage(altered,device:f.remote.id,service:f.service)
                }
                #expect(throws:ComponentAdapterError.self) { _ = try f.vault.read(account) }
                if revoke {
                    #expect(try String(contentsOf:marker,encoding:.utf8) == "x")
                } else {
                    #expect(!FileManager.default.fileExists(atPath:marker.path))
                }
            }
        }
    }
}
#endif
