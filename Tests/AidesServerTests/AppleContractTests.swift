import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct AppleContractTests {
    private func cases() throws -> [CJ] {
        let path = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appending(path: "Fixtures/ComponentContract/apple.json")
        return try JSONDecoder().decode([CJ].self, from: Data(contentsOf: path))
    }

    private func package(_ connector: CJ, minimum: String) throws -> PackageContract {
        let manifest = #"""
        {"schemaVersion":1,"minAidesVersion":"\#(minimum)","id":"demo","name":"Demo","version":"1.0.0",
         "connectors":[{"id":"source","name":"Source","entry":"connector/source.json"}]}
        """#
        return PackageContract(files: ["component.json": Data(manifest.utf8),
                                       "connector/source.json": try JSONEncoder().encode(connector)])
    }

    @Test func sdkVectorsMatchExecutionAndInstallation() throws {
        let rows = try cases()
        #expect(rows.count >= 164)
        var covered = Set<AppleRoute>()
        for row in rows {
            let connector = try #require(row["connector"])
            let op = try #require(connector["operations"]?.list.first)
            let minimum = try row.field("minimum")
            let name = try row.field("name")
            let valid = row["valid"] == .bool(true)
            let recognized = (try? ComponentExecutionContract.validate(op, in: connector,
                                                                         path: name, minimum: minimum)) != nil
            #expect(recognized == valid, "\(name)")
            let contract = try package(connector, minimum: minimum)
            let accepted = (try? contract.validate()) != nil
            #expect(accepted == valid, "\(name)")
            if valid {
                let callers = try op.packageArray("availability", name)
                for caller in ["view", "agent", "widget", "script", "automation", "other"] {
                    #expect(HostContract.permits(op, caller) == callers.contains(caller), "\(name) \(caller)")
                }
                covered.insert(try #require(AppleRoute.resolve(op, caller: callers[0])))
            }
        }
        #expect(covered == Set(AppleRoute.all))
    }

    @Test func forecastRequiresNativeDisplayAtDispatchAndOnPairedDevice() throws {
        let rows = try cases()
        let row = try #require(rows.first { $0["name"] == .string("apple.weather.forecast") })
        let op = try #require(row["connector"]?["operations"]?.list.first)
        let route = try #require(AppleRoute.resolve(op, caller: "view"))
        #expect(route.callers == ["view", "widget"])
        #expect(route.accepts(input: .object([:])))
        #expect(!route.accepts(input: .object(["resource": .string("apple")])))
        func check(_ caller: String, _ input: CJ = .object([:])) throws {
            try AppleInvocation(workspace: UUID(), origin: UUID(), host: nil, approver: nil,
                target: UUID(), area: UUID(), project: nil, component: "demo", installation: UUID(),
                binding: UUID(), generation: UUID(), resource: "selected", profile: "apple.weather",
                operation: "forecast", input: input, mutation: false, caller: caller).checkEnvelope()
        }
        for caller in ["view", "widget"] {
            try check(caller)
            #expect(throws: AppleFailure.invalid) { try check(caller, .object(["latitude": .number(0)])) }
        }
        for caller in ["agent", "automation", "script", "View", "unknown"] {
            #expect(!HostContract.permits(op, caller))
            #expect(throws: AppleFailure.invalid) { try check(caller) }
            var invalid = try #require(op.objectValue)
            invalid["availability"] = .array([.string("view"), .string(caller), .string("widget")])
            #expect(!HostContract.permits(.object(invalid), "view"))
            #expect(!HostContract.permits(.object(invalid), "widget"))
        }
    }

    private func weatherPages() throws -> [CJ] {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appending(path: "Fixtures/ComponentContract/apple-weather-pages.json")
        return try JSONDecoder().decode([CJ].self, from: Data(contentsOf: url))
    }

    @Test func appleWeatherPageVectorsMatchBothNativeSurfaces() throws {
        let pages = try weatherPages()
        let rows = try cases()
        let row = try #require(rows.first { $0["name"] == .string("apple.weather.forecast") })
        let connector = try #require(row["connector"])
        let entry = CJ.object(["requires":.array([.string("connector:source")])])
        let manifest = CJ.object(["connectors":.array([.object(["id":.string("source"),"entry":.string("source.json")])])])
        #expect(pages.count >= 10)
        for fixture in pages {
            let page = try #require(fixture["page"])
            let valid = fixture["valid"] == .bool(true)
            let name = try fixture.field("name")
            #expect(AppleRoute.acceptsWeatherPage(page) == valid, "\(name)")
            for kind in ["view", "widget"] {
                let accepted = (try? PackageContract(files: [:]).validatePage(page, path: "page.json",
                    entry: entry, caller: kind, definitions: ["source.json":connector], manifest: manifest)) != nil
                #expect(accepted == valid, "\(name) \(kind)")
            }
        }
    }

    @Test func forecastCannotBeGrantedToAnAgentEvenOnAnEligibleBinding() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let fixture = try await AppleSourceFixture(f)
        let rows = try cases()
        let row = try #require(rows.first { $0["name"] == .string("apple.weather.forecast") })
        let op = try #require(row["connector"]?["operations"]?.list.first)
        var state = await f.service.store.snapshot()
        var raw = fixture.scope
        raw["projects"] = .array([])
        raw["operations"] = .array([.string("forecast")])
        let key = fixture.instance.uuidString
        let old = try #require(rows.first { $0["name"] == .string("weather legacy agent and native displays") })
        state.installed?[key]?.definitions?["connector/source.json"] = old["connector"]
        #expect(throws: (any Error).self) { try fixture.choose(raw, state: &state) }
        state.installed?[key]?.definitions?["connector/source.json"] = row["connector"]
        raw["appleCloud"] = .bool(true)
        #expect(throws: (any Error).self) { try fixture.choose(raw, state: &state) }
        raw["appleCloud"] = .bool(false)
        let ticket = try fixture.choose(raw, state: &state)
        let binding = try fixture.save(raw, ticket: ticket.invocation.id, in: &state)
        let settings = try #require(state.components.settings[binding.id])
        for caller in ["view", "widget"] {
            let grant = try AppleHost.selection(op, caller: caller, binding: binding, settings: settings, state: state)
            #expect(grant.device == f.owner)
        }
        for cloud in [false, true] {
            #expect(throws: (any Error).self) {
                try AppleHost.selection(op, caller: "agent", binding: binding, settings: settings, state: state, cloud: cloud)
            }
        }
    }

    @Test func forecastHostRechecksTheInstalledPageBeforeDispatch() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let fixture = try await AppleSourceFixture(f)
        let rows = try cases()
        let row = try #require(rows.first { $0["name"] == .string("apple.weather.forecast") })
        let op = try #require(row["connector"]?["operations"]?.list.first)
        var state = await f.service.store.snapshot()
        let key = fixture.instance.uuidString
        let initial = try #require(state.installed?[key])
        let manifest = try JSONDecoder().decode(ComponentManifest.self, from: Data(#"""
        {"id":"synthetic","name":"Demo","schemaVersion":1,"minAidesVersion":"0.8.1","version":"1.0.0",
         "connectors":[{"id":"source","name":"Source","entry":"connector/source.json"}],
         "views":[{"id":"panel","name":"Panel","entry":"views/panel.json","requires":["connector:source"]}],
         "widgets":[{"id":"panel","name":"Panel","entry":"widgets/panel.json","requires":["connector:source"]}]}
        """#.utf8))
        state.installed?[key] = InstalledComponent(manifest: manifest, source: initial.source, hashes: [:],
            generation: initial.generation, installation: initial.installation, github: initial.github,
            digest: initial.digest, definitions: ["connector/source.json":try #require(row["connector"])])
        var raw = fixture.scope
        raw["projects"] = .array([])
        raw["operations"] = .array([.string("forecast")])
        let ticket = try fixture.choose(raw, state: &state)
        let binding = try fixture.save(raw, ticket: ticket.invocation.id, in: &state)
        let settings = try #require(state.components.settings[binding.id])
        let workspace = try #require(state.workspaceID)
        let gateway = OperationGateway(registry: fixture.registry)
        let pages = try weatherPages()
        for kind in [EntryKind.view, .widget] {
            let page = ComponentBinding(area: fixture.area, component: key, kind: kind, entry: "panel")
            let path = kind.rawValue + "s/panel.json"
            func request(_ readOnly: Bool) throws -> AppleHost {
                let id = UUID()
                let payload = CJ.object(["requestID":.id(id), "workspaceID":.id(workspace), "action":.string("invoke"),
                    "binding":.id(page.id), "source":.string("forecast"), "operation":.string("forecast"),
                    "readOnly":.bool(readOnly), "input":.object([:])])
                let call = ComponentInvocation(device:f.peer, source:.page(page), binding:binding,
                    payload:payload, settings:settings, id:id, store:f.service.store, gateway:gateway,
                    host:f.service.host, areaEpoch:nil)
                return try AppleHost(call, op:op, grant:"", state:state)
            }
            for test in pages {
                state.installed?[key]?.definitions?[path] = test["page"]
                let accepted = (try? request(true)) != nil
                #expect(accepted == (test["valid"] == .bool(true)))
                #expect(throws: (any Error).self) { try request(false) }
            }
        }
    }

    @Test func descriptorsCannotExpandCallersOrChangeEffects() throws {
        for row in try cases() where row["valid"] == .bool(true) {
            let op = try #require(row["connector"]?["operations"]?.list.first)
            let caller = try #require(op["availability"]?.strings.first)
            let route = try #require(AppleRoute.resolve(op, caller: caller))
            var fields = try #require(op.objectValue)
            for candidate in ["view", "agent", "widget", "script", "automation", "unknown"] {
                fields["availability"] = .array([.string(candidate)])
                #expect(HostContract.permits(.object(fields), candidate) == route.callers.contains(candidate))
            }
            fields["availability"] = op["availability"]
            for effect in ["read", "create", "update", "delete", "execute", "outbound"] {
                fields["effects"] = .array(route.effects.symmetricDifference([effect]).sorted().map(CJ.string))
                #expect(!HostContract.permits(.object(fields), caller))
            }
        }
    }

    @Test func installedApplePackageRefusesLegacyOrMismatchedClients() throws {
        let rows = try cases()
        let connector = try #require(rows.first?["connector"])
        let (manifest, definitions) = try package(connector, minimum: "0.8.1").validate()
        let item = InstalledComponent(manifest: manifest, source: "test", hashes: [:], definitions: definitions)
        #expect(item.hostRequirements == .object(["apple": .int(1)]))
        for caps in [CJ.null, HostCapability.capabilities(for: "0.8.0"), .object(["apple": .int(2)]),
                     .object(["apple": .bool(true)]), .object(["apple.calendar": .int(1)])] {
            #expect(throws: StorageError.self) {
                try item.requireClient(.object(["hostCapabilities": caps]))
            }
        }
        try item.requireClient(.object(["hostCapabilities": HostCapability.advertisement]))
    }

    @Test func malformedEffectsAndExtraControlFieldsFailAtRuntime() throws {
        let rows = try cases()
        let op = try #require(rows.first?["connector"]?["operations"]?.list.first)
        var changes = try #require(op.objectValue)
        for (field, value) in [("effects", CJ.array([.string("read"), .null])),
                               ("availability", .array([.string("view"), .string("script")])),
                               ("resources", .array([.string("apple"), .string("hidden")])),
                               ("verification", .object([:])), ("connection", .string("other"))] {
            changes[field] = value
            #expect(!HostContract.permits(.object(changes), "view"), "\(field)")
            changes[field] = op[field]
        }
        var execution = try #require(op["execution"]?.objectValue)
        execution["target"] = .string("somewhere")
        changes["execution"] = .object(execution)
        #expect(!HostContract.permits(.object(changes), "view"))
    }
}
