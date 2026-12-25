#if DEBUG
import AidesCore
import AidesExecution
import Foundation
import Testing
@testable import AidesServer

struct GmailTests {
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
            .appending(path: "Fixtures/Transport/gmail.py")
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

    static let client = "123-fixture.apps.googleusercontent.com"
    static let subject = "1234567890"

    @Test func identityRechecksTheLeaseAfterTLS() async throws {
        try await loopback { peer in
            let revoked: @Sendable () async throws -> Void = { throw ComponentAdapterError.conflict }
            await #expect(throws:ComponentAdapterError.conflict) {
                try await GmailOAuth.userInfo("unpublished",transport:peer.transport,beforeWrite:revoked)
            }
            await #expect(throws:ComponentAdapterError.conflict) {
                try await GmailAgentOAuth.identity("unpublished",transport:peer.transport,beforeWrite:revoked)
            }
        }
    }

    @Test func permissions() throws {
        #expect(GmailOAuth.installed == nil)
        #expect(!ServiceHost.adapters.flatMap { $0.routes }.contains { $0.profile == "gmail" })
        #expect(GmailService.routes.allSatisfy { $0.callers == ["view"] && $0.methods == ["oauth"] })
        #expect(!OAuthProvider.installed.contains { $0.id == "gmail" })
        let root = GmailOAuth.prefix
        #expect(try GmailOAuth.requested(["mail.send"]) == ["openid",root+"userinfo.email",root+"gmail.send"])
        #expect(try GmailOAuth.requested(["mail.draft","mail.send"]) == ["openid",root+"userinfo.email",root+"gmail.compose"])
        #expect(try GmailOAuth.requested(["mail.list"]) == ["openid",root+"gmail.readonly"])
        #expect(try GmailOAuth.requested(["mail.folderDelete"]) == ["openid",root+"gmail.labels"])
        #expect(try GmailOAuth.requested(GmailOAuth.permissions) == ["openid",root+"userinfo.email",root+"gmail.modify"])
        let read = try GmailOAuth.profile(Self.client,ceiling:["openid",root+"gmail.readonly"])
        #expect(read.scopes == ["mail.list","mail.body","mail.attachment"])
        let compose = try GmailOAuth.profile(Self.client,ceiling:["openid",root+"userinfo.email",root+"gmail.compose"])
        #expect(compose.scopes == ["mail.draft","mail.send"])
        #expect(throws:ComponentAdapterError.unavailable) {
            try GmailOAuth.profile(Self.client,ceiling:["openid",root+"gmail.compose"])
        }
        #expect(throws:ComponentAdapterError.unavailable) {
            try GmailOAuth.profile(Self.client,ceiling:["openid",root+"gmail.messages.readonly"])
        }
        for key in ["mail.agent","mail.cloud","mail.local","mail.sync"] {
            #expect(throws:ComponentAdapterError.denied) { try GmailOAuth.requested(["mail.list",key]) }
        }
    }

    @Test func mixedUseIsDenied() {
        let account = CJ.object(["entry":.string("gmail"),"declaration":.string("gmail"),"method":.string("oauth"),"origin":.string(GmailOAuth.origin)])
        func allowed(_ capability: String, _ id: String, _ profile: String = "gmail", automatic: Bool = false, callers:[String] = ["view"]) -> Bool {
            let execution: CJ = .object(["action":.string("read"),"adapter":.string("host"),"capability":.string(capability),
                                          "profile":.object(["id":.string(profile)])])
            let op: CJ = .object(["connection":.string("gmail"),"id":.string(id),"execution":execution,
                                   "availability":.array(callers.map(CJ.string))])
            return GmailService.allows(op,account:account,automatic:automatic)
        }
        #expect(allowed("service","inbox",automatic:true))
        for caller in ["agent","widget","script","automation"] {
            #expect(!allowed("service","inbox",callers:[caller]))
            #expect(!allowed("service","inbox",callers:["view",caller]))
        }
        #expect(!allowed("service","refresh"))
        #expect(!allowed("service","history",automatic:true))
        #expect(!allowed("service","compose",automatic:true))
        #expect(!allowed("service","find","gmailagent"))
        #expect(!allowed("service","send","fastmail"))
        #expect(!allowed("model","generate"))
        #expect(!allowed("file","write"))
        #expect(!allowed("sync","refresh"))
        let forbidden = Set(["find","extract","refresh","snapshot"])
        #expect(forbidden.isDisjoint(with:GmailService.routes.map(\.operation)))
    }

    @Test func delegated() async throws {
        try await loopback { peer in
            let provider = try GmailOAuth.profile(Self.client)
            let callback = try await OAuthCallback(provider:provider,expiry:.now + .seconds(30))
            defer { callback.close() }
            let account = try HostAccount.decode(.object(["id":.id(UUID()),"generation":.id(UUID()),
                "workspace":.id(UUID()),"owner":.id(UUID()),"installation":.id(UUID()),
                "entry":.string("gmail"),"declaration":.string("gmail"),"origin":.string(GmailOAuth.origin),
                "name":.string("Test"),"subject":.string(Self.subject),"method":.string("oauth"),
                "privateNetwork":.bool(false),"permissions":.array([.string("mail.list")])]))
            let (url, registration) = try await provider.begin(account,callback:callback,transport:peer.transport)
            #expect(url.absoluteString.contains("code_challenge_method=S256"))
            #expect(url.absoluteString.contains("gmail.readonly") && !url.absoluteString.contains("gmail.send"))
            let grant = try await provider.exchange(.code("approved",callback),account:account,
                                                   registration:registration,transport:peer.transport)
            let refreshed = try await provider.exchange(.refresh(try #require(grant.refresh)),account:account,
                                                       registration:registration,transport:peer.transport)
            #expect(refreshed.refresh == "initial")
            #expect(await GmailOAuth.withdrawRetired(refreshed,for:account,transport:peer.transport) == "accepted")
            var wrong = registration
            wrong.verifiedSubject = "not-this-account"
            let other = try HostAccountSecret(access:grant.access,refresh:grant.refresh,oauth:wrong)
            #expect(await GmailOAuth.withdrawRetired(other,for:account,transport:peer.transport) == "unconfirmed")
            let altered = OAuthRegistration(client:registration.client,profile:"wrong",standard:nil)
            let forged = try HostAccountSecret(access:grant.access,refresh:grant.refresh,oauth:altered)
            #expect(await GmailOAuth.withdrawRetired(forged,for:account,transport:peer.transport) == "unconfirmed")
            for scenario in ["denied","extra","account"] {
                try peer.scenario(scenario)
                await #expect(throws:ComponentAdapterError.denied) {
                    try await provider.exchange(.refresh("initial"),account:account,registration:registration,transport:peer.transport)
                }
            }
        }
    }

    @Test func workspace() async throws {
        try await loopback { peer in
            try peer.scenario("workspace")
            let provider = try GmailOAuth.profile(Self.client)
            try await OAuthCoordinator.$current.withValue(OAuthCoordinator(providers:[provider],transport:peer.transport)) {
                try await exercise(peer)
            }
        }
    }

    @Test func composeWorkspace() async throws {
        try await loopback { peer in
            try peer.scenario("workspace")
            let provider = try GmailOAuth.profile(Self.client)
            try await OAuthCoordinator.$current.withValue(OAuthCoordinator(providers:[provider],transport:peer.transport)) {
                try await exercise(peer,compose:true)
            }
        }
    }

    // Keep the provider-specific negative checks alongside the shared H1 path.
    private enum Incoming: ServiceAdapter {
        static let routes = GmailAttachmentService.routes
        static func execute(_ session: ServiceSession) async throws -> CJ {
            if session.route.operation == "attachments" {
                let mail = try GmailMail(session)
                let account = try session.principal()
                var fields = try #require(CJ.encoding(account).objectValue)
                fields["generation"] = .id(UUID())
                let alternate = try ServiceSession(session.request,route:session.route,transport:session.transport,
                    account:HostAccount.decode(.object(fields)),endpoint:session.endpoint())
                let token = try mail.input.field("id")
                #expect(throws:ComponentAdapterError.denied) {
                    try GmailMail(alternate).resolve("message",token) as String
                }
                fields["generation"] = .id(account.generation)
                fields["subject"] = .string("99999")
                let other = try ServiceSession(session.request,route:session.route,transport:session.transport,
                    account:HostAccount.decode(.object(fields)),endpoint:session.endpoint())
                #expect(throws:ComponentAdapterError.denied) {
                    try GmailMail(other).resolve("message",token) as String
                }
                return try await MailAttachmentService.execute(session)
            }
            let (ticket,pin) = try await MailAttachmentTicket.open(session)
            var fields = session.request.input.objectValue ?? [:]
            fields["attachment"] = .string(pin)
            let original = MailAttachmentService.derived(session,input:.object(fields),ticket:ticket)
            let falseSave = GmailService.route("attachmentsave",["mail.attachment"],["id","version","attachment"])
            let readOnly = try ServiceSession(original,route:falseSave,transport:session.transport,
                account:session.principal(),endpoint:session.endpoint())
            await #expect(throws:ComponentAdapterError.denied) {
                try await GmailService.attachmentBytes(readOnly)
            }
            return try await MailAttachmentService.execute(session)
        }
    }

    @Test func incoming() async throws {
        try await loopback { peer in
            try peer.scenario("workspace")
            let provider = try GmailOAuth.profile(Self.client)
            try await OAuthCoordinator.$current.withValue(OAuthCoordinator(providers:[provider],transport:peer.transport)) {
                try await exercise(peer,incoming:true)
            }
        }
    }

    private func exercise(_ peer: Peer, compose: Bool = false, incoming: Bool = false) async throws {
        let delivery = ComponentDelivery(testHostHandler: {
            if $0.capability == "file" { return try await FileHost.execute($0) }
            return try await ServiceHost.execute($0,adapters:[GmailService.self,Incoming.self],transport:peer.transport)
        })
        let host = try Host(environment:["AIDES_DATA_DIR":peer.root.appending(path:"workspace").path])
        let service = try await AidesService(host:host)
        let owner = PairedDevice(name:"Host"), remote = PairedDevice(name:"Remote")
        let area = Area(name:"Mail",icon:.book,sortOrder:0)

        let routes = GmailService.routes.filter { route in
            compose || !GmailService.composeRoutes.contains { $0.operation == route.operation }
        } + (incoming ? Incoming.routes : [])
        let archive: LocalImport
        if let path = incoming ? MailAttachmentTests.path : ProcessInfo.processInfo.environment["AIDES_TEST_GMAIL_ARCHIVE"] {
            archive = try ComponentArchive.unpack(Data(contentsOf:URL(filePath:path)))
        } else { archive = try fixture(routes,compose:compose) }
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
            var package = try #require(state.installed?.values.first)
            let id = try #require(package.installation)
            #expect(!GmailOAuth.trusted(package,installation:id))
            GmailInstallation.markFixtureTrusted(&package)
            #expect(GmailOAuth.trusted(package,installation:id))
            #expect(!GmailOAuth.trusted(package,installation:UUID()))
            state.installed?[package.storageKey] = package
            state.components.areaMembers = [area.id:[id.uuidString]]
            return id
        }
        let gateway = OperationGateway(registry:registry)
        let initial = await service.store.snapshot()
        let workspace = try #require(initial.workspaceID)
        let names = routes.map(\.operation) + (compose ? ["filelist","fileinspect"] : [])
        let permissions = Set(routes.flatMap(\.scopes))
        if !compose && !incoming {
            try await pairedSignIn(service,gateway:gateway,device:remote.id,owner:owner.id,
                                  installation:installation,workspace:workspace,peer:peer)
            try peer.scenario("workspace")
        }
        let start = try await gateway.manage(.object(["action":.string("oauthBegin"),
            "workspaceID":.id(workspace), "revision":.int(await service.store.snapshot().contextRevision ?? 0),
            "hostCapabilities":HostCapability.advertisement,"installation":.id(installation),
            "entry":.string("gmail"),"origin":.string(GmailOAuth.origin),
            "declaration":.string("gmail"),"name":.string("Work"),"method":.string("oauth"),
            "subject":.string(Self.subject),"scopes":.array(permissions.map(CJ.string))]), device:owner.id,service:service)
        let items = try #require(URLComponents(string:start.field("authorization"))?.queryItems)
        let redirect = try #require(items.first(where: { $0.name == "redirect_uri" })?.value)
        let nonce = try #require(items.first(where: { $0.name == "state" })?.value)
        let callback = try #require(URL(string: redirect + (compose ? "?code=compose&state=" : "?code=approved&state=") + nonce
            + "&iss=https%3A%2F%2Faccounts.google.com"))
        let (_, response) = try await URLSession(configuration:.ephemeral).data(from:callback)
        #expect((response as? HTTPURLResponse)?.statusCode == 200)
        let linked = try await gateway.manage(.object(["action":.string("oauthPoll"),
            "workspaceID":.id(workspace), "flow":try #require(start["flow"])]),device:owner.id,service:service)
        let id = try linked.identifier("connection")
        let (_,page) = try await service.store.update { state in
            var options: [String:CJ] = ["installation":.id(installation),"area":.id(area.id),"kind":.string("connector"),
                "entry":.string("gmail"), "connection":.id(id), "operations":.array(names.map(CJ.string))]

            if compose {
                let folder = peer.root.appending(path:"selected")
                try FileManager.default.createDirectory(at:folder,withIntermediateDirectories:false)
                try Data("safe bytes".utf8).write(to:folder.appending(path:"Agenda.txt"))
                let grant = ComponentFileGrant(pin:try ComponentFilePin.choose(folder,directory:true),actions:["list","read"],
                    resource:"attachments",installation:installation.uuidString,area:area.id,entry:"gmail",binding:nil)
                let token = UUID()
                try JSONEncoder().encode(grant).write(to: registry.data.appending(path:token.uuidString + ".file-grant"))
                options["resources"] = .array([.string("attachments")])
                options["fileTokens"] = .object(["source":.id(token)])
            }
            if incoming { try MailAttachmentTests.output(&options,registry:registry,root:peer.root) }
            try state.saveBinding(.object(options),registry:registry)
            let source = try #require(state.bindings?.last)
            try state.saveBinding(.object(["installation":.id(installation),"area":.id(area.id),"kind":.string("view"),
                "entry":.string("gmail"),"connector":.id(source.id)]),registry:registry)
            return (source, try #require(state.bindings?.last))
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
            if reply["status"] == .string("waiting"), ["open","thread","history","attachments","attachmentpreview"].contains(op) {
                return try await call("approve",key:key)
            }
            return reply
        }
        let boxes = try #require(try await call("folders")["data"]?["items"]?.list)

        #expect(boxes.count == 5)
        try peer.scenario("mismatch")
        await #expect(throws:ComponentAdapterError.conflict) { try await call("inbox") }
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
            if action == "trash" { #expect(receipt["folder"] == .string("TRASH")) }
            if action == "restore" { #expect(receipt["folder"] == .string("INBOX")) }
            current = try pin(receipt)
        }

        let first = try #require(try await call("history")["data"])
        #expect(first["rebuilt"] == .bool(true) && first["unread"] == .int(1))
        let original = ["cursor":try #require(first["cursor"])]
        try peer.scenario("repeat")
        await #expect(throws:ComponentAdapterError.limit) { try await call("history",original) }
        try peer.scenario("normal")
        let delta = try #require(try await call("history",original)["data"])
        #expect(delta["rebuilt"] == .bool(false) && delta["changed"] == .int(2))
        try peer.scenario("expired")
        #expect(try await call("history",["cursor":try #require(delta["cursor"])])["data"]?["rebuilt"] == .bool(true))
        await #expect(throws:ComponentAdapterError.denied) { try await call("history",["cursor":cursor]) }
        let renamed = try await approve("folderrename",pin(boxes[4]).merging(["name":.string("New")]) { _,v in v })
        #expect(renamed["name"] == .string("New"))
        await #expect(throws:ComponentAdapterError.conflict) { try await approve("folderdelete",pin(boxes[3])) }
        await #expect(throws:ComponentAdapterError.conflict) { try await approve("folderdelete",pin(boxes[0])) }
        #expect(try await approve("folderdelete",pin(renamed))["status"] == .string("verified"))

        try peer.scenario("forbidden")
        let refused = try #require(try await call("folders")["data"])
        #expect(refused == .object(["status":.string("restricted"),"items":.array([])]))
        try peer.scenario("rate")
        let limited = try #require(try await call("folders")["data"])
        #expect(limited["status"] == .string("rateLimited") && limited["retryAfter"] == .int(60))
        let recorded = try Data(contentsOf:peer.root.appending(path:"calls"))
        try peer.scenario("normal")
        #expect(try await call("inbox")["data"]?["status"] == .string("rateLimited"))
        #expect(try Data(contentsOf:peer.root.appending(path:"calls")) == recorded)
        let pending = UUID()
        let last = current.merging(["change":CJ.string("star")]) { $1 }
        #expect(try await call("change",last,key:pending)["status"] == .string("waiting"))
        let account = try HostAccount.decode(#require(await service.store.snapshot().components.connections[id]))
        let revoked = try await gateway.manage(.object(["action":.string("disconnect"),"connection":.id(id),
            "revision":.int(await service.store.snapshot().contextRevision ?? 0)]),device:owner.id,service:service)
        #expect(revoked["local"] == .string("disconnected") && revoked["provider"] == .string("accepted"))
        #expect(throws:ComponentAdapterError.unavailable) { try HostAccountVault(host:host).read(account) }
        let log = peer.root.appending(path:"calls")
        let activity = try Data(contentsOf:log)
        await #expect(throws:(any Error).self) { try await call("approve",key:pending) }
        await #expect(throws:(any Error).self) { try await call("history",original) }
        let reopened = try await AidesService(host:host)
        #expect(await reopened.store.snapshot().components.connections[id] == nil)
        #expect(try Data(contentsOf:log) == activity)
    }

    private func fixture(_ routes: [ServiceRoute], compose: Bool) throws -> LocalImport {
        let manifest = #"""
        {"id":"email","name":"Demo","schemaVersion":1,"minAidesVersion":"0.8.0","version":"1.0.0",
         "connectors":[{"id":"gmail","name":"Source","entry":"connector/source.json"}],
         "views":[{"id":"gmail","name":"Panel","entry":"views/panel.json","requires":["connector:gmail"]}]}
        """#
        var operations = routes.map { route in
            let method = route.action == "refresh" ? "read" : route.action == "send" ? "create" : route.action
            let resource = route.requiresResource ? #""resources":["attachments"],"# : ""
            let capability = route.action == "refresh" ? "sync" : "service"
            let output = route.operation == "attachmentpreview" ?
                MailAttachmentTests.previewSchema : route.operation == "open" ? #""properties":{"title":{"type":"string"},"status":{"type":"string"},"contentPreview":{"type":"object","additionalProperties":true}},"# : ""
            return #"""
            {\#(resource)"id":"\#(route.operation)","name":"Test","effects":["\#(method)","outbound"],"availability":["\#(route.callers.sorted().last!)"],
            "connection":"gmail","input":{"type":"object","additionalProperties":true},
            "output":{"type":"object",\#(output)"additionalProperties":true},
            "execution":{"adapter":"host","capability":"\#(capability)","action":"\#(route.action)","version":1,"profile":{"id":"gmail"}}}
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
        {\#(resources)"connections":[{"id":"gmail","origin":"https://gmail.googleapis.com"}],"operations":[\#(operations.joined(separator:","))]}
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
        let files = ["component.json":Data(manifest.utf8),"connector/source.json":Data(body.utf8),
                     "views/panel.json":Data(view.utf8)]
        return LocalImport(source:try TaskBasis.fingerprint(files),files:files)
    }
}
#endif
