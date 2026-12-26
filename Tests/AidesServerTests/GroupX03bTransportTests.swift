#if DEBUG
import AidesCore
import AidesExecution
import Foundation
import Testing
@testable import AidesServer

struct GroupX03bTransportTests {
    @Test func pairedCalendarDecisionsThroughTLS() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let server = Process(), pipe = Pipe()
        let script = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appending(path: "Fixtures/Transport/nextcloud_calendar.py")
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
        try await OAuthCoordinator.$current.withValue(OAuthCoordinator(transport: transport)) {
            let fixture = try await AccountFixture(root.appending(path: "workspace"))
            try await exercise(fixture, transport: transport, audit: root.appending(path: "methods"))
        }
    }

    private func install(_ f: AccountFixture, registry: ComponentRegistry, routes: [ServiceRoute]) async throws -> UUID {
        let manifest = """
        {"id":"calendar","name":"Calendar","version":"1.7.0","minAidesVersion":"0.8.3","schemaVersion":1,
         "connectors":[{"id":"caldav","name":"Nextcloud","entry":"connector/caldav.json"}],
         "views":[{"id":"caldav","name":"Events","entry":"views/caldav.json","requires":["connector:caldav"]}]}
        """
        let operations = routes.map { route in
            """
            {"id":"\(route.operation)","name":"Event","effects":["\(route.action)","outbound"],"availability":["view"],
             "resources":["calendar"],"connection":"caldav","input":{"type":"object","additionalProperties":true},
             "output":{"type":"object","additionalProperties":true},
             "execution":{"adapter":"host","capability":"service","action":"\(route.action)","version":1,
             "profile":{"id":"caldav"}}}
            """
        }
        let connector = """
        {"connections":[{"id":"caldav","origin":"https://caldav.invalid"}],
         "resources":[{"id":"calendar","type":"resource"}],"operations":[\(operations.joined(separator: ","))]}
        """
        let actions = ["create","move","reply","cancel"].map { #"{"id":"\#($0)","operation":"\#($0)"}"# }
        let view = """
        {"title":"Events","layout":[{"type":"text","text":"Events"}],
         "dataSources":[{"id":"events","operation":"events"}],"actions":[\(actions.joined(separator: ","))]}
        """
        let archive = LocalImport(source: "test", files: ["component.json": Data(manifest.utf8),
            "connector/caldav.json": Data(connector.utf8), "views/caldav.json": Data(view.utf8)])
        let token = UUID()
        try archive.stage(in: f.service.host.directory, id: token)
        let before = await f.service.store.snapshot()
        let installed = try await OperationGateway(registry: registry).manage(
            .object(["action": .string("install"), "token": .id(token), "revision": .int(before.contextRevision ?? 0),
                     "hostCapabilities": HostCapability.advertisement]), device: f.owner.id, service: f.service)
        let id = try installed.identifier("installation")
        try await f.service.store.update { state in
            state.components.areaMembers = [f.area.id: [id.uuidString]]
        }
        return id
    }

    private func exercise(_ f: AccountFixture, transport: ServiceTransport, audit: URL) async throws {
        let routes = GroupX03b.routes.filter { ["events","create","move","reply","cancel"].contains($0.operation) }
        let registry = ComponentRegistry(workspace: f.service.host.directory, testImports: true)
        let id = try await install(f, registry: registry, routes: routes)
        let workspace = try #require(await f.service.store.snapshot().workspaceID)
        let base: [String:CJ] = ["workspaceID": .id(workspace), "entry": .string("caldav"), "installation": .id(id)]
        let login = base.merging(["name": .string("Work"), "endpoint": .string("https://origin.test:8443/cloud"),
            "privateNetwork": .bool(false), "confirmed": .bool(true),
            "scopes": .array(Set(routes.flatMap(\.scopes)).sorted().map(CJ.string))]) { _,v in v }
        let start = try await f.manage("nextcloudBegin", login, as: f.remote.id)
        let poll = ["workspaceID": CJ.id(workspace), "flow": try #require(start["flow"])]
        let waiting = try await f.manage("nextcloudPoll", poll, as: f.remote.id)
        #expect(waiting == .object(["status": .string("waiting")]))
        let connected = try await f.manage("nextcloudPoll", poll, as: f.remote.id)
        let account = try connected.identifier("connection")
        let request = base.merging(["connection": .id(account)]) { _,v in v }
        let choices = try await f.manage("nextcloudChoices", request, as: f.remote.id)
        #expect(choices["items"]?.list.compactMap { $0["id"]?.stringValue } == ["personal"])
        #expect(choices["items"]?.list.first?["writable"] == .bool(true))
        let page = try await f.service.store.update { state -> ComponentBinding in
            try state.saveBinding(.object(["installation": .id(id), "area": .id(f.area.id), "kind": .string("connector"),
                "entry": .string("caldav"), "resources": .array([.string("personal")]), "connection": .id(account),
                "dataPurposes": .array([.string("display")]),
                "operations": .array(routes.map { .string($0.operation) })]), registry: registry, device: f.owner.id)
            let source = try #require(state.bindings?.last)
            try state.saveBinding(.object(["installation": .id(id), "area": .id(f.area.id), "kind": .string("view"),
                "entry": .string("caldav"), "connector": .id(source.id)]), registry: registry, device: f.owner.id)
            return try #require(state.bindings?.last)
        }
        let delivery = ComponentDelivery(testHostHandler: { try await ServiceHost.execute($0, transport: transport) })
        func methods() throws -> [Substring] {
            try String(contentsOf: audit, encoding: .utf8).split(separator: "\n")
        }
        func invoke(_ fields: [String:CJ], as device: UUID) async throws -> CJ {
            try await f.service.invokePage(.object(fields), device: device, delivery: delivery)
        }
        func payload(_ operation: String, _ input: [String:CJ]) -> [String:CJ] {
            ["action": .string("invoke"), "hostCapabilities": HostCapability.advertisement,
             "binding": .id(page.id), "version": .int(page.version), "area": .id(page.area),
             "operation": .string(operation), "requestID": .id(UUID()), "presentationVersion": .int(4),
             "readOnly": .bool(operation == "events"), "input": .object(input)]
        }
        func events(_ from: String, _ until: String, as device: UUID) async throws -> [CJ] {
            var fields = payload("events", ["resource": .string("personal"), "start": .string(from),
                                           "end": .string(until), "offset": .int(0)])
            var result = try await invoke(fields, as: device)
            if result["status"] == .string("waiting") {
                fields["action"] = .string("approve")
                fields["approval"] = fields["requestID"]
                fields["allow"] = .bool(true)
                result = try await invoke(fields, as: device)
            }
            #expect(result["data"]?["next"] == .int(-1))
            return try #require(result["data"]?["items"]?.arrayValue)
        }

        // The paired device originates the draft. The owner sees the server's
        // review, not client-supplied prose. Only the origin can pick up data.
        func decide(_ action: String, _ draft: [String:CJ], preview: String, allow: Bool = true) async throws {
            let prior = try methods()
            var fields = payload(action, draft)
            let waiting = try await invoke(fields, as: f.remote.id)
            try #require(waiting["status"] == .string("waiting"))
            fields["action"] = .string("approve")
            fields["approval"] = fields["requestID"]
            let review = try await invoke(fields.merging(["inspect": .bool(true)]) { _,v in v }, as: f.owner.id)
            let arguments = try #require(review["review"]?["arguments"]?.stringValue)
            #expect(arguments.contains("Nextcloud CalDAV") && arguments.contains("personal"))
            #expect(arguments.contains(preview))
            #expect(try methods() == prior)
            let approval = fields.merging(["allow": .bool(allow),
                "reviewDigest": try #require(review["reviewDigest"])]) { _,v in v }
            let decision = try await invoke(approval, as: f.owner.id)
            #expect(decision == .object(["status": .string(allow ? "ok" : "denied")]))
            await #expect(throws: (any Error).self) { try await invoke(approval, as: f.owner.id) }
            if !allow {
                #expect(try methods() == prior)
                return
            }
            let receipt = try await invoke(fields.merging(["pickup": .bool(true)]) { _,v in v }, as: f.remote.id)
            #expect(receipt["data"] == .object(["status": .string("verified"), "resource": .string("personal")]))
            let calls = try methods().dropFirst(prior.count)
            #expect(calls.filter { $0 == "PUT" }.count == 1)
            #expect(Array(calls.suffix(2)) == ["PUT","REPORT"])
        }
        func target(_ item: CJ) -> [String:CJ] {
            var input: [String:CJ] = ["scope": .string("single")]
            for key in ["id","version","resource","title","guests","notify"] { input[key] = item[key] }
            input["previousStart"] = item["start"]
            input["previousEnd"] = item["end"]
            return input
        }

        let weekly = try await events("2027-03-06","2027-03-21", as: f.remote.id)
        #expect(weekly.map { $0["start"] } == [.string("2027-03-07T09:00:00-08:00"),.string("2027-03-14T09:00:00-07:00")])
        let occurrence = try #require(weekly.last)
        #expect(occurrence["canMove"] == .bool(true) && occurrence["series"] == .bool(true))
        let move = target(occurrence).merging(["start": .string("2027-03-14T11:15:00-07:00"),
                                              "end": .string("2027-03-14T12:15:00-07:00")]) { _,v in v }
        try await decide("move", move, preview: "One event", allow: false)
        try await decide("move", move, preview: "2027-03-14T11:15:00-07:00")
        let moved = try await events("2027-03-06","2027-03-21", as: f.owner.id)
        #expect(moved.map { $0["start"] } == [weekly.first?["start"],move["start"]])
        #expect(moved.last?["version"] != occurrence["version"])

        let invitations = try await events("2027-03-22","2027-03-23", as: f.remote.id)
        let meeting = try #require(invitations.first)
        #expect(meeting["canReply"] == .bool(true) && meeting["canMove"] == .bool(false))
        #expect(meeting["notify"] == .string("host@example.test"))
        let response = target(meeting).merging(["response": .string("accepted")]) { _,v in v }
        try await decide("reply", response, preview: "host@example.test")
        let accepted = try await events("2027-03-22","2027-03-23", as: f.owner.id)
        #expect(accepted.first?["response"] == .string("accepted"))

        let before = try await events("2027-03-24","2027-03-27", as: f.owner.id)
        #expect(before.isEmpty)
        let create: [String:CJ] = ["resource": .string("personal"), "title": .string("Offsite"),
                                   "start": .string("2027-03-24"), "end": .string("2027-03-26")]
        let forged = create.merging(["resource": .string("hidden")]) { _,v in v }
        let prior = try methods()
        await #expect(throws: (any Error).self) { try await invoke(payload("create", forged), as: f.remote.id) }
        #expect(try methods() == prior)
        try await decide("create", create, preview: "Exclusive end")
        let days = try await events("2027-03-24","2027-03-27", as: f.owner.id)
        let day = try #require(days.first)
        #expect(day["allDay"] == .bool(true) && day["end"] == .string("2027-03-26"))
        try await decide("cancel", target(day), preview: "Mark cancelled")
        let after = try await events("2027-03-24","2027-03-27", as: f.remote.id)
        #expect(after.isEmpty)

        let state = await f.service.store.snapshot()
        let identity = try #require(state.accounts.links[account]?.account)
        let scope: [String:CJ] = ["workspaceID": .id(workspace), "account": .id(identity), "connections": .array([.id(account)])]
        let impact = try await f.manage("accountImpact", scope.merging(["remove": .bool(false)]) { _,v in v })
        let review = scope.merging(["preview": try #require(impact["preview"])]) { _,v in v }
        let receipt = try await f.manage("accountDisconnect", review)
        #expect(receipt["local"] == .string("disconnected"))
        #expect(receipt["results"]?.list.first?["provider"] == .string("accepted"))
        let stopped = try methods()
        #expect(stopped.last == "DELETE")
        #expect(stopped.filter { $0 == "PUT" }.count == 4)
        await #expect(throws: (any Error).self) { try await events("2027-03-06","2027-03-21", as: f.remote.id) }
        #expect(try methods() == stopped)
    }
}
#endif
