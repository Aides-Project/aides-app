import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct OptionalMigrationTests {
    private let manifest = #"{"schemaVersion":1,"minAidesVersion":"0.8.1","name":"Study","version":"1.1.0","id":"study","connectors":[{"id":"study","name":"Study","entry":"connector/study.json"}]}"#
    private let schema = #"""
    {"id":"study","version":2,"name":"Study","collections":[
        {"id":"cards","unique":["id","title"],"references":{"deck":"decks"},
         "schema":{"type":"object","properties":{
             "id":{"type":"string"},"title":{"type":"string"},"deck":{"type":"string"},
             "document":{"type":"string","format":"uuid"},"source":{"type":"string","maxLength":80},
             "date":{"type":"string","format":"date"},"time":{"type":"string"},"zone":{"type":"string"}},
           "required":["id","title","deck"]}},
        {"id":"decks","schema":{"type":"object","properties":{"id":{"type":"string"}}}}
    ],"migration":{"from":1,"changes":[{"collection":"cards","optional":["document","source"]}]}}
    """#

    private func validate(_ target:String, minimum:String = "0.8.1") throws -> InstalledComponent {
        let files = ["component.json":Data(manifest.replacingOccurrences(of:"0.8.1",with:minimum).utf8),
                     "connector/study.json":Data("{\"datasets\":[\(target)]}".utf8)]
        let (manifest,definitions) = try PackageContract(files:files).validate()
        return InstalledComponent(manifest:manifest, source:"test", hashes:[:], installation:UUID(), definitions:definitions)
    }

    @Test func installationRequiresSafeAdjacentVersion() throws {
        _ = try validate(schema)
        for minimum in ["0.8.0","0.8.1-rc.1"] {
            #expect(throws:(any Error).self) { try validate(schema, minimum:minimum) }
        }
        for invalid in [
            #"[]"#, #"[""]"#, #"[" "]"#, #"["document","document"]"#, #"["missing"]"#, #"["id"]"#,
            #"["version"]"#, #"["title"]"#, #"["deck"]"#, #"["document",1]"#, "null", "true", #""document""#
        ] {
            let target = schema.replacingOccurrences(of:#"["document","source"]"#,with:invalid)
            #expect(throws:(any Error).self) { try validate(target) }
        }
        for (old,new) in [
            (#""from":1"#,#""from":0"#), (#""from":1"#,#""from":2"#), (#""version":2"#,#""version":3"#),
            (#""required":["id""#,#""required":["source","id""#),
            (#""unique":["id""#,#""unique":["source","id""#),
            (#""references":{"deck""#,#""references":{"source":"decks","deck""#),
            (#""optional":"#,#""add":["source"],"optional":"#),
            (#""optional":"#,#""rename":{"old":"document"},"optional":"#),
            (#""optional":"#,#""erase":true,"optional":"#),
            (#""changes":["#,#""changes":[{"collection":"cards","optional":["date"]},"#),
            (#""migration":"#,#""civilTimes":[{"collection":"cards","date":"date","time":"time","timeZone":"source"}],"migration":"#),
            (#""format":"uuid""#,#""format":"credential""#),
            (#""format":"uuid""#,#""format":"reference""#)
        ] {
            let target = schema.replacingOccurrences(of:old,with:new)
            #expect(target != schema)
            #expect(throws:(any Error).self) { try validate(target) }
        }
    }

    private func sourceSchema() throws -> CJ {
        let prior = schema.components(separatedBy:#"],"migration":"#)[0] + "]}"
        let original = prior.replacingOccurrences(of:#""version":2"#,with:#""version":1"#)
            .replacingOccurrences(of:#""required":["id""#,with:#""required":["document","source","id""#)
        return try JSONDecoder().decode(CJ.self, from:Data(original.utf8))
    }

    @Test func replacementWithoutVersionChangeCannotBypassRequiredFields() throws {
        let previous = try sourceSchema()
        let prior = CJ.object(["datasets":.array([previous])])
        try PackageSchema.checkReplacement(from:prior,to:prior)
        let raw = String(decoding:try JSONEncoder().encode(prior),as:UTF8.self)
        let changed = raw.replacingOccurrences(of:#"["document","source","id""#,with:#"["id""#)
        let replacement = try JSONDecoder().decode(CJ.self, from:Data(changed.utf8))
        #expect(throws:StorageError.self) { try PackageSchema.checkReplacement(from:prior,to:replacement) }
    }

    @Test func onlyReviewedRequiredFieldsMayChange() throws {
        let package = try validate(schema)
        let original = try sourceSchema()
        let row = CJ.object(["id":.string("old"),"title":.string("Study"),"deck":.string("a"),"document":.id(UUID()),
                             "source":.string("Quotation"),"version":.int(5)])
        var dataset = ComponentDataset(area:UUID(),name:"Example",definition:original,manager:UUID())
        dataset.records = ["cards":[row],"decks":[.object(["id":.string("a")])]]
        func preview(_ raw:String, source:ComponentDataset) throws -> DatasetMigration {
            let target = try JSONDecoder().decode(CJ.self, from:Data(raw.utf8))
            return try DatasetMigration(source:source,target:target,package:package)
        }

        let upgrade = try preview(schema,source:dataset)
        #expect(upgrade.candidate.records == dataset.records)
        #expect(upgrade.candidate.revision == dataset.revision+1)
        #expect(upgrade.ticket["changes"]?.strings == ["cards.document: required → optional","cards.source: required → optional"])
        for (old,new) in [
            (#"["document","source"]"#,#"["document"]"#),
            (#"["document","source"]"#,#"["document","source","date"]"#),
            (#""maxLength":80"#,#""maxLength":81"#),
            (#""unique":["id","title"]"#,#""unique":["id"]"#),
            (#""references":{"deck":"decks"}"#,#""references":{}"#),
            (#""version":2"#,#""version":1"#)
        ] {
            let target = schema.replacingOccurrences(of:old,with:new)
            #expect(target != schema)
            #expect(throws:(any Error).self) { try preview(target,source:dataset) }
        }
        var corrupt = dataset
        corrupt.records["decks"] = []
        #expect(throws:(any Error).self) { try preview(schema,source:corrupt) }
        corrupt = dataset
        var duplicate = try #require(row.objectValue)
        duplicate["id"] = .string("another")
        corrupt.records["cards"]?.append(.object(duplicate))
        #expect(throws:(any Error).self) { try preview(schema,source:corrupt) }
        corrupt = dataset
        var partial = try #require(row.objectValue)
        partial["source"] = nil
        corrupt.records["cards"] = [.object(partial)]
        #expect(throws:(any Error).self) { try preview(schema,source:corrupt) }
        #expect(dataset.definition == original && dataset.records["cards"] == [row])
    }
}
