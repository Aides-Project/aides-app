import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct ComponentDetailCatalogTests {
    @Test func configurationIsScopedByKindEvenWhenOnlyOneSiblingHasAForm() throws {
        let bytes = Data("""
        {"schemaVersion":1,"id":"sample","name":"Sample","version":"1.0.0",
         "skills":[{"id":"agenda","entry":"a","name":"Agenda"}],
         "widgets":[{"id":"agenda","entry":"b","name":"Agenda"}],
         "views":[{"id":"today","entry":"c","name":"Agenda"}]}
        """.utf8)
        let manifest = try JSONDecoder().decode(ComponentManifest.self, from: bytes)
        let a = CJ.object(["type":.string("object"), "title":.string("Skill")])
        let b = CJ.object(["type":.string("object"), "title":.string("Widget")])
        for widget in [b, nil] {
            let package = InstalledComponent(manifest: manifest, source: "local", hashes: [:], installation: UUID(),
                definitions: ["a":.object(["configuration":a]), "b":.object(widget.map { ["configuration":$0] } ?? [:]),
                              "c":.object(["configuration":b])])
            var state = ServerState()
            state.installed = [package.storageKey:package]
            let catalog = try state.componentCatalog(.object([:]))
            let row = try #require(catalog["installations"]?.list.first)
            #expect(row["pages"]?["agenda"] == nil)
            #expect(row["pages"]?["today"]?["configuration"] == b)
            #expect(row["entryConfigurations"]?["skill.agenda"] == a)
            #expect(row["entryConfigurations"]?["widget.agenda"] == widget)
        }
    }
}
