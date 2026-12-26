import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct DataPurposePolicyTests {
    private func operation(_ profile: String, adapter: String = "host") -> CJ {
        .object(["id": .string("search"), "availability": .array([.string("view")]),
            "execution": .object(["adapter": .string(adapter), "capability": .string("service"),
                "profile": .object(["id": .string(profile)])])])
    }

    @Test func missingAuthorityDoesNotBecomeLegacy() throws {
        let state = ServerState()
        let binding = ComponentBinding(area: UUID(), component: UUID().uuidString, kind: .connector, entry: "fixture")
        let op = operation("oauth.v2.fixture")
        let execution = try #require(op["execution"])
        #expect(DataPurposePolicy.managed(execution))
        #expect(ContentUse.privateTurn(execution))
        #expect(!ContentUse.permits(op, account: nil, basis: nil, explicit: false))
        #expect(throws: ComponentAdapterError.denied) {
            try DataPurposePolicy.grant(for: op, binding: binding, state: state)
        }
        for legacy in ["oauth.fixture", "googledrive", "gmailagent", "rss", "notion"] {
            #expect(try DataPurposePolicy.grant(for: operation(legacy), binding: binding, state: state) == nil)
        }
        let impostor = try #require(operation("oauth.v2.fixture", adapter: "http")["execution"])
        #expect(!DataPurposePolicy.managed(impostor))
    }

    @Test func unreviewedCloudUseCannotOverrideSensitiveSource() {
        for profile in ["homeassistant", "immich", "paperless", "usda", "aeroapi", "dropbox", "oauth.v2.dropbox"] {
            let ceiling = DataPurposePolicy.sensitivity(for: profile)
            #expect(!ceiling.contains(.cloudModel))
            #expect(ceiling.contains(.display))
            #expect(ceiling.contains(.localModel))
        }
    }
}

#if DEBUG
extension DataPurposePolicyTests {
    @Test func publicOperationPinsOnlyTheLiveResourceAndInstalledGrant() throws {
        let route = ServiceRoute(profile: "fixture.public", operation: "read", action: "read",
            origin: "", endpoint: .anonymous, methods: [], scopes: [], callers: ["view", "agent"],
            inputs: ["resource"], uses: [.display, .localModel, .cloudModel, .index])
        let area = Area(name: "Fixture", icon: .book, sortOrder: 0)
        let installation = UUID()
        let manifest = try JSONDecoder().decode(ComponentManifest.self, from: Data(#"""
        {"id":"fixture","name":"Fixture","schemaVersion":1,"minAidesVersion":"0.8.3","version":"1.0.0",
         "connectors":[{"id":"source","name":"Source","entry":"connector/source.json"}]}
        """#.utf8))
        let definition = try JSONDecoder().decode(CJ.self, from: Data(#"""
        {"resources":[{"id":"root","type":"resource"}],"operations":[
            {"id":"read","name":"Read","effects":["read","outbound"],"availability":["view","agent"],
             "resources":["root"],"input":{"type":"object","additionalProperties":false},
             "output":{"type":"object","additionalProperties":true},"execution":{
             "adapter":"host","capability":"service","action":"read","profile":{"id":"fixture.public"},"version":1}}]}
        """#.utf8))
        let op = try #require(definition["operations"]?.arrayValue?.first)
        let package = InstalledComponent(manifest: manifest, source: "sample", hashes: [:],
            installation: installation, definitions: ["connector/source.json": definition])
        var binding = ComponentBinding(area: area.id, component: package.storageKey, kind: .connector, entry: "source")
        binding.generation = UUID()
        var state = ServerState()
        state.workspaceID = UUID()
        state.app.areas = [area]
        state.installed = [package.storageKey: package]
        state.components.areaMembers = [area.id: [package.storageKey]]
        state.bindings = [binding]
        let permitted = CJ.array([.string("display"), .string("localModel"), .string("cloudModel")])
        var settings: [String:CJ] = ["operations": .array([.string("read")]),
            "resources": .array([.string("one"), .string("two")]),
            "resourcePurposes": .object(["one": permitted, "two": .array([.string("display")])]),
            "dataPurposes": .array(DataPurpose.allCases.map { .string($0.rawValue) })]
        state.components.settings[binding.id] = .object(settings)

        func live(_ root: String?) throws -> DataPurposeGrant {
            let value = try DataPurposePolicy.grant(for: op, binding: binding, state: state, resource: root)
            return try #require(value)
        }
        try DataPurposePolicy.$fixtureRoutes.withValue([route]) {
            let catalog = DataPurposePolicy.catalog(definition, entry: binding.entry, package: package, state: state)
            #expect(catalog?["read"]?.strings == ["cloudModel", "display", "index", "localModel"])
            let first = try live("one")
            #expect(first.allowed == [.display, .localModel])
            binding.eligible = true
            state.bindings = [binding]
            let cloud = try live("one")
            #expect(cloud.allowed == [.display, .localModel, .cloudModel])
            binding.eligible = false
            state.bindings = [binding]
            #expect(try !cloud.permits(.cloudModel, current: live("one").sources))
            #expect(try live(nil).allowed == [.display])
            #expect(try !first.permits(.display, current: live("two").sources))
            #expect(try first.permits(.localModel, current: live("one").sources))
            #expect(throws: ComponentAdapterError.denied) { try live("other") }
            settings["dataPurposes"] = .array([.string("display")])
            state.components.settings[binding.id] = .object(settings)
            let narrowed = try live("one")
            #expect(!first.permits(.display, current: narrowed.sources))
            #expect(narrowed.allowed == [.display])
            state.installed?[package.storageKey]?.generation = UUID()
            #expect(try !narrowed.permits(.display, current: live("one").sources))
            state.components.settings[binding.id] = .object([:])
            #expect(throws: ComponentAdapterError.denied) { try live("one") }
        }
        state.components.settings[binding.id] = .object(settings)
        var empty = route
        empty.uses = []
        for invalid in [[empty], [route, route]] {
            DataPurposePolicy.$fixtureRoutes.withValue(invalid) {
                #expect(throws: ComponentAdapterError.denied) { try live("one") }
            }
        }
    }
}
#endif
