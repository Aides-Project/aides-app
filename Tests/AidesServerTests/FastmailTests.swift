#if DEBUG
import AidesCore
import AidesExecution
import Foundation
import Testing
@testable import AidesServer

struct FastmailTests {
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
            .appending(path: "Fixtures/Transport/fastmail.py")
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

    @Test func registration() async throws {
        try await loopback { peer in
            let provider = try #require(OAuthProvider.installed.first { $0.id == "fastmail" })
            let callback = try await OAuthCallback(provider: provider, expiry: .now + .seconds(30))
            defer { callback.close() }
            func account(_ scopes: [String]) throws -> HostAccount {
                try HostAccount.decode(.object(["id":.id(UUID()), "generation":.id(UUID()),
                    "workspace":.id(UUID()), "owner":.id(UUID()), "installation":.id(UUID()),
                    "entry":.string("fastmail"), "declaration":.string("fastmail"), "origin":.string(JMAPSession.origin),
                    "name":.string("Test"), "subject":.string("A"), "method":.string("oauth"),
                    "privateNetwork":.bool(false), "permissions":.array(scopes.map(CJ.string))]))
            }
            let reader = try account(["mail.list"])
            try #require(!FastmailOAuth.allowsRegistration(.init()))
            await #expect(throws: ComponentAdapterError.unavailable) {
                try await provider.begin(reader, callback: callback, transport: .init())
            }
            try peer.scenario("reader")
            let (url, registration) = try await provider.begin(reader, callback: callback, transport: peer.transport)
            func review(_ url: URL, sending: Bool) throws {
                let items = try #require(URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems)
                let query = Dictionary(grouping: items, by: \.name)
                #expect(query.values.allSatisfy { $0.count == 1 })
                #expect(query["code_challenge_method"]?.first?.value == "S256")
                #expect(query["code_challenge"]?.first?.value == OAuthProvider.challenge(callback.verifier))
                #expect(query["redirect_uri"]?.first?.value == callback.redirect)
                #expect(query["resource"]?.first?.value == JMAPSession.origin + "/jmap/session")
                #expect(query["prompt"]?.first?.value == "consent")
                let scopes = try #require(query["scope"]?.first?.value).components(separatedBy: " ")
                let mail = [JMAPSession.core, JMAPSession.mail, "offline_access"]
                #expect(scopes.sorted() == (sending ? mail + [JMAPSession.submission] : mail).sorted())
            }
            try review(url, sending: false)
            let sender = try account(["mail.send"])
            try peer.scenario("sender")
            let (sendURL, sendRegistration) = try await provider.begin(sender, callback: callback, transport: peer.transport)
            try review(sendURL, sending: true)
            let grant = try await provider.exchange(.code("approved", callback), account: reader,
                                                     registration: registration, transport: peer.transport)
            let next = try await provider.exchange(.refresh(try #require(grant.refresh)), account: reader,
                                                    registration: registration, transport: peer.transport)
            #expect(next.refresh == "updated")
            #expect(await provider.withdraw(next, for: reader, transport: peer.transport) == "accepted")
            for scenario in ["extra", "no-refresh", "no-scope", "repeated", "coarse"] {
                try peer.scenario(scenario)
                await #expect(throws: ComponentAdapterError.denied) {
                    try await provider.exchange(.code("approved", callback), account: reader,
                                                 registration: registration, transport: peer.transport)
                }
            }
            try peer.scenario("reduced")
            await #expect(throws: ComponentAdapterError.denied) {
                try await provider.exchange(.code("approved", callback), account: sender,
                                             registration: sendRegistration, transport: peer.transport)
            }
            try peer.scenario("same-refresh")
            await #expect(throws: ComponentAdapterError.denied) {
                try await provider.exchange(.refresh(try #require(grant.refresh)), account: reader,
                                             registration: registration, transport: peer.transport)
            }
            try peer.scenario("token-html")
            await #expect(throws: ComponentAdapterError.denied) {
                try await provider.exchange(.code("approved", callback), account: reader,
                                             registration: registration, transport: peer.transport)
            }
            #expect(try String(contentsOf:peer.root.appending(path:"withdrawals"),encoding:.utf8) == "1")
            for scenario in ["foreign", "policy", "wider", "no-offline", "duplicate", "invalid-dpop"] {
                try peer.scenario(scenario)
                await #expect(throws: ComponentAdapterError.denied) {
                    try await provider.begin(reader, callback: callback, transport: peer.transport)
                }
            }
        }
    }

    @Test func bodyLimits() throws {
        let leaf: CJ = .object(["type":.string("text/plain"), "partId":.string("1")])
        let value: CJ = .object(["value":.string("ok"), "isTruncated":.bool(false), "isEncodingProblem":.bool(false)])
        func item(_ tree: CJ) -> CJ {
            .object(["bodyStructure":tree, "textBody":.array([leaf]), "bodyValues":.object(["1":value])])
        }
        #expect(try FastmailReader.body(item(leaf)).0 == Data("ok".utf8))
        var tree = leaf
        for _ in 0...16 { tree = .object(["subParts":.array([tree])]) }
        #expect(throws: ComponentAdapterError.limit) { try FastmailReader.body(item(tree)) }
        let attachment: CJ = .object(["disposition":.string("attachment"), "subParts":.array([leaf])])
        #expect(throws: ComponentAdapterError.denied) { try FastmailReader.body(item(attachment)) }
    }

    @Test func workspace() async throws {
        try await loopback { peer in
            try await OAuthCoordinator.$current.withValue(OAuthCoordinator(transport:peer.transport)) {
                try await exercise(peer)
            }
        }
    }

    @Test func incoming() async throws {
        try await loopback { peer in
            try peer.scenario("compose-incoming")
            try await OAuthCoordinator.$current.withValue(OAuthCoordinator(transport:peer.transport)) {
                try await exercise(peer,incoming:true)
            }
        }
    }

    @Test func composeWorkspace() async throws {
        try await loopback { peer in
            try peer.scenario("compose")
            try await OAuthCoordinator.$current.withValue(OAuthCoordinator(transport:peer.transport)) {
                try await exercise(peer, compose:true)
            }
        }
    }

    @Test(arguments: [false,true]) func restrictedMailAgent(_ revoke: Bool) async throws {
        try await loopback { peer in
            try await OAuthCoordinator.$current.withValue(OAuthCoordinator(transport:peer.transport)) {
                try await exercise(peer, revoke:revoke)
            }
        }
    }

    struct Inbox {
        let service: AidesService
        let source, page: ComponentBinding
        let device, other: UUID
        let delivery: ComponentDelivery
    }

    func exercise(_ peer: Peer, compose: Bool = false, incoming: Bool = false, revoke: Bool? = nil,
                  selectedMail: LocalImport? = nil, workflow: ((Inbox) async throws -> Void)? = nil) async throws {
        let delivery = ComponentDelivery(testHostHandler: {
            if $0.capability == "file" { return try await FileHost.execute($0) }
            if $0.capability == "sync" { return try await SyncHost.execute($0, transport:peer.transport) }
            return try await ServiceHost.execute($0, transport:peer.transport)
        })
        let host = try Host(environment:["AIDES_DATA_DIR":peer.root.appending(path:"workspace").path])
        let service = try await AidesService(host:host)
        let owner = PairedDevice(name:"Host"), remote = PairedDevice(name:"Remote")
        let area = Area(name:"Mail",icon:.book,sortOrder:0)
        let statistics = !compose && !incoming && revoke == nil ? MailStatisticsTests.path : nil
        let base = FastmailService.routes.filter { selectedMail == nil || ["inbox","find"].contains($0.operation) }
        let routes = base + (compose ? FastmailComposeService.routes : [])
            + (incoming ? MailAttachmentService.routes.filter { $0.profile == "fastmail" } : [])
            + (statistics == nil ? [] : MailStatisticsService.routes.filter { $0.profile == "fastmail" })
        let archive: LocalImport
        if let selectedMail {
            archive = selectedMail
        } else if let statistics {
            archive = try ComponentArchive.unpack(Data(contentsOf:URL(filePath:statistics)))
        } else if let path = incoming ? MailAttachmentTests.path : ProcessInfo.processInfo.environment[compose ? "AIDES_TEST_COMPOSE_ARCHIVE" : "AIDES_TEST_EMAIL_ARCHIVE"] {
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
        let scopes = selectedMail == nil ? permissions : permissions.union(["mail.local"])
        let start = try await gateway.manage(.object(["action":.string("oauthBegin"),
            "workspaceID":.id(workspace), "revision":.int(initial.contextRevision ?? 0),
            "hostCapabilities":HostCapability.advertisement,"installation":.id(installation),
            "entry":.string("fastmail"),"origin":.string(JMAPSession.origin),
            "declaration":.string("fastmail"),"name":.string(revoke == nil ? "Work" : "Hidden mailbox alias"),"method":.string("oauth"),
            "subject":.string("A"),"scopes":.array(scopes.map(CJ.string))]), device:owner.id,service:service)
        let items = try #require(URLComponents(string:start.field("authorization"))?.queryItems)
        let redirect = try #require(items.first(where: { $0.name == "redirect_uri" })?.value)
        let nonce = try #require(items.first(where: { $0.name == "state" })?.value)
        let callback = try #require(URL(string: redirect + "?code=approved&state=" + nonce + "&iss=" + JMAPSession.origin))
        let (_, response) = try await URLSession(configuration:.ephemeral).data(from:callback)
        #expect((response as? HTTPURLResponse)?.statusCode == 200)
        let linked = try await gateway.manage(.object(["action":.string("oauthPoll"),
            "workspaceID":.id(workspace), "flow":try #require(start["flow"])]),device:owner.id,service:service)
        let id = try linked.identifier("connection")
        let (source,page) = try await service.store.update { state in
            var options: [String:CJ] = ["installation":.id(installation),"area":.id(area.id),"kind":.string("connector"),
                "entry":.string("fastmail"), "connection":.id(id), "operations":.array(names.map(CJ.string))]
            if revoke != nil { options["eligible"] = .bool(true) }
            if compose {
                let folder = peer.root.appending(path:"selected")
                try FileManager.default.createDirectory(at:folder,withIntermediateDirectories:false)
                try Data("safe bytes".utf8).write(to:folder.appending(path:"Agenda.txt"))
                let grant = ComponentFileGrant(pin:try ComponentFilePin.choose(folder,directory:true),actions:["list","read"],
                    resource:"attachments",installation:installation.uuidString,area:area.id,entry:"fastmail",binding:nil)
                let token = UUID()
                try JSONEncoder().encode(grant).write(to: registry.data.appending(path:token.uuidString + ".file-grant"))
                options["resources"] = .array([.string("attachments")])
                options["fileTokens"] = .object(["source":.id(token)])
            }
            if incoming { try MailAttachmentTests.output(&options,registry:registry,root:peer.root) }
            try state.saveBinding(.object(options),registry:registry)
            let source = try #require(state.bindings?.last)
            try state.saveBinding(.object(["installation":.id(installation),"area":.id(area.id),"kind":.string("view"),
                "entry":.string("fastmail"),"connector":.id(source.id)]),registry:registry)
            return (source, try #require(state.bindings?.last))
        }
        let account = try HostAccount.decode(#require(await service.store.snapshot().components.connections[id]))
        try await withThrowingTaskGroup(of: Void.self) { group in
            for _ in 0..<5 {
                group.addTask {
                    _ = try await OAuthCoordinator.current.credential(account, host: host, store:service.store, check:{})
                }
            }
            try await group.waitForAll()
        }
        #expect(try String(contentsOf:peer.root.appending(path:"renewals"),encoding:.utf8) == "1")
        #expect(source.id != page.id)
        if let workflow {
            return try await workflow(Inbox(service:service,source:source,page:page,device:remote.id,
                                            other:owner.id,delivery:delivery))
        }
        if let revoke {
            try await verifyMailBoundary(service, registry:registry, source:source, device:remote.id,
                                         account:account, delivery:delivery, revoke:revoke)
            return
        }
        if compose {
            try await exerciseCompose(peer,host:host,service:service,page:page,device:remote.id,delivery:delivery)
            return
        }
        func call(_ op: String, _ input: [String:CJ] = [:], key: UUID = UUID(), allow: Bool = true) async throws -> CJ {
            let reply = try await service.invokePage(.object(["action":.string(op == "approve" ? "approve" : "invoke"),
                "hostCapabilities":HostCapability.advertisement,"binding":.id(page.id),"version":.int(page.version),
                "area":.id(area.id),"operation":.string(op),"approval":.id(key),"allow":.bool(allow),
                "requestID":.id(key),"presentationVersion":.int(4),"readOnly":.bool(["folders","inbox"].contains(op)),
                "input":.object(input)]),device:remote.id,delivery:delivery)
            if reply["status"] == .string("waiting"), ["open","thread"].contains(op) {
                return try await call("approve",key:key)
            }
            return reply
        }
        if incoming {
            let row = try #require(try await call("inbox")["data"]?["items"]?.list.first)
            return try await MailAttachmentTests.exercise(service,page:page,device:remote.id,delivery:delivery,
                root:peer.root,row:row,name:"sample.txt",value:"attachment",
                swap:{ try peer.scenario("compose-file") },restore:{ try peer.scenario("compose-incoming") })
        }
        let boxes = try #require(try await call("folders")["data"]?["items"]?.list)
        #expect(boxes.count == 4)
        try peer.scenario("filtered")
        let filters: [String:CJ] = ["sender":.string("Alice"), "after":.string("2026-01-01"),
            "before":.string("2026-01-02"),"keyword":.string("Agenda"), "unread":.bool(true),
            "folder":.string(""),"cursor":.string("")]
        let inbox = try #require(try await call("inbox",filters)["data"])
        let row = try #require(inbox["items"]?.list.first)
        #expect(row["subject"] == .string("Agenda m0"))
        #expect(row["account"] == .string("Work"))
        #expect(inbox["items"]?.list.count == 50)
        var next = filters
        next["cursor"] = try #require(inbox["next"])
        #expect(try await call("inbox",next)["data"]?["items"]?.list.count == 1)
        try peer.scenario("conflict")
        await #expect(throws: ComponentAdapterError.conflict) { try await call("inbox",next) }
        next["sender"] = .string("Bob")
        await #expect(throws: ComponentAdapterError.denied) { try await call("inbox",next) }
        try peer.scenario("normal")
        let target = ["id":try #require(row["id"]), "version":try #require(row["version"])]
        #expect(try await call("thread",target)["data"]?["items"]?.list.count == 2)
        let preview = try #require(try await call("open",target)["data"]?["contentPreview"])
        let data = String(decoding: try JSONEncoder().encode(preview), as:UTF8.self)
        #expect(data.contains("Safe message"))
        #expect(!data.contains("tracker.example") && !data.contains("bad()"))
        await #expect(throws: ComponentAdapterError.conflict) {
            try await call("open",["id":try #require(row["id"]),"version":.string("old")])
        }
        let reads = try String(contentsOf:peer.root.appending(path:"calls"), encoding:.utf8)
        #expect(reads.split(separator:"\n").filter { $0 == "Body" }.count == 1)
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
        #expect(try !String(contentsOf:peer.root.appending(path:"calls"),encoding:.utf8).contains("/set"))
        try peer.scenario("mismatch")
        await #expect(throws: ComponentAdapterError.conflict) { try await approve("change",star) }
        try peer.scenario("denied")
        await #expect(throws:(any Error).self) { try await approve("change",star) }
        try peer.scenario("normal")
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
        let folders = try #require(try await call("folders")["data"]?["items"]?.list)
        await #expect(throws: ComponentAdapterError.denied) { try await approve("folderdelete",pin(folders[0])) }
        var rename = try pin(folders[3])
        rename["name"] = .string("Projects")
        let renamed = try await approve("folderrename",rename)
        #expect(renamed["name"] == .string("Projects"))
        try peer.scenario("notempty")
        let occupied = try #require(try await call("folders")["data"]?["items"]?.list.last)
        await #expect(throws: ComponentAdapterError.denied) { try await approve("folderdelete",pin(occupied)) }
        try peer.scenario("normal")
        #expect(try await approve("folderdelete",pin(renamed))["status"] == .string("verified"))
        try peer.scenario("lost")
        let lost = UUID()
        await #expect(throws: ComponentAdapterError.unknown) { try await approve("change",star,key:lost) }
        let calls = peer.root.appending(path:"calls")
        let before = try Data(contentsOf:calls)
        #expect(try await call("change",star,key:lost)["status"] == .string("unknown"))
        #expect(try Data(contentsOf:calls) == before)
        try peer.scenario("normal")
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
        #expect(history.filter { $0 == "Mailbox/changes" }.count == 2)
        #expect(history.filter { $0 == "Thread/changes" }.count == 2)
        #expect(history.filter { $0 == "Email/changes" }.count == 2)
        if statistics == nil {
            #expect(history.suffix(4).contains("Thread/get"))
            #expect(!history.suffix(4).contains("Email/get"))
        } else {
            #expect(history.suffix(6).contains("Thread/get"))
            #expect(history.suffix(2) == ["Email/query","Email/get"])
        }
        let complete = try await service.store.snapshot().components.checkpoint(rule)?.committed?.token
        #expect(complete != nil && complete != saved)
        try peer.scenario("broken")
        let failed = try await refresh()
        #expect(failed.syncIssue != nil)
        #expect(try await service.store.snapshot().components.checkpoint(rule)?.committed?.token == complete)
        if statistics != nil {
            let previous = try Data(contentsOf:calls)
            try await MailStatisticsTests.checkWidgets(service,registry:registry,source:source,
                device:remote.id,otherDevice:owner.id,delivery:delivery,rule:rule,stale:true,partial:true)
            #expect(try Data(contentsOf:calls) == previous)
        }
        if ProcessInfo.processInfo.environment["AIDES_TEST_EMAIL_ARCHIVE"] != nil {
            let widget = try await service.store.update { state in
                try state.saveBinding(.object(["installation":.id(installation),"area":.id(area.id),
                    "kind":.string("widget"),"entry":.string("fastmail"),"connector":.id(source.id)]),registry:registry)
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
        #expect(revoked["provider"] == .string("accepted"))
        let final = await service.store.snapshot()
        #expect(final.components.connections[id] == nil)
        #expect(final.components.sync?[rule] == nil)
        #expect(throws: ComponentAdapterError.unavailable) { try HostAccountVault(host:host).read(account) }
        await #expect(throws:(any Error).self) { try await call("inbox") }
    }

    private func fixture(_ routes: [ServiceRoute], compose: Bool) throws -> LocalImport {
        let manifest = #"""
        {"id":"demo","name":"Demo","schemaVersion":1,"minAidesVersion":"0.8.0","version":"1.0.0",
         "connectors":[{"id":"fastmail","name":"Source","entry":"connector/source.json"}],
         "views":[{"id":"fastmail","name":"Panel","entry":"views/panel.json","requires":["connector:fastmail"]}]}
        """#
        var operations = routes.map { route in
            let method = route.action == "refresh" ? "read" : route.action == "send" ? "create" : route.action
            let resource = route.requiresResource ? #""resources":["attachments"],"# : ""
            let capability = route.action == "refresh" ? "sync" : "service"
            let output = route.operation == "attachmentpreview" ?
                MailAttachmentTests.previewSchema : route.operation == "open" ? #""properties":{"title":{"type":"string"},"status":{"type":"string"},"contentPreview":{"type":"object","additionalProperties":true}},"# : ""
            return #"""
            {\#(resource)"id":"\#(route.operation)","name":"Test","effects":["\#(method)","outbound"],"availability":["\#(route.callers.sorted().last!)"],
            "connection":"fastmail","input":{"type":"object","additionalProperties":true},
            "output":{"type":"object",\#(output)"additionalProperties":true},
            "execution":{"adapter":"host","capability":"\#(capability)","action":"\#(route.action)","version":1,"profile":{"id":"fastmail"}}}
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
        {\#(resources)"connections":[{"id":"fastmail","origin":"https://api.fastmail.com"}],"operations":[\#(operations.joined(separator:","))]}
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
