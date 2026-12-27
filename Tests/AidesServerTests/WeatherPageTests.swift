#if DEBUG
import AidesCore
import Foundation
import Testing
@testable import AidesServer

/// Both connectors expose "forecast". Exercise the actual installed package,
/// including page-to-connector resolution, rather than selecting by verb.
struct WeatherPageTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_WEATHER_TEST_PACKAGE"] != nil))
    func installedWeatherSurfacesStayWithTheirSelectedSource() async throws {
        let folder = try #require(ProcessInfo.processInfo.environment["AIDES_WEATHER_TEST_PACKAGE"])
        let package = URL(fileURLWithPath: folder)
        let archive = try LocalImport(at: package.appending(path: "component"))
        // Weather 1.1 requested automatic time zones but did not expose the response field.
        let (manifest, definitions) = try PackageContract(files: archive.files).validate()
        let path = try manifest.fixtureConnectorPath("forecast")
        let connector = try #require(definitions[path])
        let forecast = try #require(connector["operations"]?.list.first { $0["id"] == .string("forecast") })
        let requiresZone = forecast["output"]?["required"]?.strings.contains("timeZone") == true
        let sample = try Data(contentsOf: package.appending(path: "test/fixtures/apple.json"))
        let projection = try #require(try JSONDecoder().decode(CJ.self, from: sample)["forecast"])
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let server = try Host(environment: ["AIDES_DATA_DIR":root.path])
        let service = try await AidesService(host: server)
        let registry = ComponentRegistry(workspace: server.directory)
        let area = Area(name: "Weather", icon: .book, sortOrder: 0)
        let peer = PairedDevice(name: "Twin"), target = PairedDevice(name: "Twin")
        let (workspace, pages) = try await service.store.update { state -> (UUID,[ComponentBinding]) in
            state.app.devices += [peer, target]
            state.app.areas.append(area)
            state.contextRevision = 0
            try registry.install(archive, state: &state)
            let key = try #require(state.installed?.keys.first)
            let workspace = try #require(state.workspaceID)
            let generation = try #require(state.installed?[key]?.generation)
            state.components.areaMembers = [area.id:[key]]
            var pages = [ComponentBinding]()
            for (connector, view, widget) in [("forecast","weather","current"), ("apple","appleforecast","applecurrent")] {
                var fields: [String:CJ] = [
                    "kind":.string("connector"), "area":.id(area.id), "entry":.string(connector), "installation":.string(key),
                    "enabled":.bool(true), "operations":.array([.string("forecast")]), "projects":.array([])
                ]
                if connector == "apple" {
                    let revision = try #require(state.contextRevision)
                    let choice = CJ.object(["workspaceID":.id(workspace), "revision":.int(revision), "target":.id(target.id),
                                            "generation":.id(generation), "hostCapabilities":HostCapability.advertisement,
                                            "scope":.object(fields)])
                    var ticket = try AppleSourceChoice(choice, from: peer.id, in: state, registry: registry)
                    ticket.finish(.init(value:.object(["resourceID":.string("wk1.synthetic"),"label":.string("Selected point")])))
                    state.context.appleChoices[ticket.invocation.id] = ticket
                    try state.editContext(revision, device: peer.id)
                    fields["appleTicket"] = .id(ticket.invocation.id)
                } else {
                    fields["configuration"] = .object(["latitude":.int(10), "longitude":.int(20), "temperature_unit":.string("celsius")])
                }
                try state.saveBinding(.object(fields), registry: registry, device: peer.id)
                let source = try #require(state.bindings?.last)
                for (kind, entry) in [("view",view), ("widget",widget)] {
                    try state.saveBinding(.object(["area":.id(area.id), "installation":.string(key), "kind":.string(kind),
                                                   "entry":.string(entry), "connector":.id(source.id)]), registry: registry, device: peer.id)
                    pages.append(try #require(state.bindings?.last))
                }
            }
            return (workspace, pages)
        }
        @Sendable func read(_ page: ComponentBinding, _ delivery: ComponentDelivery) async throws -> CJ {
            try await service.invokePage(.object([
                "action":.string("invoke"), "workspaceID":.id(workspace), "requestID":.id(UUID()), "binding":.id(page.id),
                "version":.int(page.version), "area":.id(area.id), "hostCapabilities":HostCapability.advertisement,
                "source":.string("forecast"), "operation":.string("forecast"), "input":.object([:]),
                "presentationVersion":.int(4), "readOnly":.bool(true)
            ]), device: peer.id, delivery: delivery)
        }
        // No actual HTTP requests or system permissions in either branch.
        let simulated = ComponentDelivery(transport: { request in
            let url = try #require(request.url)
            #expect(url.host == "api.open-meteo.com" && request.httpMethod == "GET")
            #expect(url.query?.contains("latitude=10") == true && url.query?.contains("longitude=20") == true)
            #expect(url.query?.contains("timezone=auto") == true)
            let body = #"""
            {"timezone":"Africa/Ndjamena","current":{"temperature_2m":5,"precipitation":0,"wind_speed_10m":9,"time":"2026-06-11T13:00"},
             "current_units":{"temperature_2m":"°C"},"daily":{"temperature_2m_min":[0,1,2],"temperature_2m_max":[9,8,7],
             "time":["2026-06-11","2026-06-12","2026-06-13"]}}
            """#
            return (Data(body.utf8),try #require(HTTPURLResponse(url:url,statusCode:200,httpVersion:nil,headerFields:nil)))
        })
        let session = UUID()
        func bridge(_ action: AppleBridgeCall.Action, ticket: AppleBridgeReply? = nil,
                    capabilities: AppleCapabilities? = nil, result: AppleResult? = nil) async throws -> AppleBridgeReply {
            try await AppleBroker.shared.receive(AppleBridgeCall(action, workspace:workspace, session:session,
                capabilities:capabilities, ticket:ticket?.ticket, lease:ticket?.lease, result:result),
                from:target.id, in:service.store)
        }
        let profile = AppleServiceStatus(profile:"apple.weather", access:.unknown, operations:["forecast"])
        let capabilities = AppleCapabilities(os:"fixture", version:"0.8.1", session:.interactive, services:[profile])
        _ = try await bridge(.register, capabilities:capabilities)
        if requiresZone {
            let incomplete = ComponentDelivery(transport: { request in
                let (body, response) = try await simulated.transport(request)
                var fields = try JSONDecoder().decode([String:CJ].self, from: body)
                fields["timezone"] = nil
                return (try JSONEncoder().encode(fields), response)
            })
            await #expect(throws: ComponentAdapterError.failed) { try await read(pages[0], incomplete) }
        }
        for page in pages.prefix(2) {
            let result = try await read(page, simulated)
            #expect(result["data"]?["temp"] == .int(5))
            #expect(result["data"]?["unit"] == .string("°C"))
            if requiresZone { #expect(result["data"]?["timeZone"] == .string("Africa/Ndjamena")) }
            #expect(result["data"]?["cacheState"] == .string("live"))
            let fetched = try #require(result["data"]?["fetchedAt"]?.stringValue)
            #expect(ISO8601DateFormatter().date(from: fetched) != nil)
            #expect(result["data"]?["high2"] == .int(7))
            #expect(result["data"]?["alerts"] == nil)
            #expect(result["data"]?["attribution"] == nil)
        }
        for page in pages.suffix(2) {
            let reading = Task { try await read(page, simulated) }
            defer { reading.cancel() }
            let deadline = ContinuousClock.now + .seconds(3)
            var pending = try await bridge(.poll)
            while pending.ticket == nil && ContinuousClock.now < deadline {
                try await Task.sleep(for:.milliseconds(15))
                pending = try await bridge(.poll)
            }
            try #require(pending.ticket != nil)
            let lease = try await bridge(.claim, ticket:pending)
            let call = try #require(lease.invocation)
            #expect(call.origin == peer.id && call.target == target.id)
            #expect(call.profile == "apple.weather" && call.caller == page.kind.rawValue)
            #expect(call.input == .object([:]) && call.resource == "wk1.synthetic")
            #expect(call.approver == nil && !call.mutation)
            _ = try await bridge(.check, ticket:lease)
            _ = try await bridge(.complete, ticket:lease, result:.init(value:projection))
            let response = try await reading.value
            #expect(response["data"] == projection)
            let credit = try #require(response["data"]?["attribution"])
            #expect(credit["serviceName"] == .string("Apple Weather"))
            #expect(credit["legalPageURL"] == .string("https://weatherkit.apple.com/legal-attribution.html"))
            #expect(try await bridge(.poll).ticket == nil)
        }
        let stored = try await service.store.snapshot().workspaceSnapshot()
        let summary = try #require(projection["alerts"]?.list.first?["summary"]?.stringValue)
        #expect(!String(decoding: stored, as: UTF8.self).contains(String(summary.prefix(12))))
        _ = try await bridge(.disconnect)
        for page in pages.suffix(2) {
            let offline = try await read(page, simulated)
            #expect(offline["appleFailure"] == .string("offline"))
            #expect(offline["data"] == nil)
        }
        try await service.store.update { state in state.app.devices.removeAll { $0.id == target.id } }
        for page in pages.suffix(2) {
            await #expect(throws: (any Error).self) { try await read(page, simulated) }
        }
        #expect(try await read(pages[0], simulated)["data"]?["temp"] == .int(5))
    }
}
#endif
