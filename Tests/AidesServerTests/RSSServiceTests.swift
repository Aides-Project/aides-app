#if DEBUG
import AidesCore
import AidesExecution
import Foundation
import Testing
@testable import AidesServer

private struct RSSFixture: Sendable {
    let root: URL
    let service: AidesService
    let transport: ServiceTransport
    let owner = PairedDevice(name:"Host")
    let remote = PairedDevice(name:"Viewer")
    let area = Area(name:"Area",icon:.book,sortOrder:0)
    let other = Area(name:"Second",icon:.book,sortOrder:1)
    let installation: UUID
    let url = "https://origin.test/feed"

    init(root: URL, transport: ServiceTransport) async throws {
        self.root = root
        self.transport = transport
        let host = try Host(environment:["AIDES_DATA_DIR":root.appending(path:"workspace").path])
        service = try await AidesService(host:host)
        let manifest = #"""
        {"id":"demo","name":"Demo","schemaVersion":1,"minAidesVersion":"0.8.0","version":"1.0.0",
         "connectors":[{"id":"source","name":"Source","entry":"connector/source.json"}],
         "views":[{"id":"panel","name":"Panel","entry":"views/panel.json","requires":["connector:source"]}],
         "widgets":[{"id":"card","name":"Card","entry":"widgets/card.json","requires":["connector:source"]}]}
        """#
        let ops = RSSService.routes.map { route in
            let capability = route.action == "refresh" ? "sync" : "service"
            let callers = route.callers.sorted().map { "\"\($0)\"" }.joined(separator:",")
            let preview = route.operation == "article" ? #","contentPreview":{"type":"object","additionalProperties":true}"# : ""
            return #"""
            {"id":"\#(route.operation)","name":"Test","effects":["read","outbound"],"availability":[\#(callers)],
            "resources":["feed"],"input":{"type":"object","additionalProperties":true},
            "output":{"type":"object","required":["source","asOf","stale","status","items"],"properties":{
              "source":{"type":"string"},"asOf":{"type":"string"},"status":{"type":"string"},
              "stale":{"type":"boolean"},"retryAfter":{"type":"integer"},"text":{"type":"string"},
              "items":{"type":"array","items":{"type":"object","additionalProperties":true}}\#(preview)}},
            "execution":{"adapter":"host","capability":"\#(capability)","action":"\#(route.action)","version":1,"profile":{"id":"rss"}}}
            """#
        }
        let body = #"{"resources":[{"id":"feed"}],"operations":[\#(ops.joined(separator:","))]}"#
        let view = #"""
        {"title":"Panel","dataSources":[{"id":"cached","operation":"cached"},{"id":"auto","operation":"timeline"}],
         "actions":[{"id":"fetch","operation":"timeline"},{"id":"open","operation":"article"}],
         "layout":[{"type":"button","action":"fetch"},{"type":"button","action":"open"}]}
        """#
        let widget = #"""
        {"title":"Card","dataSources":[{"id":"recent","operation":"cached"}],
         "layout":[{"type":"stat","title":"Recent","source":"recent","fields":["asOf"]}]}
        """#
        let archive = LocalImport(source:"test",files:["component.json":Data(manifest.utf8),
            "connector/source.json":Data(body.utf8),"views/panel.json":Data(view.utf8),
            "widgets/card.json":Data(widget.utf8)])
        installation = try await service.store.update { [owner,remote,area,other] state in
            state.app.devices += [owner,remote]
            var profile = DeviceProfile(owner.id,alias:"Host")
            profile.verifiedHost = true
            state.devices = DeviceBoard()
            state.devices?.host = owner.id
            state.devices?.profiles = [profile]
            state.app.areas += [area,other]
            try ComponentRegistry(workspace:host.directory).install(archive,state:&state)
            let id = try #require(state.installed?.values.first?.installation)
            state.components.areaMembers = [area.id:[id.uuidString],other.id:[id.uuidString]]
            return id
        }
    }

    static func run(_ test: (RSSFixture) async throws -> Void) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at:root,withIntermediateDirectories:false)
        defer { try? FileManager.default.removeItem(at:root) }
        let server = Process(), pipe = Pipe()
        let script = URL(filePath:#filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appending(path:"Fixtures/Transport/rss.py")
        server.executableURL = URL(filePath:"/usr/bin/python3")
        server.arguments = ["-I", script.path]
        server.currentDirectoryURL = root
        server.standardOutput = pipe
        server.standardError = FileHandle.nullDevice
        try server.run()
        defer { stopLoopbackServer(server) }
        let line = String(decoding:pipe.fileHandleForReading.availableData,as:UTF8.self)
        let port = try #require(Int(line.trimmingCharacters(in:.whitespacesAndNewlines)))
        let anchor = try Data(contentsOf:root.appending(path:"ca.der"))
        let fixture = try await Self(root:root,transport:ServiceTransport(loopbackTestAnchor:anchor,port:port))
        try await test(fixture)
    }

    var calls: [String] {
        let data = (try? Data(contentsOf:root.appending(path:"calls"))) ?? Data()
        return String(decoding:data,as:UTF8.self).split(separator:"\n").map(String.init)
    }

    func mode(_ mode: String) throws {
        let file = root.appending(path:"mode")
        if mode.isEmpty { try FileManager.default.removeItem(at:file) }
        else { try Data(mode.utf8).write(to:file,options:.atomic) }
    }

    var delivery: ComponentDelivery {
        ComponentDelivery(testHostHandler: { [transport] request in
            if request.capability == "sync" { return try await SyncHost.execute(request,adapters:[RSSService.self],transport:transport) }
            return try await ServiceHost.execute(request,adapters:[RSSService.self],transport:transport)
        })
    }

    func manage(_ action:String, _ fields:[String:CJ]) async throws {
        var payload = fields
        payload["action"] = .string(action)
        payload["hostCapabilities"] = HostCapability.advertisement
        payload["revision"] = .int(await service.store.snapshot().contextRevision ?? 0)
        let gateway = OperationGateway(registry:ComponentRegistry(workspace:service.host.directory))
        _ = try await gateway.manage(.object(payload),device:remote.id,service:service)
    }

    func bind(_ area:Area, address:String? = nil) async throws -> (ComponentBinding,ComponentBinding) {
        let ops = RSSService.routes.map { CJ.string($0.operation) }
        try await manage("bind",["binding":.object(["installation":.id(installation),"area":.id(area.id),
            "kind":.string("connector"),"entry":.string("source"),"resources":.array([.string(address ?? url)]),
            "eligible":.bool(true),"operations":.array(ops)])])
        let first = await service.store.snapshot()
        let connector = try #require(first.bindings?.last)
        try await manage("bind",["binding":.object(["installation":.id(installation),"area":.id(area.id),
            "kind":.string("view"),"entry":.string("panel"),"connector":.id(connector.id)])])
        let latest = await service.store.snapshot()
        return (connector,try #require(latest.bindings?.last))
    }

    func call(_ page:ComponentBinding, _ operation:String, _ input:[String:CJ] = [:], automatic:Bool = false,
              device: UUID? = nil, on server: AidesService? = nil, envelope: Bool = false) async throws -> CJ {
        let key = UUID()
        func invoke(_ action:String) async throws -> CJ {
            try await (server ?? service).invokePage(.object(["action":.string(action),
                "hostCapabilities":HostCapability.advertisement,"binding":.id(page.id),"version":.int(page.version),
                "area":.id(page.area),"operation":.string(operation),"requestID":.id(key),"approval":.id(key),
                "allow":.bool(true),"readOnly":.bool(operation == "cached" || automatic),
                "input":.object(input)]), device:device ?? remote.id,delivery:delivery)
        }
        let pending = try await invoke("invoke")
        let result = pending["status"] == .string("waiting") ? try await invoke("approve") : pending
        if envelope { return result }
        return try #require(result["data"])
    }

    func sync(_ id:UUID, on server:AidesService? = nil, by device:UUID? = nil) async throws -> AutomationRule {
        let app = server ?? service
        _ = try await app.triggerAutomation(.object(["action":.string("runRule"),"requestID":.id(UUID()),
            "rule":.id(id)]),device:device ?? remote.id)
        let gateway = ModelGateway(host:app.host, store:app.store, chatGPT:app.chatGPT,
                                   localModels:app.localModels,client:ModelClient())
        try await app.automationTick(gateway:gateway,delivery:delivery)
        let state = await app.store.snapshot()
        return try state.automation(#require(state.components.rules[id]))
    }

    func agent(_ connector:ComponentBinding, _ operation:String, _ input:[String:CJ] = [:],
               selected:Bool = true, cloud:Bool = false, approved:Bool = true) async throws -> CJ {
        let state = await service.store.snapshot()
        let definition = try #require(state.installed?[connector.component]?.definition(connector))
        let op = try #require(definition["operations"]?.list.first { $0["id"] == .string(operation) })
        let profile = ModelProfile(name:"Synthetic", kind:cloud ? .openAI : .mock, endpoint:"",
                                   model:"fixture", connectionID:cloud ? UUID() : nil)
        let basis = TaskBasis(target:.init(profile), method:cloud ? .openAIKey : nil, reviewer:nil,refiner:nil,
            refinementEpoch:nil, automaticEpochs:[], approvedCloud:approved, cloudPreferenceRevision:nil,
            selectionDigest:"", originDigest:"", attachmentDigest:nil, reference:nil, notes:[:], bindings:[:],
            packages:[:], documents:[:], operationGrants:nil, agentVersion:1,selectedConnectors:selected ? [connector.id] : [])
        let request = HostRequest(input:.object(input), operation:op,execution:try #require(op["execution"]),
            settings:try #require(state.components.settings[connector.id]),action:"read", capability:"service",caller:"agent",
            profile:"rss",binding:connector,device:remote.id,id:UUID(),target:owner.id,directory:nil,host:service.host,
            store:service.store,selector:url,localModel:!cloud,conditional:nil,check:{},credential:{ nil },mailBasis:basis)
        return try await ServiceHost.execute(request,adapters:[RSSService.self],transport:transport)
    }
}

// These integration fixtures share the process-wide four-request feed budget.
// Each case still exercises concurrency within its own workspace.
@Suite(.serialized)
struct RSSServiceTests {
    @Test func foregroundConditionalFetchH4AndNoTracking() async throws {
        try await RSSFixture.run { f in
            let (_,page) = try await f.bind(f.area)
            let (_,other) = try await f.bind(f.other)
            #expect(try await f.call(page,"cached")["status"] == .string("unavailable"))
            await #expect(throws:(any Error).self) { try await f.call(page,"timeline",automatic:true) }
            await #expect(throws:(any Error).self) { try await f.call(page,"timeline",["resource":.string("https://other.test/feed")]) }
            await #expect(throws:(any Error).self) { try await f.call(page,"timeline",["url":.string("https://other.test/feed")]) }
            #expect(f.calls.isEmpty)
            let initial = try await f.call(page,"timeline")
            #expect(initial["status"] == .string("ok"))
            #expect(initial["source"] == .string(f.url))
            let row = try #require(initial["items"]?.list.first)
            #expect(row["summary"] == .string("Selected paragraph"))
            #expect(try await f.call(page,"cached")["items"] == initial["items"])
            #expect(try await f.call(page,"cached",device:f.owner.id)["status"] == .string("unavailable"))
            #expect(try await f.call(other,"cached")["status"] == .string("unavailable"))
            #expect(f.calls.count == 1)
            #expect(try await f.call(page,"timeline")["items"] == initial["items"])
            #expect(f.calls.last == "/feed \"first\"")
            let searched = try await f.call(page,"timeline",["query":.string("OTHER")])
            #expect(searched["items"]?.list.count == 1)
            #expect(searched["items"]?.list.first?["title"] == .string("Second"))
            let selection = ["id":try #require(row["id"]),"version":try #require(row["version"])]
            let article = try await f.call(page,"article",selection)
            let preview = try #require(article["contentPreview"])
            #expect(preview["blocked"] == .bool(true))
            #expect(preview["untrusted"] == .bool(true))
            #expect(preview["blocks"]?.list.first?["link"] == .string("https://origin.test/post"))
            #expect(preview["blocks"]?.list.last?["text"] == .string("Selected paragraph"))
            #expect(f.calls.count == 4 && f.calls.allSatisfy { $0.hasPrefix("/feed ") })
            try f.mode("new")
            await #expect(throws:(any Error).self) { try await f.call(page,"article",selection) }
            try f.mode("limited")
            let limited = try await f.call(page,"timeline")
            #expect(limited["status"] == .string("rateLimited") && limited["retryAfter"] == .int(900))
            #expect(try await f.call(page,"timeline")["status"] == .string("rateLimited"))
            let cached = try await f.call(page,"cached")
            #expect(cached["stale"] == .bool(true) && cached["items"] == initial["items"])
            #expect(f.calls.count == 6)
        }
    }

    @Test func limitsAndPrivateRedirectFailClosed() async throws {
        try await RSSFixture.run { f in
            let (_,page) = try await f.bind(f.area,address:"https://origin.test/private")
            await #expect(throws:(any Error).self) { try await f.call(page,"timeline") }
            #expect(f.calls == ["/private "])
            let (_,other) = try await f.bind(f.other)
            for value in ["invalid","error","oversize"] {
                try f.mode(value)
                await #expect(throws:(any Error).self) { try await f.call(other,"timeline") }
            }
            #expect(f.calls.count == 4)
            #expect(try await f.call(other,"cached")["status"] == .string("unavailable"))
        }
    }

    @Test func agentSelectsExactlyOneVersionAndNoImplicitCloudUse() async throws {
        try await RSSFixture.run { f in
            let (connector,_) = try await f.bind(f.area)
            await #expect(throws: ComponentAdapterError.denied) { try await f.agent(connector,"find",selected:false) }
            await #expect(throws: ComponentAdapterError.denied) { try await f.agent(connector,"find",cloud:true,approved:false) }
            await #expect(throws: ComponentAdapterError.denied) { try await f.agent(connector,"cached") }
            await #expect(throws: ComponentAdapterError.invalid) { try await f.agent(connector,"extract") }
            #expect(f.calls.isEmpty)
            let found = try await f.agent(connector,"find",["query":.string("First")])
            #expect(found["items"]?.list.count == 1)
            let row = try #require(found["items"]?.list.first)
            #expect(row["summary"] == nil && row["text"] == nil)
            let selection = ["id":try #require(row["id"]),"version":try #require(row["version"])]
            let article = try await f.agent(connector,"extract",selection,cloud:true)
            #expect(article["text"] == .string("Selected paragraph"))
            #expect(article["items"]?.list == [row] && article["source"] == .string(f.url))
            try f.mode("secret")
            let next = try await f.agent(connector,"find")
            let changed = try #require(next["items"]?.list.first)
            let secret = ["id":try #require(changed["id"]),"version":try #require(changed["version"])]
            await #expect(throws: ComponentAdapterError.denied) { try await f.agent(connector,"extract",secret) }
            await #expect(throws: ComponentAdapterError.conflict) { try await f.agent(connector,"extract",selection) }
        }
    }

    @Test func unchangedRefreshCanSupersedeAPrivateForegroundRead() async throws {
        try await RSSFixture.run { f in
            let (connector, page) = try await f.bind(f.area)
            try await f.manage("bind", ["binding": .object(["installation": .id(f.installation), "area": .id(f.area.id),
                "kind": .string("widget"), "entry": .string("card"), "connector": .id(connector.id)])])
            let initial = await f.service.store.snapshot()
            let widget = try #require(initial.bindings?.last)
            try await placeFirstBoundWidget(widget, on: f.service, as: f.owner.id)
            func stamp(_ state: ServerState, _ reader: UUID) throws -> String {
                try #require(state.componentPublication(for: reader)?.sources[widget.id.uuidString]?.content)
            }
            try await f.manage("automate", ["binding": .id(connector.id), "name": .string("Read"),
                "operation": .string("refresh"), "network": .bool(true), "budget": .int(10),
                "trigger": .string("schedule"), "schedule": .string("14:00"),
                "input": .object(["resource": .string(f.url)]), "timeZone": .string("UTC")])
            let enabled = await f.service.store.snapshot()
            let id = try #require(enabled.components.rules.keys.first)
            let first = try await f.sync(id)
            try #require(first.status == .completed)
            let a = await f.service.store.snapshot()
            var staged = a
            var checkpoint = try #require(try a.components.checkpoint(id))
            try checkpoint.accept(.unchanged)
            try staged.components.saveCheckpoint(checkpoint, for: id)
            #expect(try stamp(staged, f.remote.id) == stamp(a, f.remote.id))

            // The service orders private and scheduled reads by whole seconds.
            try await Task.sleep(for: .milliseconds(1100))
            try f.mode("new")
            _ = try await f.call(page, "timeline")
            let b = await f.service.store.snapshot()
            #expect(try stamp(a, f.owner.id) == stamp(b, f.owner.id))
            #expect(try stamp(a, f.remote.id) != stamp(b, f.remote.id))
            let foreground = try await f.call(widget, "cached", envelope: true)
            let newer = try #require(foreground["data"])
            #expect(foreground["widgetTiming"]?["unavailableAt"] != nil)
            let original = try await f.call(widget, "cached", device: f.owner.id)
            #expect(newer["items"] != original["items"])

            try f.mode("")
            let completed = try await f.sync(id)
            try #require(completed.status == .completed)
            let c = await f.service.store.snapshot()
            #expect(try a.components.checkpoint(id)?.publicationDigest() == c.components.checkpoint(id)?.publicationDigest())
            #expect(try stamp(c, f.remote.id) != stamp(b, f.remote.id))
            #expect(try stamp(c, f.owner.id) != stamp(b, f.owner.id))
            let scheduled = try await f.call(widget, "cached", envelope: true)
            #expect(scheduled["widgetTiming"] == nil)
            let current = try #require(scheduled["data"])
            #expect(current["items"] == original["items"] && current["asOf"] == completed.result?["asOf"])
            #expect(f.calls == ["/feed ", "/feed ", "/feed \"first\""])
        }
    }

    @Test func conditionalSyncAcrossRestartAndForegroundThrottle() async throws {
        try await RSSFixture.run { f in
            let (connector,page) = try await f.bind(f.area)
            var fields: [String:CJ] = ["binding":.id(connector.id), "name":.string("Read"),
                "operation":.string("refresh"), "network":.bool(false), "budget":.int(10),
                "trigger":.string("schedule"), "schedule":.string("14:00"),
                "input":.object(["resource":.string(f.url)]), "timeZone":.string("UTC")]
            await #expect(throws:(any Error).self) { try await f.manage("automate",fields) }
            fields["network"] = .bool(true)
            try await f.manage("automate",fields)
            let state = await f.service.store.snapshot()
            let key = try #require(state.components.rules.keys.first)
            let initial = try await f.sync(key)
            #expect(initial.status == .completed)
            #expect(initial.result?["items"]?.list.count == 2)
            let server = try await AidesService(host:f.service.host)
            let refreshed = try await f.sync(key,on:server)
            #expect(refreshed.status == .completed && refreshed.result?["items"] == initial.result?["items"])
            #expect(f.calls == ["/feed ", "/feed \"first\""])
            #expect(try await f.call(page,"cached",on:server)["items"] == initial.result?["items"])
            #expect(try await f.call(page,"cached",device:f.owner.id,on:server)["items"] == initial.result?["items"])
            #expect(f.calls.count == 2)
            // A pre-upgrade private subscription still belongs to its subscriber.
            try await server.store.update { state in
                var fields = try #require(state.components.rules[key]?.objectValue)
                fields["workspaceResultPin"] = nil
                state.components.rules[key] = .object(fields)
            }
            #expect(try await f.call(page,"cached",device:f.owner.id,on:server)["status"] == .string("unavailable"))
            try f.mode("limited")
            let failed = try await f.sync(key,on:server)
            #expect(failed.status == .failed && failed.syncIssue == .throttled(900))
            #expect(failed.result == refreshed.result && failed.syncStale)
            #expect(try await f.call(page,"cached",on:server)["stale"] == .bool(true))
            _ = try await f.sync(key,on:server)
            #expect(try await f.call(page,"timeline",on:server)["status"] == .string("rateLimited"))
            #expect(f.calls.count == 3)
        }
    }

    @Test func foregroundThrottleFollowsSubscriberWhenHostRunsRule() async throws {
        try await RSSFixture.run { f in
            let (connector,page) = try await f.bind(f.area)
            try await f.manage("automate",["binding":.id(connector.id), "name":.string("Read"),
                "operation":.string("refresh"), "network":.bool(true), "budget":.int(10),
                "trigger":.string("schedule"), "schedule":.string("14:00"),
                "input":.object(["resource":.string(f.url)]), "timeZone":.string("UTC")])
            let state = await f.service.store.snapshot()
            let key = try #require(state.components.rules.keys.first)
            try f.mode("limited")
            #expect(try await f.call(page,"timeline")["status"] == .string("rateLimited"))
            try f.mode("")
            let rule = try await f.sync(key,by:f.owner.id)
            #expect(rule.device == f.remote.id && rule.executor == f.owner.id)
            #expect(rule.status == .failed && rule.retryAfter != nil)
            #expect(rule.syncIssue?.label == "throttled")
            #expect(f.calls == ["/feed "])
            // The host's own foreground read has a separate grant and cache.
            #expect(try await f.call(page,"timeline",device:f.owner.id)["status"] == .string("ok"))
            #expect(try await f.call(page,"cached")["status"] == .string("unavailable"))
            #expect(f.calls == ["/feed ", "/feed "])
        }
    }

    @Test func widgetCacheAndUnsubscribeWhileReading() async throws {
        try await RSSFixture.run { f in
            let (connector,page) = try await f.bind(f.area)
            let server = f.service
            try await f.manage("bind",["binding":.object(["installation":.id(f.installation),"area":.id(f.area.id),
                "kind":.string("widget"),"entry":.string("card"),"connector":.id(connector.id)])])
            let state = await server.store.snapshot()
            let widget = try #require(state.bindings?.last)
            await #expect(throws: ComponentAdapterError.denied) { try await f.call(widget,"cached") }
            #expect(f.calls.isEmpty)
            try await placeFirstBoundWidget(widget, on: server, as: f.owner.id)
            #expect(try await f.call(widget,"cached")["status"] == .string("unavailable"))
            #expect(f.calls.isEmpty)
            _ = try await f.call(page,"timeline")
            let recent = try await f.call(widget,"cached")
            #expect(recent["items"]?.list.count == 2)
            #expect(recent["items"]?.list.first?["summary"] == nil)
            #expect(try await f.call(widget,"cached",device:f.owner.id)["status"] == .string("unavailable"))
            #expect(f.calls.count == 1)
            try await f.manage("automate",["binding":.id(connector.id), "name":.string("Read"),
                "operation":.string("refresh"), "network":.bool(true), "budget":.int(10),
                "trigger":.string("schedule"), "schedule":.string("14:00"),
                "input":.object(["resource":.string(f.url)]), "timeZone":.string("UTC")])
            let active = await server.store.snapshot()
            let key = try #require(active.components.rules.keys.first)
            _ = try await f.sync(key)
            try f.mode("slow")
            let inFlight = Task { try await f.call(page,"timeline",on:server) }
            for _ in 0..<150 where f.calls.count < 3 { try await Task.sleep(for:.milliseconds(10)) }
            try #require(f.calls.count == 3)
            let registry = ComponentRegistry(workspace:server.host.directory)
            try await server.store.update { state in
                try state.saveBinding(.object(["installation":.id(f.installation),"area":.id(f.area.id),
                    "id":.id(connector.id),"version":.int(connector.version),"kind":.string("connector"),
                    "entry":.string("source"),"resources":.array([]),"enabled":.bool(false),
                    "operations":.array([])]),registry:registry)
            }
            try f.mode("")
            await #expect(throws:(any Error).self) { try await inFlight.value }
            await #expect(throws:(any Error).self) { try await f.call(page,"cached",on:server) }
            let current = await server.store.snapshot()
            #expect(current.components.sync?[key] == nil)
            #expect(current.components.rules[key]?["result"] == nil)
            await #expect(throws:(any Error).self) { try await f.call(widget,"cached") }
            #expect(f.calls.count == 3)
        }
    }
}
#endif
