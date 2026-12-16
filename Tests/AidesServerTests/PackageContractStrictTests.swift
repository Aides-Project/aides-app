import Foundation
import AidesCore
import Testing
@testable import AidesServer

struct PackageContractStrictTests {
    private func check(connector: String = "{}", page: String = #"{"title":"Demo","layout":[{"type":"text","text":"hello"}]}"#,
                       extra: String = "") throws {
        let manifest = #"""
        {"schemaVersion":1,"minAidesVersion":"0.5.0","id":"sample","name":"Sample","version":"1.0.0",
         "connectors":[{"id":"source","name":"Source","entry":"connector/source.json"}],
         "views":[{"id":"page","name":"Display","entry":"views/page.json","requires":["connector:source"]}]\#(extra)}
        """#
        _ = try PackageContract(files:["component.json":Data(manifest.utf8),"connector/source.json":Data(connector.utf8),
                                       "views/page.json":Data(page.utf8)]).validate()
    }

    private func rejected(_ message:String, _ block:() throws -> Void) {
        do { try block(); Issue.record("Unexpected package acceptance") }
        catch { #expect(error.localizedDescription == message) }
    }

    @Test func decodingCannotCollapseAuthorityFields() throws {
        try check(connector: #"{"resources":[{"id":"a"},{"id":"b"}]}"#)
        rejected("duplicate: component.json") { try check(extra: #","i\u0064":"other""#) }
        rejected("duplicate: connector/source.json") {
            try check(connector: #"{"operations":[{"effects":["read"],"eff\u0065cts":["execute"]}]}"#)
        }
        rejected("duplicate: views/page.json") { try check(page:#"{"state":{"\u00e9":1,"e\u0301":2}}"#) }
        rejected("json: views/page.json") { try check(page:#"{"title":"Sample",}"#) }
        try check(page:#"{"title":"a \"quoted\" name","layout":[{"type":"text","text":"{\"id\":\"id\"}"}]}"#)
    }

    @Test func validatedDefaultsReachAllSchemaSites() throws {
        let valid = #"{"type":"object","properties":{"days":{"type":"array","items":{"type":"integer","minimum":1},"minItems":1,"default":[1]}}}"#
        try check(connector:#"{"configuration":\#(valid)}"#,extra:#","configuration":\#(valid)"#)
        let invalid = valid.replacingOccurrences(of:"[1]",with:"[]")
        rejected("schema: component.json#/configuration/properties/days/default") { try check(extra:#","configuration":\#(invalid)"#) }
        rejected("schema: connector/source.json#/configuration/properties/days/default") {
            try check(connector:#"{"configuration":\#(invalid)}"#)
        }
        rejected("schema: views/page.json#/configuration/properties/days/default") {
            try check(page:#"{"configuration":\#(invalid),"title":"View","layout":[{"type":"text"}]}"#)
        }
        rejected("unknownField: connector/source.json#/configuration/$ref") {
            try check(connector:#"{"configuration":{"type":"object","$ref":"https://example.org/schema"}}"#)
        }
        rejected("schema: connector/source.json#/datasets/0/collections/0/schema/properties/total/default") {
            try check(connector:#"""
                {"datasets":[{"id":"sample","version":1,"collections":[{"id":"rows","schema":{"type":"object","properties":{
                 "total":{"type":"string","format":"decimal","scale":2,"default":"0.123"}}}}]}]}
                """#)
        }
        rejected("schema: connector/source.json#/operations/0/input/properties/days/default") {
            try check(connector:#"""
                {"operations":[{"id":"list","name":"Read","input":\#(invalid),"output":{"type":"object"},
                "effects":["read"],"availability":["view"],"execution":{"adapter":"storage","action":"documents"}}]}
                """#)
        }
    }

    @Test func nativeUIAndMetadataAreCheckedBeforeProjection() throws {
        rejected("dependency: layout/source") { try check(page:#"{"title":"View","layout":[{"type":"table","source":"other"}]}"#) }
        rejected("missing: layout/asset") { try check(page:#"{"title":"View","layout":[{"type":"image","asset":"assets/icon.png"}]}"#) }
        rejected("unknownField: views/page.json#/load/script") {
            try check(page:#"{"title":"View","dataSources":[{"id":"load","operation":"list","script":true}],"layout":[{"type":"text"}]}"#)
        }
        rejected("array: component.json#/keywords") { try check(extra:#","keywords":["valid",1]"#) }
        rejected("dataset: connector/source.json#/datasets/0") {
            try check(connector:#"{"datasets":[{"id":"x","version":0,"collections":[]}]}"#)
        }
        #expect(throws: StorageError.self) { try PackageContract.version("1.2.3-01") }
        #expect(try PackageContract.version("1.2.3-beta.1+4") == [1,2,3])
    }

    @Test func semanticVersionOrderIncludesPrereleaseButIgnoresBuildTags() throws {
        let ascending = [
            "0.9.9", "1.0.0-alpha", "1.0.0-alpha.1", "1.0.0-alpha.beta",
            "1.0.0-beta", "1.0.0-beta.2", "1.0.0-beta.11",
            "1.0.0-beta.123456789012345678901234567890",
            "1.0.0-beta.a", "1.0.0-rc.1+ci", "1.0.0", "1.0.1-pre"
        ]
        for (i,lhs) in ascending.enumerated() {
            for (j,rhs) in ascending.enumerated() {
                #expect(try PackageContract.precedes(lhs,rhs) == (i < j))
            }
        }
        #expect(try !PackageContract.precedes("1.0.0+a","1.0.0+b"))
        #expect(try !PackageContract.precedes("1.0.0-beta+1","1.0.0-beta+2"))
        #expect(throws:StorageError.self) { try PackageContract.precedes("1.0.0","1.0.1-beta.01") }
    }
}
