import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct AreaCollectionProjectionTests {
    @Test func areaCatalogReportsOnlyOrdinaryCountsWithoutExposingRecordsOrBindings() throws {
        var state = ServerState()
        let area = Area(name: "Work", icon: .book, sortOrder: 0)
        let project = Project(name: "Project", areaID: area.id)
        state.app.areas = [area]
        state.app.projects = [project]
        let definition = CJ.object(["id": .string("events")])
        func fixture(_ name: String, areaID: UUID) -> ComponentDataset {
            var set = ComponentDataset(area: areaID, name: name, definition: definition)
            set.records = ["first": [.string("row-content")], "second": [.string("test"), .string("sample")]]
            return set
        }
        let ordinary = fixture("Ordinary", areaID: area.id)
        let empty = ComponentDataset(area: area.id, name: "Empty", definition: definition)
        let docs = ComponentDataset(area: area.id, name: "Documents", definition: ComponentDataset.documents)
        let other = fixture("Other", areaID: UUID())
        var source = fixture("Linked", areaID: area.id)
        let binding = UUID()
        source.favoriteBinding = binding
        var paused = fixture("Paused", areaID: area.id)
        paused.copiesVerified = false
        var restricted = fixture("Private", areaID: area.id)
        restricted.privateLocal = true
        for set in [ordinary, empty, docs, other, source, paused, restricted] {
            state.components.datasets[set.id] = set
        }

        let catalog = try state.componentCatalog(.object(["area": .id(area.id)]))
        let rows = try #require(catalog["datasets"]?.arrayValue)
        #expect(rows.count == 6)
        let indexed = Dictionary(grouping: rows) { $0["id"]?.uuid }
        #expect(indexed[other.id] == nil)
        #expect(indexed[ordinary.id]?.first?["recordCount"] == .int(3))
        #expect(indexed[empty.id]?.first?["recordCount"] == .int(0))
        #expect(indexed[source.id]?.first?["sourceBound"] == .bool(true))
        #expect(indexed[ordinary.id]?.first?["sourceBound"] == .bool(false))
        for set in [docs, source, paused, restricted] {
            #expect(indexed[set.id]?.first?["recordCount"] == nil)
        }
        let data = String(decoding: try JSONEncoder().encode(rows), as: UTF8.self)
        #expect(!data.contains(binding.uuidString) && !data.contains("row-content"))
        let nested = try state.componentCatalog(.object(["area": .id(area.id), "project": .id(project.id)]))
        #expect(nested["datasets"] == .array([]))
        #expect(try state.componentCatalog(.object([:]))["datasets"] == .array([]))
    }
}
