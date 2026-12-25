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
                "operations":.array(names.map(CJ.string)),"eligible":.bool(path != nil)]),registry:registry)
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
        func call(_ name: String, _ input: [String:CJ] = [:], key: UUID = UUID(), allow: Bool = true,
                  on server: AidesService? = nil) async throws -> CJ {
            let instance = server ?? service
            let state = await instance.store.snapshot()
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
            let reply = try await instance.invokePage(.object(["action":.string(name == "approve" ? "approve" : "invoke"),
                "hostCapabilities":HostCapability.advertisement,"binding":.id(page.id),"version":.int(page.version),
                "area":.id(area.id),"operation":.string(name),"approval":.id(key),"allow":.bool(allow),
                "requestID":.id(key),"presentationVersion":.int(4),"readOnly":.bool(auto),
                "input":.object(input)]),device:remote.id,delivery:delivery)
            if reply["status"] == .string("waiting"), routes.contains(where: { $0.operation == name && $0.action == "read" }) {
                return try await call("approve",key:key,on:instance)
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
        for flag in ["tenant", "personal", "no-owner"] {
            try mode(flag)
            await #expect(throws: ComponentAdapterError.denied) { try await call("page", selected) }
        }
        #expect(try String(contentsOf:calls,encoding:.utf8) == String(repeating:"GET /v1/users/me\n", count:3))
        try mode("moved")
        await #expect(throws: ComponentAdapterError.denied) { try await call("schema", records) }
        for (flag, status) in [("403","restricted"),("404","restricted"),("429","rateLimited")] {
            try mode(flag)
            let reply = try await call("page", selected)["data"]
            #expect(reply?["status"] == .string(status))
            #expect(reply?["items"]?.list.isEmpty == true)
            if flag == "429" {
                #expect(reply?["retryAfter"] == .int(1))
                let count = try Data(contentsOf:calls).count
                try mode("")
                #expect(try await call("schema", records)["data"]?["status"] == .string("rateLimited"))
                #expect(try Data(contentsOf:calls).count == count)
                try await Task.sleep(for:.milliseconds(1050))
            }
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
        try await Task.sleep(for:.milliseconds(1050))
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
        let rejected = try await propose("append", append)
        try mode("reject-append")
        await #expect(throws:ComponentAdapterError.denied) { try await call("approve",key:rejected) }
        try mode("")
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
        let beforeReplay = try Data(contentsOf:calls)
        let recovered = try await AidesService(host:host)
        #expect(try await call("append",paragraph,key:lost,on:recovered)["status"] == .string("unknown"))
        #expect(try Data(contentsOf:calls) == beforeReplay)
        try mode("")
        let observed = try #require(try await call("blocks",selected)["data"]?["items"]?.list)
        #expect(observed.filter { $0["title"] == .string("Check result") }.count == 1)
        let activity = try String(contentsOf:calls,encoding:.utf8).split(separator:"\n")
        #expect(activity.filter { $0.hasPrefix("PATCH") }.count == 6)
        #expect(activity.filter { $0.hasPrefix("POST /v1/pages") }.count == 2)
        #expect(!activity.contains(where: { $0.contains(uid(99)) || $0.contains(uid(12)) }))
        let secondArea = Area(name:"Second",icon:.book,sortOrder:1)
        let secondAccount = try await manage("connect", [
            "installation":.id(installation),"entry":.string(entry),"origin":.string(NotionService.origin),
            "declaration":.string("notion"),"name":.string("Read only"),"method":.string("token"),
            "subject":.string(uid(4)),"scopes":.array([.string("content.read")]),"secret":.string("second")])
        let secondID = try secondAccount.identifier("connection")
        let otherPage = try await service.store.update { state in
            state.app.areas.append(secondArea)
            state.components.areaMembers?[secondArea.id] = [installation.uuidString]
            try state.saveBinding(.object(["installation":.id(installation),"area":.id(secondArea.id),
                "kind":.string("connector"),"entry":.string(entry),"resources":.array([.string(other)]),
                "connection":.id(secondID),"operations":.array([.string("page"),.string("append")])]),registry:registry)
            let grant = try #require(state.bindings?.last)
            try state.saveBinding(.object(["installation":.id(installation),"area":.id(secondArea.id),
                "kind":.string("view"),"entry":.string(path == nil ? "panel" : "pages"),"connector":.id(grant.id)]),registry:registry)
            return try #require(state.bindings?.last)
        }
        func readOnly(_ op: String, key: UUID = UUID(), on host: AidesService) async throws -> CJ {
            let args = op == "append" ? append.merging(["resource":.string(other)]) { $1 } : [:]
            return try await host.invokePage(.object(["action":.string(op == "approve" ? "approve" : "invoke"),
                "binding":.id(otherPage.id),"area":.id(secondArea.id),"version":.int(otherPage.version),
                "operation":.string(op),"approval":.id(key),"allow":.bool(true),"requestID":.id(key),
                "input":.object(args),"hostCapabilities":HostCapability.advertisement,"presentationVersion":.int(4),
                "readOnly":.bool(op == "page")]),device:remote.id,delivery:delivery)
        }
        #expect(try await readOnly("page", on:service)["data"]?["resource"] == .string(other))
        let unauthorized = UUID()
        #expect(try await readOnly("append",key:unauthorized,on:service)["status"] == .string("waiting"))
        await #expect(throws:ComponentAdapterError.denied) { try await readOnly("approve",key:unauthorized,on:service) }
        if path != nil {
            let connector = try await service.store.snapshot().pageConnector(#require(pages["records"]))
            let widget = try await service.store.update { state in
                try state.saveBinding(.object(["installation":.id(installation),"area":.id(area.id),
                    "kind":.string("widget"),"entry":.string("recent"),"connector":.id(connector.id)]),registry:registry)
                return try #require(state.bindings?.last)
            }
            let recent = try await service.invokePage(.object(["action":.string("invoke"),"area":.id(area.id),
                "binding":.id(widget.id),"version":.int(widget.version),"operation":.string("query"),"requestID":.id(UUID()),
                "hostCapabilities":HostCapability.advertisement,"presentationVersion":.int(4),"readOnly":.bool(true),
                "input":.object(records)]),device:remote.id,delivery:delivery)
            #expect(recent["data"]?["summary"]?.list.first?["resource"] == .string(source))
            let agentInput = paragraph.merging(["text":.string("Agent change")]) { $1 }
            try await agent(service, registry:registry, source:connector, remote:remote, delivery:delivery,
                            calls:calls, input:.object(agentInput))
            let refreshed = try #require(try await call("blocks",selected)["data"]?["items"]?.list)
            #expect(refreshed.filter { $0["value"] == .string("Agent change") }.count == 1)
        }
        let pending = try await propose("append", append)
        _ = try await manage("rotateAccount",["connection":.id(id),"secret":.string("rotated"),
                                               "scopes":.array([.string("content.read")])])
        #expect(await service.store.snapshot().components.receipts[pending]?["status"] == .string("denied"))
        await #expect(throws:(any Error).self) { try await call("approve", key:pending) }
        _ = try await manage("disconnect", ["connection":.id(id)])
        let reopened = try await AidesService(host:host)
        #expect(try await readOnly("page", on:reopened)["data"]?["resource"] == .string(other))
        await #expect(throws: (any Error).self) { try await call("page", selected,on:reopened) }
    }
    private func agent(_ service: AidesService, registry: ComponentRegistry, source: ComponentBinding,
                       remote: PairedDevice, delivery: ComponentDelivery, calls: URL, input: CJ) async throws {
        let store = service.store
        let gateway = OperationGateway(registry:registry)
        let connection = CloudConnection(method:.openAIKey,isEnabled:true)
        let model = ModelProfile(name:"Cloud",kind:.openAI,endpoint:"",model:"fixture",
                                 hasCredential:true,connectionID:connection.id)
        let chat = Chat(title:"Synthetic",role:.area,areaID:source.area)
        try await store.update { state in
            state.app.cloudConnections = [connection]
            state.app.models = [model]
            state.app.chats = [chat]
            state.contextRevision = state.contextRevision ?? 0
            state.revise()
        }
        let state = await store.snapshot()
        try service.host.saveAPIKey("synthetic-model-token",for:state.keyFiles(for:connection).id(for:model))
        var selected = TurnSelection(revision:state.contextRevision ?? 0)
        selected.lookup = true
        selected.approved = [source.id]
        selected.modelID = model.id
        selected.connectionID = connection.id
        selected.credentialRevision = connection.credentialRevision
        let message = NewMessage(text:"Append a paragraph to the selected Notion page",modelID:model.id,approveCloud:true,
            cloudPreferenceRevision:nil,computerObservation:nil,attachments:nil,toolkitResourceID:nil,
            toolkitMailAccountID:nil,selection:selected)
        _ = try await service.message(in:chat.id,input:message,deviceID:remote.id)
        let task = try #require(try await store.claimQueuedReply()).run.id
        let latest: @Sendable () async -> ServerState = { await store.snapshot() }
        func approve(_ name: String, _ args: CJ) async throws {
            let pin = try #require(await latest().context.requests[task])
            let count = try Data(contentsOf:calls).count
            await #expect(throws:ApprovalWait.self) {
                try await gateway.invokeAgent(store:store,request:pin,binding:source,operation:name,input:args,
                    host:service.host,delivery:delivery,requestKey:name)
            }
            let details = try await service.operationDetails(task,device:remote.id)
            let review = try #require(details.componentReview)
            #expect(try Data(contentsOf:calls).count == count)
            let decision = OperationDecision(id:try review.identifier("operationID"),fingerprint:try review.field("digest"),
                                             sequence:try #require(details.sequence),approve:true)
            _ = try await service.decide(task,input:decision,device:remote.id)
            let claim = try #require(try await store.claimQueuedReply())
            let snapshot = await latest()
            let current = try #require(snapshot.context.requests[task])
            let context = try ChatContextPreparation.prepare(work:claim.run,model:model,snapshot:snapshot)
            var turn = try await TurnSession(current,latest:latest,work:claim.run,model:model,registry:registry,
                base:context,recovering:true,componentStore:store,componentHost:service.host,delivery:delivery)
            try await turn.continueActions(latest:latest)
        }
        try await approve("page", .object(["resource":try #require(input["resource"])]))
        try await approve("append", input)
        let receipts = await latest().agentReceipts(task)
        #expect(receipts.count == 2)
        #expect(receipts.allSatisfy { $0.1["status"] == .string("ok") })
    }
}
#endif
