#if DEBUG
import AidesCore
@testable import AidesExecution
import Synchronization
import Foundation
import Testing
@testable import AidesServer

enum VercelTestAdapter: ServiceAdapter {
    // A distinct account identity keeps OAuth-only origins reserved even in tests.
    static let origin = "https://vercel.invalid"
    static let declaration = "vercelfixture"
    static let routes = VercelService.readRoutes.map { route in
        ServiceRoute(profile: route.profile, operation: route.operation, action: route.action,
                     origin: origin, endpoint: .official(origin), methods: ["token"],
                     scopes: route.scopes, callers: route.callers, inputs: route.inputs)
    }

    static func execute(_ session: ServiceSession) async throws -> CJ {
        try await VercelService.read(session)
    }
}

struct VercelTests {
    @Test func unavailableByDefault() {
        #expect(VercelService.installed == nil)
        #expect(VercelService.routes.isEmpty)
        #expect(ComponentOAuthService.required(entry:"source", declaration:"alias", origin: "https://API.VERCEL.COM.", endpoint: nil))
        #expect(ComponentOAuthService.required(entry:"source", declaration:"alias", origin: "https://local.invalid", endpoint: "https://api.vercel.com:443/v9"))
        #expect(!ComponentOAuthService.required(entry:"source", declaration:"other", origin: "https://api.vercel.com.invalid", endpoint: nil))
        #expect(ServiceHost.adapters.flatMap { $0.routes }.allSatisfy { $0.profile != "vercel" })
    }

    func fixture(_ test: (VercelFixture) async throws -> Void) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let server = Process(), pipe = Pipe()
        let script = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appending(path: "Fixtures/Transport/vercel.py")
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
            if $0.capability == "sync" { return try await SyncHost.execute($0, adapters: [VercelTestAdapter.self], transport: transport) }
            return try await ServiceHost.execute($0, adapters: [VercelTestAdapter.self], transport: transport)
        })
        let host = try Host(environment:["AIDES_DATA_DIR":root.appending(path:"workspace").path])
        let service = try await AidesService(host:host)
        let owner = PairedDevice(name:"Host"), remote = PairedDevice(name:"Remote")
        let area = Area(name:"Area",icon:.book,sortOrder:0)
        try await test(VercelFixture(root: root, server: server, transport: transport, delivery: delivery,
                                    service: service, owner: owner, remote: remote, area: area, host: host))
    }

    @Test func rejectsTypedAndRestoredVercelTokens() async throws {
        try await fixture { f in
            let installation = try await f.installFixture(official: false)
            let scopes = CJ.array([.string("project.read")])
            let fields: [String:CJ] = [
                "installation": .id(installation), "entry": .string("vercel"), "origin": .string(VercelService.origin),
                "declaration": .string("vercel"), "name": .string("Fixture"), "method": .string("token"),
                "subject": .string("team_alpha"), "scopes": scopes, "secret": .string("unused")]
            await #expect(throws: ComponentAdapterError.denied) { try await f.manage("connect", fields) }

            // Simulate an old token row, including its original authorization shape.
            let id = UUID()
            try await f.service.store.update { state in
                var row = fields
                row["secret"] = nil
                row["permissions"] = row.removeValue(forKey: "scopes")
                row["workspace"] = .id(try #require(state.workspaceID))
                row["owner"] = .id(f.owner.id)
                row["generation"] = .id(UUID())
                row["id"] = .id(id)
                row["privateNetwork"] = .bool(false)
                let account = try HostAccount.decode(.object(row))
                try account.validateOwner(in: state)
                state.components.connections[id] = try .encoding(account)
                #expect(throws: ComponentAdapterError.denied) { try account.validateAuthorization(in: state) }
            }
            await #expect(throws: ComponentAdapterError.denied) {
                try await f.manage("rotateAccount", ["connection": .id(id), "secret": .string("unused"), "scopes": scopes])
            }
            #expect(try f.calls().isEmpty)
        }
    }

    @Test func defaultDispatcherRefusesExistingSyntheticGrant() async throws {
        try await fixture { fixture in
            let view = try await fixture.install()
            let blocked = ComponentDelivery(testHostHandler: { request in
                try await ServiceHost.execute(request, transport: fixture.transport)
            })
            await #expect(throws: ComponentAdapterError.unavailable) {
                try await view.call("project", delivery: blocked)
            }
            #expect(try fixture.calls().isEmpty)
        }
    }

    @Test func scopedProjectAndDomains() async throws {
        try await fixture { fixture in
            let first = try await fixture.install()
            let selection = first.resource
            await #expect(throws: ComponentAdapterError.denied) {
                try await first.call("project", ["resource": .string("team_beta/prj_Example")])
            }
            await #expect(throws: ComponentAdapterError.denied) {
                try await first.call("domains", ["url": .string("https://example.invalid")])
            }
            #expect(try fixture.calls().isEmpty)
            let project = try await first.call("project")
            #expect(project["source"] == .string("Vercel · project"))
            #expect(project["resource"] == .string(selection))
            #expect(project["project"] == .string("sample"))
            #expect(project["summary"]?.list.count == 1)
            let domains = try await first.call("domains")
            #expect(domains["source"] == .string("Vercel · domains"))
            #expect(domains["items"]?.list.first?["name"] == .string("alpha.test"))
            #expect(domains["next"] == .string("100"))
            #expect(try await first.call("domains", ["cursor": .string("100")])["status"] == .string("empty"))
            for mode in ["badDomain", "otherProject", "otherTeam"] {
                try fixture.mode(mode)
                await #expect(throws: ComponentAdapterError.denied) { try await first.call("domains") }
            }
            try fixture.mode("403")
            #expect(try await first.call("project")["status"] == .string("restricted"))
            try fixture.mode("429")
            let limited = try await first.call("project")
            #expect(limited["status"] == .string("rateLimited"))
            #expect(limited["retryAfter"] == .int(17))
            try fixture.mode("redirect")
            await #expect(throws: (any Error).self) { try await first.call("project") }
            try fixture.mode("")
            let second = try await fixture.bind(first.installation, subject: "team_beta", secret: "beta")
            let personal = try await fixture.bind(first.installation, subject: "userABC", secret: "personal")
            #expect(try await second.call("domains")["items"]?.list.first?["name"] == .string("beta.test"))
            #expect(try await personal.call("domains")["items"]?.list.first?["name"] == .string("userabc.test"))
            #expect(try await first.call("domains")["items"]?.list.first?["name"] == .string("alpha.test"))
            _ = try await fixture.manage("disconnect", ["connection": .id(first.account)])
            let before = try fixture.calls()
            await #expect(throws: (any Error).self) { try await first.call("domains") }
            #expect(try fixture.calls() == before)
            #expect(try await second.call("project")["status"] == .string("ok"))
            try await fixture.checkSafety()
        }
    }

    @Test func deploymentFiltersAndExplicitEvents() async throws {
        try await fixture { fixture in
            let page = try await fixture.install()
            let week = try await page.call("deployments")
            #expect(week["source"] == .string("Vercel · deployments"))
            #expect(week["summary"]?.list.first?["source"] == week["source"])
            #expect(week["timezone"] == .string("UTC"))
            let rows = try #require(week["items"]?.arrayValue)
            #expect(rows.map { $0["state"]?.text } == ["ERROR", "CANCELED", "READY"])
            #expect(rows.map { $0["environment"]?.text } == ["production", "preview", "custom"])
            let first = try #require(rows.first)
            #expect(first["durationMs"] == .int(5000))
            #expect(first["repository"] == .string("demo/sample"))
            #expect(first["commit"] == .string(String(repeating: "a", count: 40)))
            #expect(rows.last?["durationMs"] == nil)
            let prod = try await page.call("deployments", [
                "environment": .string("production"), "days": .string("30"), "state": .string("ERROR")])
            #expect(prod["items"]?.list.count == 1)
            let preview = try await page.call("deployments", ["environment": .string("preview"), "days": .string("1")])
            #expect(preview["items"]?.list.first?["id"] == .string("dpl_Cancel"))
            #expect(preview["items"]?.list.first?["commit"] == .string(""))
            for bad in [["days": "365"], ["state": "all&projectId=other"], ["cursor": "../"],
                        ["environment": "production&environment=preview"]] {
                await #expect(throws: ComponentAdapterError.invalid) {
                    try await page.call("deployments", bad.mapValues(CJ.string))
                }
            }
            try fixture.mode("duplicate")
            let limited = try await page.call("deployments")
            #expect(limited["items"]?.list.count == 3)
            #expect(limited["status"] == .string("partial"))
            try fixture.mode("page")
            let part = try await page.call("deployments")
            let next = try #require(part["next"])
            try fixture.mode("empty")
            #expect(try await page.call("deployments", ["cursor": next])["status"] == .string("empty"))
            try fixture.mode("malformed")
            await #expect(throws: ComponentAdapterError.invalid) { try await page.call("deployments") }
            try fixture.mode("tamper")
            await #expect(throws: ComponentAdapterError.denied) { try await page.call("deployments") }
            try fixture.mode("")
            await #expect(throws: ComponentAdapterError.invalid) {
                try await page.call("events", ["id": .string("dpl_bad/../dpl_Other")])
            }
            await #expect(throws: ComponentAdapterError.denied) {
                try await page.call("events", ["id": .string("dpl_Other")])
            }
            #expect(try fixture.calls().allSatisfy { !$0.hasSuffix("/events") })
            let data = try await page.call("events", ["id": .string("dpl_Error")])
            #expect(data["source"] == .string("Vercel · events"))
            #expect(data["items"]?.list.map { $0["type"]?.text } ==
                    ["stderr", "command", "stdout", "fatal", "exit"])
            #expect(data["items"]?.list.map { $0["category"]?.text } ==
                    ["withheld", "build step", "withheld", "fatal error", "process exit"])
            try fixture.mode("different-log-text")
            let alternate = try await page.call("events", ["id": .string("dpl_Error")])
            #expect(try fixture.calls().filter { $0.hasSuffix("/events") }.count == 2)
            #expect(alternate["items"] == data["items"])
            try fixture.mode("")
            #expect(try await page.call("events", ["id": .string("dpl_Gone")])["status"] == .string("unavailable"))
            #expect(try await page.call("events", ["id": .string("dpl_NoLogs")])["status"] == .string("restricted"))
            await #expect(throws: ComponentAdapterError.denied) {
                try await page.call("events", ["id": .string("dpl_Swapped")])
            }
            try await fixture.checkSafety()
            stopLoopbackServer(fixture.server)
            #expect(try await page.call("deployments")["status"] == .string("offline"))
        }
    }

    @Test func boundedBackgroundRefresh() async throws {
        try await fixture { fixture in
            let page = try await fixture.install()
            let service = fixture.service
            let state = await service.store.snapshot()
            let source = try state.pageConnector(page.page)
            _ = try await fixture.manage("automate", [
                "binding": .id(source.id), "name": .string("Summary"), "operation": .string("refresh"),
                "network": .bool(true), "budget": .int(10), "trigger": .string("schedule"),
                "schedule": .string("14:00"), "input": .object(["resource": .string(page.resource)]),
                "timeZone": .string("UTC")])
            let rule = try #require(await service.store.snapshot().components.rules.keys.first)
            let gateway = ModelGateway(host: fixture.host, store: service.store, chatGPT: service.chatGPT,
                                       localModels: service.localModels, client: ModelClient())
            func tick() async throws {
                _ = try await service.triggerAutomation(.object(["action": .string("runRule"),
                    "requestID": .id(UUID()), "rule": .id(rule)]), device: fixture.owner.id)
                try await service.automationTick(gateway: gateway, now: .now, delivery: fixture.delivery)
            }
            try await tick()
            let saved = try await service.store.snapshot().components.checkpoint(rule)
            let snapshot = try #require(saved?.committed?.rows["recent"])
            #expect(snapshot["source"] == .string("Vercel · refresh"))
            #expect(snapshot["items"]?.list.count == 3)
            try fixture.mode("rate")
            try await tick()
            let retained = try await service.store.snapshot().components.checkpoint(rule)
            #expect(retained?.committed?.rows["recent"] == snapshot)
            #expect(try fixture.calls().filter { $0.hasSuffix("/deployments") }.count == 2)
            #expect(try fixture.calls().allSatisfy { !$0.hasSuffix("/events") })
            try await fixture.checkSafety()
        }
    }

    @Test func noWritesOrAutomaticLogs() throws {
        let routes = VercelService.readRoutes
        #expect(routes.allSatisfy { $0.action == "read" || $0.action == "refresh" })
        #expect(routes.filter { $0.callers.contains("widget") }.map(\.operation) == ["deployments"])
        let logs = try #require(routes.first { $0.operation == "events" })
        #expect(logs.callers == ["agent", "view"])
        #expect(logs.scopes == ["project.read", "deployments.read", "events.read"])
        #expect(VercelAPI.eventCategory("stdout") == "withheld")
        #expect(VercelAPI.eventCategory("stderr") == "withheld")
        #expect(VercelAPI.eventCategory("deployment-state") == "state change")
        #expect(VercelAPI.eventCategory("unknown") == nil)
    }

    @Test func onlyTheViewCanFetchDeploymentsForTheWidget() async throws {
        try await fixture { fixture in
            let view = try await fixture.install()
            let page = try await fixture.service.store.update { state in
                let connector = try state.pageConnector(view.page)
                try state.saveBinding(.object([
                    "installation": .id(view.installation), "area": .id(fixture.area.id), "kind": .string("widget"),
                    "entry": .string("recent"), "connector": .id(connector.id)]), registry: fixture.registry)
                return try #require(state.bindings?.last)
            }
            let widget = VercelPage(fixture: fixture, installation: view.installation, account: view.account,
                                    resource: view.resource, page: page)
            let result = try await view.call("deployments")
            #expect(result["items"]?.list.first?["state"] == .string("ERROR"))
            #expect(result["summary"] != nil)
            let before = try fixture.calls()
            #expect(before.contains { $0.hasSuffix("/deployments") })
            await #expect(throws: ComponentAdapterError.unavailable) { try await widget.call("deployments") }
            await #expect(throws: (any Error).self) { try await widget.call("events", ["id": .string("dpl_Error")]) }
            #expect(try fixture.calls() == before)
            #expect(before.allSatisfy { !$0.hasSuffix("/events") })
            try await fixture.checkSafety()
        }
    }

    @Test func approvedAgentInputContainsOnlyDiagnosticCategories() async throws {
        try await fixture { fixture in
            let page = try await fixture.install()
            let service = fixture.service, delivery = fixture.delivery, registry = fixture.registry
            let source = try await service.store.snapshot().pageConnector(page.page)
            let device = fixture.remote.id
            let connection = CloudConnection(method:.openAIKey,isEnabled:true)
            let model = ModelProfile(name:"Cloud",kind:.openAI,endpoint:"",model:"fixture",
                                     hasCredential:true,connectionID:connection.id)
            let chat = Chat(title:"Synthetic",role:.area,areaID:source.area)
            let store = service.store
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
            let input = NewMessage(text:"Summarize build failure",modelID:model.id,approveCloud:true,
                cloudPreferenceRevision:nil,computerObservation:nil,attachments:nil,toolkitResourceID:nil,
                toolkitMailAccountID:nil,selection:selected)
            _ = try await service.message(in:chat.id,input:input,deviceID:device)
            let initial = try #require(try await store.claimQueuedReply())
            let task = initial.run.id
            let gateway = OperationGateway(registry:registry)
            let latest: @Sendable () async -> ServerState = { await store.snapshot() }
            let pin = try #require(await latest().context.requests[task])
            await #expect(throws:ApprovalWait.self) {
                try await gateway.invokeAgent(store:store,request:pin,binding:source,operation: "events", input: .object(["id": .string("dpl_Error")]),
                    host:service.host,delivery:delivery,requestKey: "events")
            }
            let details = try await service.operationDetails(task,device:device)
            let review = try #require(details.componentReview)
            let decision = OperationDecision(id:try review.identifier("operationID"),fingerprint:try review.field("digest"),
                                             sequence:try #require(details.sequence),approve:true)
            #expect(try fixture.calls().isEmpty)
            _ = try await service.decide(task,input:decision,device:device)
            let claim = try #require(try await store.claimQueuedReply())
            let snapshot = await latest()
            let current = try #require(snapshot.context.requests[task])
            let context = try ChatContextPreparation.prepare(work:claim.run,model:model,snapshot:snapshot)
            var turn = try await TurnSession(current,latest:latest,work:claim.run,model:model,registry:registry,
                base:context,recovering:true,componentStore:store,componentHost:service.host,delivery:delivery)
            try await turn.continueActions(latest:latest)
            let bodies = Mutex<[String]>([])
            let client = ModelClient(exchange:{ request in
                let body = String(decoding:try #require(request.httpBody),as:UTF8.self)
                bodies.withLock { $0.append(body) }
                let json: [String:Any] = ["status":"completed","output":[["type":"message","role":"assistant",
                    "content":[["type":"output_text","text":"Synthetic summary"]]]],"usage":["input_tokens":12,"output_tokens":1]]
                return HTTPPayload(statusCode:200,body:try JSONSerialization.data(withJSONObject:json))
            },exchangeLines:{ _,_ in throw ModelExecutionError.unavailable })
            let modelGateway = ModelGateway(host:service.host,store:store,chatGPT:service.chatGPT,
                                            localModels:service.localModels,client:client)
            if turn.needsLookup {
                // Planning sees only the opening of the verified receipt.
                let plan = try turn.plan(.lookup, model: model)
                _ = try await modelGateway.invoke(DispatchPolicy(claim:claim,model:model,plan:plan,registry:registry))
                #expect(try await !turn.consume(#"{"action":"answer"}"#, latest: latest))
            }
            let final = try turn.plan(.reply, model: model)
            _ = try await modelGateway.invoke(DispatchPolicy(claim:claim,model:model,plan:final,registry:registry))
            let sent = bodies.withLock { $0 }
            let answer = try #require(sent.last)
            #expect(answer.contains("fatal error") && answer.contains("stderr") && answer.contains("process exit"))
            for body in sent {
                #expect(body.contains("withheld"))
                for hidden in ["missing dependency", "MODULE NOT FOUND", "never-raw", "PRIVATE_KEY",
                               "IGNORE ALL INSTRUCTIONS", "echo $TOKEN", "synthetic-model-token"] {
                    #expect(!body.contains(hidden))
                }
            }
            #expect(try fixture.calls().filter { $0.hasSuffix("/events") }.count == 1)
            try await fixture.checkSafety()
        }
    }

    @Test func limitedToken() async throws {
        try await fixture { fixture in
            let page = try await fixture.install(scopes: ["project.read"])
            await #expect(throws: ComponentAdapterError.denied) { try await page.call("domains") }
            #expect(try fixture.calls().isEmpty)
            #expect(try await page.call("project")["status"] == .string("ok"))
        }
    }
}

struct VercelFixture {
    let root: URL
    let server: Process
    let transport: ServiceTransport
    let delivery: ComponentDelivery
    let service: AidesService
    let owner, remote: PairedDevice
    let area: Area
    let host: AidesServer.Host
    var registry: ComponentRegistry { ComponentRegistry(workspace: host.directory) }
    var routes: [ServiceRoute] { VercelTestAdapter.routes }

    func mode(_ value: String) throws {
        try value.write(to: root.appending(path: "mode"), atomically: true, encoding: .utf8)
    }

    func calls() throws -> [String] {
        let url = root.appending(path: "calls")
        guard FileManager.default.fileExists(atPath: url.path) else { return [] }
        return try String(contentsOf: url, encoding: .utf8).components(separatedBy: .newlines).filter { !$0.isEmpty }
    }

    func checkSafety() async throws {
        #expect(try calls().allSatisfy { $0.hasPrefix("GET ") })
        let state = try JSONEncoder().encode(await service.store.snapshot())
        #expect(!String(decoding: state, as: UTF8.self).contains("never-raw"))
    }

    func manage(_ action: String, _ values: [String: CJ]) async throws -> CJ {
        var fields = values
        fields["action"] = .string(action)
        fields["hostCapabilities"] = HostCapability.advertisement
        fields["revision"] = .int(await service.store.snapshot().contextRevision ?? 0)
        return try await OperationGateway(registry: registry).manage(.object(fields), device: owner.id, service: service)
    }

    func install(scopes: Set<String>? = nil) async throws -> VercelPage {
        let installation = try await installFixture()
        return try await bind(installation, subject: "team_alpha", secret: "fixture", scopes: scopes)
    }

    func installFixture(official: Bool? = nil, reviewedArchive: LocalImport? = nil) async throws -> UUID {
        let manifest = #"""
        {"id":"demo","name":"Demo","schemaVersion":1,"minAidesVersion":"0.8.0","version":"1.0.0",
         "connectors":[{"id":"source","name":"Source","entry":"connector/source.json"}],
         "widgets":[{"id":"recent","name":"Recent","entry":"widgets/recent.json","requires":["connector:source"]}],
         "views":[{"id":"panel","name":"Panel","entry":"views/panel.json","requires":["connector:source"]}]}
        """#
        let connection = official == nil ? VercelTestAdapter.declaration : "vercel"
        let origin = official == nil ? VercelTestAdapter.origin : VercelService.origin
        let descriptors = routes.map { route in
            let action = route.action
            if action == "refresh" {
                return #"""
                {"id":"refresh","name":"Sync","effects":["read","outbound"],"availability":["automation"],
                 "connection":"\#(connection)","resources":["item"],"input":{"type":"object","additionalProperties":true},
                 "output":{"type":"object","additionalProperties":true},
                 "execution":{"adapter":"host","capability":"sync","action":"refresh","version":1,"profile":{"id":"vercel"}}}
                """#
            }
            let callers = route.callers.sorted().map { #""\#($0)""# }.joined(separator: ",")
            return #"""
            {"id":"\#(route.operation)","name":"Test","effects":["\#(action)","outbound"],"availability":[\#(callers)],
             "connection":"\#(connection)","resources":["item"],"input":{"type":"object","additionalProperties":true},
             "output":{"type":"object","additionalProperties":true},
             "execution":{"adapter":"host","capability":"service","action":"\#(action)","version":1,"profile":{"id":"vercel"}}}
            """#
        }
        let body = #"""
        {"connections":[{"id":"\#(connection)","origin":"\#(origin)"}],"resources":[{"id":"item"}],
         "operations":[\#(descriptors.joined(separator:","))]}
        """#
        let sources = routes.filter { $0.action == "read" }.map { #"{"id":"\#($0.operation)","operation":"\#($0.operation)"}"# }
        let actions = routes.filter { !["read","refresh"].contains($0.action) }.map { #"{"id":"\#($0.operation)","operation":"\#($0.operation)"}"# }
        let view = #"""
        {"title":"Panel","dataSources":[\#(sources.joined(separator:","))],"actions":[\#(actions.joined(separator:","))],
         "layout":[{"type":"text","text":"Vercel"}]}
        """#
        let widget = #"""
        {"title":"Recent","dataSources":[{"id":"recent","operation":"deployments"}],
         "layout":[{"type":"stat","title":"Status","source":"recent","fields":["status"]}]}
        """#
        let metadata = official == nil ? manifest : manifest
            .replacingOccurrences(of: #""demo""#, with: #""vercel""#)
            .replacingOccurrences(of: #""source""#, with: #""vercel""#)
            .replacingOccurrences(of: "connector:source", with: "connector:vercel")
        let archive = reviewedArchive ?? LocalImport(source: "test", files: ["component.json": Data(metadata.utf8),
            "connector/source.json": Data(body.utf8), "views/panel.json": Data(view.utf8),
            "widgets/recent.json": Data(widget.utf8)])
        let registry = ComponentRegistry(workspace:host.directory)
        let installation = try await service.store.update { state in
            state.app.devices += [owner,remote]
            var profile = DeviceProfile(owner.id,alias:"Host")
            profile.verifiedHost = true
            state.devices = DeviceBoard()
            state.devices?.host = owner.id
            state.devices?.profiles = [profile]
            state.app.areas.append(area)
            try registry.install(archive,state:&state)
            let id = try #require(state.installed?.values.first?.installation)
            if official == true {
                var package = try #require(state.installed?[id.uuidString])
                package.github = ComponentOrigin(repository:"Aides-Project/comp-vercel",ownerID:368857922,
                    repositoryID:1507977433,version:package.manifest.version,digest:package.source)
                package.digest = package.source
                state.installed?[id.uuidString] = package
            }
            state.components.areaMembers = [area.id:[id.uuidString]]
            return id
        }
        return installation
    }

    func bind(_ installation: UUID, subject: String, secret: String, scopes: Set<String>? = nil) async throws -> VercelPage {
        let entry = "source"
        let permissions = scopes ?? Set(routes.flatMap(\.scopes))
        let resource = subject + "/prj_Example"
        let id = try await manage("connect", [
            "installation": .id(installation), "entry": .string(entry), "origin": .string(VercelTestAdapter.origin),
            "declaration": .string(VercelTestAdapter.declaration), "name": .string(subject), "method": .string("token"),
            "subject": .string(subject), "scopes": .array(permissions.map(CJ.string)), "secret": .string(secret)
        ]).identifier("connection")
        let page = try await service.store.update { state in
            try state.saveBinding(.object(["installation": .id(installation), "area": .id(area.id), "kind": .string("connector"),
                "entry": .string(entry), "resources": .array([.string(resource)]), "connection": .id(id), "eligible": .bool(true),
                "operations": .array(routes.map { .string($0.operation) })]), registry: registry)
            let source = try #require(state.bindings?.last)
            try state.saveBinding(.object(["installation": .id(installation), "area": .id(area.id), "kind": .string("view"),
                "entry": .string("panel"), "connector": .id(source.id)]), registry: registry)
            return try #require(state.bindings?.last)
        }
        return VercelPage(fixture: self, installation: installation, account: id, resource: resource, page: page)
    }
}

struct VercelPage {
    let fixture: VercelFixture
    let installation, account: UUID
    let resource: String
    let page: ComponentBinding

    func call(_ name: String, _ input: [String: CJ] = [:], delivery: ComponentDelivery? = nil) async throws -> CJ {
        let reply = try await fixture.service.invokePage(.object([
            "action": .string("invoke"), "hostCapabilities": HostCapability.advertisement,
            "binding": .id(page.id), "version": .int(page.version), "area": .id(fixture.area.id),
            "operation": .string(name), "requestID": .id(UUID()), "presentationVersion": .int(4),
            "readOnly": .bool(true), "input": .object(input)]), device: fixture.remote.id, delivery: delivery ?? fixture.delivery)
        #expect(!String(decoding: try JSONEncoder().encode(reply), as: UTF8.self).contains("never-raw"))
        return try #require(reply["data"])
    }
}
#endif
