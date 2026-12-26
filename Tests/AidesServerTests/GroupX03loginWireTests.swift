#if DEBUG
import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct GroupX03loginWireTests {
    private let site = "https://origin.test:8443/cloud"

    /// Install a narrow read-only connector from the actual reviewed route.
    /// Each product must independently advertise one to be usable here.
    private func install(_ entry: String, in f: AccountFixture) async throws -> [String:CJ] {
        let source = try #require(ComponentServiceSource.source(entry))
        let routes = ServiceHost.adapters.flatMap { $0.routes }
        let route = try #require(routes.first { $0.profile == entry && $0.action == "read" && $0.callers.contains("view") })
        let manifest = """
        {"id":"\(source.component)","name":"Demo","schemaVersion":1,"version":"1.0.0","minAidesVersion":"0.8.3",
         "connectors":[{"id":"\(entry)","name":"Demo","entry":"connector/\(entry).json"}]}
        """
        let connector = """
        {"connections":[{"id":"\(entry)","origin":"\(source.origin)"}],
         "resources":[{"id":"dav","type":"resource"}],"operations":[
          {"id":"\(route.operation)","name":"Read","effects":["read","outbound"],"availability":["view"],
           "resources":["dav"],"connection":"\(entry)","input":{"type":"object"},"output":{"type":"object"},
           "execution":{"adapter":"host","capability":"service","action":"read","version":1,"profile":{"id":"\(entry)"}}}]}
        """
        let archive = LocalImport(source:"test", files:["component.json":Data(manifest.utf8),
            "connector/\(entry).json":Data(connector.utf8)])
        let token = UUID()
        try archive.stage(in:f.service.host.directory, id:token)
        let gateway = OperationGateway(registry:ComponentRegistry(workspace:f.service.host.directory, testImports:true))
        let before = await f.service.store.snapshot()
        let workspace = try #require(before.workspaceID)
        let installed = try await gateway.manage(.object(["action":.string("install"), "token":.id(token),
            "revision":.int(before.contextRevision ?? 0), "hostCapabilities":HostCapability.advertisement]),
            device:f.owner.id, service:f.service)
        return ["workspaceID":.id(workspace), "entry":.string(entry), "name":.string("Example"),
                "installation":try #require(installed["installation"]), "endpoint":.string(site),
                "privateNetwork":.bool(false), "confirmed":.bool(true), "scopes":.array(route.scopes.sorted().map(CJ.string))]
    }

    private func isolated(peer: String = "nextcloud_files", _ body: (AccountFixture) async throws -> Void) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path:UUID().uuidString)
        try FileManager.default.createDirectory(at:root, withIntermediateDirectories:false)
        defer { try? FileManager.default.removeItem(at:root) }
        let process = Process(), pipe = Pipe()
        let script = URL(filePath:#filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appending(path:"Fixtures/Transport/\(peer).py")
        process.executableURL = URL(filePath:"/usr/bin/python3")
        process.arguments = ["-I",script.path]
        process.currentDirectoryURL = root
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        try process.run()
        defer { stopLoopbackServer(process) }
        let line = String(decoding:pipe.fileHandleForReading.availableData,as:UTF8.self)
        let port = try #require(Int(line.trimmingCharacters(in:.whitespacesAndNewlines)))
        let anchor = try Data(contentsOf:root.appending(path:"ca.der"))
        let transport = ServiceTransport(loopbackTestAnchor:anchor,port:port)
        try await OAuthCoordinator.$current.withValue(OAuthCoordinator(transport:transport)) {
            try await body(AccountFixture(root.appending(path:"workspace")))
        }
    }

    @Test func priorRetirementReceiptsRemainUnclassified() throws {
        let id = UUID(), connection = UUID()
        let prior: CJ = .object(["connection":.id(connection), "provider":.string("unconfirmed")])
        let row: CJ = .object(["id":.id(id), "scopeDigest":.string("old"), "revision":.int(3),
                               "removing":.bool(true), "pending":.array([]), "results":.array([prior])])
        let decoded = try RetirementReceipt.decode(row, id:id)
        #expect(decoded.projection["results"] == .array([prior]))
        #expect(try CJ.encoding(decoded) == row)
    }

    @Test func browserReceiptIsDeviceBoundSingleUseAndRevokedAfterLocalDisconnect() async throws {
        try await isolated { f in
            let fields = try await install("nextcloud",in:f)
            let remote = f.remote.id
            let workspace = try #require(fields["workspaceID"])
            let begin = try await f.manage("nextcloudBegin",fields,as:remote)
            #expect(begin["login"] == .string(site + "/login/v2/flow/synthetic-browser-only-5678"))
            #expect(Set(begin.objectValue?.keys.map { $0 } ?? []) == ["flow","login"])
            let poll: [String:CJ] = ["workspaceID":workspace, "flow":try #require(begin["flow"])]
            await #expect(throws:(any Error).self) { try await f.manage("nextcloudPoll",poll) }
            await #expect(throws:(any Error).self) { try await f.manage("nextcloudCancel",poll) }
            let waiting = try await f.manage("nextcloudPoll",poll,as:remote)
            #expect(waiting == .object(["status":.string("waiting")]))
            let success = try await f.manage("nextcloudPoll",poll,as:remote)
            let id = try success.identifier("connection")
            #expect(success == .object(["status":.string("connected"),"connection":.id(id)]))
            await #expect(throws:(any Error).self) { try await f.manage("nextcloudPoll",poll,as:remote) }
            let ready = await f.service.store.snapshot()
            let account = try HostAccount.decode(#require(ready.components.connections[id]))
            #expect(account.subject == "id1" && account.authorizedBy == remote)
            #expect(account.endpoint == site && account.isNextcloud)
            let secret = try f.vault.read(account)
            #expect(try NextcloudCredential.decode(secret.access,subject:account.subject).password == "synthetic-credential")
            let request: [String:CJ] = ["workspaceID":workspace, "connection":.id(id)]
            let local = try await f.manage("accountStatus",request)
            #expect(local["status"] == .string("connected") && local["canRotate"] == .bool(false))
            let folderRequest = request.merging(["entry":.string(account.entry),"installation":.id(account.installation)]) { _,v in v }
            let list = try await f.manage("nextcloudChoices",folderRequest)
            #expect(list["items"]?.list.map { $0["id"] } == [.string("/Work Space")])
            let identity = try #require(ready.accounts.links[id]?.account)
            let scope: [String:CJ] = ["workspaceID":workspace, "account":.id(identity),"connections":.array([.id(id)])]
            await #expect(throws:(any Error).self) { try await f.manage("disconnect",request) }
            let impact = try await f.manage("accountImpact",scope.merging(["remove":.bool(false)]) { _,v in v })
            #expect(impact["nextcloud"]?.list.first?["connection"] == .id(id))
            #expect(impact["manual"] == .int(0))
            let directory = try await f.manage("accounts",["workspaceID":workspace])
            let review = scope.merging(["preview":try #require(impact["preview"])]) { _,v in v }
            let receipt = try await f.manage("accountDisconnect",review)
            #expect(receipt["local"] == .string("disconnected"))
            #expect(receipt["results"]?.list.first?["provider"] == .string("accepted"))
            #expect(receipt["results"]?.list.first?["nextcloud"] == .bool(true))
            let history = try await f.manage("accountReceipts",["workspaceID":workspace],as:remote)
            #expect(history["receipts"]?.list.first == receipt)
            #expect(throws:ComponentAdapterError.self) { try f.vault.read(account) }
            await #expect(throws:(any Error).self) { try await f.manage("nextcloudChoices",folderRequest) }
            let displayed = try JSONEncoder().encode([directory,impact,receipt,waiting,success,list])
            for value in [site, "alias@example.test", "synthetic-credential", "synthetic-host-only", "synthetic-browser", secret.access] {
                #expect(displayed.range(of:Data(value.utf8)) == nil)
            }
        }
    }

    @Test func cancelAndPairingRotationInvalidateTheOriginalChallenge() async throws {
        try await isolated { f in
            let fields = try await install("nextcloud",in:f)
            let device = f.remote.id
            for invalid in [["confirmed":CJ.bool(false)], ["secret":.string("forged")],
                            ["subject":.string("forged")], ["endpoint":.string("http://origin.test")],
                            ["scopes":.array([.string("dav.other")])], ["identity":.id(UUID())]] {
                let request = fields.merging(invalid) { _,v in v }
                await #expect(throws:(any Error).self) { try await f.manage("nextcloudBegin",request,as:device) }
            }
            for cancel in [true,false] {
                let start = try await f.manage("nextcloudBegin",fields,as:device)
                let request: [String:CJ] = ["workspaceID":try #require(fields["workspaceID"]), "flow":try #require(start["flow"])]
                if cancel { _ = try await f.manage("nextcloudCancel",request,as:device) }
                else {
                    try await f.service.store.update { state in
                        state.tokenOwners["fixture-rotated"] = device
                    }
                }
                await #expect(throws:(any Error).self) { try await f.manage("nextcloudPoll",request,as:device) }
            }
            #expect(await f.service.store.snapshot().components.connections.isEmpty)
        }
    }

    private func authorize(_ fields: [String:CJ], in f: AccountFixture, as device: UUID) async throws -> UUID {
        let start = try await f.manage("nextcloudBegin",fields,as:device)
        let poll: [String:CJ] = ["workspaceID":try #require(fields["workspaceID"]), "flow":try #require(start["flow"])]
        let result = try await f.manage("nextcloudPoll",poll,as:device)
        return try result.identifier("connection")
    }

    private func choices(_ account: HostAccount, in f: AccountFixture) async throws -> [CJ] {
        let fields: [String:CJ] = ["workspaceID":.id(account.workspace), "entry":.string(account.entry),
                                   "installation":.id(account.installation), "connection":.id(account.id)]
        let reply = try await f.manage("nextcloudChoices",fields,as:f.remote.id)
        return try #require(reply["items"]?.arrayValue)
    }

    @Test func separatePasswordsAndPickerPermissionsSurviveARejectedRemoteWithdrawal() async throws {
        try await isolated(peer:"nextcloud_grants") { f in
            let files = try await install("nextcloud",in:f)
            let calendar = try await install("caldav",in:f)
            let contacts = try await install("carddav",in:f)
            let fileID = try await authorize(files,in:f,as:f.remote.id)
            let first = await f.service.store.snapshot()
            let group = try #require(first.accounts.links[fileID]?.account)
            let linkedCalendar = calendar.merging(["identity":.id(group)]) { _,v in v }
            let linkedContacts = contacts.merging(["identity":.id(group)]) { _,v in v }
            let calID = try await authorize(linkedCalendar,in:f,as:f.owner.id)
            let cardID = try await authorize(linkedContacts,in:f,as:f.remote.id)
            let ready = await f.service.store.snapshot()
            #expect(ready.accounts.links[calID]?.account == group)
            #expect(ready.accounts.links[cardID]?.account == group)
            let file = try HostAccount.decode(#require(ready.components.connections[fileID]))
            let cal = try HostAccount.decode(#require(ready.components.connections[calID]))
            let book = try HostAccount.decode(#require(ready.components.connections[cardID]))
            #expect(file.scopes == ["dav.list"] && cal.scopes == ["cal.read"] && book.scopes == ["card.read"])
            let calendarList = try await choices(cal,in:f)
            #expect(calendarList.map { $0["id"] } == [.string("personal")])
            let books = try await choices(book,in:f)
            let editable = books.filter { $0["writable"] == .bool(true) }
            #expect(books.count == 4 && editable.map { $0["id"] } == [.string("private")])
            let mismatched: [String:CJ] = ["workspaceID":.id(file.workspace), "entry":.string(cal.entry),
                "installation":.id(cal.installation), "connection":.id(file.id)]
            await #expect(throws:(any Error).self) { try await f.manage("nextcloudChoices",mismatched) }
            // A fresh identity and trailing slash cannot turn the files
            // password into an independently revocable contacts credential.
            let alias = contacts.merging(["endpoint":.string(site + "/")]) { _,v in v }
            await #expect(throws:ComponentAdapterError.denied) { try await authorize(alias,in:f,as:f.owner.id) }
            #expect(await f.service.store.snapshot().components.connections.count == 3)

            let scope: [String:CJ] = ["workspaceID":.id(cal.workspace), "account":.id(group),"connections":.array([.id(calID)])]
            let preview = try await f.manage("accountImpact",scope.merging(["remove":.bool(false)]) { _,v in v })
            #expect(preview["nextcloud"]?.list.map { $0["connection"] } == [.id(calID)])
            let review = scope.merging(["preview":try #require(preview["preview"])]) { _,v in v }
            let receipt = try await f.manage("accountDisconnect",review)
            let outcome: CJ = .object(["connection":.id(calID),"provider":.string("unconfirmed"),"nextcloud":.bool(true)])
            #expect(receipt["local"] == .string("disconnected") && receipt["results"] == .array([outcome]))
            let withdrawals = f.service.host.directory.deletingLastPathComponent().appending(path:"withdrawals")
            #expect(try String(contentsOf:withdrawals,encoding:.utf8) == "calendar")
            #expect(throws:ComponentAdapterError.self) { try f.vault.read(cal) }
            await #expect(throws:(any Error).self) { try await choices(cal,in:f) }
            #expect(try await choices(file,in:f).first?["id"] == .string("/Projects"))
            #expect(try await choices(book,in:f) == books)
            let repair = calendar.merging(["reauthorizeConnection":.id(calID)]) { _,v in v }
            let wrongSite = repair.merging(["endpoint":.string(site + "/other")]) { _,v in v }
            await #expect(throws:(any Error).self) { try await authorize(wrongSite,in:f,as:f.remote.id) }
            // Fifth login belongs to another UID and cannot restore this link.
            await #expect(throws:(any Error).self) { try await authorize(repair,in:f,as:f.remote.id) }
            #expect(await f.service.store.snapshot().accountState(calID) == .disconnected)
            let replacement = try await authorize(repair,in:f,as:f.remote.id)
            #expect(replacement == calID)
            let final = await f.service.store.snapshot()
            let renewed = try HostAccount.decode(#require(final.components.connections[replacement]))
            #expect(renewed.generation != cal.generation && renewed.scopes == cal.scopes)
            #expect(try await choices(renewed,in:f) == calendarList)
            #expect(final.accounts.links[replacement]?.account == group)
            #expect(final.components.connections[fileID] == ready.components.connections[fileID])
            #expect(final.components.connections[cardID] == ready.components.connections[cardID])

            let restarted = try await AidesService(host:f.service.host)
            let gateway = OperationGateway(registry:ComponentRegistry(workspace:f.service.host.directory))
            let history = try await gateway.manage(.object(["action":.string("accountReceipts"),
                "workspaceID":.id(cal.workspace)]),device:f.remote.id,service:restarted)
            #expect(history["receipts"]?.list.first == receipt)
        }
    }
}
#endif
