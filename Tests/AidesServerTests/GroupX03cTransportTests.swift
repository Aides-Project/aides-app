#if DEBUG
import AidesCore
import AidesExecution
import Foundation
import Testing
@testable import AidesServer

struct GroupX03cTransportTests {
    @Test func approvedRemoteEditAndRevocationThroughTLS() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path:UUID().uuidString)
        try FileManager.default.createDirectory(at:root,withIntermediateDirectories:false)
        defer { try? FileManager.default.removeItem(at:root) }
        let process = Process(), pipe = Pipe()
        let script = URL(filePath:#filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appending(path:"Fixtures/Transport/nextcloud_contacts.py")
        process.executableURL = URL(filePath:"/usr/bin/python3")
        process.arguments = ["-I",script.path]
        process.currentDirectoryURL = root
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        try process.run()
        defer { stopLoopbackServer(process) }
        let line = String(decoding:pipe.fileHandleForReading.availableData,as:UTF8.self)
        let port = try #require(Int(line.trimmingCharacters(in:.whitespacesAndNewlines)))
        let anchor = try Data(contentsOf:root.appending(path:"ca.der"))
        let transport = ServiceTransport(loopbackTestAnchor:anchor,port:port)
        try await OAuthCoordinator.$current.withValue(OAuthCoordinator(transport:transport)) {
            try await exercise(AccountFixture(root.appending(path:"workspace")),transport:transport)
        }
    }

    private func exercise(_ f:AccountFixture,transport:ServiceTransport) async throws {
        let manifest = """
        {"id":"contacts","name":"Contacts","version":"1.2.0","minAidesVersion":"0.8.3","schemaVersion":1,
         "connectors":[{"id":"carddav","name":"Nextcloud","entry":"connector/carddav.json"}],
         "views":[{"id":"carddav","name":"Book","entry":"views/carddav.json","requires":["connector:carddav"]}]}
        """
        let routes = GroupX03c.routes.filter { ["search","phones","update"].contains($0.operation) }
        let ops = routes.map { route in
            """
            {"id":"\(route.operation)","name":"Card","effects":["\(route.action)","outbound"],"availability":["view"],
             "resources":["book"],"connection":"carddav","input":{"type":"object","additionalProperties":true},
             "output":{"type":"object","additionalProperties":true},
             "execution":{"adapter":"host","capability":"service","action":"\(route.action)","version":1,
             "profile":{"id":"carddav"}}}
            """
        }
        let connector = """
        {"connections":[{"id":"carddav","origin":"https://carddav.invalid"}],
         "resources":[{"id":"book","type":"resource"}],"operations":[\(ops.joined(separator:","))]}
        """
        let view = """
        {"title":"Book","layout":[{"type":"text","text":"Book"}],
         "dataSources":[{"id":"search","operation":"search"}],
         "actions":[{"id":"phones","operation":"phones"},{"id":"update","operation":"update"}]}
        """
        let archive = LocalImport(source:"test",files:["component.json":Data(manifest.utf8),
            "connector/carddav.json":Data(connector.utf8),"views/carddav.json":Data(view.utf8)])
        let registry = ComponentRegistry(workspace:f.service.host.directory,testImports:true)
        let token = UUID()
        try archive.stage(in:f.service.host.directory,id:token)
        let before = await f.service.store.snapshot()
        let installed = try await OperationGateway(registry:registry).manage(
            .object(["action":.string("install"),"token":.id(token),"revision":.int(before.contextRevision ?? 0),
                     "hostCapabilities":HostCapability.advertisement]),device:f.owner.id,service:f.service)
        let id = try installed.identifier("installation")
        try await f.service.store.update { state in
            state.components.areaMembers = [f.area.id:[id.uuidString]]
        }
        let workspace = try #require(before.workspaceID)
        let choices: [String:CJ] = ["workspaceID":.id(workspace),"entry":.string("carddav"),"installation":.id(id)]
        let request = choices.merging(["name":.string("Work"),"endpoint":.string("https://origin.test:8443/cloud"),
            "privateNetwork":.bool(false),"confirmed":.bool(true),
            "scopes":.array(Set(routes.flatMap(\.scopes)).sorted().map(CJ.string))]) { _,v in v }
        let start = try await f.manage("nextcloudBegin",request)
        let poll = ["workspaceID":CJ.id(workspace),"flow":try #require(start["flow"])]
        _ = try await f.manage("nextcloudPoll",poll)
        let connected = try await f.manage("nextcloudPoll",poll)
        let account = try connected.identifier("connection")
        let books = try await f.manage("nextcloudChoices",choices.merging(["connection":.id(account)]) { _,v in v })
        #expect(books["items"]?.list.first?["id"] == .string("contacts"))
        let page = try await f.service.store.update { state -> ComponentBinding in
            try state.saveBinding(.object(["installation":.id(id),"area":.id(f.area.id),"kind":.string("connector"),
                "entry":.string("carddav"),"resources":.array([.string("contacts")]),"connection":.id(account),
                "dataPurposes":.array([.string("display")]),
                "operations":.array(routes.map { .string($0.operation) })]),registry:registry,device:f.owner.id)
            let source = try #require(state.bindings?.last)
            try state.saveBinding(.object(["installation":.id(id),"area":.id(f.area.id),"kind":.string("view"),
                "entry":.string("carddav"),"connector":.id(source.id)]),registry:registry,device:f.owner.id)
            return try #require(state.bindings?.last)
        }
        let delivery = ComponentDelivery(testHostHandler:{ try await ServiceHost.execute($0,transport:transport) })
        func invoke(_ op:String,_ input:[String:CJ],as device:UUID) async throws -> CJ {
            let key = UUID()
            var fields: [String:CJ] = ["action":.string("invoke"),"hostCapabilities":HostCapability.advertisement,
                "binding":.id(page.id),"version":.int(page.version),"area":.id(page.area),"operation":.string(op),
                "requestID":.id(key),"presentationVersion":.int(4),"readOnly":.bool(op == "search"),
                "input":.object(input)]
            let result = try await f.service.invokePage(.object(fields),device:device,delivery:delivery)
            if result["status"] != .string("waiting") {
                #expect(op == "search")
                return result
            }
            fields["action"] = .string("approve")
            fields["approval"] = .id(key)
            fields["allow"] = .bool(true)
            let state = await f.service.store.snapshot()
            fields["reviewDigest"] = try state.reviewPage(key,payload:.object(fields),device:device)["reviewDigest"]
            return try await f.service.invokePage(.object(fields),device:device,delivery:delivery)
        }
        let search: [String:CJ] = ["query":.string("Alex"),"offset":.int(0)]
        let listing = try await invoke("search",search,as:f.remote.id)
        let selected = try #require(listing["data"]?["items"]?.list.first?["id"])
        let phones = try await invoke("phones",["id":selected],as:f.remote.id)
        let work = try #require(phones["data"]?["items"]?.list.last)
        #expect(work["label"] == .string("work"))
        let edit = try await invoke("update",["id":selected,"selectedName":.string("Alex"),"field":.string("phone"),
            "index":try #require(work["index"]),"previous":try #require(work["value"]),"value":.string("+12025550109")],
            as:f.remote.id)
        #expect(edit["data"]?["verified"] == .bool(true))
        let current = try await invoke("search",search,as:f.owner.id)
        let fresh = try #require(current["data"]?["items"]?.list.first?["id"])
        let updated = try await invoke("phones",["id":fresh],as:f.owner.id)
        #expect(updated["data"]?["items"]?.list.map { $0["value"] } == [.string("+12025550100"),.string("+12025550109")])
        let state = await f.service.store.snapshot()
        let identity = try #require(state.accounts.links[account]?.account)
        let scope: [String:CJ] = ["workspaceID":.id(workspace),"account":.id(identity),"connections":.array([.id(account)])]
        let impact = try await f.manage("accountImpact",scope.merging(["remove":.bool(false)]) { _,v in v })
        let review = scope.merging(["preview":try #require(impact["preview"])]) { _,v in v }
        let receipt = try await f.manage("accountDisconnect",review)
        #expect(receipt["local"] == .string("disconnected"))
        #expect(receipt["results"]?.list.first?["provider"] == .string("accepted"))
        await #expect(throws:(any Error).self) { try await invoke("phones",["id":fresh],as:f.owner.id) }
    }
}
#endif
