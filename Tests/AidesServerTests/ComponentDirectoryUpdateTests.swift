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
}
#endif
