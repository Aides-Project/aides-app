#if DEBUG
import AidesCore
import AidesExecution
import Foundation
import Testing
import struct Vapor.Abort
@testable import AidesServer

struct WebDAVTests {
    /// Upgraded archives negotiate every declared host capability at install,
    /// even though this regression only exercises the original manual account.
    static func install(_ archive: LocalImport, service: AidesService, device: UUID) async throws -> UUID {
        let token = UUID()
        try archive.stage(in: service.host.directory, id: token)
        let registry = ComponentRegistry(workspace: service.host.directory, testImports: true)
        let before = await service.store.snapshot()
        let result = try await OperationGateway(registry: registry).manage(.object([
            "action": .string("install"), "token": .id(token), "revision": .int(before.contextRevision ?? 0),
            "hostCapabilities": HostCapability.advertisement
        ]), device: device, service: service)
        return try result.identifier("installation")
    }

    /// Exercise every manual surface in the supplied package. Also try its
    /// independent Nextcloud entries against the same manual binding.
    static func manualPages(_ entries: [ComponentEntry], source: ComponentBinding, kind: String,
                            state: ServerState, registry: ComponentRegistry) throws -> [ComponentEntry] {
        var pages = [ComponentEntry]()
        for page in entries {
            if page.requires == ["connector:nextcloud"] {
                var isolated = state
                let fields: CJ = .object(["installation": .string(source.component), "area": .id(source.area),
                    "kind": .string(kind), "entry": .string(page.id), "connector": .id(source.id)])
                do {
                    try isolated.saveBinding(fields, registry: registry)
                    Issue.record("Manual connection unexpectedly bound a Nextcloud \(kind)")
                } catch let error as Abort {
                    #expect(error.status.code == 403)
                }
            } else {
                #expect(page.requires?.contains("connector:" + source.entry) == true)
                pages.append(page)
            }
        }
        #expect(!pages.isEmpty)
        return pages
    }

    @Test func isolatedWorkspace() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let server = Process(), pipe = Pipe()
        let script = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appending(path: "Fixtures/Transport/webdav.py")
        server.executableURL = URL(filePath: "/usr/bin/python3")
        server.arguments = ["-I", script.path]
        server.currentDirectoryURL = root
        server.standardOutput = pipe
        server.standardError = FileHandle.nullDevice
        try server.run()
        defer { stopLoopbackServer(server) }
        let line = String(decoding: pipe.fileHandleForReading.availableData, as: UTF8.self)
        let port = try #require(Int(line.trimmingCharacters(in: .whitespacesAndNewlines)))
        let anchor = try Data(contentsOf: root.appending(path: "ca.der"))
        let transport = ServiceTransport(loopbackTestAnchor: anchor, port: port)
        let delivery = ComponentDelivery(testHostHandler: {
            if $0.capability == "file" { return try await FileHost.execute($0) }
            if $0.capability == "sync" { return try await SyncHost.execute($0, transport:transport) }
            return try await ServiceHost.execute($0, transport: transport)
        })
        let host = try Host(environment:["AIDES_DATA_DIR":root.appending(path:"workspace").path])
        let service = try await AidesService(host:host)
        let owner = PairedDevice(name:"Host"), remote = PairedDevice(name:"Remote")
        let area = Area(name:"Area",icon:.book,sortOrder:0)
        let second = Area(name:"Second",icon:.book,sortOrder:1)
        let manifest = #"""
        {"id":"davdemo","name":"Demo","schemaVersion":1,"minAidesVersion":"0.8.0","version":"1.0.0",
         "connectors":[{"id":"source","name":"Source","entry":"connector/source.json"}],
         "widgets":[{"id":"recent","name":"Recent","entry":"widgets/recent.json","requires":["connector:source"]}],
         "views":[{"id":"panel","name":"Panel","entry":"views/panel.json","requires":["connector:source"]}]}
        """#
        let path = ProcessInfo.processInfo.environment["AIDES_TEST_WEBDAV_ARCHIVE"]
        let supplied = try path.map { try ComponentArchive.unpack(Data(contentsOf:URL(filePath:$0))) }
        let connector = try supplied.map { archive in
            let (metadata, definitions) = try PackageContract(files: archive.files).validate()
            let path = try metadata.fixtureConnectorPath("webdav")
            return try #require(definitions[path])
        }
        let remotePreview = connector?["operations"]?.list.contains { $0["id"] == .string("previewfile") } ?? true
        let routes = WebDAVService.routes.filter { remotePreview || $0.operation != "previewfile" }
        let fileActions = ["filelist":"list","digest":"read","preview":"preview","save":"create"]
        let names = routes.map(\.operation) + fileActions.keys.sorted()
        let descriptors = routes.map { route in
            let action = route.action
            if action == "refresh" {
                return #"""
                {"id":"refresh","name":"Sync","effects":["read","outbound"],"availability":["automation"],
                 "connection":"webdav","resources":["item"],"input":{"type":"object","additionalProperties":true},
                 "output":{"type":"object","additionalProperties":true},
                 "execution":{"adapter":"host","capability":"sync","action":"refresh","version":1,"profile":{"id":"webdav"}}}
                """#
            }
            let schema = route.operation == "previewfile"
                ? #"{"type":"object","properties":{"name":{"type":"string"},"kind":{"type":"string"},"size":{"type":"integer"},"mediaType":{"type":"string"},"preview":{"type":"object","additionalProperties":true}},"additionalProperties":true}"#
                : #"{"type":"object","additionalProperties":true}"#
            let availability = route.callers.sorted().map { "\"" + $0 + "\"" }.joined(separator:",")
            return #"""
            {"id":"\#(route.operation)","name":"Test","effects":["\#(action)","outbound"],"availability":[\#(availability)],
             "connection":"webdav","resources":["item"],"input":{"type":"object","additionalProperties":true},
             "output":\#(schema),
             "execution":{"adapter":"host","capability":"service","action":"\#(action)","version":1,"profile":{"id":"webdav"}}}
            """#
        }
        let local = fileActions.map { operation, action in
            let effect = action == "create" ? "create" : "read"
            return #"""
            {"id":"\#(operation)","name":"Test","effects":["\#(effect)"],"availability":["view"],
             "resources":["item"],"input":{"type":"object","additionalProperties":true},
             "output":{"type":"object","additionalProperties":true},
             "execution":{"adapter":"host","capability":"file","action":"\#(action)","version":1}}
            """#
        }
        let body = #"""
        {"connections":[{"id":"webdav","origin":"https://webdav.invalid"}],"resources":[{"id":"item"}],
         "operations":[\#((descriptors + local).joined(separator:","))]}
        """#
        let sources = routes.filter { $0.action == "read" && !["download","previewfile"].contains($0.operation) }.map { #"{"id":"\#($0.operation)","operation":"\#($0.operation)"}"# }
        let actions = routes.filter { !["read","refresh"].contains($0.action) || ["download","previewfile"].contains($0.operation) }.map { #"{"id":"\#($0.operation)","operation":"\#($0.operation)"}"# }
        let view = #"""
        {"title":"Panel","dataSources":[{"id":"filelist","operation":"filelist"},\#(sources.joined(separator:","))],"actions":[{"id":"digest","operation":"digest"},{"id":"preview","operation":"preview"},{"id":"save","operation":"save"},\#(actions.joined(separator:","))],
         "layout":[{"type":"text","text":"WebDAV"}]}
        """#
        let widget = #"""
        {"title":"Recent","dataSources":[{"id":"snapshot","operation":"snapshot"}],
         "layout":[{"type":"text","text":"Recent"}]}
        """#
        let archive: LocalImport
        if let supplied { archive = supplied }
        else {
            archive = LocalImport(source:"test",files:["component.json":Data(manifest.utf8),
                "connector/source.json":Data(body.utf8),"views/panel.json":Data(view.utf8),"widgets/recent.json":Data(widget.utf8)])
        }
        let entry = path == nil ? "source" : "webdav"
        let registry = ComponentRegistry(workspace:host.directory)
        try await service.store.update { state in
            state.app.devices += [owner,remote]
            var profile = DeviceProfile(owner.id,alias:"Host",enabled:false)
            profile.verifiedHost = true
            state.devices = DeviceBoard()
            state.devices?.host = owner.id
            state.devices?.profiles = [profile]
            state.app.areas += [area, second]
            if state.workspaceID == nil { state.workspaceID = UUID() }
            state.contextRevision = state.contextRevision ?? 0
        }
        let installation = try await Self.install(archive, service: service, device: owner.id)
        try await service.store.update { state in
            state.components.areaMembers = [area.id:[installation.uuidString],second.id:[installation.uuidString]]
        }
        func manage(_ action: String, _ values: [String:CJ], as actorID:UUID? = nil) async throws -> CJ {
            var fields = values
            fields["action"] = .string(action)
            fields["hostCapabilities"] = HostCapability.advertisement
            fields["revision"] = .int(await service.store.snapshot().contextRevision ?? 0)
            return try await OperationGateway(registry:registry).manage(.object(fields),device:actorID ?? owner.id,service:service)
        }
        let endpoint = "https://origin.test:8443/remote.php/dav/files/test/Work%20Space/"
        func connect(_ url: String, scopes: [String] = ["dav.list"], subject:String = "test", secret:String = "fixture") async throws -> UUID {
            let connected = try await manage("connect", [
                "installation":.id(installation),"entry":.string(entry),"origin":.string(WebDAVService.origin),
                "declaration":.string("webdav"),"name":.string("Fixture"),"method":.string("appPassword"),
                "subject":.string(subject),"scopes":.array(scopes.map(CJ.string)),"secret":.string(secret),
                "endpoint":.string(url)])
            return try connected.identifier("connection")
        }
        for bad in ["http://origin.test","https://127.0.0.1","https://192.168.254.253",
                    "https://webdav.invalid",endpoint + "%2e%2e",endpoint + "%E2%80%AEspoof",endpoint + "%E2%80%8B"] {
            await #expect(throws: (any Error).self) { try await connect(bad) }
        }
        let id = try await connect(endpoint, scopes:Array(Set(routes.flatMap(\.scopes))) + ["dav.agent","dav.local","dav.cloud"])
        let inputDir = root.appending(path:"input")
        let outputDir = root.appending(path:"output")
        for directory in [inputDir,outputDir] { try FileManager.default.createDirectory(at:directory,withIntermediateDirectories:false) }
        let bytes = Data((0..<(1 << 19)).map { UInt8(truncatingIfNeeded:$0) })
        try bytes.write(to:inputDir.appending(path:"local.bin"))
        let pages = try await service.store.update { state -> [ComponentBinding] in
            func grant(_ url:URL, actions:Set<String>) throws -> CJ {
                let file = ComponentFileGrant(pin:try ComponentFilePin.choose(url,directory:true),actions:actions,
                    resource:"dav",installation:installation.uuidString,area:area.id,entry:entry,binding:nil)
                let token = UUID()
                try JSONEncoder().encode(file).write(to:registry.data.appending(path:token.uuidString + ".file-grant"))
                return .id(token)
            }
            try state.saveBinding(.object(["installation":.id(installation),"area":.id(area.id),"kind":.string("connector"),
                "fileTokens":.object(["source":try grant(inputDir,actions:["list","read"]),
                                      "output":try grant(outputDir,actions:["create"])]),
                "entry":.string(entry),"resources":.array([.string("dav")]),"connection":.id(id),
                "operations":.array(names.map(CJ.string))]),registry:registry)
            let source = try #require(state.bindings?.last)
            let views = try #require(state.installed?[installation.uuidString]?.manifest.views)
            return try Self.manualPages(views, source:source, kind:"view", state:state, registry:registry).map { panel in
                try state.saveBinding(.object(["installation":.id(installation),"area":.id(area.id),"kind":.string("view"),
                    "entry":.string(panel.id),"connector":.id(source.id)]),registry:registry)
                return try #require(state.bindings?.last)
            }
        }
        func call(_ name: String, _ input: [String:CJ] = [:], key: UUID = UUID(), allow: Bool = true,
                  on server: AidesService? = nil, group:[ComponentBinding]? = nil) async throws -> CJ {
            let instance = server ?? service
            let pages = group ?? pages
            let state = await instance.store.snapshot()
            let page: ComponentBinding
            if name == "approve" {
                let pageID = state.components.receipts[key]?["page"]?.uuid
                page = try #require(pages.first { $0.id == pageID })
            } else {
                page = try #require(pages.first { page in
                    let definition = state.installed?[page.component]?.definition(page)
                    return ["actions","dataSources"].contains { field in
                        definition?[field]?.list.contains { $0["operation"] == .string(name) } == true
                    }
                })
            }
            let auto = state.installed?[page.component]?.definition(page)?["dataSources"]?.list.contains {
                $0["operation"] == .string(name)
            } == true
            let reply = try await instance.invokePage(.object(["action":.string(name == "approve" ? "approve" : "invoke"),
                "hostCapabilities":HostCapability.advertisement,"binding":.id(page.id),"version":.int(page.version),
                "area":.id(page.area),"operation":.string(name),"approval":.id(key),"allow":.bool(allow),
                "requestID":.id(key),"presentationVersion":.int(4),"readOnly":.bool(auto),
                "input":.object(input)]),device:remote.id,delivery:delivery)
            if reply["status"] == .string("waiting"), routes.contains(where: { $0.operation == name && $0.action == "read" }) {
                return try await call("approve",key:key,on:server,group:group)
            }
            return reply
        }
        let calls = root.appending(path:"calls")
        for input in [["path":"../private"],["path":"https://elsewhere.test/"],["resource":"other"],["depth":"infinity"]] {
            await #expect(throws:(any Error).self) { try await call("browse",input.mapValues(CJ.string)) }
        }
        #expect(!FileManager.default.fileExists(atPath:calls.path))
        let methods = try await call("capabilities")
        #expect(methods["data"]?["methods"] == .string("PROPFIND, GET, PUT, MKCOL, MOVE, COPY"))
        #expect(methods["data"]?["summary"]?.list.first?["methods"] == methods["data"]?["methods"])
        let listing = try await call("browse", ["path":.string("")])
        #expect(listing["data"]?["items"]?.list.count == 2)
        #expect(try await call("browse", ["path":.string("missing")])["data"]?["status"] == .string("unavailable"))
        let browseSchema = connector?["operations"]?.list.first { $0["id"] == .string("browse") }?["output"]
        let offline = try await call("browse",["path":.string("offline")])
        let supportsOffline = browseSchema?["properties"]?["status"]?["enum"]?.strings.contains("offline") == true
        #expect(offline["data"]?["status"] == .string(supportsOffline ? "offline" : "unavailable"))
        #expect(offline["data"]?["summary"]?.list.first?["status"] == offline["data"]?["status"])
        let firstPage = try await call("browse",["path":.string("paged")])
        #expect(firstPage["data"]?["items"]?.list.count == 50)
        #expect(firstPage["data"]?["summary"]?.list.first?["next"] == .int(50))
        let nextPage = try await call("browse",["path":.string("paged"),"offset":.int(50)])
        #expect(nextPage["data"]?["items"]?.list.count == 5)
        #expect(nextPage["data"]?["items"]?.list.first?["name"] == .string("report-50"))
        #expect(nextPage["data"]?["next"] == nil)
        let nested = try await call("browse", ["path":.string("子目录")])
        #expect(nested["data"]?["status"] == .string("partial"))
        #expect(nested["data"]?["items"]?.list.contains { $0["code"] == .int(403) } == true)
        let item = try await call("inspect", ["path":.string("子目录/图 100%.txt")])
        #expect(item["data"]?["items"]?.list.first?["etag"] == .string("\"version-1\""))
        #expect(try await call("browse", ["path":.string("busy")])["data"]?["retryAfter"] == .int(17))
        #expect(try await call("browse", ["path":.string("forbidden")])["data"]?["status"] == .string("restricted"))
        await #expect(throws:(any Error).self) { try await call("browse", ["path":.string("redirect")]) }
        await #expect(throws:(any Error).self) { try await call("browse", ["path":.string("malice")]) }
        for path in ["no-tag/hidden.txt", "alias/hidden.txt"] {
            await #expect(throws:ComponentAdapterError.denied) {
                try await call("inspect",["path":.string(path)])
            }
        }
        let inspected = try String(contentsOf:calls,encoding:.utf8)
        #expect(inspected.contains("PROPFIND \nPROPFIND 子目录\nPROPFIND 子目录/图 100%.txt\n"))
        #expect(!inspected.contains("hidden.txt"))
        let who = try #require(await service.store.snapshot().workspaceID)
        let visible = try await service.fileLocation(.init(workspace:who,area:area.id),device:remote.id)
        let location = try #require(visible.locations.first { $0.provider == .webdav })
        #expect(location.actions.contains(.preview) == remotePreview)
        let listingRequest = FileLocationRequest(workspace:who,area:area.id,reference:location.id,action:.browse)
        let rootRows = try await service.fileLocation(listingRequest,device:remote.id,delivery:delivery)
        let folderRow = try #require(rootRows.items.first { $0.kind == "folder" })
        let noTagRow = try #require(rootRows.items.first { $0.name == "no-tag" })
        #expect(noTagRow.actions.isDisjoint(with:[.preview,.read,.move,.rename]))
        let search = FileLocationRequest(workspace:who,area:area.id,reference:location.id,action:.browse,
                                         item:folderRow.id,query:".TXT")
        let found = try await service.fileLocation(search,device:remote.id,delivery:delivery)
        #expect(found.status == .partial && found.items.count == 1)
        let report = try #require(found.items.first)
        #expect(report.name == "图 100%.txt" && report.actions.contains(.preview) == remotePreview)
        func requestPreview(_ item:String, as device:UUID, id:UUID = UUID()) async throws -> FileLocationReply {
            try await service.fileLocation(.init(workspace:who,area:area.id,reference:location.id,
                action:.preview,item:item,offset:1,requestID:id),device:device,delivery:delivery)
        }
        for bad in [noTagRow.id,folderRow.id] {
            await #expect(throws:ComponentAdapterError.denied) { try await requestPreview(bad,as:remote.id) }
        }
        await #expect(throws:ComponentAdapterError.denied) { try await requestPreview(report.id,as:owner.id) }
        if remotePreview {
            let initially = try Data(contentsOf:calls)
            let rejected = try await requestPreview(report.id,as:remote.id)
            #expect(rejected.status == .waiting && rejected.approvalPage == location.id.page)
            let deniedID = try #require(rejected.approval)
            #expect(try await call("approve",key:deniedID,allow:false)["status"] == .string("denied"))
            #expect(try Data(contentsOf:calls) == initially)
            // Even if the listing is valid, a redirect or a change after GET
            // must never return a preview or a reusable download handle.
            for mode in ["redirect-get","change-after-get","normal"] {
                let flag = root.appending(path:mode)
                try Data().write(to:flag)
                let pending = try await requestPreview(report.id,as:remote.id)
                let key = try #require(pending.approval)
                switch mode {
                case "redirect-get":
                    await #expect(throws:(any Error).self) { try await call("approve",key:key) }
                case "change-after-get":
                    await #expect(throws:ComponentAdapterError.conflict) { try await call("approve",key:key) }
                default:
                    let accepted = try await call("approve",key:key)
                    #expect(accepted["data"]?["preview"]?["text"] == .string("example"))
                    #expect(accepted["data"]?["file"] == nil && accepted["data"]?["handle"] == nil)
                }
                try FileManager.default.removeItem(at:flag)
            }
        } else {
            await #expect(throws:ComponentAdapterError.denied) { try await requestPreview(report.id,as:remote.id) }
        }
        if remotePreview {
            let selection: [String:CJ] = ["path":.string("子目录/图 100%.txt"),"etag":.string("\"version-1\""),"page":.int(1)]
            let preview = try await call("previewfile",selection)
            let output = try #require(preview["data"]?.objectValue)
            #expect(Set(output.keys) == ["name","kind","size","mediaType","preview"])
            #expect(output["preview"]?["text"] == .string("example"))
            for tag in ["W/\"weak\"","\"stale\""] {
                var stale = selection
                stale["etag"] = .string(tag)
                await #expect(throws:ComponentAdapterError.conflict) { try await call("previewfile",stale) }
            }
            var badPage = selection
            badPage["page"] = .int(501)
            await #expect(throws:(any Error).self) { try await call("previewfile",badPage) }
        }
        let localFiles = try await call("filelist")
        let token = try #require(localFiles["data"]?["items"]?.list.first?["handle"])
        let directory = try #require(localFiles["data"]?["directory"])
        let upload: [String:CJ] = ["path":.string("remote.bin"),"handle":token]
        let denied = UUID()
        #expect(try await call("upload",upload,key:denied)["status"] == .string("waiting"))
        #expect(try await call("approve",key:denied,allow:false)["status"] == .string("denied"))
        #expect(try !String(contentsOf:calls,encoding:.utf8).contains("PUT"))
        let digest = ComponentAdapterHost.digest(bytes)
        #expect(try await call("digest",["handle":token])["data"]?["digest"] == .string(digest))
        let create = UUID()
        let summary = try await call("upload",upload,key:create)
        #expect(summary["review"]?["arguments"]?.text.contains(digest) == true)
        let uploaded = try await call("approve",key:create)
        #expect(uploaded["data"]?["digest"] == .string(digest))
        let download = try await call("download",["path":.string("remote.bin"),"etag":.string("\"version-1\"")])
        #expect(download["data"]?["summary"]?.list.first?["file"] == nil)
        #expect(uploaded["data"]?["summary"]?.list.first?["digest"] == .string(digest))
        let staged = try #require(download["data"]?["file"])
        #expect(staged["digest"] == .string(digest))
        let save = UUID()
        #expect(try await call("save",["directory":directory,"name":.string("copy.bin"),"handle":staged],key:save)["status"] == .string("waiting"))
        #expect(try await call("approve",key:save)["status"] == .string("ok"))
        #expect(try Data(contentsOf:outputDir.appending(path:"copy.bin")) == bytes)
        let text = try await call("download",["path":.string("子目录/图 100%.txt")])
        let textFile = try #require(text["data"]?["file"])
        #expect(try await call("preview",["handle":textFile])["data"]?["preview"] != nil)
        let replacement: [String:CJ] = ["path":.string("remote.bin"),"handle":token,"etag":.string("\"version-1\"")]
        let replace = UUID()
        #expect(try await call("replace",replacement,key:replace)["status"] == .string("waiting"))
        #expect(try await call("approve",key:replace)["data"]?["status"] == .string("verified"))
        let ignores = root.appending(path:"ignores-condition")
        try Data().write(to:ignores)
        let unsafe = UUID()
        #expect(try await call("replace",replacement,key:unsafe)["status"] == .string("waiting"))
        await #expect(throws:ComponentAdapterError.conflict) { try await call("approve",key:unsafe) }
        try FileManager.default.removeItem(at:ignores)
        #expect(try String(contentsOf:calls,encoding:.utf8).components(separatedBy:"PUT remote.bin\n").count == 3)
        let noTag = try await call("download",["path":.string("no-tag"),"etag":.string("")])
        #expect(noTag["data"]?["file"]?["size"] == .int(3))
        var bad = replacement
        bad["path"] = .string("no-tag")
        let refused = UUID()
        #expect(try await call("replace",bad,key:refused)["status"] == .string("waiting"))
        await #expect(throws:ComponentAdapterError.conflict) { try await call("approve",key:refused) }
        for (path,error) in [("race.bin",ComponentAdapterError.conflict),("lost.bin",.unknown),("different.bin",.unknown)] {
            let key = UUID()
            let proposal: [String:CJ] = ["path":.string(path),"handle":token]
            #expect(try await call("upload",proposal,key:key)["status"] == .string("waiting"))
            await #expect(throws:error) { try await call("approve",key:key) }
            #expect(try await call("upload",proposal,key:key)["status"] == .string(error == .conflict ? "failed":"unknown"))
            let log = try String(contentsOf:calls,encoding:.utf8)
            #expect(log.components(separatedBy:"PUT " + path + "\n").count == 2)
            if error == .unknown {
                let reopened = try await AidesService(host:host)
                #expect(try await call("upload",proposal,key:key,on:reopened)["status"] == .string("unknown"))
                #expect(try String(contentsOf:calls,encoding:.utf8) == log)
            }
        }
        #expect(try await call("inspect",["path":.string("lost.bin")])["data"]?["status"] == .string("ok"))
        let folder = UUID()
        #expect(try await call("mkdir",["path":.string("归档")],key:folder)["status"] == .string("waiting"))
        #expect(try await call("approve",key:folder)["data"]?["status"] == .string("verified"))
        let etag = CJ.string("\"version-1\"")
        for target in ["https://download.test/stolen","../secret","/other","work/%2e%2e/leak"] {
            await #expect(throws:ComponentAdapterError.invalid) {
                try await call("move",["path":.string("remote.bin"),"destination":.string(target),"etag":etag])
            }
        }
        let copy = UUID()
        let target = CJ.string("归档/副本 %.bin")
        let copied = try await call("copy",["path":.string("remote.bin"),"destination":target,"etag":etag],key:copy)
        #expect(copied["review"]?["arguments"]?.text.contains("Overwrite F") == true)
        #expect(try await call("approve",key:copy)["data"]?["path"] == target)
        for (name,outcome) in [("remote.bin",ComponentAdapterError.conflict),("conflict.bin",.conflict),("unknown.bin",.unknown)] {
            let key = UUID()
            #expect(try await call("move",["path":target,"destination":.string(name),"etag":etag],key:key)["status"] == .string("waiting"))
            await #expect(throws:outcome) { try await call("approve",key:key) }
        }
        let missing = UUID()
        let disappeared: [String:CJ] = ["path":.string("vanished.bin"),"destination":.string("other.bin"),"etag":etag]
        #expect(try await call("move",disappeared,key:missing)["status"] == .string("waiting"))
        await #expect(throws:ComponentAdapterError.conflict) { try await call("approve",key:missing) }
        #expect(try await call("move",disappeared,key:missing)["status"] == .string("failed"))
        #expect(try !String(contentsOf:calls,encoding:.utf8).contains("MOVE vanished.bin"))
        let move = UUID()
        #expect(try await call("move",["path":target,"destination":.string("moved.bin"),"etag":etag],key:move)["status"] == .string("waiting"))
        #expect(try await call("approve",key:move)["data"]?["status"] == .string("verified"))
        #expect(try await call("inspect",["path":target])["data"]?["status"] == .string("empty"))
        #expect(try await call("download",["path":.string("moved.bin")])["data"]?["file"]?["digest"] == .string(digest))

        let state = await service.store.snapshot()
        let source = try state.pageConnector(#require(pages.first))
        let widgetPage = try await service.store.update { state in
            let widgets = try #require(state.installed?[installation.uuidString]?.manifest.widgets)
            let eligible = try Self.manualPages(widgets, source:source, kind:"widget", state:state, registry:registry)
            let entry = try #require(eligible.first)
            try state.saveBinding(.object(["installation":.id(installation),"area":.id(area.id),
                "kind":.string("widget"),"entry":.string(entry.id),"connector":.id(source.id)]),registry:registry)
            return try #require(state.bindings?.last)
        }
        var ruleInput: [String:CJ] = ["binding":.id(source.id),"name":.string("Sync"),"operation":.string("refresh"),
            "network":.bool(false),"budget":.int(10),"trigger":.string("schedule"),"schedule":.string("14:00"),
            "input":.object([:]),"timeZone":.string("UTC")]
        await #expect(throws:(any Error).self) { try await manage("automate",ruleInput,as:remote.id) }
        ruleInput["network"] = .bool(true)
        _ = try await manage("automate",ruleInput,as:remote.id)
        let rule = try #require(await service.store.snapshot().components.rules.keys.first)
        func refresh() async throws {
            _ = try await service.triggerAutomation(.object(["action":.string("runRule"),
                "requestID":.id(UUID()),"rule":.id(rule)]),device:remote.id)
            let gateway = ModelGateway(host:host,store:service.store,chatGPT:service.chatGPT,
                                       localModels:service.localModels,client:ModelClient())
            try await service.automationTick(gateway:gateway,now:.now,delivery:delivery)
        }
        #expect(try await call("snapshot")["data"]?["stale"] == .bool(true))
        try await refresh()
        let cached = try await call("snapshot")
        #expect(cached["data"]?["stale"] == .bool(false))
        #expect(cached["data"]?["items"]?.list.count == 7)
        let beforeWidget = try Data(contentsOf:calls)
        let widgetData = try await call("snapshot",group:[widgetPage])
        #expect(widgetData["data"]?["items"] == cached["data"]?["items"])
        #expect(widgetData["data"]?["summary"] == nil)
        #expect(cached["data"]?["summary"]?.list.first?["stale"] == .bool(false))
        #expect(try Data(contentsOf:calls) == beforeWidget)
        try Data().write(to:root.appending(path:"partial"))
        try await refresh()
        let stale = try await call("snapshot")
        #expect(stale["data"]?["stale"] == .bool(true))
        #expect(stale["data"]?["items"] == cached["data"]?["items"])
        #expect(try await call("snapshot",group:[widgetPage])["data"]?["stale"] == .bool(true))
        #expect(stale["data"]?["summary"]?.list.first?["stale"] == .bool(true))
        // This supplies synthetic model routing metadata at the adapter boundary.
        // No model is contacted and no account is passed to a model.
        func agent(_ binding:ComponentBinding, cloud:Bool, selected:Bool = true, approved:Bool = true) async throws -> CJ {
            let current = await service.store.snapshot()
            let op = try #require(current.installed?[binding.component]?.definition(binding)?["operations"]?.list.first {
                $0["id"] == .string("browse")
            })
            let profile = ModelProfile(name:"Synthetic",kind:cloud ? .openAI : .mock,endpoint:"",
                                       model:"fixture",connectionID:cloud ? UUID() : nil)
            let basis = TaskBasis(target:.init(profile),method:cloud ? .openAIKey : nil,reviewer:nil,refiner:nil,
                refinementEpoch:nil,automaticEpochs:[],approvedCloud:approved && cloud,cloudPreferenceRevision:nil,
                selectionDigest:"",originDigest:"",attachmentDigest:nil,reference:nil,notes:[:],bindings:[:],packages:[:],
                documents:[:],operationGrants:nil,agentVersion:1,selectedConnectors:selected ? [binding.id] : [])
            let request = HostRequest(input:.object([:]),operation:op,execution:try #require(op["execution"]),
                settings:try #require(current.components.settings[binding.id]),action:"read",capability:"service",
                caller:"agent",profile:"webdav",binding:binding,device:remote.id,id:UUID(),target:owner.id,
                directory:nil,host:host,store:service.store,selector:"dav",localModel:!cloud,conditional:nil,
                check:{ try Task.checkCancellation() },credential:{ throw ComponentAdapterError.denied },mailBasis:basis)
            return try await ServiceHost.execute(request,transport:transport)
        }
        try FileManager.default.removeItem(at:root.appending(path:"partial"))
        for cloud in [false,true] {
            let metadata = try await agent(source,cloud:cloud)
            #expect(metadata["source"] == .string("WebDAV"))
            #expect(metadata["summary"] == nil)
            let text = String(decoding:try JSONEncoder().encode(metadata),as:UTF8.self)
            for forbidden in ["origin.test","Fixture","Work%20Space","fixture","Basic","local.bin"] {
                #expect(!text.contains(forbidden))
            }
            await #expect(throws:ComponentAdapterError.denied) { try await agent(source,cloud:cloud,selected:false) }
        }
        await #expect(throws:ComponentAdapterError.denied) { try await agent(source,cloud:true,approved:false) }
        let other = try await connect("https://origin.test:8443/remote.php/dav/files/second/only/",
                                      scopes:["dav.list","dav.sync"],subject:"second",secret:"other")
        func bindSecond() async throws -> [ComponentBinding] {
            try await service.store.update { state in
                try state.saveBinding(.object(["installation":.id(installation),"area":.id(second.id),
                    "kind":.string("connector"),"entry":.string(entry),"resources":.array([.string("dav")]),
                    "connection":.id(other),"operations":.array(names.map(CJ.string))]),registry:registry)
                let source = try #require(state.bindings?.last)
                let views = try #require(state.installed?[installation.uuidString]?.manifest.views)
                return try Self.manualPages(views, source:source, kind:"view", state:state, registry:registry).map { panel in
                    try state.saveBinding(.object(["installation":.id(installation),"area":.id(second.id),
                        "kind":.string("view"),"entry":.string(panel.id),"connector":.id(source.id)]),registry:registry)
                    return try #require(state.bindings?.last)
                }
            }
        }
        let secondPages = try await bindSecond()
        #expect(try await call("browse",group:secondPages)["data"]?["status"] == .string("empty"))
        #expect(try await call("snapshot",group:secondPages)["data"]?["status"] == .string("unavailable"))
        let restricted = try await service.fileLocation(.init(workspace:who,area:second.id),device:remote.id)
        let metadataOnly = try #require(restricted.locations.first { $0.provider == .webdav })
        #expect(metadataOnly.actions.isDisjoint(with:[.preview,.read,.create]))
        if remotePreview {
            let selected: [String:CJ] = ["path":.string("report.txt"),"etag":.string("\"version-1\"")]
            await #expect(throws:ComponentAdapterError.denied) { try await call("previewfile",selected,group:secondPages) }
        }
        await #expect(throws:ComponentAdapterError.denied) { try await call("upload",upload,group:secondPages) }
        await #expect(throws:ComponentAdapterError.denied) { try await call("preview",["handle":textFile],group:secondPages) }
        let secondState = await service.store.snapshot()
        let secondSource = try secondState.pageConnector(#require(secondPages.first))
        await #expect(throws:ComponentAdapterError.denied) { try await agent(secondSource,cloud:false) }
        let original = try HostAccount.decode(#require(secondState.components.connections[other]))
        let rotation: [String:CJ] = ["connection":.id(other),"workspaceID":.id(original.workspace),
                                     "secret":.string("rotated"),"scopes":.array([.string("dav.list")])]
        await #expect(throws:(any Error).self) { try await manage("rotateAccount",rotation,as:UUID()) }
        let expanded = rotation.merging(["scopes":CJ.array([.string("dav.list"),.string("dav.replace")])]) { _,v in v }
        await #expect(throws:(any Error).self) { try await manage("rotateAccount",expanded,as:remote.id) }
        _ = try await manage("rotateAccount",rotation,as:remote.id)
        let after = await service.store.snapshot()
        let principal = try HostAccount.decode(#require(after.components.connections[other]))
        #expect(principal.generation != original.generation && principal.scopes == ["dav.list"])
        #expect(principal.owner == owner.id && principal.authorizedBy == remote.id)
        #expect(throws:ComponentAdapterError.self) { try HostAccountVault(host:host).read(original) }
        try Data().write(to:root.appending(path:"rotated"))
        let probe = CJ.object(["action":.string("probeAccount"),"connection":.id(other),
            "workspaceID":.id(original.workspace),"revision":.int(after.contextRevision ?? 0),
            "hostCapabilities":HostCapability.advertisement])
        let outcome = try await OperationGateway(registry:registry).probeAccount(
            probe,device:remote.id,service:service,transport:transport)
        #expect(outcome == .object(["status":.string("verified")]))
        await #expect(throws:(any Error).self) { try await call("browse",group:secondPages) }
        let rotated = try await bindSecond()
        #expect(try await call("browse",group:rotated)["data"]?["status"] == .string("empty"))
        await #expect(throws:ComponentAdapterError.denied) { try await call("snapshot",group:rotated) }
        let pending = UUID()
        #expect(try await call("mkdir",["path":.string("later")],key:pending)["status"] == .string("waiting"))
        // Retire the source while an approved GET is running. Existing copies
        // are independent, but neither the in-flight nor a stale request can
        // deliver the old preview, and other roots must continue to work.
        let hold = root.appending(path:"hold-get")
        var active: Task<CJ,Error>?
        if remotePreview {
            try Data().write(to:hold)
            let preview = try await requestPreview(report.id,as:remote.id)
            let key = try #require(preview.approval)
            let panel = try #require(pages.first { $0.id == preview.approvalPage })
            let approval = CJ.object(["action":.string("approve"),"binding":.id(panel.id),
                "area":.id(area.id),"version":.int(panel.version),"hostCapabilities":HostCapability.advertisement,
                "presentationVersion":.int(4),"allow":.bool(true),"approval":.id(key)])
            active = Task { try await service.invokePage(approval,device:remote.id,delivery:delivery) }
            let marker = root.appending(path:"reading")
            for _ in 0..<300 {
                if FileManager.default.fileExists(atPath:marker.path) { break }
                try await Task.sleep(for:.milliseconds(10))
            }
            try #require(FileManager.default.fileExists(atPath:marker.path))
        }
        _ = try await manage("disconnect",["connection":.id(id)])
        if let active {
            try FileManager.default.removeItem(at:hold)
            await #expect(throws:(any Error).self) { try await active.value }
        }
        await #expect(throws:(any Error).self) { try await call("approve",key:pending) }
        await #expect(throws:(any Error).self) { try await call("snapshot") }
        await #expect(throws:ComponentAdapterError.denied) { try await requestPreview(report.id,as:remote.id) }
        #expect(try Data(contentsOf:outputDir.appending(path:"copy.bin")) == bytes)
        let restarted = try await AidesService(host:host)
        #expect(try await call("browse",on:restarted,group:rotated)["data"]?["status"] == .string("empty"))
        await #expect(throws:(any Error).self) { try await call("snapshot",on:restarted) }
        #expect(try !String(contentsOf:calls,encoding:.utf8).contains("MKCOL later"))
        #expect(!FileManager.default.fileExists(atPath:root.appending(path:"leak").path))
        try await FileCopyEndpoint.$transport.withValue(transport) {
            try await roundTrip(archive,entry:entry,endpoint:endpoint,root:root,transport:transport)
        }
    }
}
#endif
