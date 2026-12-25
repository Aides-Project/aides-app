#if DEBUG
import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct FastmailPurgeTests {
    @Test func attachmentCopyOutlivesItsAuthorizationButNotItsCachedMetadata() async throws {
        let fixture = FastmailTests()
        try await fixture.loopback { peer in
            try peer.scenario("compose-incoming")
            try await OAuthCoordinator.$current.withValue(OAuthCoordinator(transport:peer.transport)) {
                try await fixture.exercise(peer,incoming:true) { inbox in
                    let service = inbox.service, page = inbox.page
                    let registry = ComponentRegistry(workspace:service.host.directory)
                    let gateway = OperationGateway(registry:registry)
                    let initial = await service.store.snapshot()
                    let settings = try #require(initial.components.settings[inbox.source.id])
                    let id = try settings.identifier("connection")
                    let account = try HostAccount.decode(#require(initial.components.connections[id]))
                    let identity = try #require(initial.accounts.links[id]?.account)
                    let proof = try #require(initial.accounts.identities[identity]?.proof)

                    func call(_ op: String, _ input: [String:CJ], key: UUID = UUID()) async throws -> CJ {
                        try await service.invokePage(.object([
                            "action":.string(op == "approve" ? "approve" : "invoke"),
                            "hostCapabilities":HostCapability.advertisement, "binding":.id(page.id),
                            "version":.int(page.version), "area":.id(page.area), "operation":.string(op),
                            "approval":.id(key), "allow":.bool(true), "requestID":.id(key), "presentationVersion":.int(4),
                            "readOnly":.bool(["inbox","filelist"].contains(op)), "input":.object(input)]),
                            device:inbox.device,delivery:inbox.delivery)
                    }
                    func approved(_ op: String, _ input: [String:CJ]) async throws -> CJ {
                        let key = UUID()
                        try #require(try await call(op,input,key:key)["status"] == .string("waiting"))
                        return try #require(try await call("approve",[:],key:key)["data"])
                    }
                    let row = try #require(try await call("inbox",[:])["data"]?["items"]?.list.first)
                    var input = ["id":try #require(row["id"]),"version":try #require(row["version"])]
                    let list = try await approved("attachments",input)
                    input["attachment"] = try #require(list["items"]?.list.first?["attachment"])
                    let directory = try await call("filelist",["resource":.string("attachments")])
                    input["directory"] = try #require(directory["data"]?["directory"])
                    input["resource"] = .string("attachments")
                    let saved = try await approved("attachmentsave",input)
                    let key = try saved.identifier("receipt")
                    let copy = peer.root.appending(path:"downloads/sample.txt")
                    #expect(try Data(contentsOf:copy) == Data("attachment".utf8))
                    let journal = await service.store.snapshot().components.receipts[key]?["fileJournal"]
                    #expect(journal?["items"]?.list.first?["name"] == .string("sample.txt"))

                    func retire(remove: Bool, as device: UUID) async throws -> CJ {
                        let current = await service.store.snapshot()
                        var fields: [String:CJ] = ["action":.string("accountImpact"), "workspaceID":.id(account.workspace),
                            "revision":.int(current.contextRevision ?? 0), "account":.id(identity), "remove":.bool(remove)]
                        let impact = try await gateway.manage(.object(fields),device:device,service:service)
                        #expect(impact["resourceSelections"] == .int(remove ? 0 : 1))
                        fields["remove"] = nil
                        fields["preview"] = .id(try impact.identifier("preview"))
                        fields["action"] = .string(remove ? "accountRemove" : "accountDisconnect")
                        return try await gateway.manage(.object(fields),device:device,service:service)
                    }
                    let receipt = try await retire(remove:false,as:inbox.other)
                    #expect(receipt["local"] == .string("disconnected"))
                    #expect(receipt["results"]?.list.first?["provider"] == .string("accepted"))
                    let detached = await service.store.snapshot()
                    let previous = try HostAccount.decode(#require(detached.accounts.links[id]?.recovery?["row"]))
                    #expect(previous.subject != account.subject)
                    #expect(AccountRecovery.sameSubject(previous,account,proof:proof))
                    let foreign = try OAuthIdentityNamespace(provider:"Google",domain:"google")
                        .proof(subject:account.subject,workspace:account.workspace)
                    #expect(!AccountRecovery.sameSubject(previous,account,proof:foreign))
                    #expect(detached.components.settings[inbox.source.id]?["fileGrants"] == nil)
                    #expect(detached.context.pageResults[key] == nil)
                    let record = try #require(detached.components.receipts[key])
                    #expect(record["status"] == .string("ok"))
                    #expect(record["fileJournal"] == DriveUse.saveJournal(saved["items"]?.list ?? []))
                    #expect(record["resultDigest"] == nil && record["hostGrant"] == nil)
                    #expect(throws:ComponentAdapterError.self) { try HostAccountVault(host:service.host).read(account) }
                    await #expect(throws:(any Error).self) { try await call("attachmentsave",input,key:key) }

                    #expect(try await retire(remove:true,as:inbox.device)["local"] == .string("removed"))
                    let reopened = try #require(try StateStore<ServerState>.readExisting(directory:service.host.directory))
                    #expect(reopened.accounts.identities[identity] == nil && reopened.accounts.links[id] == nil)
                    #expect(reopened.components.connections[id] == nil && reopened.components.settings[inbox.source.id] == nil)
                    for payload in try [reopened.workspaceSnapshot()] + Array(reopened.workspaceRows().values) {
                        #expect(!String(decoding:payload,as:UTF8.self).contains("sample.txt"))
                    }
                    #expect(try Data(contentsOf:copy) == Data("attachment".utf8))
                }
            }
        }
    }

    @Test(arguments:["fastmail","gmail"])
    func uninstallPurgesOnlyMatchingGrantAndLeavesIndependentDocuments(_ provider: String) throws {
        var state = ServerState()
        let first = try AccountContentTests.Fixture(&state,service:provider)
        let other = try AccountContentTests.Fixture(&state,service:provider)
        let item = CJ.object(["index":.int(0),"status":.string("unknown"),
                              "name":.string("private-name"),"digest":.string("private-digest")])
        let original = CJ.object(["items":.array([item]),"proof":.string("private-proof")])
        for source in [first,other] {
            var row = try #require(state.components.receipts[source.dispatch]?.objectValue)
            row["fileJournal"] = original
            state.components.receipts[source.dispatch] = .object(row)
        }
        state.indexLegacyMailScopes()
        state.reconcileAccounts()
        let saved = ComponentDataset(area:first.binding.area,name:"Saved",definition:ComponentDataset.documents,
                                     manager:first.installation)
        state.components.datasets[saved.id] = saved
        state.uninstallComponent(first.installation.uuidString)
        first.expectPurged(state)
        other.expectRetained(state)
        #expect(state.components.receipts[first.dispatch]?["fileJournal"] == DriveUse.saveJournal([item]))
        #expect(state.components.receipts[other.dispatch]?["fileJournal"] == original)
        #expect(state.components.datasets[saved.id]?.name == saved.name)
    }
}
#endif
