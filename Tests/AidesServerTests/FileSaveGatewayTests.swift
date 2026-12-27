#if DEBUG
import AidesCore
import Foundation
import Testing
@testable import AidesServer

private final class FileSaveBundle {}

struct FileSaveFixture {
    let service: AidesService
    let folder: URL
    let output: URL
    let page: ComponentBinding
    let first: UUID
    let second: UUID

    static func make(_ root: URL, sameFolder: Bool = false, widget: Bool = false,
                     single: Bool = false, namedPreview: Bool = false, transformProfile: String = "text", grants: Set<String> = ["list","read","move","update","delete"]) async throws -> Self {
        let host = try Host(environment:["AIDES_DATA_DIR":root.appending(path:"workspace").path])
        let service = try await AidesService(host:host)
        let registry = ComponentRegistry(workspace:host.directory)
        let folder = root.appending(path:"folder"), output = sameFolder ? folder : root.appending(path:"output")
        try LocalImport.makeDirectory(folder)
        if !sameFolder { try LocalImport.makeDirectory(output) }
        try LocalImport.makeDirectory(registry.data)
        for name in ["a.txt","b.txt","c.txt"] {
            try Data((name == "c.txt" ? "abc" : "abd").utf8).write(to: folder.appending(path: name))
        }
        let manifest = #"""
        {"id":"demo","name":"Demo","schemaVersion":1,"minAidesVersion":"0.8.0","version":"1.0.0",
        "connectors":[{"id":"source","name":"Source","entry":"connector/source.json"}],
        "widgets":[{"id":"card","name":"Card","entry":"widgets/card.json","requires":["connector:source"]}],
        "views":[{"id":"panel","name":"Panel","entry":"views/panel.json","requires":["connector:source"]}]}
        """#
        let rules = ["rename","duplicates"]
        let reads = ["list","plan","receipt","compare","transform","scope","pinned"] + rules, writes = ["create","move","update","delete"]
        let transfer = grants.contains("transfer") ? ["receive"] : []
        func descriptor(_ name: String) -> String {
            if name == "receive" {
                return #"""
                {"id":"receive","name":"Receive","effects":["read"],"availability":["view"],
                 "resources":["file"],"input":{"type":"object","properties":{"handle":{"type":"string"},"transfer":{"type":"boolean"}}},
                 "output":{"type":"object","additionalProperties":true},
                 "execution":{"adapter":"host","capability":"file","action":"read","version":1}}
                """#
            }
            let operation = (["plan","receipt","compare","scope"] + rules).contains(name) ? "read" : (name == "pinned" ? "list" : name)
            let availability = name == "pinned" ? #""view","widget""# : #""view""#
            let capability = name == "transform" ? "format" : "file"
            let effect = reads.contains(name) ? "read" : (name == "move" ? "update" : name)
            let profile = name == "transform" ? transformProfile : name
            let output: String
            switch namedPreview ? name : "" {
            case "compare":
                output = #"{"type":"object","properties":{"equal":{"type":"boolean"},"source":{"type":"string"},"otherName":{"type":"string"}},"additionalProperties":false}"#
            case "plan":
                output = #"{"type":"object","properties":{"items":{"type":"array","items":{"type":"object","properties":{"index":{"type":"integer"},"name":{"type":"string"},"status":{"type":"string"},"source":{"type":"string"}},"additionalProperties":false}}}}"#
            default:
                output = #"{"type":"object","additionalProperties":true}"#
            }
            return #"""
            {"id":"\#(name)","name":"Test","effects":["\#(effect)"],"availability":[\#(availability)],
             "resources":["file"],"input":{"type":"object","additionalProperties":true},
             "output":\#(output),
             "execution":{"adapter":"host","capability":"\#(capability)","action":"\#(operation)","version":1,"profile":{"id":"\#(profile)"}}}
            """#
        }
        func controls(_ list: [String]) -> String {
            list.map { #"{"id":"use-\#($0)","operation":"\#($0)"}"# }.joined(separator: ",")
        }
        let connector = #"""
        {"resources":[{"id":"file","type":"directory"}],"operations":[\#((reads + writes + transfer).map(descriptor).joined(separator: ","))]}
        """#
        let explicit = transfer.isEmpty ? "" : #"{"id":"receive","operation":"receive","input":{"transfer":true}},"#
        let view = #"""
        {"title":"Panel","dataSources":[\#(controls(reads.filter { !rules.contains($0) }))],"actions":[\#(explicit){"id":"explicit","operation":"scope"},\#(controls(writes + rules))],"layout":[{"type":"text","text":"Files"}]}
        """#
        let card = #"""
        {"title":"Card","dataSources":[{"id":"pin","operation":"pinned"}],"layout":[{"type":"list","source":"pin","fields":["name"]}]}
        """#
        let archive = LocalImport(source:"test",files:["component.json":Data(manifest.utf8),
            "connector/source.json":Data(connector.utf8),"views/panel.json":Data(view.utf8),"widgets/card.json":Data(card.utf8)])
        let area = Area(name:"Area",icon:.book,sortOrder:0)
        let first = PairedDevice(name:"One"), second = PairedDevice(name:"Two")
        let page = try await service.store.update { state in
            state.app.devices += [first,second]
            var devices = DeviceBoard()
            devices.host = first.id
            devices.profiles = [DeviceProfile(first.id, alias: "Test Mac", enabled: true)]
            state.devices = devices
            state.app.areas.append(area)
            try registry.install(archive,state:&state)
            let id = try #require(state.installed?.keys.first)
            func stage(_ root: URL, _ actions: Set<String>, directory: Bool = true) throws -> CJ {
                let grant = ComponentFileGrant(pin: try ComponentFilePin.choose(root, directory: directory), actions: actions,
                    resource: "file", installation: id, area: area.id, entry: "source", binding: nil)
                let token = UUID()
                try JSONEncoder().encode(grant).write(to: registry.data.appending(path: token.uuidString + ".file-grant"))
                return .id(token)
            }
            try state.saveBinding(.object(["installation":.string(id),"area":.id(area.id),"kind":.string("connector"),
                "entry":.string("source"),"resources":.array([.string("file")]),
                "fileTokens":.object(["source":try stage(single ? folder.appending(path: "a.txt") : folder, grants, directory: !single),
                                      "output":try stage(output, ["create"])]),
                "operations":.array((reads + writes + transfer).map(CJ.string))]),registry:registry)
            let source = try #require(state.bindings?.last)
            try state.saveBinding(.object(["installation":.string(id),"area":.id(area.id),"kind":.string(widget ? "widget" : "view"),
                "entry":.string(widget ? "card" : "panel"),"connector":.id(source.id)]),registry:registry)
            return try #require(state.bindings?.last)
        }
        return Self(service: service, folder: folder, output: output, page: page, first: first.id, second: second.id)
    }

    func call(_ name: String, _ input: CJ = .object([:]), id: UUID = UUID(), device: UUID? = nil,
              delivery: ComponentDelivery = .init(), allow: Bool = true, automatic: Bool = false) async throws -> CJ {
        try await service.invokePage(.object(["action":.string(name == "approve" ? "approve" : "invoke"),
            "hostCapabilities":HostCapability.advertisement, "binding":.id(page.id),"version":.int(page.version),
            "area":.id(page.area),"operation":.string(name), "requestID":.id(id), "approval":.id(id),"allow":.bool(allow),
            "readOnly":.bool(automatic || ["list","plan","receipt","compare","transform","pinned"].contains(name)),"input":input]),
            device:device ?? second, delivery:delivery)
    }

    /// Revoke only the file connector from another paired device. The Area
    /// membership, saved resource selection and page remain in place.
    func disableFileSource() async throws {
        let state = await service.store.snapshot()
        let source = try state.pageConnector(page)
        let saved = try HostFileSelection.grants(#require(state.components.settings[source.id]))
        try #require(!saved.isEmpty)
        let binding: CJ = .object(["id":.id(source.id), "version":.int(source.version),
            "installation":.string(source.component), "area":.id(source.area),
            "kind":.string("connector"), "entry":.string(source.entry), "enabled":.bool(false),
            "resources":.array([.string("file")]), "operations":.array([])])
        let gateway = OperationGateway(registry: ComponentRegistry(workspace: service.host.directory))
        _ = try await gateway.manage(.object(["action":.string("bind"), "binding":binding,
            "revision":.int(state.contextRevision ?? 0)]), device:first, service:service)
        let changed = await service.store.snapshot()
        let disabled = try #require(changed.bindings?.first { $0.id == source.id })
        #expect(!disabled.enabled && disabled.version > source.version)
        #expect(changed.componentMembership == state.componentMembership)
        let retained = try HostFileSelection.grants(#require(changed.components.settings[source.id]))
        #expect(retained.mapValues(\.pin) == saved.mapValues(\.pin))
        #expect(retained.mapValues(\.actions) == saved.mapValues(\.actions))
        #expect(throws:(any Error).self) { try changed.activeBinding(source.id) }
    }

    func listing() async throws -> (CJ,CJ,CJ,CJ) {
        let page = try await call("list")
        let rows = try #require(page["data"]?["items"]?.list)
        try #require(rows.count == 3)
        return try (#require(rows[0]["handle"]),#require(rows[1]["handle"]),#require(rows[2]["handle"]),#require(page["data"]?["directory"]))
    }
}

struct FileSaveGatewayTests {
    @Test(arguments: [false, true]) func declaredPreviewNamesOnly(_ named: Bool) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let f = try await FileSaveFixture.make(root, namedPreview: named)
        let (a,b,c,dir) = try await f.listing()
        let compared = try await f.call("compare", .object(["handle":a,"other":c]))
        #expect(compared["data"]?["equal"] == .bool(false))
        #expect(compared["data"]?["source"] == (named ? .string("a.txt") : nil))
        #expect(compared["data"]?["otherName"] == (named ? .string("c.txt") : nil))
        try Data("kept".utf8).write(to: f.output.appending(path:"busy.txt"))
        func item(_ token: CJ, _ name: String) -> CJ {
            .object(["directory":dir,"handle":token,"name":.string(name)])
        }
        let items: [CJ] = [item(a, "free.txt"), item(b, "busy.txt"), item(c, "../secret.txt"),
                           item(.string("invalid"), "refused.txt"),
                           .object(["directory":dir,"folder":.bool(true),"name":.string("folder")])]
        let report = try await f.call("plan", .object(["action":.string("create"), "items":.array(items)]))
        let rows = try #require(report["data"]?["items"]?.arrayValue)
        try #require(rows.map { $0["status"]?.text } == ["ready","conflict","invalid","denied","ready"])
        #expect(rows[0]["source"] == (named ? .string("a.txt") : nil))
        #expect(rows[1]["source"] == (named ? .string("b.txt") : nil))
        #expect(rows[2]["name"] == .string(""))
        #expect(rows.dropFirst(2).allSatisfy { $0["source"] == nil })
        #expect(try FileManager.default.contentsOfDirectory(atPath: f.output.path) == ["busy.txt"])
    }

    @Test func preflightApprovalAndReceipt() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let f = try await FileSaveFixture.make(root)
        let (a,b,c,dir) = try await f.listing()
        for (other,equal) in [(b,true),(c,false)] {
            let response = try await f.call("compare",.object(["handle":a,"other":other]))
            #expect(response["data"]?["equal"] == .bool(equal))
        }
        let external = root.appending(path: "outside")
        try Data("untouched".utf8).write(to: external)
        try FileManager.default.createSymbolicLink(at: f.output.appending(path:"c.txt"), withDestinationURL: external)
        try Data("different".utf8).write(to: f.output.appending(path:"b.txt"))
        func item(_ handle: CJ, _ name: String) -> CJ { .object(["handle":handle,"directory":dir,"name":.string(name)]) }
        let batch = [item(a,"a.txt"), item(b,"B.txt"), item(c,"c.txt"), item(c,"../escape.txt"),item(.string("fake"),"d.txt")]
        let report = try await f.call("plan",.object(["action":.string("move"), "items":.array(batch)]))
        #expect(report["data"]?["items"]?.list.map { $0["status"]?.text } == ["ready","conflict","conflict","invalid","denied"])
        await #expect(throws:ComponentAdapterError.conflict) { try await f.call("move",.object(["items":.array(batch)])) }
        let id = UUID()
        let review = try await f.call("move",batch[0],id:id)
        #expect(review["status"] == .string("waiting"))
        #expect(review["review"]?["arguments"]?.text.contains("output/a.txt") == true)
        #expect(review["review"]?["arguments"]?.text.contains(a.text) == false)
        #expect(!FileManager.default.fileExists(atPath:f.output.appending(path:"a.txt").path))
        // A second device must inspect this page's pending proposal first.
        await #expect(throws:(any Error).self) { try await f.call("approve",id:id,device:f.first) }
        func act(_ device:UUID, _ fields:[String:CJ]) async throws -> CJ {
            let request:[String:CJ] = ["action":.string("approve"),"approval":.id(id),"binding":.id(f.page.id),
                "area":.id(f.page.area),"version":.int(f.page.version),"hostCapabilities":HostCapability.advertisement]
            return try await f.service.invokePage(.object(request.merging(fields) { _,v in v }),device:device)
        }
        let details = try await act(f.first,["inspect":.bool(true)])
        try #require(details["review"] == review["review"])
        #expect(details["originDevice"]?.uuid == f.second && details["executionDevice"]?.uuid == f.first)
        let digest = try #require(details["reviewDigest"])
        let vote:[String:CJ] = ["allow":.bool(true),"reviewDigest":digest]
        await #expect(throws:(any Error).self) { try await act(f.second,vote) }
        let result = try await act(f.first,vote)
        #expect(result["status"] == .string("ok") && result["data"] == nil)
        await #expect(throws:(any Error).self) { try await f.call("approve",id:id) }
        let pickup:[String:CJ] = ["pickup":.bool(true)]
        await #expect(throws:(any Error).self) { try await act(f.first,pickup) }
        let committed = try await act(f.second,pickup)
        #expect(try await act(f.second,pickup)["data"] == nil)
        #expect(committed["data"]?["items"]?.list.first?["status"] == .string("ok"))
        let receipt = try await f.call("receipt", .object(["receipt":.id(id)]))
        #expect(receipt["data"] == committed["data"])
        await #expect(throws:ComponentAdapterError.denied) { try await f.call("receipt", .object(["receipt":.id(id)]),device:f.first) }
        #expect(try await f.call("move",batch[0],id:id)["status"] == .string("ok"))
        #expect(!FileManager.default.fileExists(atPath:f.folder.appending(path:"a.txt").path))
        #expect(try Data(contentsOf:f.output.appending(path:"a.txt")) == Data("abd".utf8))
        #expect(try Data(contentsOf:f.output.appending(path:"b.txt")) == Data("different".utf8))
        #expect(try Data(contentsOf:f.folder.appending(path:"b.txt")) == Data("abd".utf8))
        #expect(try Data(contentsOf:external) == Data("untouched".utf8))
    }

    @Test func batchCopyAndCollisionRecheck() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let f = try await FileSaveFixture.make(root, sameFolder: true)
        let (a,b,_,dir) = try await f.listing()
        func item(_ handle: CJ, _ name: String) -> CJ { .object(["handle":handle,"directory":dir,"name":.string(name)]) }
        let ring = try await f.call("plan", .object(["action":.string("move"),"items":.array([item(a,"b.txt"),item(b,"a.txt")])]))
        #expect(ring["data"]?["items"]?.list.map { $0["status"]?.text } == ["conflict","conflict"])
        await #expect(throws:ComponentAdapterError.conflict) {
            try await f.call("create",.object(["items":.array([item(a,"D.txt"),item(b,"d.txt")])]))
        }
        let batch = CJ.object(["items":.array([item(a,"d.txt"),.object(["directory":dir,"name":.string("folder"),"folder":.bool(true)])])])
        let id = UUID(), race = UUID()
        _ = try await f.call("create",batch,id:id)
        _ = try await f.call("create",batch,id:race)
        let response = try await f.call("approve",id:id)
        #expect(response["data"]?["items"]?.list.count == 2)
        #expect(try Data(contentsOf:f.folder.appending(path:"d.txt")) == Data("abd".utf8))
        await #expect(throws:ComponentAdapterError.conflict) { try await f.call("approve",id:race) }
        let single = UUID()
        _ = try await f.call("delete",.object(["handle":a]),id:single)
        _ = try await f.call("approve",id:single)
        #expect(try Data(contentsOf:f.folder.appending(path:FileSaveStep.recovery(single))) == Data("abd".utf8))
    }

    @Test func formatOutputAndApprovalTimeReplacement() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let f = try await FileSaveFixture.make(root)
        let (a,b,_,dir) = try await f.listing()
        let workers = Bundle(for:FileSaveBundle.self).bundleURL.deletingLastPathComponent()
        let capacity = FormatCapacity()
        let runner = ComponentDelivery(testHostHandler: {
            try await FormatHost.execute($0, directory: workers, capacity: capacity)
        })
        let reply = try await f.call("transform",.object(["name":.string("new.txt"),
            "params":.object(["text":.string("new")])]),delivery:runner)
        let staged = try #require(reply["data"]?["file"]?["handle"])
        await #expect(throws:ComponentAdapterError.denied) { try await f.call("update", .object(["handle":a,"staged":staged])) }
        let file = try #require(reply["data"]?["file"])
        for (key,value) in [("handle",a),("digest",CJ.string("fake")),("name",CJ.string("fake.txt")),
                            ("size",CJ.int(100)),("path",CJ.string("fake"))] {
            var changed = try #require(file.objectValue)
            changed[key] = value
            let forgery = CJ.object(["directory":dir,"handle":.object(changed),"name":.string("fresh.txt")])
            await #expect(throws:ComponentAdapterError.denied) { try await f.call("create",forgery) }
        }
        let create = UUID()
        _ = try await f.call("create", .object(["directory":dir,"handle":file,"name":.string("fresh.txt")]), id:create)
        _ = try await f.call("approve",id:create)
        #expect(try Data(contentsOf:f.output.appending(path:"fresh.txt")) == Data("new".utf8))
        // Synthetic worker for an edit. TextFormat itself only creates new files.
        let editor = ComponentDelivery(testHostHandler:{ request in
            try await HostFiles.stage(request,name:"edited.txt",bytes:Data("edited".utf8))
        })
        let result = try await f.call("transform", .object(["handle":a,"attachments":.array([b])]),delivery:editor)
        let edited = try #require(result["data"]?["handle"])
        let editedFile = try #require(result["data"])
        var altered = try #require(editedFile.objectValue)
        altered["digest"] = .string("changed")
        let invalidUpdate = CJ.object(["handle":a,"staged":.object(altered)])
        await #expect(throws:ComponentAdapterError.denied) { try await f.call("update", invalidUpdate) }
        let update = CJ.object(["handle":a,"staged":editedFile])
        await #expect(throws:ComponentAdapterError.denied) { try await f.call("update", .object(["handle":b,"staged":edited])) }
        let id = UUID(), stale = UUID()
        _ = try await f.call("update", update,id:id)
        _ = try await f.call("create",.object(["directory":dir,"handle":edited,"name":.string("stale.txt")]),id:stale)
        _ = try await f.call("approve",id:id)
        #expect(try Data(contentsOf:f.folder.appending(path:"a.txt")) == Data("edited".utf8))
        await #expect(throws:ComponentAdapterError.conflict) { try await f.call("approve",id:stale) }
        #expect(!FileManager.default.fileExists(atPath:f.output.appending(path:"stale.txt").path))
    }

    @Test func partialBatchAndReopenAfterInterruptedReceipt() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let f = try await FileSaveFixture.make(root)
        let (a,b,c,dir) = try await f.listing()
        let items = [a,b,c].enumerated().map { index, handle in
            CJ.object(["handle":handle,"directory":dir,"name":.string("\(index).txt")])
        }
        let id = UUID(), batch = CJ.object(["items":.array(items)])
        _ = try await f.call("create",batch,id:id)
        await FileSaveHost.$failure.withValue({ index, phase in
            if phase == "installed" && index == 1 { throw ComponentAdapterError.unknown }
        }) {
            await #expect(throws:ComponentAdapterError.unknown) { try await f.call("approve",id:id) }
        }
        let reopened = try await AidesService(host: f.service.host)
        let next = FileSaveFixture(service: reopened, folder: f.folder, output: f.output, page: f.page, first: f.first, second: f.second)
        #expect(try await next.call("create",batch,id:id)["status"] == .string("unknown"))
        let query = CJ.object(["receipt":.id(id)])
        let receipt = try await next.call("receipt",query)
        #expect(receipt["data"]?["items"]?.list.map { $0["status"]?.text } == ["ok","ok","pending"])
        #expect(try FileManager.default.contentsOfDirectory(atPath:f.output.path).sorted() == ["0.txt","1.txt"])
        try Data("replacement".utf8).write(to:f.output.appending(path:"1.txt"),options:.atomic)
        let changed = try await next.call("receipt",query)
        #expect(changed["data"]?["items"]?.list.map { $0["status"]?.text } == ["ok","unknown","pending"])
    }

    @Test func diskFullDuringWriteAndWithdrawnAccess() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let f = try await FileSaveFixture.make(root)
        let (a,_,_,dir) = try await f.listing()
        let id = UUID(), stale = UUID(), deny = UUID()
        let copy = CJ.object(["handle":a,"directory":dir,"name":.string("copy.txt")])
        _ = try await f.call("create",copy,id:deny)
        #expect(try await f.call("approve",id:deny,allow:false)["status"] == .string("denied"))
        _ = try await f.call("create",copy,id:id)
        await FileSaveHost.$failure.withValue({ _, phase in
            if phase == "write" { throw POSIXError(.ENOSPC) }
        }) {
            await #expect(throws:ComponentAdapterError.failed) { try await f.call("approve",id:id) }
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath:f.output.path).isEmpty)
        _ = try await f.call("create",copy,id:stale)
        try await f.service.store.update { state in
            let binding = try state.pageConnector(f.page)
            state.components.settings[binding.id] = nil
        }
        await #expect(throws:(any Error).self) { try await f.call("approve",id:stale) }
        #expect(try FileManager.default.contentsOfDirectory(atPath:f.output.path).isEmpty)
        #expect(try Data(contentsOf:f.folder.appending(path:"a.txt")) == Data("abd".utf8))
    }

    @Test func simultaneousSavesPublishExactlyOneFile() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let f = try await FileSaveFixture.make(root)
        let (a,_,c,dir) = try await f.listing()
        let one = UUID(), two = UUID()
        for (id, token) in [(one,a),(two,c)] {
            _ = try await f.call("create",.object(["handle":token,"directory":dir,"name":.string("one.txt")]),id:id)
        }
        async let first = try? f.call("approve",id:one)
        async let second = try? f.call("approve",id:two)
        let results = await [first,second]
        #expect(results.filter { $0?["status"] == .string("ok") }.count == 1)
        #expect(try FileManager.default.contentsOfDirectory(atPath:f.output.path) == ["one.txt"])
        let bytes = try Data(contentsOf:f.output.appending(path:"one.txt"))
        #expect([Data("abc".utf8),Data("abd".utf8)].contains(bytes))
    }

    @Test func listOnlyCannotCopyCompareMoveOrRemove() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let f = try await FileSaveFixture.make(root,grants:["list"])
        let (a,b,_,dir) = try await f.listing()
        let copy = CJ.object(["handle":a,"directory":dir,"name":.string("copy.txt")])
        await #expect(throws:ComponentAdapterError.denied) { try await f.call("compare",.object(["handle":a,"other":b])) }
        await #expect(throws:ComponentAdapterError.denied) { try await f.call("create",copy) }
        await #expect(throws:ComponentAdapterError.denied) { try await f.call("move",copy) }
        await #expect(throws:ComponentAdapterError.denied) { try await f.call("delete",.object(["handle":a])) }
    }
}
#endif
