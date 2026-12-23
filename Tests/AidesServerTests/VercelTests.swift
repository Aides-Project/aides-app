#if DEBUG
import AidesCore
import AidesExecution
import Foundation
import Testing
@testable import AidesServer

private enum VercelTestAdapter: ServiceAdapter {
    // Fixture-only token, installed directly into a disposable host vault.
    static let routes = VercelService.readRoutes.map { route in
        ServiceRoute(profile: route.profile, operation: route.operation, action: route.action,
                     origin: route.origin, endpoint: route.endpoint, methods: ["token"],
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
        #expect(VercelService.matches("alias", origin: "https://API.VERCEL.COM.", endpoint: nil))
        #expect(VercelService.matches("alias", origin: "https://local.invalid", endpoint: "https://api.vercel.com:443/v9"))
        #expect(!VercelService.matches("other", origin: "https://api.vercel.com.invalid", endpoint: nil))
        #expect(ServiceHost.adapters.flatMap { $0.routes }.allSatisfy { $0.profile != "vercel" })
    }

    private func fixture(_ test: (VercelFixture) async throws -> Void) async throws {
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
        try await test(VercelFixture(root: root, server: server, delivery: delivery,
                                    service: service, owner: owner, remote: remote, area: area, host: host))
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
            #expect(project["resource"] == .string(selection))
            #expect(project["project"] == .string("sample"))
            #expect(project["summary"]?.list.count == 1)
            let domains = try await first.call("domains")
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

    @Test func limitedToken() async throws {
        try await fixture { fixture in
            let page = try await fixture.install(scopes: ["project.read"])
            await #expect(throws: ComponentAdapterError.denied) { try await page.call("domains") }
            #expect(try fixture.calls().isEmpty)
            #expect(try await page.call("project")["status"] == .string("ok"))
        }
    }
}

private struct VercelFixture {
    let root: URL
    let server: Process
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
        let manifest = #"""
        {"id":"demo","name":"Demo","schemaVersion":1,"minAidesVersion":"0.8.0","version":"1.0.0",
         "connectors":[{"id":"source","name":"Source","entry":"connector/source.json"}],
         "views":[{"id":"panel","name":"Panel","entry":"views/panel.json","requires":["connector:source"]}]}
        """#
        let descriptors = routes.map { route in
            let action = route.action
            if action == "refresh" {
                return #"""
                {"id":"refresh","name":"Sync","effects":["read","outbound"],"availability":["automation"],
                 "connection":"vercel","resources":["item"],"input":{"type":"object","additionalProperties":true},
                 "output":{"type":"object","additionalProperties":true},
                 "execution":{"adapter":"host","capability":"sync","action":"refresh","version":1,"profile":{"id":"vercel"}}}
                """#
            }
            return #"""
            {"id":"\#(route.operation)","name":"Test","effects":["\#(action)","outbound"],"availability":["view"],
             "connection":"vercel","resources":["item"],"input":{"type":"object","additionalProperties":true},
             "output":{"type":"object","additionalProperties":true},
             "execution":{"adapter":"host","capability":"service","action":"\#(action)","version":1,"profile":{"id":"vercel"}}}
            """#
        }
        let body = #"""
        {"connections":[{"id":"vercel","origin":"https://api.vercel.com"}],"resources":[{"id":"item"}],
         "operations":[\#(descriptors.joined(separator:","))]}
        """#
        let sources = routes.filter { $0.action == "read" }.map { #"{"id":"\#($0.operation)","operation":"\#($0.operation)"}"# }
        let actions = routes.filter { !["read","refresh"].contains($0.action) }.map { #"{"id":"\#($0.operation)","operation":"\#($0.operation)"}"# }
        let view = #"""
        {"title":"Panel","dataSources":[\#(sources.joined(separator:","))],"actions":[\#(actions.joined(separator:","))],
         "layout":[{"type":"text","text":"Vercel"}]}
        """#
        let archive = LocalImport(source: "test", files: ["component.json": Data(manifest.utf8),
            "connector/source.json": Data(body.utf8), "views/panel.json": Data(view.utf8)])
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
        return try await bind(installation, subject: "team_alpha", secret: "fixture", scopes: scopes)
    }

    func bind(_ installation: UUID, subject: String, secret: String, scopes: Set<String>? = nil) async throws -> VercelPage {
        let permissions = scopes ?? Set(routes.flatMap(\.scopes))
        let resource = subject + "/prj_Example"
        let registration: [String: CJ] = [
            "installation": .id(installation), "entry": .string("source"), "origin": .string(VercelService.origin),
            "declaration": .string("vercel"), "name": .string(subject), "method": .string("token"),
            "subject": .string(subject), "scopes": .array(permissions.map(CJ.string)), "secret": .string(secret)]
        await #expect(throws: ComponentAdapterError.denied) { try await manage("connect", registration) }
        let id = UUID()
        let page = try await service.store.update { state in
            let workspace = try #require(state.workspaceID)
            let account = try HostAccount.decode(.object([
                "id": .id(id), "installation": .id(installation), "workspace": .id(workspace),
                "owner": .id(owner.id), "generation": .id(UUID()), "name": .string(subject),
                "entry": .string("source"), "origin": .string(VercelService.origin),
                "declaration": .string("vercel"), "method": .string("token"),
                "subject": .string(subject), "privateNetwork": .bool(false),
                "permissions": .array(permissions.sorted().map(CJ.string))
            ]))
            try account.validateOwner(in: state)
            try HostAccountVault(host: host).stage(HostAccountSecret(access: secret), for: account)
            state.components.connections[id] = try .encoding(account)
            try state.saveBinding(.object(["installation": .id(installation), "area": .id(area.id), "kind": .string("connector"),
                "entry": .string("source"), "resources": .array([.string(resource)]), "connection": .id(id),
                "operations": .array(routes.map { .string($0.operation) })]), registry: registry)
            let source = try #require(state.bindings?.last)
            try state.saveBinding(.object(["installation": .id(installation), "area": .id(area.id), "kind": .string("view"),
                "entry": .string("panel"), "connector": .id(source.id)]), registry: registry)
            return try #require(state.bindings?.last)
        }
        await #expect(throws: ComponentAdapterError.denied) {
            try await manage("rotateAccount", ["connection": .id(id), "secret": .string("unused"),
                                                "scopes": .array(permissions.map(CJ.string))])
        }
        return VercelPage(fixture: self, installation: installation, account: id, resource: resource, page: page)
    }
}

private struct VercelPage {
    let fixture: VercelFixture
    let installation, account: UUID
    let resource: String
    let page: ComponentBinding

    func call(_ name: String, _ input: [String: CJ] = [:]) async throws -> CJ {
        let reply = try await fixture.service.invokePage(.object([
            "action": .string("invoke"), "hostCapabilities": HostCapability.advertisement,
            "binding": .id(page.id), "version": .int(page.version), "area": .id(fixture.area.id),
            "operation": .string(name), "requestID": .id(UUID()), "presentationVersion": .int(4),
            "readOnly": .bool(true), "input": .object(input)]), device: fixture.remote.id, delivery: fixture.delivery)
        #expect(!String(decoding: try JSONEncoder().encode(reply), as: UTF8.self).contains("never-raw"))
        return try #require(reply["data"])
    }
}
#endif
