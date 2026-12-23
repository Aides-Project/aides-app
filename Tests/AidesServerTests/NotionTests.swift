#if DEBUG
import AidesCore
import AidesExecution
import Foundation
import Testing
@testable import AidesServer

struct NotionTests {
    @Test func isolatedWorkspace() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let server = Process(), pipe = Pipe()
        let script = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appending(path: "Fixtures/Transport/notion.py")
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
            return try await ServiceHost.execute($0, transport: transport)
        })
        let host = try Host(environment:["AIDES_DATA_DIR":root.appending(path:"workspace").path])
        let service = try await AidesService(host:host)
        let owner = PairedDevice(name:"Host"), remote = PairedDevice(name:"Remote")
        let area = Area(name:"Area",icon:.book,sortOrder:0)
        let manifest = #"""
        {"id":"demo","name":"Demo","schemaVersion":1,"minAidesVersion":"0.8.0","version":"1.0.0",
         "connectors":[{"id":"source","name":"Source","entry":"connector/source.json"}],
         "views":[{"id":"panel","name":"Panel","entry":"views/panel.json","requires":["connector:source"]}]}
        """#
        let routes = NotionService.routes
        let names = routes.map(\.operation)
        let descriptors = routes.map { route in
            let action = route.action
            return #"""
            {"id":"\#(route.operation)","name":"Test","effects":["\#(action)","outbound"],"availability":["view"],
             "connection":"notion","resources":["item"],"input":{"type":"object","additionalProperties":true},
             "output":{"type":"object","additionalProperties":true},
             "execution":{"adapter":"host","capability":"service","action":"\#(action)","version":1,"profile":{"id":"notion"}}}
            """#
        }
        let body = #"""
        {"connections":[{"id":"notion","origin":"https://api.notion.com"}],"resources":[{"id":"item"}],
         "operations":[\#(descriptors.joined(separator:","))]}
        """#
        let sources = routes.filter { $0.action == "read" }.map { #"{"id":"\#($0.operation)","operation":"\#($0.operation)"}"# }
        let actions = routes.filter { !["read","refresh"].contains($0.action) }.map { #"{"id":"\#($0.operation)","operation":"\#($0.operation)"}"# }
        let view = #"""
        {"title":"Panel","dataSources":[\#(sources.joined(separator:","))],"actions":[\#(actions.joined(separator:","))],
         "layout":[{"type":"text","text":"Notion"}]}
        """#
        let path = ProcessInfo.processInfo.environment["AIDES_TEST_NOTION_ARCHIVE"]
        let archive: LocalImport
        if let path { archive = try ComponentArchive.unpack(Data(contentsOf:URL(filePath:path))) }
        else {
            archive = LocalImport(source:"test",files:["component.json":Data(manifest.utf8),
                "connector/source.json":Data(body.utf8),"views/panel.json":Data(view.utf8)])
        }
        let entry = path == nil ? "source" : "notion"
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
        func manage(_ action: String, _ values: [String:CJ]) async throws -> CJ {
            var fields = values
            fields["action"] = .string(action)
            fields["hostCapabilities"] = HostCapability.advertisement
            fields["revision"] = .int(await service.store.snapshot().contextRevision ?? 0)
            return try await OperationGateway(registry:registry).manage(.object(fields),device:owner.id,service:service)
        }
        func uid(_ index: Int) -> String { String(format: "11111111-1111-4111-8111-%012d", index) }
        let account = uid(0), page = account + "/page/" + uid(1)
        let source = account + "/source/" + uid(2) + "/" + uid(3)
        let other = uid(4) + "/page/" + uid(1)
        let resources = [page, source, other]
        let connected = try await manage("connect", [
            "installation":.id(installation),"entry":.string(entry),"origin":.string(NotionService.origin),
            "declaration":.string("notion"),"name":.string("Fixture"),"method":.string("token"),
            "subject":.string(account),"scopes":.array(NotionService.permissions.map(CJ.string)),"secret":.string("synthetic")])
        let id = try connected.identifier("connection")
        let pages = try await service.store.update { state -> [String:ComponentBinding] in
            try state.saveBinding(.object(["installation":.id(installation),"area":.id(area.id),"kind":.string("connector"),
                "entry":.string(entry),"resources":.array(resources.map(CJ.string)), "connection":.id(id),
                "operations":.array(names.map(CJ.string))]),registry:registry)
            let source = try #require(state.bindings?.last)
            var pages = [String:ComponentBinding]()
            let views = try #require(state.installed?[installation.uuidString]?.manifest.views)
            for panel in views {
                try state.saveBinding(.object(["installation":.id(installation),"area":.id(area.id),"kind":.string("view"),
                    "entry":.string(panel.id),"connector":.id(source.id)]),registry:registry)
                pages[panel.id] = try #require(state.bindings?.last)
            }
            return pages
        }
        func call(_ name: String, _ input: [String:CJ] = [:], key: UUID = UUID(), allow: Bool = true) async throws -> CJ {
            let state = await service.store.snapshot()
            let page: ComponentBinding
            if name == "approve" {
                let pageID = state.components.receipts[key]?["page"]?.uuid
                page = try #require(pages.values.first { $0.id == pageID })
            } else {
                let isPage = ["page","blocks","append","createpage","editblock"].contains(name)
                page = try #require(pages[path == nil ? "panel" : (isPage ? "pages" : "records")])
            }
            let auto = state.installed?[page.component]?.definition(page)?["dataSources"]?.list.contains {
                $0["operation"] == .string(name)
            } == true
            let reply = try await service.invokePage(.object(["action":.string(name == "approve" ? "approve" : "invoke"),
                "hostCapabilities":HostCapability.advertisement,"binding":.id(page.id),"version":.int(page.version),
                "area":.id(area.id),"operation":.string(name),"approval":.id(key),"allow":.bool(allow),
                "requestID":.id(key),"presentationVersion":.int(4),"readOnly":.bool(auto),
                "input":.object(input)]),device:remote.id,delivery:delivery)
            if reply["status"] == .string("waiting"), routes.contains(where: { $0.operation == name && $0.action == "read" }) {
                return try await call("approve",key:key)
            }
            return reply
        }
        let calls = root.appending(path: "calls")
        func mode(_ name: String) throws {
            try Data(name.utf8).write(to: root.appending(path: "case"), options: .atomic)
        }
        let selected: [String:CJ] = ["resource":.string(page)]
        let records: [String:CJ] = ["resource":.string(source)]
        await #expect(throws: ComponentAdapterError.denied) { try await call("page", ["resource":.string(other)]) }
        await #expect(throws: ComponentAdapterError.denied) { try await call("page", records) }
        #expect(!FileManager.default.fileExists(atPath:calls.path))
        try mode("tenant")
        await #expect(throws: ComponentAdapterError.denied) { try await call("page", selected) }
        #expect(try String(contentsOf:calls,encoding:.utf8) == "GET /v1/users/me\n")
        try mode("moved")
        await #expect(throws: ComponentAdapterError.denied) { try await call("schema", records) }
        for (flag, status) in [("403","restricted"),("404","restricted"),("429","rateLimited")] {
            try mode(flag)
            let reply = try await call("page", selected)["data"]
            #expect(reply?["status"] == .string(status))
            #expect(reply?["items"]?.list.isEmpty == true)
            if flag == "429" { #expect(reply?["retryAfter"] == .int(21)) }
        }
        try mode("")
        let snapshot = try #require(try await call("page",selected)["data"])
        #expect(snapshot["path"] == .string(page + " / Same"))
        #expect(snapshot["summary"]?.list.first?["resource"] == .string(page))
        #expect(!String(decoding:try JSONEncoder().encode(snapshot),as:UTF8.self).contains(uid(999)))
        let fields = try #require(try await call("schema",records)["data"]?["items"]?.list)
        #expect(fields.map { $0["title"]?.text } == ["Done","Name","Notes"])
        let blocks = try #require(try await call("blocks", selected)["data"]?["items"]?.list)
        #expect(blocks.map { $0["title"]?.text } == ["Root", "Nested", "☑ Child", "Bold", "unsupported"])
        #expect(blocks.map { $0["depth"]?.intValue } == [0, 1, 1, 0, 0])
        #expect(blocks.map { $0["editable"]?.boolValue } == [false, true, true, false, false])
        #expect(!String(decoding:try JSONEncoder().encode(blocks),as:UTF8.self).contains("Private"))
        let search: [String:CJ] = ["resource":.string(page),"search":.string("Nest")]
        #expect(try await call("blocks", search)["data"]?["items"]?.list.count == 1)
        try mode("partial")
        #expect(try await call("blocks", selected)["data"]?["status"] == .string("partial"))
        try mode("foreign")
        await #expect(throws: ComponentAdapterError.denied) { try await call("query", records) }
        try mode("")
        let first = try #require(try await call("query", records)["data"])
        #expect(first["items"]?.list.first?["name"] == .string("Name"))
        let token = try #require(first["next"])
        #expect(token.uuid != nil)
        let continuation: [String:CJ] = ["resource":.string(source),"cursor":token]
        let second = try #require(try await call("query", continuation)["data"])
        #expect(second["items"]?.list.first?["id"] == .string(uid(10)))
        #expect(second["next"] == nil)
        try mode("repeat")
        await #expect(throws: ComponentAdapterError.conflict) { try await call("query", continuation) }
        try mode("")
        let filter: [String:CJ] = ["resource":.string(source), "property":.string("done"), "type":.string("checkbox"),
                                   "name":.string("Done"), "value":.string("false")]
        let filtered = try #require(try await call("query", filter)["data"]?["items"]?.list.first)
        #expect(filtered["value"] == .string("false"))
        #expect(filtered["property"] == .string("done"))
        let different = filter.merging(["cursor":token]) { $1 }
        await #expect(throws: ComponentAdapterError.denied) { try await call("query", different) }
        let richFilter: [String:CJ] = ["resource":.string(source), "property":.string("abc%23"), "type":.string("rich_text"),
                                       "name":.string("Notes"), "value":.string("Al")]
        #expect(try await call("query", richFilter)["data"]?["items"]?.list.first?["value"] == .string("Alpha"))
        try mode("rename")
        await #expect(throws: ComponentAdapterError.conflict) { try await call("query", filter) }
        try mode("")
        let version = try #require(snapshot["version"])
        func propose(_ operation: String, _ input: [String:CJ]) async throws -> UUID {
            let key = UUID()
            let proposal = try await call(operation,input,key:key)
            #expect(proposal["status"] == .string("waiting"))
            let review = try #require(proposal["review"]?["arguments"]?.stringValue)
            let approved = try JSONDecoder().decode(CJ.self, from: Data(review.utf8))
            #expect(approved == .object(input))
            return key
        }
        func approved(_ op: String, _ input: [String:CJ]) async throws -> CJ {
            let key = try await propose(op, input)
            let receipt = try #require(try await call("approve", key:key)["data"])
            #expect(receipt["status"] == .string("verified"))
            return try #require(receipt["items"]?.list.first)
        }
        let append: [String:CJ] = ["resource":.string(page),"version":version,"type":.string("to_do"),"text":.string("Review")]
        let refusal = try await propose("append", append)
        #expect(try await call("approve", key:refusal, allow:false)["status"] == .string("denied"))
        let stale = try await propose("append", append.merging(["version":.string("stale")]) { $1 })
        await #expect(throws: ComponentAdapterError.conflict) { try await call("approve",key:stale) }
        let edit: [String:CJ] = ["resource":.string(page),"version":version,"type":.string("to_do"),"text":.string("Reviewed"),
                                "id":.string(uid(7)),"old":.string("Child")]
        let staleBlock = try await propose("editblock", edit)
        try mode("concurrent")
        await #expect(throws: ComponentAdapterError.conflict) { try await call("approve",key:staleBlock) }
        try mode("")
        let formatted = edit.merging(["id":.string(uid(8)),"type":.string("paragraph"),"old":.string("Bold")]) { $1 }
        let refused = try await propose("editblock", formatted)
        await #expect(throws: ComponentAdapterError.conflict) { try await call("approve",key:refused) }
        let property = filter.merging(["version":version,"id":.string(uid(9)),"old":.string("false"),"value":.string("true")]) { $1 }
        for flag in ["rename","moved-record"] {
            let pending = try await propose("editproperty", property)
            try mode(flag)
            if flag == "rename" {
                await #expect(throws: ComponentAdapterError.conflict) { try await call("approve",key:pending) }
            } else {
                await #expect(throws: ComponentAdapterError.denied) { try await call("approve",key:pending) }
            }
            try mode("")
        }
        let foreign = try await propose("editproperty", property.merging(["id":.string(uid(99))]) { $1 })
        await #expect(throws: ComponentAdapterError.denied) { try await call("approve",key:foreign) }
        #expect(try await approved("editblock",edit)["title"] == .string("☑ Reviewed"))
        #expect(try await approved("editproperty",property)["value"] == .string("true"))
        let notes = richFilter.merging(["version":version,"id":.string(uid(9)),"old":.string("Alpha"),"value":.string("Beta")]) { $1 }
        #expect(try await approved("editproperty",notes)["value"] == .string("Beta"))
        for (op,target) in [("createpage",page),("createrecord",source)] {
            let creation: [String:CJ] = ["resource":.string(target),"version":version,"title":.string("Same")]
            let created = try await approved(op,creation)
            #expect(created["title"] == .string("Same"))
            #expect(created["id"] != .string(uid(1)))
        }
        #expect(try await approved("append",append)["title"] == .string("☐ Review"))
        let paragraph = append.merging(["type":.string("paragraph"),"text":.string("Check result")]) { $1 }
        let lost = try await propose("append", paragraph)
        try mode("lost")
        await #expect(throws: ComponentAdapterError.unknown) { try await call("approve",key:lost) }
        #expect(try await call("append",paragraph,key:lost)["status"] == .string("unknown"))
        try mode("")
        let observed = try #require(try await call("blocks",selected)["data"]?["items"]?.list)
        #expect(observed.filter { $0["title"] == .string("Check result") }.count == 1)
        let activity = try String(contentsOf:calls,encoding:.utf8).split(separator:"\n")
        #expect(activity.filter { $0.hasPrefix("PATCH") }.count == 5)
        #expect(activity.filter { $0.hasPrefix("POST /v1/pages") }.count == 2)
        #expect(!activity.contains(where: { $0.contains(uid(99)) || $0.contains(uid(12)) }))
        _ = try await manage("disconnect", ["connection":.id(id)])
        await #expect(throws: (any Error).self) { try await call("page", selected) }
    }
}
#endif
