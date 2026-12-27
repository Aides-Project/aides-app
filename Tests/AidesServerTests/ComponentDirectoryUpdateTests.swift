#if DEBUG
import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct ComponentDirectoryUpdateTests {
    private static func files(_ root: String, version: String = "1.0.0",
                              folder: String = "report", program: String = "function main() { return {} }") -> [String:Data] {
        let minimum = root == "connector" ? "0.8.3" : "0.8.6"
        let manifest = """
        {"schemaVersion":1,"version":"\(version)","minAidesVersion":"\(minimum)","id":"writing","name":"Writing","license":"MIT",
         "connectors":[{"id":"station","name":"Station","entry":"\(root)/data/station.json"}],
         "widgets":[{"id":"report","name":"Report","entry":"widgets/report.json","requires":["connector:station"]}]}
        """
        let script = "\(root)/scripts/\(folder)/run.js"
        let operations = ["report", "detail"].map { id in
            """
            {"id":"\(id)","name":"Read","input":{"type":"object"},"output":{"type":"object"},
             "effects":["read"],"availability":["automation","widget"],
             "execution":{"adapter":"javascript","script":"\(script)","reads":[]}}
            """
        }
        let connector = "{\"operations\":[" + operations.joined(separator: ",") + "]}"
        let widget = """
        {"presentationVersion":4,"title":"@l10n:report.title","layout":[{"type":"text","text":"@l10n:report.text"}],
         "dataSources":[{"id":"report","operation":"report","input":{}}]}
        """
        return ["component.json":Data(manifest.utf8), "\(root)/data/station.json":Data(connector.utf8),
                script:Data(program.utf8), "widgets/report.json":Data(widget.utf8),
                "locales/en.json":Data(#"{"report.title":"Report","report.text":"Summary"}"#.utf8)]
    }

    @Test func operationSignaturesRetainTheFullScriptSubpathAndContent() throws {
        func signatures(_ files: [String:Data]) throws -> [String:String] {
            let (manifest, definitions) = try PackageContract(files: files).validate()
            let item = InstalledComponent(manifest: manifest, source: "test", hashes: files.mapValues(LocalImport.digest),
                                          definitions: definitions)
            let path = try #require(manifest.connectors?.first?.entry)
            return try ActivationChoice.signatures(definitions[path], package: item)
        }
        let legacy = try signatures(Self.files("connector"))
        #expect(legacy.count == 2)
        #expect(try signatures(Self.files("connectors")) == legacy)
        #expect(try signatures(Self.files("connectors", folder: "other")) != legacy)
        #expect(try signatures(Self.files("connectors", program: "function main() { return {extra:true} }")) != legacy)
    }

    private static func addPresentation(_ input: [String:Data]) throws -> [String:Data] {
        var result = input
        let path = "widgets/report.json"
        let data = try #require(input[path])
        var body = try #require(try PackageJSON.decode(data, path: path).objectValue)
        let presentation = """
        {"version":1,"variants":{"small":{"maxRows":1},"medium":{"maxRows":3},"large":{"maxRows":6}},
         "sample":{"rows":[{"title":"@l10n:report.title","value":"@l10n:report.text"}]}}
        """
        body["widgetPresentation"] = try PackageJSON.decode(Data(presentation.utf8), path: path)
        body["size"] = .string("large")
        result[path] = try JSONEncoder().encode(body)
        return result
    }

    @Test(arguments: ["auto", "notify", "manual"])
    func signedUpgradeKeepsOnlyTheExistingBindingsAndLayout(_ policy: String) async throws {
        let f = try await ComponentUpdateTests.Fixture()
        defer { f.dispose() }
        let legacy = Self.files("connector")
        try await f.remote.publishDirectoryFixture(legacy)
        let receipt = try await f.perform("install", f.selection())
        let key = try #require(receipt["installation"]?.text)
        let original = try #require(await f.service.store.snapshot().installed?[key])
        try await f.join(original)
        try await f.perform("policy", ["installation":.string(key), "updatePolicy":.string(policy)])
        let source = ComponentBinding(area: f.area.id, component: key, kind: .connector, entry: "station")
        try await f.service.store.update { state in
            try state.bind(source)
            state.components.settings[source.id] = .object(["operations":.array([.string("report")])])
            try state.recordBindingChoice(source.id)
            var card = ComponentBinding(area: source.area, component: key, kind: .widget, entry: "report")
            card.enabled = false
            try state.bind(card)
            state.components.settings[card.id] = .object(["connector":.id(source.id)])
            try state.recordBindingChoice(card.id)
            state.components.widgetLayout = [card.id:.object(["name":.string("My summary"), "size":.string("small"),
                                                             "order":.int(0), "hidden":.bool(true)])]
        }
        let before = await f.service.store.snapshot()
        let binding = try #require(before.bindings?.first { $0.id == source.id })
        func lock(_ state: ServerState) throws -> String {
            try state.automationLock(binding: binding, operation: "report", input: .object([:]),
                                     device: f.device.id, model: nil, executor: nil, recipient: nil)
        }
        let initialLock = try lock(before)
        // First a root-only change, then a widget-only update. The third
        // version replaces a shared script behind the same operation IDs.
        for version in ["1.0.1", "1.0.2", "1.0.3"] {
            let changed = version == "1.0.3"
            var files = Self.files("connectors", version: version)
            if version != "1.0.1" { files = try Self.addPresentation(files) }
            if changed { files["connectors/scripts/report/run.js"] = Data("function main() { return {a:1} }".utf8) }
            try await f.remote.publishDirectoryFixture(files)
            let results = try await f.perform("updates", ["fresh":.bool(true)])
            let status = results["updates"]?.list.first?["status"]
            let expected = policy == "auto" ? (changed ? "review" : "installed") : "available"
            #expect(status == .string(expected))
            if policy != "auto" && !changed {
                var request = try await f.selection()
                request["hostCapabilities"] = HostCapability.advertisement
                try await f.perform("install", request)
            }
            let updated = await f.service.store.snapshot()
            let live = try #require(updated.installed?[key])
            #expect(live.manifest.version == (changed ? "1.0.2" : version))
            #expect(live.executionGeneration == original.generation)
            #expect(live.effectiveUpdatePolicy == policy)
            #expect(try lock(updated) == initialLock)
            #expect(try TaskBasis.fingerprint(updated.bindings) == TaskBasis.fingerprint(before.bindings))
            #expect(updated.components.settings == before.components.settings)
            #expect(updated.components.widgetLayout == before.components.widgetLayout)
            #expect(updated.componentMembership == before.componentMembership)
            let reviewed = try ActivationChoice.signatures(live.definition(binding), package: live)
            #expect(reviewed == before.components.activationChoices?.first { $0.binding == binding.id }?.reviewed)
            try f.gateway.registry.verifyContents(live)
        }
        let root = f.gateway.registry.root.appending(path: original.directoryName)
        #expect(try LocalImport(at: root).files == legacy)
        let restored = try #require(try StateStore<ServerState>.readExisting(directory: f.service.host.directory))
        #expect(restored.installed?[key]?.manifest.version == "1.0.2")
        #expect(try lock(restored) == initialLock)
        #expect(restored.components.widgetLayout == before.components.widgetLayout)
    }

    @Test func changesBeyondTheExactDirectoryAndPresentationRequireReview() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let registry = ComponentRegistry(workspace: root)
        let gateway = OperationGateway(registry: registry)
        var state = ServerState()
        try registry.install(LocalImport(source: "fixture", files: Self.files("connector")), state: &state)
        var installed = try #require(state.installed?.values.first)
        installed.github = .init(repository: "Aides-Project/comp-writing", ownerID: OfficialCatalog.ownerID,
                                 repositoryID: 123, version: "1.0.0", digest: try #require(installed.digest))
        state.installed?[installed.storageKey] = installed
        func allowed(_ files: [String:Data]) throws -> Bool {
            _ = try PackageContract(files: files).validate()
            return gateway.automaticReplacementAllowed(installed, batch: .init(source: "fixture", files: files), in: state)
        }
        let good = try Self.addPresentation(Self.files("connectors", version: "1.0.1"))
        #expect(try allowed(good))
        #expect(try !allowed(Self.files("connectors", version: "1.0.1", folder: "other")))
        #expect(try !allowed(Self.files("connectors", version: "1.0.0")))
        for (path, from, to) in [
            ("component.json", "station.json", "renamed.json"),
            ("connectors/data/station.json", #""automation","widget""#, #""automation","widget","agent""#),
            ("connectors/data/station.json", #""name":"Read""#, #""name":"Other""#),
            ("widgets/report.json", #""operation":"report""#, #""operation":"detail""#)
        ] {
            var changed = good
            let text = String(decoding: try #require(good[path]), as: UTF8.self)
            try #require(text.contains(from))
            changed[path] = Data(text.replacingOccurrences(of: from, with: to).utf8)
            if path == "component.json" {
                changed["connectors/data/renamed.json"] = changed.removeValue(forKey: "connectors/data/station.json")
            }
            #expect(try !allowed(changed), "\(path) \(to)")
        }
        var extra = good
        extra["licenses/new.txt"] = Data("extra".utf8)
        #expect(try !allowed(extra))
        let original = registry.root.appending(path: installed.directoryName + "/connector/scripts/report/run.js")
        try Data("changed locally".utf8).write(to: original)
        #expect(try !allowed(good))
    }
}

private extension MockReleaseSource {
    func publishDirectoryFixture(_ files: [String:Data]) throws {
        let (manifest, _) = try PackageContract(files: files).validate()
        let entries = files.sorted { $0.key < $1.key }.map { ($0.key, $0.value) }
        // OfficeArchive already uses stored, UTF-8, fixed-date ZIP records.
        // Set the component profile's Unix creator and regular-file mode.
        var zip = try OfficeArchive.store(entries)
        var offset = entries.reduce(0) { $0 + 30 + $1.0.utf8.count + $1.1.count }
        for (name, _) in entries {
            zip[offset + 5] = 3
            zip[offset + 40] = 0xa4
            zip[offset + 41] = 0x81
            offset += 46 + name.utf8.count
        }
        try #require(try ComponentArchive.unpack(zip).files == files)
        overrides[manifest.version] = zip
        let capabilities = ["report","detail"].map { id in
            CJ.object(["connector":.string("station"), "operation":.string(id), "effects":.array([.string("read")]),
                       "availability":.array([.string("automation"), .string("widget")]), "adapter":.string("javascript"),
                       "resources":.array([])])
        }
        try publish(manifest.version, changes: [
            "description":.string(""), "minAidesVersion":.string(try #require(manifest.minAidesVersion)),
            "entries":.array(manifest.entries.map { .object(["kind":.string($0.0.rawValue), "id":.string($0.1.id)]) }),
            "capabilities":.array(capabilities)
        ])
    }
}
#endif
