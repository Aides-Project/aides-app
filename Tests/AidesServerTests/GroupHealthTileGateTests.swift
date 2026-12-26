import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct GroupHealthTileGateTests {
    @Test func onlyTheCurrentMeanLeavesTheHost() throws {
        let column = try JSONDecoder().decode(CJ.self, from: Data(#"""
        {"status":"ok","source":"Polar","fetched":100,"previous":{"mean":3},"delta":2,
         "current":{"mean":25200,"unit":"seconds","valid":5,"missing":2,"total":126000,
                    "days":[{"items":[{"id":"private"}]}]}}
        """#.utf8))
        #expect(try HealthTileGate.project(column) == .object([
            "status":.string("ok"), "source":.string("Polar"), "fetched":.int(100),
            "current":.object(["mean":.int(25200),"unit":.string("seconds"),"valid":.int(5),"missing":.int(2)])]))
        var bad = try #require(column.objectValue)
        var period = try #require(column["current"]?.objectValue)
        period["mean"] = .object(["leak":.string("private")])
        bad["current"] = .object(period)
        #expect(throws: ComponentAdapterError.denied) { try HealthTileGate.project(.object(bad)) }
        for status in ["empty","offline","rateLimited","unavailable"] {
            bad["status"] = .string(status)
            #expect(try HealthTileGate.project(.object(bad))["current"] == nil)
        }
    }

    @Test func linkedViewRequiresTheLiveVisibleCardAndItsOwnConnector() throws {
        let manifest = try JSONDecoder().decode(ComponentManifest.self, from: Data(#"""
        {"id":"health","name":"Health","schemaVersion":1,"minAidesVersion":"0.8.3","version":"1.0.0",
         "connectors":[{"id":"polar","name":"Polar","entry":"connector/polar.json"}],
         "views":[{"id":"polar","name":"Report","entry":"views/polar.json","requires":["connector:polar"]}],
         "widgets":[{"id":"polar","name":"Status","entry":"widgets/polar.json","requires":["connector:polar"]}]}
        """#.utf8))
        let package = InstalledComponent(manifest:manifest, source:"fixture", hashes:[:], installation:UUID(),
            definitions:["widgets/polar.json":.object(["target":.string("polar")])])
        let area = Area(name:"Personal",icon:.book,sortOrder:0)
        let source = ComponentBinding(area:area.id, component:package.storageKey, kind:.connector, entry:"polar")
        let page = ComponentBinding(area:area.id, component:package.storageKey, kind:.view, entry:"polar")
        let card = ComponentBinding(area:area.id, component:package.storageKey, kind:.widget, entry:"polar")
        var state = ServerState()
        state.app.areas = [area]
        state.installed = [package.storageKey: package]
        state.components.areaMembers = [area.id:[package.storageKey]]
        state.bindings = [source, page, card]
        let settings: CJ = .object(["connector":.id(source.id),"connectorVersion":.int(source.version)])
        state.components.settings[card.id] = settings
        state.components.settings[page.id] = settings
        let widget: CJ = .object(["binding":.id(card.id), "version":.int(card.version), "widgetRevision":.int(0)])
        let generation = try #require(package.generation)
        let query = try #require(HealthReviewQuery(.object([
            "action":.string("healthReview"), "workspaceID":.id(UUID()), "area":.id(area.id),
            "installation":.string(package.storageKey), "generation":.id(generation),
            "revision":.int(3), "presentationVersions":.array([.int(4)]), "metric":.string("sleep"),
            "days":.int(7), "through":.string("2026-03-10"), "compare":.bool(false), "widget":widget,
            "sources":.array([.object(["provider":.string("polar"),"binding":.id(page.id),"version":.int(page.version),
                "connector":.id(source.id),"connectorVersion":.int(source.version),"connection":.id(UUID())])])])))
        try HealthTileGate.validate(widget,query:query,in:state)
        func denied(_ edit: (inout ServerState) -> Void) {
            var changed = state
            edit(&changed)
            #expect(throws: (any Error).self) { try HealthTileGate.validate(widget,query:query,in:changed) }
        }
        denied { $0.components.widgetLayout = [card.id:.object(["hidden":.bool(true)])] }
        denied { $0.components.widgetRevision = 2 }
        denied {
            let duplicate = ComponentBinding(area:area.id, component:package.storageKey, kind:.view, entry:"polar")
            $0.bindings?.append(duplicate)
            $0.components.settings[duplicate.id] = settings
        }
        denied { $0.bindings?[2].version += 1 }
        denied { $0.bindings?[1].enabled = false }
        denied { $0.bindings?[0].version += 1 }
        denied { $0.components.settings[card.id] = .object(["connector":.id(UUID()), "connectorVersion":.int(0)]) }
        denied { $0.installed?[package.storageKey]?.definitions?["widgets/polar.json"] =
            .object(["target":.string("polar"),"refresh":.int(60)]) }
    }
}
