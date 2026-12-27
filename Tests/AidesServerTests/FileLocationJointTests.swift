#if DEBUG
import AidesCore
import AidesExecution
import Foundation
import Testing
@testable import AidesServer

/// Five real package archives and three independent, local TLS services.
/// The Apple endpoint stands in for the interactive Mac, not its authority.
struct FileLocationJointTests {
    typealias Client = GoogleDriveLoginTests.Client

    @Test(.enabled(if:ProcessInfo.processInfo.environment["AIDES_JOINT_ARCHIVES"] != nil))
    func sixRootsTwoAreasAndIndependentPicker() async throws {
        let directory = URL(filePath:try #require(ProcessInfo.processInfo.environment["AIDES_JOINT_ARCHIVES"]))
        let archives = try FileManager.default.contentsOfDirectory(at:directory,includingPropertiesForKeys:nil)
        func archive(_ name:String) throws -> LocalImport {
            let file = try #require(archives.first { $0.lastPathComponent.hasPrefix(name+"-") && $0.pathExtension == "zip" })
            return try ComponentArchive.unpack(Data(contentsOf:file))
        }
        try await GmailTests().loopback { google in
            try google.scenario("drive")
            let review = GoogleDriveOAuthTests.human
            let auth = try OAuthCoordinator(providers:[GoogleDriveOAuth.profile(review)],transport:google.transport)
            try await GoogleDriveOAuth.$reviewed.withValue(review) {
                try await OAuthCoordinator.$current.withValue(auth) {
                    let client = try await Client(google.root,archive:archive("google-drive"))
                    let f = client.f
                    let registry = client.gateway.registry
                    // WebDAV now also declares Nextcloud. The legacy fixture
                    // installer cannot negotiate its service-group ABI.
                    let davID = try await WebDAVTests.install(archive("webdav"), service: f.service, device: f.owner.id)
                    let packages = try ["files","pdf"].map(archive)
                    let drive = try archive("onedrive")
                    let keys = try await f.service.store.update { state in
                        for item in packages { try registry.install(item,state:&state) }
                        try registry.installReviewedFixture(drive,id:"onedrive",state:&state)
                        let ids = try Dictionary(uniqueKeysWithValues:(state.installed ?? [:]).values.map {
                            ($0.manifest.id,try #require($0.installation))
                        })
                        try #require(ids["webdav"] == davID)
                        state.components.areaMembers = [f.area.id:ids.values.map(\.uuidString),
                            f.second.id:[try #require(ids["onedrive"]).uuidString]]
                        return ids
                    }
                    try await OneDriveTests().loopback { microsoft in
                        let files = try #require(keys["files"]), dav = try #require(keys["webdav"])
                        let googleID = try await client.connect(.view).identifier("connection")
                        _ = try await f.manage("googleDriveChoices",["workspaceID":.id(client.workspace),
                            "installation":.id(client.installation),"connection":.id(googleID),"area":.id(f.area.id),
                            "offset":.int(0),"selectedID":.string("Folder")],as:f.remote.id)
                        try await bind(f,client.installation,"googledrive",googleID,"Folder",area:f.area)
                        try await microsoftAccounts(f,try #require(keys["onedrive"]),peer:microsoft)
                        let account = try await f.manage("connect",[
                            "installation":.id(dav),"entry":.string("webdav"),"origin":.string(WebDAVService.origin),
                            "declaration":.string("webdav"),"name":.string("Reports"),"method":.string("appPassword"),
                            "subject":.string("test"),"secret":.string("fixture"),"scopes":.array([.string("dav.list")]),
                            "endpoint":.string("https://origin.test:8443/remote.php/dav/files/test/Work%20Space/")])
                        try await bind(f,dav,"webdav",try account.identifier("connection"),"dav",area:f.area)
                        let folder = google.root.appending(path:"Reports")
                        try FileReportComparisonTests.report("Local",at:folder)
                        _ = try await f.service.store.update { state in
                            try FileReportComparisonTests.bind(folder,label:"Local",state:&state,registry:registry,
                                installation:files.uuidString,area:f.area.id,entry:"files",view:"organizer",actions:["list"])
                        }
                        let mac = Mac(client:client)
                        try await mac.bind(files)
                        try await check(client,mac:mac,google:google,one:microsoft,keys:keys)
                        try await mac.bridge(.disconnect)
                    }
                }
            }
        }
    }

    private func bind(_ f:AccountFixture,_ installation:UUID,_ entry:String,_ connection:UUID,
                      _ resource:String,area:Area) async throws {
        let widget = entry == "onedrive" && area.id == f.area.id
        let operations = widget ? ["browse","recent"] : ["browse"]
        let raw: CJ = .object(["installation":.id(installation),"area":.id(area.id),"kind":.string("connector"),
            "entry":.string(entry),"connection":.id(connection),"resources":.array([.string(resource)]),
            "operations":.array(operations.map(CJ.string))])
        _ = try await f.manage("bind",["binding":raw],as:f.remote.id)
        let connector = try #require(await f.service.store.snapshot().bindings?.last)
        _ = try await f.manage("bind",["binding":.object(["installation":.id(installation),
            "area":.id(area.id),"kind":.string("view"),"entry":.string("files"),"connector":.id(connector.id)])])
        if widget {
            _ = try await f.manage("bind",["binding":.object(["installation":.id(installation),
                "area":.id(area.id),"kind":.string("widget"),"entry":.string("recent"),"connector":.id(connector.id)])])
        }
    }

    private func microsoftAccounts(_ f:AccountFixture,_ installation:UUID,peer:OneDriveTests.Peer) async throws {
        let auth = try OAuthCoordinator(providers:[OneDriveOAuth.profile(OneDriveTests.client)],transport:peer.transport)
        let workspace = try #require(await f.service.store.snapshot().workspaceID)
        try await OAuthCoordinator.$current.withValue(auth) {
            for (scenario,subject) in [("workspacePersonal","9188040d-6c67-4c5b-b112-36a304b66dad:A"),
                                       ("secondUser","22222222-2222-4222-8222-222222222222:B")] {
                try peer.scenario(scenario)
                let start = try await f.manage("oauthBegin",["workspaceID":.id(workspace),"installation":.id(installation),
                    "entry":.string("onedrive"),"origin":.string(OutlookOAuth.origin),"declaration":.string("onedrive"),
                    "name":.string("Reports"),"method":.string("oauth"),"subject":.string(subject),
                    "scopes":.array(OneDriveOAuth.permissions.map(CJ.string))])
                let params = try #require(URLComponents(string:start.field("authorization"))?.queryItems)
                let redirect = try #require(params.first { $0.name == "redirect_uri" }?.value)
                let nonce = try #require(params.first { $0.name == "state" }?.value)
                let callback = try #require(URL(string:redirect+"?code=approved&state="+nonce))
                try #require(callback.host == "127.0.0.1" && callback.scheme == "http")
                let (_,response) = try await URLSession(configuration:.ephemeral).data(from:callback)
                try #require((response as? HTTPURLResponse)?.statusCode == 200)
                let linked = try await OperationGateway(registry:ComponentRegistry(workspace:f.service.host.directory))
                    .manage(.object(["action":.string("oauthPoll"),"workspaceID":.id(workspace),
                        "flow":try #require(start["flow"])]),device:f.owner.id,service:f.service)
                let id = try linked.identifier("connection")
                try await bind(f,installation,"onedrive",id,"D/F",area:f.area)
                if scenario == "workspacePersonal" { try await bind(f,installation,"onedrive",id,"D/F",area:f.second) }
            }
            try peer.scenario("copy")
        }
    }

    private struct Mac {
        let client:Client
        let session = UUID()
        var f:AccountFixture { client.f }
        @discardableResult
        func bridge(_ action:AppleBridgeCall.Action,_ ticket:AppleBridgeReply? = nil,
                    result:AppleResult? = nil) async throws -> AppleBridgeReply {
            let caps = AppleCapabilities(os:"Test",version:"0.8.1",session:.interactive,services:[
                .init(profile:"apple.files",access:.limited,operations:["browse"])])
            return try await AppleBroker.shared.receive(.init(action,workspace:client.workspace,session:session,
                capabilities:action == .register ? caps : nil,ticket:ticket?.ticket,lease:ticket?.lease,result:result),
                from:f.owner.id,in:f.service.store)
        }

        func reply(_ operation:String,output:CJ) async throws {
            for _ in 0..<100 {
                let poll = try await bridge(.poll)
                if poll.ticket != nil {
                    let claim = try await bridge(.claim,poll)
                    let call = try #require(claim.invocation)
                    try #require(call.operation == operation && call.origin == f.remote.id && call.target == f.owner.id)
                    if operation == "browse" { #expect(call.resource == "only-on-target") }
                    try await bridge(.check,claim)
                    try await bridge(.complete,claim,result:.init(value:output))
                    return
                }
                try await Task.sleep(for:.milliseconds(20))
            }
            throw AppleFailure.timeout
        }

        func bind(_ installation:UUID) async throws {
            try await bridge(.register)
            let generation = try #require(await f.service.store.snapshot().installed?[installation.uuidString]?.generation)
            var raw: [String:CJ] = ["kind":.string("connector"),"entry":.string("device"),"installation":.id(installation),
                "area":.id(f.area.id),"operations":.array([.string("browse")]),"projects":.array([]),
                "eligible":.bool(false),"appleCloud":.bool(false),"enabled":.bool(true)]
            let start = try await f.manage("appleSelect",["workspaceID":.id(client.workspace),"target":.id(f.owner.id),
                "generation":.id(generation),"scope":.object(raw)],as:f.remote.id)
            let ticket = try start.identifier("ticket")
            try await reply("selectSource",output:.object(["label":.string("iCloud Drive"),
                                                            "resourceID":.string("only-on-target")]))
            for _ in 0..<60 {
                let result = try await client.call("applePoll",["ticket":.id(ticket)])
                if result["label"] == .string("iCloud Drive") { break }
                try await Task.sleep(for:.milliseconds(20))
            }
            raw["appleTicket"] = .id(ticket)
            _ = try await f.manage("bind",["binding":.object(raw)],as:f.remote.id)
            let source = try #require(await f.service.store.snapshot().bindings?.last)
            _ = try await f.manage("bind",["binding":.object(["installation":.id(installation),
                "area":.id(f.area.id),"kind":.string("view"),"entry":.string("locations"),"connector":.id(source.id)])])
        }

        func cloudItem() async throws {
            let row: CJ = .object(["name":.string("Report.pdf"),"id":.id(UUID()),"kind":.string("file"),
                "status":.string("cloudOnly"),"location":.string("iCloud"),"issue":.string("download"),
                "version":.string(String(repeating:"a",count:64))])
            try await reply("browse",output:.object(["items":.array([row]),"status":.string("ok"),
                "offset":.int(1),"more":.bool(false)]))
        }
    }

    private func check(_ client:Client,mac:Mac,google:GmailTests.Peer,one:OneDriveTests.Peer,
                       keys:[String:UUID]) async throws {
        let f = client.f, workspace = client.workspace
        let service = f.service, device = f.remote.id, area = f.area.id
        let root = google.root.appending(path:"dav")
        try LocalImport.makeDirectory(root)
        let process = Process(), pipe = Pipe()
        let script = URL(filePath:#filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appending(path:"Fixtures/Transport/webdav.py")
        process.executableURL = URL(filePath:"/usr/bin/python3")
        process.arguments = ["-I",script.path]
        process.currentDirectoryURL = root
        process.standardOutput = pipe
        try process.run()
        defer { stopLoopbackServer(process) }
        let line = String(decoding:pipe.fileHandleForReading.availableData,as:UTF8.self)
        let port = try #require(Int(line.trimmingCharacters(in:.whitespacesAndNewlines)))
        let dav = try ServiceTransport(loopbackTestAnchor:Data(contentsOf:root.appending(path:"ca.der")),port:port)
        let microsoft = try OAuthCoordinator(providers:[OneDriveOAuth.profile(OneDriveTests.client)],transport:one.transport)
        func browse(_ location:FileLocation) async throws -> FileLocationReply {
            let request = FileLocationRequest(workspace:workspace,area:location.reference.area,
                                               reference:location.reference,action:.browse)
            switch location.provider {
            case .host,.apple: return try await service.fileLocation(request,device:device)
            case .dropbox: throw ComponentAdapterError.denied // No Dropbox credential in this legacy fixture.
            case .webdav,.onedrive,.googledrive:
                let transport = location.provider == .webdav ? dav :
                    (location.provider == .onedrive ? one.transport : google.transport)
                let delivery = ComponentDelivery(testHostHandler:{ request in
                    try #require(request.profile == location.provider.rawValue && request.caller == "view")
                    return try await ServiceHost.execute(request,transport:transport)
                })
                let auth = location.provider == .onedrive ? microsoft : OAuthCoordinator.current
                return try await OAuthCoordinator.$current.withValue(auth) {
                    try await service.fileLocation(request,device:device,delivery:delivery)
                }
            }
        }
        func locations(_ id:UUID) async throws -> [FileLocation] {
            try await service.fileLocation(.init(workspace:workspace,area:id),device:device).locations
        }
        let all = try await locations(area)
        let single = try await locations(f.second.id)
        let pair = all.filter { $0.provider == .onedrive }
        try #require(all.count == 6 && Set(all.map(\.provider)) == Set<FileLocationProvider>([.apple,.host,.onedrive,.googledrive,.webdav]))
        try #require(Set(all.map(\.reference)).count == 6 && pair.count == 2)
        #expect(all.allSatisfy { $0.status == .available && $0.actions == [.browse] })
        #expect(pair[0].account != pair[1].account && pair[0].root != pair[1].root)
        try #require(single.count == 1 && single[0].provider == .onedrive)
        let json = String(decoding:try JSONEncoder().encode(all),as:UTF8.self)
        for secret in ["only-on-target",google.root.path,"origin.test","dav.list","D/F","22222222-2222"] {
            #expect(!json.contains(secret))
        }
        for source in all {
            await #expect(throws:ComponentAdapterError.denied) {
                try await service.fileLocation(.init(workspace:workspace,area:f.second.id,
                    reference:source.reference,action:.browse),device:device)
            }
        }
        let apple = try #require(all.first { $0.provider == .apple })
        let listing = Task { try await browse(apple) }
        defer { listing.cancel() }
        try await mac.cloudItem()
        let placeholder = try #require(try await listing.value.items.first)
        #expect(placeholder.status == "cloudOnly" && placeholder.issue == "download" && placeholder.actions.isEmpty)
        let local = try #require(all.first { $0.provider == .host })
        let item = try #require(try await browse(local).items.first)
        #expect(item.name == "Report.pdf" && item.actions.isEmpty)
        await #expect(throws:ComponentAdapterError.denied) {
            try await service.fileLocation(.init(workspace:workspace,area:area,reference:local.reference,
                action:.select,item:item.id,destination:local.reference.page.uuidString),device:device)
        }
        let drive = try #require(all.first { $0.provider == .googledrive })
        let googleItems = try await browse(drive)
        #expect(googleItems.items.contains { $0.name == "file.txt" && $0.actions.isEmpty })
        let webdav = try #require(all.first { $0.provider == .webdav })
        let davItems = try await browse(webdav)
        let child = try #require(davItems.items.first { $0.name == "子目录" })
        #expect(child.actions == [.browse])
        let a = try #require(try await browse(pair[0]).items.first { $0.name == "note.txt" })
        let b = try #require(try await browse(pair[1]).items.first { $0.name == "note.txt" })
        #expect(a.version != b.version && a.id != b.id)
        #expect(try await browse(single[0]).items.contains { $0.name == "note.txt" })
        for other in [pair[1],single[0],webdav,drive] {
            await #expect(throws:ComponentAdapterError.denied) {
                try await service.resolveFileLocation(other.reference,item:a.id,device:device)
            }
        }
        // Remove a whole service, retaining all other grants and both Areas.
        _ = try await f.manage("uninstall",["installation":.id(try #require(keys["webdav"]))],as:device)
        #expect(Set(try await locations(area).map(\.reference)) == Set(all.filter { $0 != webdav }.map(\.reference)))
        #expect(try await locations(f.second.id) == single)
        await #expect(throws:ComponentAdapterError.denied) {
            try await service.resolveFileLocation(webdav.reference,item:child.id,device:device)
        }
        #expect(!FileManager.default.fileExists(atPath:root.appending(path:"leak").path))
        _ = try await f.manage("uninstall",["installation":.id(try #require(keys["files"]))])
        #expect(Set(try await locations(area).map(\.reference)) == Set((pair+[drive]).map(\.reference)))
        #expect(try await locations(f.second.id) == single)
        await #expect(throws:ComponentAdapterError.denied) {
            try await service.resolveFileLocation(local.reference,item:item.id,device:device)
        }
        let reports = google.root.appending(path:"Independent")
        try FileReportComparisonTests.report("Independent",at:reports)
        _ = try await service.store.update { state in
            try FileReportComparisonTests.bind(reports,label:"Independent",state:&state,registry:client.gateway.registry,
                installation:try #require(keys["pdf"]).uuidString,area:area)
        }
        let pdf = try #require(try await locations(area).first { $0.provider == .host })
        let report = try #require(try await browse(pdf).items.first)
        #expect(report.name == "Report.pdf" && report.actions == [.select])
        let select = FileLocationRequest(workspace:workspace,area:area,reference:pdf.reference,
            action:.select,item:report.id,destination:pdf.reference.page.uuidString)
        await #expect(throws:ComponentAdapterError.denied) { try await service.fileLocation(select,device:f.owner.id) }
        let handle = try #require(try await service.fileLocation(select,device:device).selection)
        #expect(!handle.isEmpty && handle != report.id)
        _ = try await f.manage("remove",["binding":.id(pdf.reference.page)])
        await #expect(throws:ComponentAdapterError.denied) { try await service.fileLocation(select,device:device) }
        #expect(try await browse(drive).items.contains { $0.name == "file.txt" })
        #expect(try await browse(pair[0]).items.contains { $0.name == "note.txt" })
        try one.scenario("limited")
        let limited = try await browse(pair[1])
        #expect(limited.status == .unavailable && limited.items.isEmpty)
        #expect(try await browse(drive).items.contains { $0.name == "file.txt" })
        try one.scenario("copy")
        try await OAuthCoordinator.$current.withValue(microsoft) {
            try await checkPause(client,peer:one,roots:pair,second:single[0],google:drive,ticket:b.id)
        }
        _ = try await service.revoke(device,deviceID:f.owner.id)
        await #expect(throws:(any Error).self) { try await locations(area) }
        #expect(try await service.fileLocation(.init(workspace:workspace,area:area),device:f.owner.id).locations.count == 3)
    }

    private func checkPause(_ client:Client,peer:OneDriveTests.Peer,roots:[FileLocation],
                            second:FileLocation,google:FileLocation,ticket:String) async throws {
        let f = client.f, store = f.service.store, remote = f.remote.id, workspace = client.workspace
        let snapshot = await store.snapshot()
        let source = roots[1].reference.binding
        let id = try #require(snapshot.components.settings[source]?["connection"]?.uuid)
        let account = try #require(snapshot.accounts.links[id]?.account)
        let widget = try #require(snapshot.bindings?.first {
            $0.kind == .widget && snapshot.components.settings[$0.id]?["connector"] == .id(source)
        })
        func recent(_ operation:String = "recent", refreshed:Int? = nil) async throws -> CJ {
            let delivery = ComponentDelivery(testHostHandler:{ request in
                try #require(request.profile == "onedrive" && request.caller == "widget")
                return try await ServiceHost.execute(request,transport:peer.transport)
            })
            return try await f.service.invokePage(.object(["action":.string("invoke"),"binding":.id(widget.id),
                "version":.int(refreshed ?? widget.version),"area":.id(f.area.id),"operation":.string(operation),
                "requestID":.id(UUID()),"presentationVersion":.int(4),"readOnly":.bool(true),
                "hostCapabilities":HostCapability.advertisement,"input":.object([:])]),device:remote,delivery:delivery)
        }
        await #expect(throws: ComponentAdapterError.denied) { try await recent() }
        try await placeFirstBoundWidget(widget, on: f.service, as: remote)
        #expect(try await recent()["data"]?["items"]?.list.isEmpty == false)
        await #expect(throws:(any Error).self) { try await recent("browse") }
        for paused in [true,false] {
            let control: CJ = .object(["action":.string("pauseAccount"),"account":.id(account),"connection":.id(id),
                "workspaceID":.id(workspace),"paused":.bool(paused),"revision":.int(await store.snapshot().contextRevision ?? 0)])
            _ = try await client.gateway.manage(control,device:f.owner.id,service:f.service)
            let now = try await f.service.fileLocation(.init(workspace:workspace,area:f.area.id),device:remote).locations
            let updated = try #require(now.first { $0.reference.binding == source })
            #expect(updated.status == (paused ? .paused : .available))
            #expect(updated.actions.isEmpty == paused && updated.reference != roots[1].reference)
            #expect(now.contains(roots[0]) && now.contains(google))
            #expect(try await f.service.fileLocation(.init(workspace:workspace,area:f.second.id),
                device:remote).locations == [second])
            await #expect(throws:ComponentAdapterError.denied) {
                try await f.service.resolveFileLocation(roots[1].reference,item:ticket,device:remote)
            }
            if paused {
                await #expect(throws:(any Error).self) { try await recent() }
            } else {
                let fresh = try await store.snapshot().activeBinding(widget.id)
                #expect(fresh.version > widget.version)
                await #expect(throws:(any Error).self) { try await recent() }
                #expect(try await recent(refreshed:fresh.version)["data"]?["items"]?.list.isEmpty == false)
                await #expect(throws:ComponentAdapterError.denied) {
                    try await f.service.resolveFileLocation(updated.reference,item:ticket,device:remote)
                }
            }
        }
    }
}
#endif
