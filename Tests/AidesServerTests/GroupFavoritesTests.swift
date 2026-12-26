#if DEBUG
import AidesCore
@testable import AidesExecution
@testable import AidesServer
import Foundation
import Testing

struct GroupFavoritesTests {
    private static func archive(_ entry: String, detail: String) -> LocalImport {
        let package = entry == "met" ? "art" : "encyclopedia"
        let manifest = #"""
        {"id":"\#(package)","name":"Library","schemaVersion":1,"minAidesVersion":"0.8.3","version":"1.0.0",
         "connectors":[{"id":"\#(entry)","name":"Source","entry":"connector/source.json"}],
         "views":[{"id":"\#(entry)","name":"Panel","entry":"views/panel.json","requires":["connector:\#(entry)"]}],
         "widgets":[{"id":"\#(entry)","name":"Shelf","entry":"widgets/shelf.json","requires":["connector:\#(entry)"]}]}
        """#
        let connector = #"""
        {"datasets":[{"id":"\#(entry)","name":"Bookmarks","version":1,"collections":[{"id":"bookmarks",
         "schema":{"type":"object","properties":{"id":{"type":"string","format":"uuid"},"title":{"type":"string"},
         "source":{"type":"string"},"language":{"type":"string"},"objectID":{"type":"string"},"revision":{"type":"string"},
         "fetched":{"type":"string","format":"date-time"},"permalink":{"type":"string"},"citation":{"type":"string"}},
         "required":["id"]},"unique":["id"]}]}],"operations":[
         {"id":"\#(detail)","name":"Detail","availability":["view"],"effects":["read","outbound"],
          "input":{"type":"object"},"output":{"type":"object"},
          "execution":{"adapter":"host","capability":"service","version":1,"action":"read","profile":{"id":"\#(entry)"}}},
         {"id":"saved","name":"Saved","availability":["view","widget"],"effects":["read"],
          "input":{"type":"object"},"output":{"type":"object"},
          "execution":{"adapter":"storage","action":"list","slot":"\#(entry)","collection":"bookmarks"}},
         {"id":"save","name":"Save","availability":["view"],"effects":["create"],
          "input":{"type":"object"},"output":{"type":"object"},
          "execution":{"adapter":"storage","action":"commit","slot":"\#(entry)","collection":"bookmarks"}},
         {"id":"remove","name":"Remove","availability":["view"],"effects":["delete"],
          "input":{"type":"object"},"output":{"type":"object"},
          "execution":{"adapter":"storage","action":"delete","slot":"\#(entry)","collection":"bookmarks"}}]}
        """#
        let page = #"""
        {"title":"Panel","actions":[{"id":"detail","operation":"\#(detail)"},{"id":"save","operation":"save"},
         {"id":"remove","operation":"remove"}],"layout":[{"type":"button","action":"detail"}]}
        """#
        let widget = #"""
        {"title":"Shelf","dataSources":[{"id":"saved","operation":"saved"}],
         "layout":[{"type":"text","text":"Shelf"}]}
        """#
        return LocalImport(source:"test", files:["component.json":Data(manifest.utf8),
            "connector/source.json":Data(connector.utf8), "views/panel.json":Data(page.utf8),
            "widgets/shelf.json":Data(widget.utf8)])
    }

    private func checkSourceRevocation(_ saved: ServerState, dataset: UUID, binding: ComponentBinding,
                                       detail: String, registry: ComponentRegistry) throws {
        let original = try #require(saved.components.datasets[dataset])
        #expect(LocalDatasetUse.sensitive(original, in:saved))
        #expect(throws: (any Error).self) { _ = try RecordDatasetSearch(dataset, in:saved) }
        var denied = saved
        #expect(throws: (any Error).self) {
            _ = try denied.editDataset(.object(["action":.string("export"),"dataset":.id(dataset)]),in:registry)
        }
        var userCopy = ComponentDataset(area:original.area,name:"Independent",definition:original.definition)
        userCopy.records = original.records
        denied.components.datasets[userCopy.id] = userCopy
        var fields = try #require(denied.components.settings[binding.id]?.objectValue)
        fields["operations"] = .array((fields["operations"]?.strings ?? []).filter { $0 != detail }.map(CJ.string))
        denied.components.settings[binding.id] = .object(fields)
        denied.revise()
        #expect(denied.components.datasets[dataset]?.records.isEmpty == true)
        #expect(denied.components.datasets[userCopy.id]?.records == original.records)
        var expired = saved
        fields = try #require(expired.components.settings[binding.id]?.objectValue)
        fields["expires"] = .int(1)
        expired.components.settings[binding.id] = .object(fields)
        expired.revise()
        #expect(expired.components.datasets[dataset]?.records.isEmpty == true)
    }

    @Test(arguments: ["wikipedia", "wikidata", "met"])
    func nativeApprovalAndWidget(_ entry: String) async throws {
        let detail = entry == "met" ? "object" : (entry == "wikidata" ? "getentity" : "article")
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let host = try Host(environment: ["AIDES_DATA_DIR":root.path])
        let service = try await AidesService(host:host)
        let registry = ComponentRegistry(workspace:host.directory,testImports:true)
        let area = Area(name:"Reading", icon:.book, sortOrder:0)
        let owner = PairedDevice(name:"First"), remote = PairedDevice(name:"Second")
        try await service.store.update { state in
            state.app.devices += [owner,remote]
            state.app.areas.append(area)
            state.contextRevision = state.contextRevision ?? 0
            state.revise()
        }
        let token = UUID()
        try Self.archive(entry, detail:detail).stage(in:host.directory,id:token)
        let before = await service.store.snapshot()
        let installation = try await OperationGateway(registry:registry).manage(.object([
            "action":.string("install"), "token":.id(token), "revision":.int(before.contextRevision ?? 0),
            "hostCapabilities":HostCapability.advertisement]), device:owner.id, service:service)
        let idString = try installation.field("installation")
        let (binding, page, widget, dataset) = try await service.store.update { state -> (ComponentBinding, ComponentBinding, ComponentBinding, UUID) in
            let id = idString
            state.components.areaMembers = [area.id:[id]]
            let created = try state.editDataset(.object(["action":.string("createDataset"), "area":.id(area.id),
                "installation":.string(id), "entry":.string(entry), "name":.string("Shelf")]), in:registry)
            let dataset = try #require(created["dataset"]?.uuid)
            let slots = CJ.object([entry:.object(["dataset":.id(dataset), "permissions":.array([.string("read"),.string("manage")])])])
            try state.saveBinding(.object(["installation":.string(id), "area":.id(area.id), "kind":.string("connector"),
                "entry":.string(entry), "slots":slots, "dataPurposes":.array([.string("display"),.string("storage")]),
                "operations":.array([detail,"saved","save","remove"].map(CJ.string))]), registry:registry)
            let binding = try #require(state.bindings?.last)
            var pages = [ComponentBinding]()
            for kind in ["view","widget"] {
                try state.saveBinding(.object(["installation":.string(id), "area":.id(area.id), "kind":.string(kind),
                    "entry":.string(entry), "connector":.id(binding.id)]), registry:registry)
                pages.append(try #require(state.bindings?.last))
            }
            state.revise()
            return (binding,pages[0],pages[1],dataset)
        }

        let result: CJ = .object(["source":.string(entry), "language":.string("en"), "status":.string("ok"),
            "fetched":.string("2026-01-01T00:00:00Z"), "favoriteTitle":.string("Original"),
            "favoriteID":.string("17"), "favoriteRevision":.string("42"),
            "favoriteURL":.string("https://example.org/17"), "favoriteCitation":.string("Attribution"),
            "extract":.string("DO NOT RETAIN"), "image":.string("DO NOT RETAIN")])
        let delivery = ComponentDelivery(testHostHandler: { request in
            try await request.check()
            #expect(request.operation["id"] == .string(detail))
            #expect(request.purposeGrant?.allowed == [.display])
            return result
        })
        func invoke(_ name: String, _ input: CJ, device: UUID, approve: Bool = true) async throws -> CJ {
            let reading = name == "saved"
            let source = reading ? widget : page
            let id = UUID()
            var p: [String:CJ] = ["action":.string("invoke"), "binding":.id(source.id), "version":.int(source.version),
                "area":.id(area.id), "requestID":.id(id), "operation":.string(name), "input":input,
                "readOnly":.bool(reading), "source":.string(name == detail ? "detail" : name),
                "hostCapabilities":HostCapability.advertisement]
            let first = try await service.invokePage(.object(p),device:device,delivery:delivery)
            if reading { return first }
            #expect(first["status"] == .string("waiting"))
            let pending = await service.store.snapshot()
            #expect(pending.components.receipts[id]?["payload"] == nil)
            #expect(pending.components.receipts[id]?["review"] == nil)
            if !approve { return first }
            p["action"] = .string("approve")
            p["approval"] = .id(id)
            p["allow"] = .bool(true)
            return try await service.invokePage(.object(p),device:device,delivery:delivery)
        }
        let empty = CJ.object([:])
        let id = UUID()
        var fields = try #require(KnowledgeFavorites.metadata(result, entry:entry)?.objectValue)
        fields["id"] = .id(id)
        #expect(fields.count == 9)
        func save(_ row: [String:CJ], _ revision: Int = 0) -> CJ {
            .object(["revision":.int(revision), "records":.array([.object(row)])])
        }
        let input = save(fields)
        await #expect(throws: ComponentAdapterError.denied) { try await invoke("save",input,device:owner.id) }
        let opened = try await invoke(detail, empty, device:owner.id)
        #expect(opened["data"] == result)
        await #expect(throws: ComponentAdapterError.denied) { try await invoke("save",input,device:remote.id) }
        var forged = fields
        forged["citation"] = .string("Injected")
        let invalid = save(forged)
        await #expect(throws: ComponentAdapterError.denied) { try await invoke("save",invalid,device:owner.id) }
        let saved = try await invoke("save",input,device:owner.id)
        #expect(saved["data"]?["changed"] == .int(1))
        let projected = try await invoke("saved",empty,device:remote.id)
        fields["version"] = .int(1)
        #expect(projected["data"]?["items"] == .array([.object(fields)]))
        #expect(projected["recordOffers"] == nil)
        let savedState = await service.store.snapshot()
        let package = try #require(savedState.installed?[binding.component])
        let read = try #require(package.definition(binding)?["operations"]?.list.first(where: { $0["id"] == .string("saved") }))
        let grant = try DataPurposePolicy.grant(for: read,binding:binding,state:savedState)
        #expect(grant?.allowed == [.display])
        #expect(savedState.context.knowledgeFavorites.isEmpty)
        #expect(savedState.components.datasets[dataset]?.favoriteBinding == binding.id)
        try checkSourceRevocation(savedState, dataset:dataset, binding:binding, detail:detail, registry:registry)
        await #expect(throws: ComponentAdapterError.denied) { try await invoke("save",input,device:owner.id) }
        let stale = CJ.object(["revision":.int(0),"id":.id(id),"version":.int(1)])
        await #expect(throws: ComponentAdapterError.conflict) { try await invoke("remove",stale,device:owner.id) }

        let removal = CJ.object(["revision":.int(1),"id":.id(id),"version":.int(1)])
        let removed = try await invoke("remove",removal,device:owner.id)
        #expect(removed["data"]?["revision"] == .int(2))
        let afterRemoval = try await invoke("saved",empty,device:remote.id)
        #expect(afterRemoval["data"]?["total"] == .int(0))
        _ = try await invoke(detail,empty,device:owner.id)
        fields["version"] = nil
        _ = try await invoke("save",save(fields,2),device:owner.id)
        _ = try await invoke(detail,empty,device:owner.id)
        try await service.store.update { state in
            var settings = try #require(state.components.settings[binding.id]?.objectValue)
            settings["dataPurposes"] = .array([.string("display")])
            state.components.settings[binding.id] = .object(settings)
            state.revise()
        }
        let revoked = await service.store.snapshot()
        #expect(revoked.components.datasets[dataset]?.records.isEmpty == true)
        #expect(revoked.context.knowledgeFavorites.isEmpty)
        let hidden = try await invoke("saved",empty,device:remote.id)
        #expect(hidden["data"]?["total"] == .int(0))
        _ = try await invoke(detail,empty,device:owner.id)
        #expect(await service.store.snapshot().context.knowledgeFavorites.isEmpty)
        await #expect(throws: ComponentAdapterError.denied) { try await invoke("save",input,device:owner.id) }
        try await service.store.update { state in
            var settings = try #require(state.components.settings[binding.id]?.objectValue)
            settings["dataPurposes"] = .array([.string("display"),.string("storage")])
            state.components.settings[binding.id] = .object(settings)
            state.revise()
        }
        let resumed = try await invoke("saved",empty,device:remote.id)
        #expect(resumed["data"]?["total"] == .int(0))
        await #expect(throws: ComponentAdapterError.denied) { try await invoke("save",input,device:owner.id) }
    }
}
#endif
