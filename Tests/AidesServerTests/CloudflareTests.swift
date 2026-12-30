#if DEBUG
import AidesCore
import AidesExecution
import Foundation
import Testing
@testable import AidesServer

struct CloudflareTests {
    func loopback(_ run: (URL, ServiceTransport) async throws -> Void) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let server = Process(), pipe = Pipe()
        let script = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appending(path: "Fixtures/Transport/cloudflare.py")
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
        try await run(root, transport)
    }

    @Test func isolatedWorkspace() async throws {
        try await loopback { root, transport in
            try await testToken(root, transport)
        }
    }

    private func checkTrafficErrors(_ root: URL, fetchWeek: () async throws -> CJ) async throws {
        let calls = root.appending(path:"calls")
        for (status, message, after, expected) in [
            (200, "Not available for plan", 0, "unavailable"),
            (200, "Not authorized", 0, "unavailable"),
            (200, "Rate limit", 0, "unavailable"),
            (200, "Permission denied", 1, "unavailable"),
            (401, "Rate limit", 0, "restricted"),
            (429, "Permission denied", 0, "rateLimited")
        ] {
            let spec: [String:Any] = ["status":status, "message":message, "after":after]
            try JSONSerialization.data(withJSONObject:spec).write(to:root.appending(path:"traffic-fault"))
            let before = try Data(contentsOf:calls).count
            let data = try #require(try await fetchWeek()["data"])
            let sent = String(decoding:try Data(contentsOf:calls).dropFirst(before), as:UTF8.self)
            #expect(sent == "GET zones/" + String(repeating:"b",count:32) + "\n" + String(repeating:"POST graphql\n",count:after+1))
            #expect(data["status"] == .string(after == 0 ? expected : "partial"))
            let rows = try #require(data["items"]?.arrayValue)
            #expect(rows.count == after+1 && rows.first?["status"] == .string(expected))
            #expect(rows.first?["requests"] == nil && data["requests"] == nil)
            if after == 1 { #expect(rows.last?["requests"] == .int(100)) }
            #expect(data["zone"] == nil && data["summary"]?.list.first?["zone"] == nil)
            #expect(data["retryAfter"] == (status == 429 ? CJ.int(21) : nil))
            let output = String(decoding:try JSONEncoder().encode(data),as:UTF8.self)
            #expect(!output.contains("never-raw") && !output.contains(message))
        }
    }

    private func testToken(_ root: URL, _ transport: ServiceTransport) async throws {
        let delivery = ComponentDelivery(testHostHandler: {
            if $0.capability == "sync" { return try await SyncHost.execute($0, transport:transport) }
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
        let routes = CloudflareService.routes
        let names = routes.map(\.operation)
        let descriptors = routes.map { route in
            let action = route.action
            if action == "refresh" {
                return #"""
                {"id":"refresh","name":"Sync","effects":["read","outbound"],"availability":["automation"],
                 "connection":"cloudflare","resources":["item"],"input":{"type":"object","additionalProperties":true},
                 "output":{"type":"object","additionalProperties":true},
                 "execution":{"adapter":"host","capability":"sync","action":"refresh","version":1,"profile":{"id":"cloudflare"}}}
                """#
            }
            return #"""
            {"id":"\#(route.operation)","name":"Test","effects":["\#(action)","outbound"],"availability":["view"],
             "connection":"cloudflare","resources":["item"],"input":{"type":"object","additionalProperties":true},
             "output":{"type":"object","additionalProperties":true},
             "execution":{"adapter":"host","capability":"service","action":"\#(action)","version":1,"profile":{"id":"cloudflare"}}}
            """#
        }
        let body = #"""
        {"connections":[{"id":"cloudflare","origin":"https://api.cloudflare.com"}],"resources":[{"id":"item"}],
         "operations":[\#(descriptors.joined(separator:","))]}
        """#
        let sources = routes.filter { $0.action == "read" }.map { #"{"id":"\#($0.operation)","operation":"\#($0.operation)"}"# }
        let actions = routes.filter { !["read","refresh"].contains($0.action) }.map { #"{"id":"\#($0.operation)","operation":"\#($0.operation)"}"# }
        let view = #"""
        {"title":"Panel","dataSources":[\#(sources.joined(separator:","))],"actions":[\#(actions.joined(separator:","))],
         "layout":[{"type":"text","text":"Cloudflare"}]}
        """#
        let path = ProcessInfo.processInfo.environment["AIDES_TEST_CLOUDFLARE_ARCHIVE"]
        let archive: LocalImport
        if let path { archive = try ComponentArchive.unpack(Data(contentsOf:URL(filePath:path))) }
        else {
            archive = LocalImport(source:"test",files:["component.json":Data(manifest.utf8),
                "connector/source.json":Data(body.utf8),"views/panel.json":Data(view.utf8)])
        }
        let entry = path == nil ? "source" : "cloudflare"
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
        let account = String(repeating:"a",count:32)
        let zone = account + "/" + String(repeating:"b",count:32)
        let wrong = account + "/" + String(repeating:"c",count:32)
        let other = String(repeating:"d",count:32)
        let resources = [account, zone, wrong, other, account+"/worker/demo", account+"/pages/site", account+"/r2/bucket"]
        let connected = try await manage("connect", [
            "installation":.id(installation),"entry":.string(entry),"origin":.string(CloudflareService.origin),
            "declaration":.string("cloudflare"),"name":.string("Fixture"),"method":.string("token"),
            "subject":.string(account),"scopes":.array(CloudflareService.permissions.map(CJ.string)),"secret":.string("fixture")])
        let id = try connected.identifier("connection")
        let pages = try await service.store.update { state -> [String:ComponentBinding] in
            try state.saveBinding(.object(["installation":.id(installation),"area":.id(area.id),"kind":.string("connector"),
                "entry":.string(entry),"resources":.array(resources.map(CJ.string)), "connection":.id(id),
                "operations":.array((names + (path == nil ? [] : ["status"])).map(CJ.string))]),registry:registry)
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
                let views = ["zones":"account","workers":"account","pages":"account","buckets":"account",
                             "zone":"overview","settings":"overview","certificates":"overview",
                             "versions":"deploy","deployments":"deploy","pagedeployments":"sites","usage":"storage",
                             "traffic":"traffic","security":"traffic","workerstats":"workerstats","purge":"cache"]
                page = try #require(pages[path == nil ? "panel" : (views[name] ?? "records")])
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
        await #expect(throws: ComponentAdapterError.denied) { try await call("zones", ["resource":.string(other)]) }
        #expect(!FileManager.default.fileExists(atPath:calls.path))
        await #expect(throws: ComponentAdapterError.denied) { try await call("zone", ["resource":.string(wrong)]) }
        await #expect(throws: ComponentAdapterError.denied) { try await call("traffic", ["resource":.string(wrong)]) }
        let selection: [String:CJ] = ["resource":.string(zone)]
        #expect(try await call("zone", selection)["data"]?["zone"] == .string("test.example"))
        #expect(try await call("zones", ["resource":.string(account)])["data"]?["next"] == .string("2"))
        #expect(try await call("zones", ["resource":.string(account), "cursor":.string("2")])["data"]?["next"] == nil)
        #expect(try await call("zones", ["resource":.string(account), "cursor":.string("3")])["data"]?["retryAfter"] == .int(21))
        for (name, index, title) in [("workers",0,"demo"), ("versions",4,"v1"), ("deployments",4,"prod"),
                                     ("pages",0,"site"), ("pagedeployments",5,"preview"), ("buckets",0,"bucket"),
                                     ("certificates",1,"cert")] {
            let result = try await call(name, ["resource":.string(resources[index])])["data"]
            #expect(result?["items"]?.list.first?["title"] == .string(title))
            #expect(!String(decoding:try JSONEncoder().encode(result),as:UTF8.self).contains("never"))
        }
        #expect(try await call("settings",selection)["data"]?["status"] == .string("partial"))
        await #expect(throws: ComponentAdapterError.denied) { try await call("versions",selection) }
        let week: [String:CJ] = ["resource":.string(zone),"days":.int(7)]
        let callsBeforeTraffic = try Data(contentsOf:calls).count
        let traffic = try #require(try await call("traffic",week)["data"])
        let trafficCalls = String(decoding: try Data(contentsOf:calls).dropFirst(callsBeforeTraffic), as: UTF8.self)
        #expect(trafficCalls == "GET zones/" + String(repeating:"b",count:32) + "\n" + String(repeating:"POST graphql\n",count:7))
        #expect(traffic["zone"] == .string("test.example"))
        #expect(traffic["summary"]?.list.first?["zone"] == .string("test.example"))
        if path != nil {
            print("SYNTHETIC_7D " + String(decoding:try JSONEncoder().encode(traffic),as:UTF8.self))
        }
        #expect(traffic["requests"] == .int(700))
        #expect(traffic["errors"] == .int(14))
        #expect(traffic["hitRate"] == .int(90))
        #expect(traffic["items"]?.list.count == 7)
        #expect(traffic["summary"]?.list.first?["requests"] == .int(700))
        try Data().write(to:root.appending(path:"missing"))
        let partial = try await call("traffic",week)["data"]
        #expect(partial?["status"] == .string("partial"))
        #expect(partial?["zone"] == .string("test.example"))
        #expect(partial?["items"]?.list.last?["status"] == .string("unavailable"))
        #expect(partial?["items"]?.list.last?["requests"] == nil)
        #expect(partial?["requests"] == nil)
        try Data().write(to:root.appending(path:"restrict-after-day"))
        let revoked = try await call("traffic",week)["data"]
        #expect(revoked?["status"] == .string("partial"))
        #expect(revoked?["items"]?.list.first?["status"] == .string("restricted"))
        #expect(revoked?["zone"] == nil)
        #expect(revoked?["summary"]?.list.first?["zone"] == nil)
        try await checkTrafficErrors(root) { try await call("traffic",week) }
        let security = try await call("security",selection)["data"]
        #expect(security?["events"] == .int(21))
        #expect(security?["zone"] == nil)
        #expect(try await call("workerstats",["resource":.string(resources[4])])["data"]?["errors"] == .int(3))
        #expect(try await call("usage",["resource":.string(resources[6])])["data"]?["objects"] == .int(100))
        let before = await service.store.snapshot()
        let source = try before.pageConnector(#require(pages.values.first))
        _ = try await manage("automate", ["binding":.id(source.id),"name":.string("Summary"),
            "operation":.string("refresh"),"network":.bool(true),"budget":.int(10),
            "trigger":.string("schedule"),"schedule":.string("14:00"),
            "input":.object(selection),"timeZone":.string("UTC")])
        let rule = try #require(await service.store.snapshot().components.rules.keys.first)
        _ = try await service.triggerAutomation(.object(["action":.string("runRule"),
            "requestID":.id(UUID()),"rule":.id(rule)]),device:owner.id)
        let gateway = ModelGateway(host:host,store:service.store,chatGPT:service.chatGPT,
                                   localModels:service.localModels,client:ModelClient())
        try await service.automationTick(gateway:gateway,now:.now,delivery:delivery)
        let saved = try await service.store.snapshot().components.checkpoint(rule)
        #expect(saved?.committed?.rows["day"]?["requests"] == .int(100))
        #expect(saved?.committed?.rows["day"]?["zone"] == nil)
        let create: [String:CJ] = ["resource":.string(zone),"type":.string("A"),"name":.string("www.test.example"),
                                 "content":.string("192.0.2.4"),"proxied":.bool(false),"ttl":.int(300)]
        let no = UUID()
        #expect(try await call("dnscreate",create,key:no)["status"] == .string("waiting"))
        #expect(try await call("approve",key:no,allow:false)["status"] == .string("denied"))
        #expect(try await call("dns",selection)["data"]?["status"] == .string("empty"))
        let createID = UUID()
        let review = try await call("dnscreate",create,key:createID)
        #expect(review["review"]?["arguments"]?.text.contains("192.0.2.4") == true)
        #expect(try await call("approve",key:createID)["data"]?["status"] == .string("verified"))
        func update(_ ip: String) async throws -> [String:CJ] {
            let previous = try #require(try await call("dns",selection)["data"]?["items"]?.list.first)
            var fields = create
            fields["content"] = .string(ip)
            for (k,v) in ["id":"id","version":"version","oldName":"name","oldType":"type","oldContent":"content",
                          "oldProxied":"proxied","oldTTL":"ttl"] { fields[k] = previous[v] }
            return fields
        }
        let original = try await update("192.0.2.5")
        let conflict = UUID()
        let preview = try await call("dnsupdate",original,key:conflict)
        for token in ["192.0.2.4", "192.0.2.5", "oldTTL", "oldProxied", "version"] {
            #expect(preview["review"]?["arguments"]?.text.contains(token) == true)
        }
        try Data().write(to:root.appending(path:"concurrent"))
        await #expect(throws:ComponentAdapterError.conflict) { try await call("approve",key:conflict) }
        let change = try await update("192.0.2.5")
        #expect(change["oldContent"] == .string("192.0.2.8"))
        let patch = UUID()
        _ = try await call("dnsupdate",change,key:patch)
        #expect(try await call("approve",key:patch)["data"]?["status"] == .string("verified"))
        let lost = UUID()
        let next = try await update("192.0.2.6")
        _ = try await call("dnsupdate",next,key:lost)
        await #expect(throws:ComponentAdapterError.unknown) { try await call("approve",key:lost) }
        #expect(try await call("dnsupdate",next,key:lost)["status"] == .string("unknown"))
        let beforeReplay = try Data(contentsOf:calls)
        let recovered = try await AidesService(host:host)
        #expect(try await call("dnsupdate",next,key:lost,on:recovered)["status"] == .string("unknown"))
        #expect(try Data(contentsOf:calls) == beforeReplay)
        let current = try await update("192.0.2.7")
        #expect(current["oldContent"] == .string("192.0.2.6"))
        let delete = UUID()
        _ = try await call("dnsdelete",current.filter { $0.key.hasPrefix("old") || ["resource","version","id"].contains($0.key) },key:delete)
        #expect(try await call("approve",key:delete)["data"]?["status"] == .string("verified"))
        #expect(try await call("dns",selection)["data"]?["status"] == .string("empty"))
        let url = "https://www.test.example/asset.js"
        func purge(_ urls: [String]) -> [String:CJ] {
            ["resource":.string(zone),"count":.int(1),"urls":.array(urls.map(CJ.string))]
        }
        for invalid in [[url, url+"2"],["https://other.example/p"],["https://test.example/%2A"],
                        ["https://test.example@other.example/p"]] {
            let key = UUID()
            _ = try await call("purge",purge(invalid),key:key)
            await #expect(throws:ComponentAdapterError.self) { try await call("approve",key:key) }
        }
        let clear = UUID()
        #expect(try await call("purge",purge([url]),key:clear)["review"]?["arguments"]?.text.contains("asset.js") == true)
        #expect(try await call("approve",key:clear)["data"]?["status"] == .string("accepted"))
        let activity = try String(contentsOf:calls,encoding:.utf8).split(separator:"\n")
        #expect(activity.filter { $0.hasPrefix("PATCH") }.count == 2)
        #expect(activity.filter { $0.hasSuffix("purge_cache") }.count == 1)
        #expect(activity.filter { $0.hasPrefix("POST zones") }.count == 2)
        #expect(activity.filter { $0.hasPrefix("DELETE") }.count == 1)
        if path != nil {
            let widgets = try await service.store.update { state in
                var all = [ComponentBinding]()
                for widget in try #require(state.installed?[installation.uuidString]?.manifest.widgets) {
                    try state.saveBinding(.object(["installation":.id(installation),"area":.id(area.id),"kind":.string("widget"),
                        "entry":.string(widget.id),"connector":.id(source.id)]),registry:registry)
                    all.append(try #require(state.bindings?.last))
                }
                return all
            }
            #expect(widgets.count == 5)
            for widget in widgets {
                let operation = try #require(before.installed?[widget.component]?.definition(widget)?["dataSources"]?.list.first?["operation"])
                var fields = selection
                if operation == .string("workerstats") { fields["resource"] = .string(resources[4]) }
                if ["workerstats","traffic"].contains(operation.text) { fields["days"] = .int(1) }
                let answer = try await service.invokePage(.object(["action":.string("invoke"),"area":.id(area.id),
                    "binding":.id(widget.id),"version":.int(widget.version),"operation":operation,"requestID":.id(UUID()),
                    "hostCapabilities":HostCapability.advertisement,"presentationVersion":.int(4),"readOnly":.bool(true),
                    "input":.object(fields)]),device:remote.id,delivery:delivery)
                #expect(answer["data"]?["status"] == .string("ok"))
                #expect(answer["data"]?["summary"] == nil)
            }
        }

        // Same domain in another account and Area. Grant only read permissions
        // even though the connector exposes a write. Approval must not elevate it.
        let secondary = Area(name:"Other",icon:.book,sortOrder:1)
        let secondZone = other + "/" + String(repeating:"c",count:32)
        let secondaryAccount = try await manage("connect", [
            "installation":.id(installation),"entry":.string(entry),"origin":.string(CloudflareService.origin),
            "declaration":.string("cloudflare"),"name":.string("Read only"),"method":.string("token"),
            "subject":.string(other),"scopes":.array(["zone.read","dns.read"].map(CJ.string)),"secret":.string("readonly")])
        let secondaryID = try secondaryAccount.identifier("connection")
        let reader = try await service.store.update { state in
            state.app.areas.append(secondary)
            state.components.areaMembers?[secondary.id] = [installation.uuidString]
            try state.saveBinding(.object(["installation":.id(installation),"area":.id(secondary.id),"kind":.string("connector"),
                "entry":.string(entry),"resources":.array([.string(secondZone)]),"connection":.id(secondaryID),
                "operations":.array(["dns","dnscreate"].map(CJ.string))]),registry:registry)
            let grant = try #require(state.bindings?.last)
            try state.saveBinding(.object(["installation":.id(installation),"area":.id(secondary.id),"kind":.string("view"),
                "entry":.string(path == nil ? "panel" : "records"),"connector":.id(grant.id)]),registry:registry)
            return try #require(state.bindings?.last)
        }
        func readOnly(_ op: String, key: UUID = UUID()) async throws -> CJ {
            var input = op == "dns" ? [:] : create
            input["resource"] = .string(secondZone)
            return try await service.invokePage(.object(["action":.string(op == "approve" ? "approve" : "invoke"),
                "binding":.id(reader.id),"area":.id(secondary.id),"version":.int(reader.version),
                "operation":.string(op),"approval":.id(key),"allow":.bool(true),"requestID":.id(key),
                "input":.object(input),"hostCapabilities":HostCapability.advertisement,"presentationVersion":.int(4),
                "readOnly":.bool(op == "dns")]),device:remote.id,delivery:delivery)
        }
        #expect(try await readOnly("dns")["data"]?["status"] == .string("empty"))
        let unauthorized = UUID()
        #expect(try await readOnly("dnscreate",key:unauthorized)["status"] == .string("waiting"))
        await #expect(throws:ComponentAdapterError.denied) { try await readOnly("approve",key:unauthorized) }
        let pending = UUID()
        #expect(try await readOnly("dnscreate",key:pending)["status"] == .string("waiting"))
        _ = try await manage("rotateAccount", ["connection":.id(secondaryID),"secret":.string("rotated"),
                                               "scopes":.array([.string("zone.read")])])
        #expect(await service.store.snapshot().components.receipts[pending]?["status"] == .string("denied"))
        let prior = try Data(contentsOf:calls)
        await #expect(throws:(any Error).self) { try await readOnly("approve",key:pending) }
        await #expect(throws:(any Error).self) { try await readOnly("dns") }
        #expect(try Data(contentsOf:calls) == prior)
        _ = try await manage("disconnect", ["connection":.id(secondaryID)])
        await #expect(throws:(any Error).self) { try await readOnly("dns") }
        #expect(try await call("dns",selection)["data"]?["status"] == .string("empty"))
        let reopened = try await AidesService(host:host)
        #expect(await reopened.store.snapshot().components.connections[secondaryID] == nil)
        #expect(try await call("dns",selection,on:reopened)["data"]?["status"] == .string("empty"))
    }
}
#endif
