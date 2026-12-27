import AidesCore
import Foundation
import Testing
@testable import AidesServer

#if DEBUG
struct WidgetTemplateTests {
    private func batch(version: String = "1.0.0", title: String = "Sample appointment") -> LocalImport {
        let manifest = #"""
        {"id":"agenda","name":"Calendar","schemaVersion":1,"version":"\#(version)","minAidesVersion":"0.8.6",
         "widgets":[{"id":"week","name":"Week","entry":"widgets/week.json"}]}
        """#
        let page = #"""
        {"title":"Week","presentationVersion":4,"layout":[{"type":"text","text":"@l10n:private.label"}],
         "state":{"filter":"private-value"},"size":"large","widgetPresentation":{
          "version":1,"variants":{"small":{"maxRows":1},"medium":{"maxRows":2},"large":{"maxRows":5}},
          "sample":{"rows":[{"title":"@l10n:sample.title","value":"@l10n:sample.value"}]}}}
        """#
        let english = #"{"sample.title":"\#(title)","sample.value":"09:30","private.label":"Page only"}"#
        return LocalImport(source: "fixture", files: [
            "component.json": Data(manifest.utf8), "widgets/week.json": Data(page.utf8),
            "locales/en.json": Data(english.utf8), "locales/zh-Hans.json": Data(#"{"sample.title":"项目例会"}"#.utf8)
        ])
    }

    @Test func legacyTemplateContainsOnlyHostKindAndResolvedDefault() throws {
        let (manifest, definitions) = try PackageContract(files: batch().files).validate()
        let package = InstalledComponent(manifest: manifest, source: "fixture", hashes: [:], definitions: definitions)
        let legacy = CJ.object([
            "size": .string("historical"), "legacyKind": .string("unexpected"),
            "state": .object(["name": .string("Private")]),
            "layout": .array([.object(["type": .string("list"),
                "fields": .array(["time", "date", "allDay"].map(CJ.string))])])
        ])
        let projected = try #require(package.widgetTemplate(legacy))
        #expect(projected == .object(["size": .string("medium"), "legacyKind": .string("events")]))
        #expect(try WidgetPresentation.parse(projected) == nil)
        let invalid = CJ.object(["size": .string("medium"), "widgetPresentation": .null])
        #expect(package.widgetTemplate(invalid) == nil)
        var damaged = package
        damaged.definitions?["locales/zh-Hans.json"] = .object(["sample.title": .string("https://invalid.example")])
        let body = try #require(definitions["widgets/week.json"])
        #expect(damaged.widgetTemplate(body) == nil)
    }

    @Test func sampleRequiresNoBindingAndCannotReadHiddenPageOrChangeExistingLayout() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let host = try AidesServer.Host(environment: ["AIDES_DATA_DIR": root.appending(path: "workspace").path])
        let service = try await AidesService(host: host)
        let registry = ComponentRegistry(workspace: host.directory, testImports: true)
        let gateway = OperationGateway(registry: registry)
        let area = Area(name: "Workspace", icon: .folder, sortOrder: 0)
        let desktop = PairedDevice(name: "Desktop"), laptop = PairedDevice(name: "Laptop")
        var state = await service.store.snapshot()
        state.app.devices = [desktop, laptop]
        state.app.areas = [area]
        state.contextRevision = 1
        try registry.install(batch(), state: &state)
        let package = try #require(state.installed?.values.first)
        let key = package.storageKey
        state.components.areaMembers = [area.id: [key]]
        let installed = state
        try await service.store.update { $0 = installed }
        func catalog(_ caps: CJ, stamp: CJ? = nil) async throws -> CJ {
            var request: [String:CJ] = ["action": .string("catalog"), "area": .id(area.id),
                                        "localeCapability": .int(3), "hostCapabilities": caps]
            if let stamp { request["knownLocales"] = .object([key: stamp]) }
            let result = try await gateway.manage(.object(request), device: laptop.id, service: service)
            return try #require(result["installations"]?.list.first { $0["id"] == .string(key) })
        }
        let old = try await catalog(HostCapability.capabilities(for: "0.8.5"))
        #expect(old["widgetTemplates"] == nil)
        #expect(old["hostRequirements"]?["widgetPresentation"] == nil)
        #expect(old["locales"]?["en"]?["sample.title"] == nil)
        let current = try await catalog(HostCapability.advertisement, stamp: old["localeStamp"])
        #expect(current["localeStamp"] != old["localeStamp"])
        #expect(current["hostRequirements"]?["widgetPresentation"] == .int(1))
        #expect(current["upgradeClient"] == .bool(false))
        let cli = try await gateway.manage(.object(["action": .string("catalog"),
            "hostCapabilities": HostCapability.advertisement]), device: laptop.id, service: service)
        let cliItem = try #require(cli["installations"]?.list.first)
        #expect(cliItem["hostRequirements"] == current["hostRequirements"])
        #expect(cliItem["widgetTemplates"] == nil)
        #expect(current["locales"]?["en"]?["private.label"] == nil)
        #expect(current["locales"]?["zh-Hans"]?["sample.title"] == .string("项目例会"))
        let template = try #require(current["widgetTemplates"]?["week"])
        #expect(template.objectValue?.count == 2)
        #expect(template["size"] == .string("large"))
        #expect(template["widgetPresentation"] == package.definitions?["widgets/week.json"]?["widgetPresentation"])
        let parsed = try #require(try WidgetPresentation.parse(template))
        try parsed.validate(locales: #require(current["locales"]?.objectValue))
        #expect(parsed.maxRows(for: .large) == 5)
        let cached = try await catalog(HostCapability.advertisement, stamp: current["localeStamp"])
        #expect(cached["locales"] == nil)
        #expect(cached["widgetTemplates"] == current["widgetTemplates"])
        let after = await service.store.snapshot()
        #expect(after.bindings?.isEmpty != false)
        #expect(after.components.settings.isEmpty)
        #expect(after.components.receipts.isEmpty)
        #expect(after.contextRevision == 1)

        let binding = ComponentBinding(area: area.id, component: key, kind: .widget, entry: "week")
        let hidden = CJ.object(["hidden": .bool(true), "order": .int(7), "size": .string("small"),
                                "name": .string("Personal calendar")])
        try await service.store.update { state in
            try state.bind(binding)
            state.components.widgetLayout = [binding.id: hidden]
        }
        let request = CJ.object(["action": .string("page"), "area": .id(area.id), "binding": .id(binding.id),
                                 "version": .int(1), "presentationVersion": .int(4)])
        await #expect(throws: (any Error).self) {
            try await gateway.manage(request, device: laptop.id, service: service)
        }
        let hiddenCatalog = try await catalog(HostCapability.advertisement)
        #expect(hiddenCatalog["widgetTemplates"] == current["widgetTemplates"])

        let token = UUID()
        try batch(version: "2.0.0", title: "$state.secret").stage(in: host.directory, id: token)
        await #expect(throws: StorageError.self) {
            try await gateway.manage(.object(["action": .string("install"), "installation": .string(key),
                                              "token": .id(token), "revision": .int(1)]), device: desktop.id, service: service)
        }
        let retained = await service.store.snapshot()
        #expect(retained.installed?[key]?.generation == package.generation)
        #expect(retained.components.widgetLayout?[binding.id] == hidden)
        try registry.verifyContents(package)
        try await service.store.update { $0.components.widgetLayout = nil }
        let live = try await gateway.manage(request, device: desktop.id, service: service)
        #expect(live["page"]?["widgetPresentation"] == nil)
        #expect(live["page"]?["state"]?["filter"] == .string("private-value"))
    }
}
#endif
