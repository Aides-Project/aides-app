#if DEBUG
import AidesCore
import AidesExecution
import Foundation
import Testing
@testable import AidesServer

struct OutlookTests {
    struct Peer {
        let root: URL
        let transport: ServiceTransport

        func scenario(_ value: String) throws {
            try Data(value.utf8).write(to: root.appending(path: "scenario"))
        }
    }

    func loopback(_ body: (Peer) async throws -> Void) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let server = Process(), pipe = Pipe()
        let script = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appending(path: "Fixtures/Transport/outlook.py")
        server.executableURL = URL(filePath: "/usr/bin/python3")
        server.arguments = ["-I", script.path]
        server.currentDirectoryURL = root
        server.standardOutput = pipe
        try server.run()
        defer { stopLoopbackServer(server) }
        let line = String(decoding: pipe.fileHandleForReading.availableData, as: UTF8.self)
        let port = try #require(Int(line.trimmingCharacters(in: .whitespacesAndNewlines)))
        let anchor = try Data(contentsOf: root.appending(path: "ca.der"))
        let peer = Peer(root: root, transport: ServiceTransport(loopbackTestAnchor: anchor, port: port))
        try peer.scenario("normal")
        try await body(peer)
    }

    static let client = UUID(uuidString:"11111111-1111-4111-8111-111111111111")!
    static let subject = "22222222-2222-4222-8222-222222222222:A"

    @Test func delegated() async throws {
        #expect(throws:ComponentAdapterError.unavailable) { try OutlookOAuth.profile(nil) }
        #expect(try OutlookOAuth.requested(["mail.attachment"]) == ["Mail.Read","User.Read","openid","offline_access"])
        #expect(try OutlookOAuth.requested(["mail.draft","mail.send"]).contains("Mail.ReadWrite"))
        #expect(throws:ComponentAdapterError.denied) { try OutlookOAuth.requested(["mail.sync"]) }
        try await loopback { peer in
            let provider = try OutlookOAuth.profile(Self.client)
            let callback = try await OAuthCallback(provider:provider,expiry:.now + .seconds(30))
            defer { callback.close() }
            for subject in [Self.subject, "9188040d-6c67-4c5b-b112-36a304b66dad:A"] {
                try peer.scenario(subject == Self.subject ? "normal" : "personal")
                let account = try HostAccount.decode(.object(["id":.id(UUID()),"generation":.id(UUID()),
                    "workspace":.id(UUID()),"owner":.id(UUID()),"installation":.id(UUID()),
                    "entry":.string("outlook"),"declaration":.string("outlook"),"origin":.string(OutlookOAuth.origin),
                    "name":.string("Test"),"subject":.string(subject),"method":.string("oauth"),
                    "privateNetwork":.bool(false),"permissions":.array([.string("mail.list")])]))
                let (url, registration) = try await provider.begin(account,callback:callback,transport:peer.transport)
                #expect(url.absoluteString.contains("code_challenge_method=S256"))
                #expect(url.absoluteString.contains("Mail.ReadBasic") && !url.absoluteString.contains("Mail.Send"))
                let grant = try await provider.exchange(.code("approved",callback),account:account,
                                                        registration:registration,transport:peer.transport)
                let refreshed = try await provider.exchange(.refresh(try #require(grant.refresh)),account:account,
                                                            registration:registration,transport:peer.transport)
                #expect(refreshed.refresh == "updated")
                if subject == Self.subject {
                    for scenario in ["bound","objectOK","qualified"] {
                        try peer.scenario(scenario)
                        _ = try await provider.exchange(.refresh("initial"),account:account,
                                                        registration:registration,transport:peer.transport)
                    }
                    for scenario in ["lost","duplicate","otherGraph","wrongResource","issuer","tenant","client",
                                     "audience","object","future","expiredID","wrongKeyTenant","ambiguousKey",
                                     "wrongAlgorithm","invalidHash"] {
                        try peer.scenario(scenario)
                        await #expect(throws:ComponentAdapterError.denied) {
                            try await provider.exchange(.refresh("initial"),account:account,
                                                        registration:registration,transport:peer.transport)
                        }
                    }
                }
                for scenario in ["tenantdeny","bad","extra","account",subject == Self.subject ? "personal" : "normal"] {
                    try peer.scenario(scenario)
                    await #expect(throws:ComponentAdapterError.denied) {
                        try await provider.exchange(.refresh("initial"),account:account,
                                                    registration:registration,transport:peer.transport)
                    }
                }
            }
        }
    }

    @Test func workspace() async throws {
        try await loopback { peer in
            try peer.scenario("workspace")
            let provider = try OutlookOAuth.profile(Self.client)
            try await OAuthCoordinator.$current.withValue(OAuthCoordinator(providers:[provider],transport:peer.transport)) {
                try await exercise(peer)
            }
        }
    }

    @Test func composeWorkspace() async throws {
        try await loopback { peer in
            try peer.scenario("workspace")
            let provider = try OutlookOAuth.profile(Self.client)
            try await OAuthCoordinator.$current.withValue(OAuthCoordinator(providers:[provider],transport:peer.transport)) {
                try await exercise(peer,compose:true)
            }
        }
    }

    // Keep the provider-specific negative checks alongside the shared H1 path.
    private enum Incoming: ServiceAdapter {
        static let routes = MailAttachmentService.routes.filter { $0.profile == "outlook" }
        static func execute(_ session: ServiceSession) async throws -> CJ {
            if session.route.operation == "attachments" {
                let mail = try OutlookMail(session)
                let account = try session.principal()
                var fields = try #require(CJ.encoding(account).objectValue)
                fields["generation"] = .id(UUID())
                let alternate = try ServiceSession(session.request,route:session.route,transport:session.transport,
                    account:HostAccount.decode(.object(fields)),endpoint:session.endpoint())
                let token = try mail.input.field("id")
                #expect(throws:ComponentAdapterError.denied) {
                    try OutlookMail(alternate).resolve("message",token) as String
                }
                fields["generation"] = .id(account.generation)
                fields["subject"] = .string("22222222-2222-4222-8222-222222222222:B")
                let other = try ServiceSession(session.request,route:session.route,transport:session.transport,
                    account:HostAccount.decode(.object(fields)),endpoint:session.endpoint())
                #expect(throws:ComponentAdapterError.denied) {
                    try OutlookMail(other).resolve("message",token) as String
                }
                return try await MailAttachmentService.execute(session)
            }
            let (ticket,pin) = try await MailAttachmentTicket.open(session)
            var fields = session.request.input.objectValue ?? [:]
            fields["attachment"] = .string(pin)
            let original = MailAttachmentService.derived(session,input:.object(fields),ticket:ticket)
            let falseSave = OutlookService.route("attachmentsave",["mail.attachment"],["id","version","attachment"])
            let readOnly = try ServiceSession(original,route:falseSave,transport:session.transport,
                account:session.principal(),endpoint:session.endpoint())
            await #expect(throws:ComponentAdapterError.denied) {
                try await OutlookService.attachmentBytes(readOnly)
            }
            return try await MailAttachmentService.execute(session)
        }
    }

    @Test func incoming() async throws {
        try await loopback { peer in
            try peer.scenario("workspace")
            let provider = try OutlookOAuth.profile(Self.client)
            try await OAuthCoordinator.$current.withValue(OAuthCoordinator(providers:[provider],transport:peer.transport)) {
                try await exercise(peer,incoming:true)
            }
        }
    }

    @Test(arguments:[false,true]) func restrictedOutlookAgent(_ revoke: Bool) async throws {
        try await loopback { peer in
            try peer.scenario("workspace")
            let provider = try OutlookOAuth.profile(Self.client)
            try await OAuthCoordinator.$current.withValue(OAuthCoordinator(providers:[provider],transport:peer.transport)) {
                try await exercise(peer,revoke:revoke)
            }
        }
    }

    @Test(arguments:[false,true]) func readOnlyWorkspace(_ body: Bool) async throws {
        try await loopback { peer in
            try peer.scenario(body ? "body" : "normal")
            let provider = try OutlookOAuth.profile(Self.client)
            try await OAuthCoordinator.$current.withValue(OAuthCoordinator(providers:[provider],transport:peer.transport)) {
                try await exercise(peer,readOnlyBody:body)
            }
        }
    }

    private func exercise(_ peer: Peer, compose: Bool = false, incoming: Bool = false,
                          revoke: Bool? = nil, readOnlyBody: Bool? = nil) async throws {
        let delivery = ComponentDelivery(testHostHandler: {
            if $0.capability == "file" { return try await FileHost.execute($0) }
            if $0.capability == "sync" { return try await SyncHost.execute($0, transport:peer.transport) }
            return try await ServiceHost.execute($0,adapters:[OutlookService.self,Incoming.self,MailStatisticsService.self],transport:peer.transport)
        })
        let host = try Host(environment:["AIDES_DATA_DIR":peer.root.appending(path:"workspace").path])
        let service = try await AidesService(host:host)
        let owner = PairedDevice(name:"Host"), remote = PairedDevice(name:"Remote")
        let area = Area(name:"Mail",icon:.book,sortOrder:0)
        let statistics = !compose && !incoming && revoke == nil && readOnlyBody == nil ? MailStatisticsTests.path : nil
        let routes = OutlookService.routes.filter { item in
            if let readOnlyBody {
                return ["folders","inbox","thread"].contains(item.operation) || (readOnlyBody && item.operation == "open")
            }
            return compose || !OutlookService.composeRoutes.contains(where:{ $0.operation == item.operation })
        } + (incoming ? Incoming.routes : [])
            + (statistics == nil ? [] : MailStatisticsService.routes.filter { $0.profile == "outlook" })
        let archive: LocalImport
        if let statistics {
            archive = try ComponentArchive.unpack(Data(contentsOf:URL(filePath:statistics)))
        } else if let path = incoming ? MailAttachmentTests.path : ProcessInfo.processInfo.environment[compose ? "AIDES_TEST_OUTLOOK_COMPOSE_ARCHIVE" : "AIDES_TEST_OUTLOOK_ARCHIVE"] {
            archive = try ComponentArchive.unpack(Data(contentsOf:URL(filePath:path)))
        } else {
            archive = try fixture(routes, compose:compose)
        }
        let registry = ComponentRegistry(workspace:host.directory)
        let installation = try await service.store.update { state in
            state.app.devices += [owner,remote]
            var profile = DeviceProfile(owner.id,alias:"Host",enabled:false)
            profile.verifiedHost = true
            state.devices = DeviceBoard()
            state.devices?.host = owner.id
            state.devices?.profiles = [profile]
            state.app.areas.append(area)
            try registry.install(archive,state:&state)
            let id = try #require(state.installed?.values.first?.installation)
            state.components.areaMembers = [area.id:[id.uuidString]]
            return id
        }
        let gateway = OperationGateway(registry:registry)
        let initial = await service.store.snapshot()
        let workspace = try #require(initial.workspaceID)
        let names = routes.map(\.operation) + (compose ? ["filelist","fileinspect"] : [])
        let permissions = Set(routes.flatMap(\.scopes)).union(revoke == nil ? [] : ["mail.cloud"])
        let start = try await gateway.manage(.object(["action":.string("oauthBegin"),
            "workspaceID":.id(workspace), "revision":.int(initial.contextRevision ?? 0),
            "hostCapabilities":HostCapability.advertisement,"installation":.id(installation),
            "entry":.string("outlook"),"origin":.string(OutlookOAuth.origin),
            "declaration":.string("outlook"),"name":.string(revoke == nil ? "Work" : "Hidden mailbox alias"),"method":.string("oauth"),
            "subject":.string(Self.subject),"scopes":.array(permissions.map(CJ.string))]), device:owner.id,service:service)
        let items = try #require(URLComponents(string:start.field("authorization"))?.queryItems)
        let redirect = try #require(items.first(where: { $0.name == "redirect_uri" })?.value)
        let nonce = try #require(items.first(where: { $0.name == "state" })?.value)
        let callback = try #require(URL(string: redirect + (compose ? "?code=compose&state=" : "?code=approved&state=") + nonce))
        let (_, response) = try await URLSession(configuration:.ephemeral).data(from:callback)
        #expect((response as? HTTPURLResponse)?.statusCode == 200)
        let linked = try await gateway.manage(.object(["action":.string("oauthPoll"),
            "workspaceID":.id(workspace), "flow":try #require(start["flow"])]),device:owner.id,service:service)
        let id = try linked.identifier("connection")
        let (source,page) = try await service.store.update { state in
            var options: [String:CJ] = ["installation":.id(installation),"area":.id(area.id),"kind":.string("connector"),
                "entry":.string("outlook"), "connection":.id(id), "operations":.array(names.map(CJ.string))]
            if revoke != nil { options["eligible"] = .bool(true) }
            if compose {
                let folder = peer.root.appending(path:"selected")
                try FileManager.default.createDirectory(at:folder,withIntermediateDirectories:false)
                try Data("safe bytes".utf8).write(to:folder.appending(path:"Agenda.txt"))
                let grant = ComponentFileGrant(pin:try ComponentFilePin.choose(folder,directory:true),actions:["list","read"],
                    resource:"attachments",installation:installation.uuidString,area:area.id,entry:"outlook",binding:nil)
                let token = UUID()
                try JSONEncoder().encode(grant).write(to: registry.data.appending(path:token.uuidString + ".file-grant"))
                options["resources"] = .array([.string("attachments")])
                options["fileTokens"] = .object(["source":.id(token)])
            }
            if incoming { try MailAttachmentTests.output(&options,registry:registry,root:peer.root) }
            try state.saveBinding(.object(options),registry:registry)
            let source = try #require(state.bindings?.last)
            try state.saveBinding(.object(["installation":.id(installation),"area":.id(area.id),"kind":.string("view"),
                "entry":.string("outlook"),"connector":.id(source.id)]),registry:registry)
            return (source, try #require(state.bindings?.last))
        }
        let account = try HostAccount.decode(#require(await service.store.snapshot().components.connections[id]))
        if let revoke {
            try peer.scenario("agent")
            // The cross-provider H9 harness checks the actual outgoing model
            // body, review, revocation, history and replay without a network.
            return try await FastmailTests().verifyMailBoundary(service,registry:registry,source:source,
                device:remote.id,account:account,delivery:delivery,revoke:revoke)
        }
        if compose {
            return try await exerciseCompose(peer,host:host,service:service,page:page,device:remote.id,delivery:delivery)
        }
        func call(_ op: String, _ input: [String:CJ] = [:], key: UUID = UUID(), allow: Bool = true) async throws -> CJ {
            let reply = try await service.invokePage(.object(["action":.string(op == "approve" ? "approve" : "invoke"),
                "hostCapabilities":HostCapability.advertisement,"binding":.id(page.id),"version":.int(page.version),
                "area":.id(area.id),"operation":.string(op),"approval":.id(key),"allow":.bool(allow),
                "requestID":.id(key),"presentationVersion":.int(4),"readOnly":.bool(["folders","inbox"].contains(op)),
                "input":.object(input)]),device:remote.id,delivery:delivery)
            if reply["status"] == .string("waiting"), ["open","thread","attachments","attachmentpreview"].contains(op) {
                return try await call("approve",key:key)
            }
            return reply
        }
        let boxes = try #require(try await call("folders")["data"]?["items"]?.list)

        #expect(boxes.count == 6)
        try peer.scenario("badnext")
        await #expect(throws:ComponentAdapterError.denied) { try await call("inbox") }
        try peer.scenario("filtered")
        let filters: [String:CJ] = ["sender":.string("Alice"), "after":.string("2026-01-01"),
            "before":.string("2026-01-02"),"keyword":.string("Agenda"), "unread":.bool(true),
            "folder":.string(""),"cursor":.string("")]
        let inbox = try #require(try await call("inbox",filters)["data"])
        let row = try #require(inbox["items"]?.list.first)
        #expect(row["subject"] == .string("Agenda"))
        #expect(row["account"] == .string("Work"))
        #expect(inbox["items"]?.list.count == 1)
        var next = filters
        let cursor = try #require(inbox["next"])
        next["cursor"] = cursor
        #expect(try await call("inbox",next)["data"]?["items"]?.list.count == 1)
        next["sender"] = .string("Bob")
        await #expect(throws: ComponentAdapterError.denied) { try await call("inbox",next) }
        try peer.scenario("normal")
        let target = ["id":try #require(row["id"]), "version":try #require(row["version"])]
        if let readOnlyBody {
            let calls = peer.root.appending(path:"calls")
            #expect(row["body"] == nil && row["contentPreview"] == nil)
            #expect(try await call("thread",target)["data"]?["items"]?.list.count == 1)
            if readOnlyBody {
                #expect(try await call("open",target)["data"]?["contentPreview"] != nil)
            }
            let previous = try Data(contentsOf:calls)
            for op in (readOnlyBody ? [] : ["open"]) + ["change","draft","send","trash"] {
                await #expect(throws:(any Error).self) { try await call(op,target) }
            }
            #expect(try Data(contentsOf:calls) == previous)
            #expect(String(decoding:previous,as:UTF8.self).split(separator:"\n").allSatisfy { $0.hasPrefix("GET ") })
            return
        }
        if incoming {
            try peer.scenario("unsafe")
            await #expect(throws:(any Error).self) { try await call("attachments",target) }
            try peer.scenario("normal")
            try await MailAttachmentTests.exercise(service,page:page,device:remote.id,delivery:delivery,
                root:peer.root,row:row,name:"sample.txt",value:"attachment",
                swap:{ try peer.scenario("swapped") },restore:{ try peer.scenario("normal") })
            return
        }
        #expect(try await call("thread",target)["data"]?["items"]?.list.count == 1)
        let preview = try #require(try await call("open",target)["data"]?["contentPreview"])
        let data = String(decoding: try JSONEncoder().encode(preview), as:UTF8.self)
        #expect(data.contains("Safe message"))
        #expect(!data.contains("tracker.example") && !data.contains("bad()"))
        await #expect(throws: ComponentAdapterError.conflict) {
            try await call("open",["id":try #require(row["id"]),"version":.string("old")])
        }
        func approve(_ op: String, _ input: [String:CJ], key: UUID = UUID()) async throws -> CJ {
            #expect(try await call(op,input,key:key)["status"] == .string("waiting"))
            return try #require(try await call("approve",key:key)["data"])
        }
        func pin(_ item: CJ) throws -> [String:CJ] {
            ["id":try #require(item["id"]), "version":try #require(item["version"])]
        }
        let star = target.merging(["change":.string("star")]) { _, new in new }
        let denied = UUID()
        #expect(try await call("change",star,key:denied)["status"] == .string("waiting"))
        _ = try await call("approve",key:denied,allow:false)
        var current = target
        for action in ["star","unstar","read","unread","archive","move","trash","restore"] {
            var args = current
            if action != "trash" { args["change"] = .string(action) }
            if action == "move" {
                args["destination"] = boxes[2]["id"]
                await #expect(throws: ComponentAdapterError.denied) { try await approve("change",args) }
                args["destination"] = boxes[3]["id"]
            }
            let receipt = try await approve(action == "trash" ? "trash" : "change",args)
            #expect(receipt["status"] == .string("verified"))
            if action == "star" {
                #expect(receipt["starred"] == .bool(true))
                await #expect(throws: ComponentAdapterError.conflict) { try await approve("change",star) }
            }
            if action == "trash" { #expect(receipt["folder"] == .string("Trash")) }
            if action == "restore" { #expect(receipt["folder"] == .string("Inbox")) }
            current = try pin(receipt)
        }

        let calls = peer.root.appending(path:"calls")
        try peer.scenario("workspace")
        _ = try await gateway.manage(.object([
            "action":.string("automate"), "revision":.int(await service.store.snapshot().contextRevision ?? 0),
            "hostCapabilities":HostCapability.advertisement, "binding":.id(source.id), "name":.string("Inbox"),
            "operation":.string("refresh"), "network":.bool(true), "budget":.int(10),
            "trigger":.string("schedule"), "schedule":.string("14:00"),
            "input":.object([:]), "timeZone":.string("UTC")]),device:remote.id,service:service)
        let rule = try #require(await service.store.snapshot().components.rules.keys.first)
        let model = ModelGateway(host:host, store:service.store, chatGPT:service.chatGPT,
                                 localModels:service.localModels, client:ModelClient())
        func refresh() async throws -> AutomationRule {
            _ = try await service.triggerAutomation(.object(["action":.string("runRule"),
                "requestID":.id(UUID()), "rule":.id(rule)]), device:remote.id)
            try await service.automationTick(gateway:model, now:.now, delivery:delivery)
            let state = await service.store.snapshot()
            return try state.automation(#require(state.components.rules[rule]))
        }
        let first = try await refresh()
        #expect(first.status == .completed)
        #expect(first.result?["unread"] == .int(3))
        let stable = try await refresh()
        #expect(stable.result?["unread"] == .int(3))
        let saved = try await service.store.snapshot().components.checkpoint(rule)?.committed?.token
        #expect(saved != nil)
        try peer.scenario("expired")
        let expired = try await refresh()
        #expect(expired.result?["unread"] == .int(7))
        let history = try String(contentsOf:calls,encoding:.utf8).split(separator:"\n")

        #expect(history.filter { $0 == "GET mailFolders/Work/messages/delta" }.count == 6)
        #expect(history.filter { $0 == "GET mailFolders/Inbox/messages/delta" }.count == 4)
        let complete = try await service.store.snapshot().components.checkpoint(rule)?.committed
        #expect(complete?.rows.count == (statistics == nil ? 7:10))
        #expect(complete?.rows.values.allSatisfy { !$0.text.contains("://") } == true)
        try peer.scenario("swapped")
        let swapped = try await refresh()
        #expect(swapped.syncIssue != nil)
        #expect(try await service.store.snapshot().components.checkpoint(rule)?.committed?.rows == complete?.rows)
        try peer.scenario("broken")
        let failed = try await refresh()
        #expect(failed.syncIssue != nil)
        #expect(try await service.store.snapshot().components.checkpoint(rule)?.committed?.rows == complete?.rows)
        if statistics != nil {
            let previous = try Data(contentsOf:calls)
            try await MailStatisticsTests.checkWidgets(service,registry:registry,source:source,
                device:remote.id,otherDevice:owner.id,delivery:delivery,rule:rule,stale:true,partial:false)
            #expect(try Data(contentsOf:calls) == previous)
        }
        if ProcessInfo.processInfo.environment["AIDES_TEST_OUTLOOK_ARCHIVE"] != nil {
            let widget = try await service.store.update { state in
                try state.saveBinding(.object(["installation":.id(installation),"area":.id(area.id),
                    "kind":.string("widget"),"entry":.string("outlook"),"connector":.id(source.id)]),registry:registry)
                return try #require(state.bindings?.last)
            }
            let previous = try Data(contentsOf:calls)
            let snapshot = try await service.invokePage(.object(["action":.string("invoke"),"area":.id(area.id),
                "binding":.id(widget.id),"version":.int(widget.version),"operation":.string("snapshot"),"requestID":.id(UUID()),
                "hostCapabilities":HostCapability.advertisement,"presentationVersion":.int(4),"readOnly":.bool(true),
                "input":.object([:])]),device:remote.id,delivery:delivery)
            #expect(snapshot["data"]?["unread"] == .int(7))
            #expect(snapshot["data"]?["stale"] == .bool(true))
            #expect(try Data(contentsOf:calls) == previous)
        }
        let revoked = try await gateway.manage(.object(["action":.string("disconnect"), "connection":.id(id),
            "revision":.int(await service.store.snapshot().contextRevision ?? 0)]),device:owner.id,service:service)
        #expect(revoked["local"] == .string("disconnected"))
        #expect(revoked["provider"] == .string("unsupported"))
        let final = await service.store.snapshot()
        #expect(final.components.connections[id] == nil)
        #expect(final.components.sync?[rule] == nil)
        #expect(throws: ComponentAdapterError.unavailable) { try HostAccountVault(host:host).read(account) }
        await #expect(throws:(any Error).self) { try await call("inbox") }
    }

    private func fixture(_ routes: [ServiceRoute], compose: Bool) throws -> LocalImport {
        let manifest = #"""
        {"id":"demo","name":"Demo","schemaVersion":1,"minAidesVersion":"0.8.0","version":"1.0.0",
         "connectors":[{"id":"outlook","name":"Source","entry":"connector/source.json"}],
         "views":[{"id":"outlook","name":"Panel","entry":"views/panel.json","requires":["connector:outlook"]}]}
        """#
        var operations = routes.map { route in
            let method = route.action == "refresh" ? "read" : route.action == "send" ? "create" : route.action
            let resource = route.requiresResource ? #""resources":["attachments"],"# : ""
            let capability = route.action == "refresh" ? "sync" : "service"
            let output = route.operation == "attachmentpreview" ?
                MailAttachmentTests.previewSchema : route.operation == "open" ? #""properties":{"title":{"type":"string"},"status":{"type":"string"},"contentPreview":{"type":"object","additionalProperties":true}},"# : ""
            return #"""
            {\#(resource)"id":"\#(route.operation)","name":"Test","effects":["\#(method)","outbound"],"availability":["\#(route.callers.sorted().last!)"],
            "connection":"outlook","input":{"type":"object","additionalProperties":true},
            "output":{"type":"object",\#(output)"additionalProperties":true},
            "execution":{"adapter":"host","capability":"\#(capability)","action":"\#(route.action)","version":1,"profile":{"id":"outlook"}}}
            """#
        }
        let incoming = routes.contains { $0.operation == "attachments" }
        let resources = compose || incoming ? #""resources":[{"id":"attachments","type":"directory"}],"# : ""
        if compose || incoming {
            for (id,action) in [("filelist","list"),("fileinspect","read")] {
                operations.append(#"""
                {"id":"\#(id)","name":"File","resources":["attachments"],"effects":["read"],"availability":["view"],
                 "input":{"type":"object","additionalProperties":true},"output":{"type":"object","additionalProperties":true},
                 "execution":{"adapter":"host","version":1,"capability":"file","action":"\#(action)"}}
                """#)
            }
        }
        let body = #"""
        {\#(resources)"connections":[{"id":"outlook","origin":"https://graph.microsoft.com"}],"operations":[\#(operations.joined(separator:","))]}
        """#
        let reads = ["folders","inbox"] + (compose ? ["filelist","localdrafts","identities"] : incoming ? ["filelist"] : [])
        let sources = reads.map { #"{"id":"\#($0)","operation":"\#($0)"}"# }
        var actions = routes.filter { $0.callers.contains("view") && !reads.contains($0.operation) }
            .map { #"{"id":"\#($0.operation)","operation":"\#($0.operation)"}"# }
        if compose { actions.append(#"{"id":"fileinspect","operation":"fileinspect"}"#) }
        let view = #"""
        {"title":"Panel","dataSources":[\#(sources.joined(separator:","))],"actions":[\#(actions.joined(separator:","))],
         "layout":[{"type":"text","text":"Mail"}]}
        """#
        return LocalImport(source:"test",files:["component.json":Data(manifest.utf8),
            "connector/source.json":Data(body.utf8),"views/panel.json":Data(view.utf8)])
    }
}
#endif
