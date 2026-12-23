#if DEBUG
import AidesCore
import AidesExecution
import Foundation
import Testing
@testable import AidesServer

struct OneDriveTests {
    struct Peer {
        let root: URL
        let transport: ServiceTransport

        func scenario(_ value: String) throws {
            try Data(value.utf8).write(to: root.appending(path: "scenario"))
        }
    }

    private func loopback(_ body: (Peer) async throws -> Void) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let server = Process(), pipe = Pipe()
        let script = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appending(path: "Fixtures/Transport/onedrive.py")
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
        #expect(throws:ComponentAdapterError.unavailable) { try OneDriveOAuth.profile(nil) }
        #expect(try OneDriveOAuth.requested(["drive.read"]) == ["Files.Read","User.Read","openid","offline_access"])
        #expect(try OneDriveOAuth.requested(["drive.read","drive.write"]).contains("Files.ReadWrite"))
        #expect(throws:ComponentAdapterError.denied) { try OneDriveOAuth.requested(["drive.upload"]) }
        try await loopback { peer in
            let provider = try OneDriveOAuth.profile(Self.client)
            let callback = try await OAuthCallback(provider:provider,expiry:.now + .seconds(30))
            defer { callback.close() }
            for subject in [Self.subject, "9188040d-6c67-4c5b-b112-36a304b66dad:A"] {
                try peer.scenario(subject == Self.subject ? "normal" : "personal")
                let account = try HostAccount.decode(.object(["id":.id(UUID()),"generation":.id(UUID()),
                    "workspace":.id(UUID()),"owner":.id(UUID()),"installation":.id(UUID()),
                    "entry":.string("onedrive"),"declaration":.string("onedrive"),"origin":.string(OutlookOAuth.origin),
                    "name":.string("Test"),"subject":.string(subject),"method":.string("oauth"),
                    "privateNetwork":.bool(false),"permissions":.array([.string("drive.read")])]))
                let (url, registration) = try await provider.begin(account,callback:callback,transport:peer.transport)
                #expect(url.absoluteString.contains("code_challenge_method=S256"))
                #expect(url.absoluteString.contains("Files.Read") && !url.absoluteString.contains("Mail.Send"))
                let grant = try await provider.exchange(.code("approved",callback),account:account,
                                                        registration:registration,transport:peer.transport)
                let refreshed = try await provider.exchange(.refresh(try #require(grant.refresh)),account:account,
                                                            registration:registration,transport:peer.transport)
                #expect(refreshed.refresh == "updated")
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
            let provider = try OneDriveOAuth.profile(Self.client)
            try await OAuthCoordinator.$current.withValue(OAuthCoordinator(providers:[provider],transport:peer.transport)) {
                try await exercise(peer)
            }
        }
    }

    private func exercise(_ peer: Peer) async throws {
        let delivery = ComponentDelivery(testHostHandler: {
            if $0.capability == "file" { return try await FileHost.execute($0) }
            if $0.capability == "sync" { return try await SyncHost.execute($0, transport:peer.transport) }
            return try await ServiceHost.execute($0,transport:peer.transport)
        })
        let host = try Host(environment:["AIDES_DATA_DIR":peer.root.appending(path:"workspace").path])
        let service = try await AidesService(host:host)
        let owner = PairedDevice(name:"Host"), remote = PairedDevice(name:"Remote")
        let area = Area(name:"Drive",icon:.book,sortOrder:0)
        let routes = OneDriveService.routes
        let archive: LocalImport
        if let path = ProcessInfo.processInfo.environment["AIDES_TEST_ONEDRIVE_ARCHIVE"] {
            archive = try ComponentArchive.unpack(Data(contentsOf:URL(filePath:path)))
        } else {
            archive = try fixture(routes)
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
        let names = routes.map(\.operation) + ["filelist"]
        let permissions = OneDriveOAuth.permissions
        let start = try await gateway.manage(.object(["action":.string("oauthBegin"),
            "workspaceID":.id(workspace), "revision":.int(initial.contextRevision ?? 0),
            "hostCapabilities":HostCapability.advertisement,"installation":.id(installation),
            "entry":.string("onedrive"),"origin":.string(OutlookOAuth.origin),
            "declaration":.string("onedrive"),"name":.string("Work"),"method":.string("oauth"),
            "subject":.string(Self.subject),"scopes":.array(permissions.map(CJ.string))]), device:owner.id,service:service)
        let items = try #require(URLComponents(string:start.field("authorization"))?.queryItems)
        let redirect = try #require(items.first(where: { $0.name == "redirect_uri" })?.value)
        let nonce = try #require(items.first(where: { $0.name == "state" })?.value)
        let callback = try #require(URL(string: redirect + "?code=approved&state=" + nonce))
        let (_, response) = try await URLSession(configuration:.ephemeral).data(from:callback)
        #expect((response as? HTTPURLResponse)?.statusCode == 200)
        let linked = try await gateway.manage(.object(["action":.string("oauthPoll"),
            "workspaceID":.id(workspace), "flow":try #require(start["flow"])]),device:owner.id,service:service)
        let id = try linked.identifier("connection")
        let (source,page) = try await service.store.update { state in
            var options: [String:CJ] = ["installation":.id(installation),"area":.id(area.id),"kind":.string("connector"),
                "entry":.string("onedrive"), "connection":.id(id), "operations":.array(names.map(CJ.string))]
            options["resources"] = .array([.string("D/F")])
            let folder = peer.root.appending(path:"downloads")
            try FileManager.default.createDirectory(at:folder,withIntermediateDirectories:false)
            let grant = try ComponentFileGrant(pin:ComponentFilePin.choose(folder,directory:true),actions:["create"],
                resource:"D/F",installation:installation.uuidString,area:area.id,entry:"onedrive",binding:nil)
            let token = UUID()
            try JSONEncoder().encode(grant).write(to:registry.data.appending(path:token.uuidString + ".file-grant"))
            options["fileTokens"] = .object(["output":.id(token)])
            try state.saveBinding(.object(options),registry:registry)
            let source = try #require(state.bindings?.last)
            try state.saveBinding(.object(["installation":.id(installation),"area":.id(area.id),"kind":.string("view"),
                "entry":.string("onedrive"),"connector":.id(source.id)]),registry:registry)
            return (source, try #require(state.bindings?.last))
        }
        let account = try HostAccount.decode(#require(await service.store.snapshot().components.connections[id]))
        func call(_ op: String, _ input: [String:CJ] = [:], key: UUID = UUID(), allow: Bool = true) async throws -> CJ {
            let reply = try await service.invokePage(.object(["action":.string(op == "approve" ? "approve" : "invoke"),
                "hostCapabilities":HostCapability.advertisement,"binding":.id(page.id),"version":.int(page.version),
                "area":.id(area.id),"operation":.string(op),"approval":.id(key),"allow":.bool(allow),
                "requestID":.id(key),"presentationVersion":.int(4),"readOnly":.bool(["browse","recent","filelist"].contains(op)),
                "input":.object(input)]),device:remote.id,delivery:delivery)
            if reply["status"] == .string("waiting"), ["details","versions","preview"].contains(op) {
                return try await call("approve",key:key)
            }
            return reply
        }
        let listing = try #require(try await call("browse")["data"])
        #expect(listing["status"] == .string("ok"))
        #expect(listing["items"]?.list.count == 2)
        let row = try #require(listing["items"]?.list.first)
        let target = ["id":try #require(row["id"]), "version":try #require(row["version"])]
        #expect(try await call("details",target)["data"]?["items"]?.list.first == row)
        #expect(try await call("versions",target)["data"]?["items"]?.list.first?["title"] == .string("1.0"))
        #expect(try await call("browse",["folder":.string("S"),"query":.string("NoTe")])["data"]?["items"]?.list.first?["id"] == .string("N"))
        try peer.scenario("repeat")
        #expect(try await call("browse")["data"]?["items"]?.list.count == 2)
        try peer.scenario("outside")
        let filtered = try #require(try await call("browse")["data"])
        #expect(filtered["status"] == .string("partial"))
        #expect(filtered["items"]?.list.count == 2)
        for input in [["folder":CJ.string("X")],["resource":.string("E/F")],["folder":.string("../E")]] {
            await #expect(throws:(any Error).self) { try await call("browse",input) }
        }
        try peer.scenario("limited")
        #expect(try await call("browse")["data"]?["status"] == .string("rateLimited"))
        try peer.scenario("restricted")
        #expect(try await call("browse")["data"]?["status"] == .string("restricted"))
        for scenario in ["root","badnext","account"] {
            try peer.scenario(scenario)
            await #expect(throws:(any Error).self) { try await call("browse") }
        }
        try peer.scenario("changed")
        await #expect(throws:ComponentAdapterError.conflict) { try await call("details",target) }
        try peer.scenario("normal")
        func approve(_ op: String, _ input: [String:CJ], key: UUID = UUID()) async throws -> CJ {
            #expect(try await call(op,input,key:key)["status"] == .string("waiting"))
            return try #require(try await call("approve",key:key)["data"])
        }
        try peer.scenario("spoof")
        await #expect(throws:ComponentAdapterError.denied) { try await call("preview",target) }
        try peer.scenario("expired")
        let preview = try #require(try await call("preview",target)["data"])
        #expect(preview["size"] == .int(4))
        #expect(!String(decoding:try JSONEncoder().encode(preview),as:UTF8.self).contains("synthetic"))
        let files = try #require(try await call("filelist")["data"])
        var save = target
        save["directory"] = files["directory"]
        save["name"] = .string("note.txt")
        save["resource"] = .string("D/F")
        let download = try await approve("download",save)
        #expect(download["items"]?.list.first?["status"] == .string("ok"))
        #expect(try Data(contentsOf:peer.root.appending(path:"downloads/note.txt")) == Data("test".utf8))
        await #expect(throws:ComponentAdapterError.conflict) { try await call("download",save) }
        try peer.scenario("normal")
        let mkdir = ["resource":CJ.string("D/F"),"name":.string("New"),"folderVersion":try #require(listing["version"])]
        let made = try await approve("mkdir",mkdir)
        #expect(made["status"] == .string("verified"))
        await #expect(throws:ComponentAdapterError.conflict) { try await approve("mkdir",mkdir) }
        var rename = target
        rename["resource"] = .string("D/F")
        rename["old"] = .string("note.txt")
        rename["name"] = .string("new.txt")
        try peer.scenario("race")
        await #expect(throws:ComponentAdapterError.conflict) { try await approve("rename",rename) }
        try peer.scenario("normal")
        let renamed = try await approve("rename",rename)
        #expect(renamed["items"]?.list.first?["title"] == .string("new.txt"))
        var move = rename
        move["name"] = nil
        move["old"] = .string("new.txt")
        move["version"] = renamed["version"]
        move["destination"] = .string("C")
        move["destinationVersion"] = made["version"]
        let moved = try await approve("move",move)
        #expect(moved["items"]?.list.first?["path"] == .string("C/T"))
        #expect(source.id != page.id)
        let revoked = try await gateway.manage(.object(["action":.string("disconnect"), "connection":.id(id),
            "revision":.int(await service.store.snapshot().contextRevision ?? 0)]),device:owner.id,service:service)
        #expect(revoked["local"] == .string("disconnected"))
        #expect(revoked["provider"] == .string("unsupported"))
        let final = await service.store.snapshot()
        #expect(final.components.connections[id] == nil)
        #expect(throws: ComponentAdapterError.unavailable) { try HostAccountVault(host:host).read(account) }
        await #expect(throws:(any Error).self) { try await call("browse") }
    }

    private func fixture(_ routes: [ServiceRoute]) throws -> LocalImport {
        let manifest = #"""
        {"id":"demo","name":"Demo","schemaVersion":1,"minAidesVersion":"0.8.0","version":"1.0.0",
         "connectors":[{"id":"onedrive","name":"Source","entry":"connector/source.json"}],
         "views":[{"id":"onedrive","name":"Panel","entry":"views/panel.json","requires":["connector:onedrive"]}]}
        """#
        var operations = routes.map { route in
            let method = route.action == "refresh" ? "read" : route.action
            let resource = route.requiresResource ? #""resources":["drive"],"# : ""
            let capability = route.action == "refresh" ? "sync" : "service"
            let output = route.operation == "preview" ? MailAttachmentTests.previewSchema : ""
            return #"""
            {\#(resource)"id":"\#(route.operation)","name":"Test","effects":["\#(method)","outbound"],"availability":["\#(route.action == "refresh" ? "automation" : "view")"],
            "connection":"onedrive","input":{"type":"object","additionalProperties":true},
            "output":{"type":"object",\#(output)"additionalProperties":true},
            "execution":{"adapter":"host","capability":"\#(capability)","action":"\#(route.action)","version":1,"profile":{"id":"onedrive"}}}
            """#
        }
        for (id, action) in [("filelist","list")] {
            operations.append(#"""
            {"id":"\#(id)","name":"File","resources":["drive"],"effects":["read"],"availability":["view"],
             "input":{"type":"object","additionalProperties":true},"output":{"type":"object","additionalProperties":true},
             "execution":{"adapter":"host","version":1,"capability":"file","action":"\#(action)"}}
            """#)
        }
        let resources = #""resources":[{"id":"drive","type":"directory"}],"#
        let body = #"""
        {\#(resources)"connections":[{"id":"onedrive","origin":"https://graph.microsoft.com"}],"operations":[\#(operations.joined(separator:","))]}
        """#
        let reads = ["browse","recent","filelist"]
        let sources = reads.map { #"{"id":"\#($0)","operation":"\#($0)"}"# }
        let actions = routes.filter { $0.callers.contains("view") && !reads.contains($0.operation) }
            .map { #"{"id":"\#($0.operation)","operation":"\#($0.operation)"}"# }
        let view = #"""
        {"title":"Panel","dataSources":[\#(sources.joined(separator:","))],"actions":[\#(actions.joined(separator:","))],
         "layout":[{"type":"text","text":"Drive"}]}
        """#
        return LocalImport(source:"test",files:["component.json":Data(manifest.utf8),
            "connector/source.json":Data(body.utf8),"views/panel.json":Data(view.utf8)])
    }
}
#endif
