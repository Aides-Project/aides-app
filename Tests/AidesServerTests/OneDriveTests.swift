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

    func loopback(_ body: (Peer) async throws -> Void) async throws {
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

    @Test func locationActionsRespectContentBudgets() throws {
        func item(_ name: String, size: Int?) throws -> Set<FileLocationAction> {
            var row: [String:CJ] = ["id":.string("T"),"title":.string(name),"type":.string("file"),
                "path":.string("T"),"version":.string("v1")]
            row["size"] = size.map(CJ.int)
            return try ResolvedLocationItem(row:.object(row),provider:.onedrive,folder:"",
                                             allowed:[.details,.preview,.read]).actions
        }
        #expect(try item("tiny.TXT",size:128 << 10) == [.details,.read,.preview])
        #expect(try item("large.txt",size:(128 << 10) + 1) == [.details,.read])
        #expect(try item("report.docx",size:FileCopyPlan.maximumBytes) == [.details,.read])
        #expect(try item("report.docx",size:FileCopyPlan.maximumBytes + 1) == [.details])
        #expect(try item("sheet.pdf",size:OneDrive.byteLimit) == [.details,.preview])
        #expect(try item("sheet.pdf",size:OneDrive.byteLimit + 1) == [.details])
        #expect(try item("missing.txt",size:nil) == [.details])
    }

    @Test func ticketIsolation() throws {
        let tenant = try OneDrive.tenant("https://sample-my.sharepoint.com/personal/test")
        #expect(try OneDrive.ticketHost("https://sample-my.sharepoint.com/download?ticket=temporary",
                                       upload:false,tenant:tenant) == "sample-my.sharepoint.com")
        for url in ["https://other.sharepoint.com/file","https://storage.files.1drv.com/file",
                    "https://sample-my.sharepoint.com.invalid/file","https://sample-my.sharepoint.com:444/file",
                    "https://sample-my.sharepoint.com/path/%2e%2e/file","https://name@sample-my.sharepoint.com/file"] {
            #expect(throws:(any Error).self) { try OneDrive.ticketHost(url,upload:false,tenant:tenant) }
        }
        #expect(throws:(any Error).self) {
            try OneDrive.ticketHost("https://storage.files.1drv.com/file",upload:true,tenant:nil)
        }
        #expect(throws:(any Error).self) {
            try OneDrive.ticketHost("https://other.sharepoint.com/file",upload:true,tenant:nil)
        }
        for op in ["preview","upload","download"] {
            let route = try #require(OneDriveService.routes.first(where:{ $0.operation == op }))
            #expect(route.callers == ["view"] && route.methods == ["oauth"] && route.requiresResource)
        }
        #expect(throws:ComponentAdapterError.denied) { try OneDriveOAuth.requested(["drive.read","mail.list"]) }
    }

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
                #expect(try String(contentsOf:peer.root.appending(path:"renewed-permission"),encoding:.utf8) == "read")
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

    @Test func copyAcrossAccounts() async throws {
        try await loopback { peer in
            try peer.scenario("workspacePersonal")
            let provider = try OneDriveOAuth.profile(Self.client)
            try await OAuthCoordinator.$current.withValue(OAuthCoordinator(providers:[provider],transport:peer.transport)) {
                try await FileCopyEndpoint.$transport.withValue(peer.transport) {
                    try await exercise(peer,copy:true)
                }
            }
        }
    }

    private func exercise(_ peer: Peer, copy: Bool = false) async throws {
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
        let names = routes.map(\.operation) + ["list","read"]
        let permissions = OneDriveOAuth.permissions
        func connect(_ subject: String) async throws -> UUID {
            let current = await service.store.snapshot()
            let start = try await gateway.manage(.object(["action":.string("oauthBegin"),
                "workspaceID":.id(workspace), "revision":.int(current.contextRevision ?? 0),
                "hostCapabilities":HostCapability.advertisement,"installation":.id(installation),
                "entry":.string("onedrive"),"origin":.string(OutlookOAuth.origin),
                "declaration":.string("onedrive"),"name":.string("Work"),"method":.string("oauth"),
                "subject":.string(subject),"scopes":.array(permissions.map(CJ.string))]), device:owner.id,service:service)
            let items = try #require(URLComponents(string:start.field("authorization"))?.queryItems)
            let redirect = try #require(items.first(where: { $0.name == "redirect_uri" })?.value)
            let nonce = try #require(items.first(where: { $0.name == "state" })?.value)
            let callback = try #require(URL(string: redirect + "?code=approved&state=" + nonce))
            let (_, response) = try await URLSession(configuration:.ephemeral).data(from:callback)
            #expect((response as? HTTPURLResponse)?.statusCode == 200)
            let linked = try await gateway.manage(.object(["action":.string("oauthPoll"),
                "workspaceID":.id(workspace), "flow":try #require(start["flow"])]),device:owner.id,service:service)
            return try linked.identifier("connection")
        }
        let id = try await connect(copy ? "9188040d-6c67-4c5b-b112-36a304b66dad:A" : Self.subject)
        try peer.scenario("secondUser")
        let second = try await connect("22222222-2222-4222-8222-222222222222:B")
        try peer.scenario(copy ? "copy" : "normal")
        #expect(id != second)
        let packaged = ProcessInfo.processInfo.environment["AIDES_TEST_ONEDRIVE_ARCHIVE"] != nil
        let (source,filesPage,transferPage,widget): (ComponentBinding, ComponentBinding, ComponentBinding, ComponentBinding?) = try await service.store.update { state in
            var options: [String:CJ] = ["installation":.id(installation),"area":.id(area.id),"kind":.string("connector"),
                "entry":.string("onedrive"), "connection":.id(id), "operations":.array(names.map(CJ.string))]
            options["resources"] = .array([.string("D/F")])
            if !copy {
                let folder = peer.root.appending(path:"downloads")
                try FileManager.default.createDirectory(at:folder,withIntermediateDirectories:false)
                let grant = try ComponentFileGrant(pin:ComponentFilePin.choose(folder,directory:true),actions:["create"],
                    resource:"D/F",installation:installation.uuidString,area:area.id,entry:"onedrive",binding:nil)
                let token = UUID()
                try JSONEncoder().encode(grant).write(to:registry.data.appending(path:token.uuidString + ".file-grant"))
                let uploads = peer.root.appending(path:"uploads")
                try FileManager.default.createDirectory(at:uploads,withIntermediateDirectories:false)
                for name in ["report.docx","second.docx"] {
                    try FileManager.default.copyItem(at:peer.root.appending(path:"report.docx"),to:uploads.appending(path:name))
                }
                let input = try ComponentFileGrant(pin:ComponentFilePin.choose(uploads,directory:true),actions:["list","read"],
                    resource:"D/F",installation:installation.uuidString,area:area.id,entry:"onedrive",binding:nil)
                let selected = UUID()
                try JSONEncoder().encode(input).write(to:registry.data.appending(path:selected.uuidString + ".file-grant"))
                options["fileTokens"] = .object(["output":.id(token),"source":.id(selected)])
            }
            try state.saveBinding(.object(options),registry:registry)
            let source = try #require(state.bindings?.last)
            func page(_ entry: String, _ kind: String = "view") throws -> ComponentBinding {
                try state.saveBinding(.object(["installation":.id(installation),"area":.id(area.id),"kind":.string(kind),
                    "entry":.string(entry),"connector":.id(source.id)]),registry:registry)
                return try #require(state.bindings?.last)
            }
            let files = try page(packaged ? "files" : "onedrive")
            return try (source,files,packaged ? page("transfer") : files,packaged ? page("recent","widget") : nil)
        }
        let account = try HostAccount.decode(#require(await service.store.snapshot().components.connections[id]))
        func call(_ op: String, _ input: [String:CJ] = [:], key: UUID = UUID(), allow: Bool = true,
                  on server: AidesService? = nil) async throws -> CJ {
            let instance = server ?? service
            var target = op
            if op == "approve" {
                target = await instance.store.snapshot().components.receipts[key]?["operation"]?.text ?? ""
            }
            let page = ["preview","download","list","read","upload"].contains(target) ? transferPage :
                (target == "recent" ? widget ?? filesPage : filesPage)
            let reply = try await instance.invokePage(.object(["action":.string(op == "approve" ? "approve" : "invoke"),
                "hostCapabilities":HostCapability.advertisement,"binding":.id(page.id),"version":.int(page.version),
                "area":.id(area.id),"operation":.string(op),"approval":.id(key),"allow":.bool(allow),
                "requestID":.id(key),"presentationVersion":.int(4),"readOnly":.bool(["browse","recent","list"].contains(op)),
                "input":.object(input)]),device:remote.id,delivery:delivery)
            if reply["status"] == .string("waiting"), ["details","versions","preview"].contains(op) {
                return try await call("approve",key:key,on:instance)
            }
            return reply
        }
        let listing = try #require(try await call("browse")["data"])
        #expect(listing["status"] == .string("ok"))
        #expect(listing["items"]?.list.count == 2)
        if copy {
            try await exerciseCopy(peer:peer, service:service, owner:owner.id, remote:remote.id,
                                   source:source, second:second, operations:names, listing:listing,
                                   files:filesPage.entry, transfer:transferPage.entry, delivery:delivery)
            return
        }
        if let widget {
            #expect(widget.kind == .widget)
            let recent = try #require(try await call("recent")["data"])
            #expect(recent["summary"]?.list.first?["resource"] == .string("D/F"))
            #expect(recent["items"]?.list.count == 2)
        }
        let row = try #require(listing["items"]?.list.first)
        let target = ["id":try #require(row["id"]), "version":try #require(row["version"])]
        #expect(try await call("details",target)["data"]?["items"]?.list.first == row)
        #expect(try await call("versions",target)["data"]?["items"]?.list.first?["title"] == .string("1.0"))
        #expect(try await call("browse",["folder":.string("S"),"query":.string("NoTe")])["data"]?["items"]?.list.first?["id"] == .string("N"))
        try peer.scenario("duplicateParent")
        await #expect(throws:ComponentAdapterError.invalid) { try await call("browse") }
        try peer.scenario("nested")
        let nested = try #require(try await call("browse",["folder":.string("S/G")])["data"])
        #expect(nested["status"] == .string("partial"))
        #expect(nested["items"]?.list.map { $0["id"] } == [.string("L")])
        try peer.scenario("movedAncestor")
        await #expect(throws:ComponentAdapterError.denied) {
            try await call("browse",["folder":.string("S/G")])
        }
        try peer.scenario("paged")
        let page = try #require(try await call("browse")["data"])
        #expect(page["items"]?.list.count == 100)
        let current = await service.store.snapshot()
        let browse = current.installed?[source.component]?.definition(source)?["operations"]?.list.first { $0["id"] == .string("browse") }
        if browse?["input"]?["properties"]?["offset"] != nil {
            #expect(page["next"] == .int(100))
            let last = try #require(try await call("browse",["offset":.int(100)])["data"])
            #expect(last["items"]?.list.count == 1 && last["next"] == nil)
            #expect(last["items"]?.list.first?["id"] == .string("Last"))
            await #expect(throws:(any Error).self) { try await call("browse",["offset":.int(-1)]) }
            await #expect(throws:(any Error).self) { try await call("browse",["offset":.int(102)]) }
        } else {
            #expect(page["next"] == nil && page["status"] == .string("partial"))
        }
        let search = try #require(try await call("browse",["query":.string("RESUME")])["data"])
        #expect(search["items"]?.list.count == 1 && search["next"] == nil)
        try peer.scenario("alternate")
        #expect(try await call("browse")["data"]?["items"]?.list.count == 2)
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
        for scenario in ["previewOversize", "previewUnsupported"] {
            try peer.scenario(scenario)
            let record = try #require(try await call("browse")["data"]?["items"]?.list.first)
            let selection = ["id":try #require(record["id"]), "version":try #require(record["version"])]
            await #expect(throws:(any Error).self) { try await call("preview",selection) }
            #expect(!FileManager.default.fileExists(atPath:peer.root.appending(path:"unexpected-ticket").path))
        }
        try peer.scenario("spoof")
        await #expect(throws:ComponentAdapterError.denied) { try await call("preview",target) }
        try peer.scenario("expired")
        let preview = try #require(try await call("preview",target)["data"])
        #expect(preview["size"] == .int(4))
        #expect(!String(decoding:try JSONEncoder().encode(preview),as:UTF8.self).contains("synthetic"))
        let files = try #require(try await call("list")["data"])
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
        func uploadInput(_ name: String) async throws -> [String:CJ] {
            let chosen = try #require(files["items"]?.list.first(where:{ $0["name"] == .string(name) }))
            let handle = try #require(chosen["handle"])
            let read = try #require(try await call("read",["handle":handle])["data"])
            return ["resource":.string("D/F"),"name":.string(name),"folderVersion":try #require(listing["version"]),
                    "handle":handle,"digest":try #require(read["digest"])]
        }
        let upload = try await uploadInput("report.docx")
        var mismatch = upload
        mismatch["digest"] = .string(String(repeating:"0",count:64))
        await #expect(throws:ComponentAdapterError.conflict) { try await approve("upload",mismatch) }
        let cancelled = UUID()
        #expect(try await call("upload",upload,key:cancelled)["status"] == .string("waiting"))
        _ = try await call("approve",key:cancelled,allow:false)
        let frames = peer.root.appending(path:"frames")
        #expect(!FileManager.default.fileExists(atPath:frames.path))
        try peer.scenario("late")
        await #expect(throws:ComponentAdapterError.conflict) { try await approve("upload",upload) }
        try peer.scenario("resume")
        let uploaded = try await approve("upload",upload)
        #expect(uploaded["status"] == .string("verified"))
        #expect(uploaded["digest"] == upload["digest"])
        #expect(try String(contentsOf:frames,encoding:.utf8) == "PUT\nPUT\nPUT\nGET\nPUT\n")
        var roundtrip = ["resource":CJ.string("D/F"),"id":.string("R"),"version":try #require(uploaded["version"])]
        #expect(try await call("details",roundtrip)["data"]?["items"] == uploaded["items"])
        roundtrip["directory"] = files["directory"]
        roundtrip["name"] = .string("report.docx")
        _ = try await approve("download",roundtrip)
        let report = try Data(contentsOf:peer.root.appending(path:"report.docx"))
        #expect(try Data(contentsOf:peer.root.appending(path:"downloads/report.docx")) == report)
        try peer.scenario("uncertain")
        let another = try await uploadInput("second.docx"), last = UUID()
        await #expect(throws:ComponentAdapterError.unknown) { try await approve("upload",another,key:last) }
        let history = try Data(contentsOf:frames)
        await #expect(throws:(any Error).self) { try await call("approve",key:last) }
        #expect(try await call("upload",another,key:last)["status"] == .string("unknown"))
        let recovered = try await AidesService(host:host)
        #expect(try await call("upload",another,key:last,on:recovered)["status"] == .string("unknown"))
        #expect(try Data(contentsOf:frames) == history)
        #expect(try await call("browse",["query":.string("second")])["data"]?["items"]?.list.count == 1)
        try peer.scenario("normal")
        _ = try await gateway.manage(.object([
            "action":.string("automate"), "revision":.int(await service.store.snapshot().contextRevision ?? 0),
            "hostCapabilities":HostCapability.advertisement,"binding":.id(source.id),"name":.string("Updates"),
            "operation":.string("refresh"),"network":.bool(true),"budget":.int(10),
            "trigger":.string("schedule"),"schedule":.string("14:00"),
            "input":.object(["resource":.string("D/F")]),"timeZone":.string("UTC")]),device:remote.id,service:service)
        let rule = try #require(await service.store.snapshot().components.rules.keys.first)
        let model = ModelGateway(host:host,store:service.store,chatGPT:service.chatGPT,
                                 localModels:service.localModels,client:ModelClient())
        func refresh() async throws -> AutomationRule {
            _ = try await service.triggerAutomation(.object(["action":.string("runRule"),
                "requestID":.id(UUID()),"rule":.id(rule)]),device:remote.id)
            try await service.automationTick(gateway:model,now:.now,delivery:delivery)
            let state = await service.store.snapshot()
            return try state.automation(#require(state.components.rules[rule]))
        }
        let first = try await refresh()
        #expect(first.status == .completed)
        #expect(first.result?["items"]?.list.count == 4)
        #expect(try await refresh().result?["items"] == first.result?["items"])
        let committed = try await service.store.snapshot().components.checkpoint(rule)?.committed
        #expect(committed?.token == "\"c1\"")
        try peer.scenario("badnext")
        let failed = try await refresh()
        #expect(failed.syncIssue == .conflict)
        let retry = try #require(failed.retryAfter)
        #expect(try await service.store.snapshot().components.checkpoint(rule)?.committed?.rows == committed?.rows)
        try peer.scenario("removed")
        try await service.automationTick(gateway:model,now:Date(timeIntervalSince1970:Double(retry+1)),delivery:delivery)
        let afterRetry = await service.store.snapshot()
        let refreshed = try afterRetry.automation(#require(afterRetry.components.rules[rule]))
        #expect(refreshed.status == .completed && refreshed.result?["items"]?.list.count == 3)
        #expect(try await service.store.snapshot().components.checkpoint(rule)?.committed?.token == "\"c2\"")
        // The same remote IDs, labels and tags in another account and Area
        // must not accept the first binding's pins, even after disconnection.
        let other = Area(name:"Other",icon:.book,sortOrder:1)
        let otherPage = try await service.store.update { state in
            state.app.areas.append(other)
            state.components.areaMembers?[other.id] = [installation.uuidString]
            let options: [String:CJ] = ["installation":.id(installation),"area":.id(other.id),"kind":.string("connector"),
                "entry":.string("onedrive"), "connection":.id(second), "operations":.array(names.map(CJ.string)),
                "resources":.array([.string("D/F")])]
            try state.saveBinding(.object(options),registry:registry)
            let binding = try #require(state.bindings?.last)
            try state.saveBinding(.object(["installation":.id(installation),"area":.id(other.id),"kind":.string("view"),
                "entry":.string(filesPage.entry),"connector":.id(binding.id)]),registry:registry)
            return try #require(state.bindings?.last)
        }
        func otherBrowse(on instance:AidesService? = nil) async throws -> CJ {
            try await (instance ?? service).invokePage(.object(["action":.string("invoke"),"area":.id(other.id),
                "binding":.id(otherPage.id),"version":.int(otherPage.version),"operation":.string("browse"),
                "requestID":.id(UUID()),"hostCapabilities":HostCapability.advertisement,
                "presentationVersion":.int(4),"readOnly":.bool(true),"input":.object([:])]),device:remote.id,delivery:delivery)
        }
        let otherListing = try #require(try await otherBrowse()["data"])
        #expect(otherListing["version"] != listing["version"])
        var wrong = mkdir
        wrong["folderVersion"] = otherListing["version"]
        wrong["name"] = .string("Rejected")
        await #expect(throws:ComponentAdapterError.conflict) { try await approve("mkdir",wrong) }
        let revoked = try await gateway.manage(.object(["action":.string("disconnect"), "connection":.id(id),
            "revision":.int(await service.store.snapshot().contextRevision ?? 0)]),device:owner.id,service:service)
        #expect(revoked["local"] == .string("disconnected"))
        #expect(revoked["provider"] == .string("unsupported"))
        let final = await service.store.snapshot()
        #expect(final.components.connections[id] == nil)
        #expect(final.components.sync?[rule] == nil)
        #expect(throws: ComponentAdapterError.unavailable) { try HostAccountVault(host:host).read(account) }
        await #expect(throws:(any Error).self) { try await call("browse") }
        let reopened = try await AidesService(host:host)
        #expect(await reopened.store.snapshot().components.connections[id] == nil)
        // Independent copies belong to the person who saved them. Neither
        // connection cleanup nor reopening the workspace may remove them.
        #expect(try Data(contentsOf:peer.root.appending(path:"downloads/note.txt")) == Data("test".utf8))
        #expect(try Data(contentsOf:peer.root.appending(path:"downloads/report.docx")) == report)
        await #expect(throws:(any Error).self) { try await call("browse",on:reopened) }
        #expect(try await otherBrowse(on:reopened)["data"]?["version"] == otherListing["version"])
        try await service.store.update { state in
            try state.saveBinding(.object(["installation":.id(installation),"area":.id(other.id),"kind":.string("view"),
                "entry":.string(otherPage.entry),"id":.id(otherPage.id),"version":.int(otherPage.version),
                "enabled":.bool(false)]),registry:registry)
        }
        let calls = peer.root.appending(path:"calls"), log = try Data(contentsOf:calls)
        await #expect(throws:(any Error).self) { try await otherBrowse() }
        #expect(try Data(contentsOf:calls) == log)
    }

    func fixture(_ routes: [ServiceRoute], component: String = "demo") throws -> LocalImport {
        let manifest = #"""
        {"id":"\#(component)","name":"Demo","schemaVersion":1,"minAidesVersion":"0.8.0","version":"1.0.0",
         "connectors":[{"id":"onedrive","name":"Source","entry":"connector/source.json"}],
         "views":[{"id":"onedrive","name":"Panel","entry":"views/panel.json","requires":["connector:onedrive"]}]}
        """#
        var operations = routes.map { route in
            let method = route.action == "refresh" ? "read" : route.action
            let resource = route.requiresResource ? #""resources":["drive"],"# : ""
            let capability = route.action == "refresh" ? "sync" : "service"
            let page = #"""
            "properties":{"resource":{"type":"string"},"folder":{"type":"string"},"query":{"type":"string"},
                          "offset":{"type":"integer","minimum":0,"maximum":10000}},
            """#
            let input = route.operation == "browse" ? page : ""
            let next = #"""
            "properties":{"resource":{"type":"string"},"folder":{"type":"string"},"version":{"type":"string"},
                          "summary":{"type":"array","items":{"type":"object","additionalProperties":true}},
                          "items":{"type":"array","items":{"type":"object","additionalProperties":true}},"status":{"type":"string"},
                          "source":{"type":"string"},"asOf":{"type":"string"},"retryAfter":{"type":"integer"},
                          "next":{"type":"integer","minimum":1,"maximum":10000}},
            """#
            let output = route.operation == "preview" ? MailAttachmentTests.previewSchema : (route.operation == "browse" ? next : "")
            return #"""
            {\#(resource)"id":"\#(route.operation)","name":"Test","effects":["\#(method)","outbound"],"availability":["\#(route.action == "refresh" ? "automation" : "view")"],
            "connection":"onedrive","input":{"type":"object",\#(input)"additionalProperties":true},
            "output":{"type":"object",\#(output)"additionalProperties":true},
            "execution":{"adapter":"host","capability":"\#(capability)","action":"\#(route.action)","version":1,"profile":{"id":"onedrive"}}}
            """#
        }
        for (id, action) in [("list","list"),("read","read")] {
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
        let reads = ["browse","recent","list"]
        let sources = reads.map { #"{"id":"\#($0)","operation":"\#($0)"}"# }
        var actions = routes.filter { $0.callers.contains("view") && !reads.contains($0.operation) }
            .map { #"{"id":"\#($0.operation)","operation":"\#($0.operation)"}"# }
        actions.append(#"{"id":"read","operation":"read"}"#)
        let view = #"""
        {"title":"Panel","dataSources":[\#(sources.joined(separator:","))],"actions":[\#(actions.joined(separator:","))],
         "layout":[{"type":"text","text":"Drive"}]}
        """#
        return LocalImport(source:"test",files:["component.json":Data(manifest.utf8),
            "connector/source.json":Data(body.utf8),"views/panel.json":Data(view.utf8)])
    }
}
#endif
