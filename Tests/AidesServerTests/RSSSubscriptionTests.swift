import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct RSSSubscriptionTests {
    private struct Fixture {
        let source = "https://first.test/news"
        let other = "https://second.test/news"
        let dataset = UUID(), token = UUID(), rule = UUID(), review = UUID()
        var state = ServerState()
        var fields: [String:CJ] = [:]
        let connector: ComponentBinding

        init() throws {
            let area = Area(name:"Sample",icon:.book,sortOrder:0)
            let workspace = UUID(), key = UUID(), generation = UUID()
            state.workspaceID = workspace
            state.app.areas = [area]
            let manifest = try JSONDecoder().decode(ComponentManifest.self, from: Data(#"""
            {"id":"sample","schemaVersion":1,"name":"Sample","version":"1.0.0",
             "connectors":[{"id":"main","name":"Sample","entry":"connector/feed.json"}]}
            """#.utf8))
            let definition = try JSONDecoder().decode(CJ.self, from: Data(#"""
            {"datasets":[{"id":"reading","version":1,"collections":[
              {"id":"marks","schema":{"type":"object","additionalProperties":true}},
              {"id":"feeds","schema":{"type":"object","additionalProperties":true}}]}],
             "operations":[
              {"id":"cached","execution":{"adapter":"host","capability":"service","profile":{"id":"rss"}}},
              {"id":"delete-mark","effects":["delete"],"availability":["view"],
               "execution":{"adapter":"storage","slot":"reading","action":"delete","collection":"marks"}},
              {"id":"delete-feed","effects":["delete"],"availability":["view"],
               "execution":{"adapter":"storage","slot":"reading","action":"delete","collection":"feeds"}}]}
            """#.utf8))
            state.installed = [key.uuidString:InstalledComponent(manifest:manifest,source:"sample",hashes:[:],
                generation:generation,installation:key,definitions:["connector/feed.json":definition])]
            var b = ComponentBinding(area:area.id, component:key.uuidString, kind:.connector, entry:"main")
            b.generation = token
            b.version = 3
            connector = b
            let second = ComponentBinding(area:area.id,component:key.uuidString,kind:.connector,entry:"main")
            state.bindings = [b,second]
            let spec = try #require(definition["datasets"]?.list.first)
            var data = ComponentDataset(id:dataset, area:area.id,name:"History",definition:spec,manager:key)
            for collection in ["feeds","marks"] {
                data.records[collection] = [source,other].map { .object(["id":.string($0),"source":.string($0),"version":.int(1)]) }
            }
            state.components.datasets[dataset] = data
            let slot = CJ.object(["dataset":.id(dataset),"permissions":.array([.string("read"),.string("manage")])])
            for (id,url) in [(b.id,source),(second.id,other)] {
                state.components.settings[id] = .object(["resources":.array([.string(url)]),"slots":.object(["reading":slot]),
                    "operations":.array([.string("delete-mark"),.string("delete-feed")])])
            }
            state.components.rules[rule] = .object(["binding":.id(b.id)])
            state.components.sync = [rule:Data()]
            state.components.receipts[review] = .object(["binding":.id(b.id),"status":.string("waiting")])
            fields = ["action":.string("removeRSS"),"workspaceID":.id(workspace),"area":.id(area.id),"installation":.id(key),
                "generation":.id(generation),"binding":.id(b.id),"version":.int(3),"source":.string(source)]
        }

        mutating func remove(_ extra:[String:CJ] = [:]) throws {
            try state.removeRSS(.object(fields.merging(extra){ _, value in value }),originalGeneration:token)
        }

        var erase: CJ { .object(["confirmed":.bool(true),"dataset":.id(dataset),"revision":.int(0)]) }
    }

    @Test func revokeAndRetainByDefaultOrClearOnlyConfirmedSource() throws {
        for clear in [false,true] {
            var f = try Fixture()
            try f.remove(clear ? ["erase":f.erase] : [:])
            #expect(f.state.bindings?.count == 1)
            #expect(f.state.components.settings[f.connector.id] == nil)
            #expect(f.state.components.rules[f.rule] == nil)
            #expect(f.state.components.sync?[f.rule] == nil)
            #expect(f.state.components.receipts[f.review]?["status"] == .string("denied"))
            let data = try #require(f.state.components.datasets[f.dataset])
            #expect(data.revision == (clear ? 1 : 0))
            for collection in ["feeds","marks"] {
                #expect(data.records[collection]?.map { $0["source"]?.text } == (clear ? [f.other] : [f.source,f.other]))
            }
        }
    }

    @Test func rejectStaleOrAmbiguousErasureWithoutChangingBindingOrRows() throws {
        var f = try Fixture()
        let stale = CJ.object(["confirmed":.bool(true),"dataset":.id(f.dataset),"revision":.int(1)])
        for changes: [String:CJ] in [["installation":.id(UUID())],["binding":.id(UUID())],["generation":.id(UUID())],
            ["workspaceID":.id(UUID())],["area":.id(UUID())],["source":.string(f.other)],["version":.int(4)],
            ["erase":stale],["erase":.object(["dataset":.id(f.dataset),"revision":.int(0)])]] {
            #expect(throws:(any Error).self) { try f.remove(changes) }
        }
        #expect(throws:(any Error).self) { try f.state.removeRSS(.object(f.fields),originalGeneration:UUID()) }
        let second = try #require(f.state.bindings?.last?.id)
        f.state.components.settings[second] = f.state.components.settings[f.connector.id]
        #expect(throws:(any Error).self) { try f.remove(["erase":f.erase]) }
        f.state.components.settings[second] = nil
        var settings = try #require(f.state.components.settings[f.connector.id]?.objectValue)
        settings["operations"] = .array([.string("delete-mark")])
        f.state.components.settings[f.connector.id] = .object(settings)
        #expect(throws:(any Error).self) { try f.remove(["erase":f.erase]) }
        #expect(f.state.bindings?.count == 2)
        #expect(f.state.components.rules[f.rule] != nil)
        #expect(f.state.components.datasets[f.dataset]?.records["marks"]?.count == 2)
        #expect(f.state.components.datasets[f.dataset]?.revision == 0)
    }
}
