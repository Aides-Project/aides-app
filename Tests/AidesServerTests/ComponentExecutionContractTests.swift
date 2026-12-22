import Foundation
import AidesCore
import Testing
@testable import AidesServer

struct ComponentExecutionContractTests {
    private let location = "connector/example.json#/operations/0"

    private func check(_ execution: String, _ effects: [String]) throws {
        let op: CJ = .object([
            "execution":try JSONDecoder().decode(CJ.self,from:Data(execution.utf8)),
            "effects":.array(effects.map(CJ.string)),
            "input":.object(["type":.string("object")]), "availability":.array([.string("view")])
        ])
        try ComponentExecutionContract.validate(op,in:.object([:]),path:location)
    }

    @Test func refusesMixedAdaptersUndeclaredEffectsAndMissingReferences() throws {
        try check(#"{"adapter":"storage","action":"summary","collection":"records","field":"amount"}"#,["read"])
        try check(#"{"adapter":"http","url":"https://api.example.org/items/{id}","method":"GET"}"#,["read","outbound"])
        try check(#"{"adapter":"cli","program":"/bin/ls","arguments":["-1"]}"#,["read","execute"])
        #expect(throws:StorageError.self) {
            try check(#"{"adapter":"cli","program":"/bin/ls","arguments":["-R"]}"#,["read","execute"])
        }
        let invalid: [(String,String)] = [
            (#"{"adapter":"http","method":"GET","url":"https://example.org/items"}"#, "operation: /execution/url"),
            (#"{"adapter":"http","method":"DELETE","url":"https://example.org/items"}"#, "operation: /effects"),
            (#"{"adapter":"files","action":"read","name":"data","program":"pwd"}"#, "unknownField: /execution/program"),
            (#"{"adapter":"javascript","reads":["missing"]}"#, "operation: /execution/reads"),
            (#"{"adapter":"storage","action":"summary","collection":"rows"}"#, "string: /execution/field"),
            (#"{"adapter":"storage","action":"commit","collection":"rows"}"#, "operation: /effects"),
            (#"{"adapter":"browser","action":"submit","url":"https://forms.example.org/submit"}"#,"operation: /effects")
        ]
        for (index,example) in invalid.enumerated() {
            let expected = example.1.replacingOccurrences(of:": ",with:": " + location)
            #expect(throws: (any Error).self) {
                do { try check(example.0,index == 0 ? ["read"] : ["read","outbound"]) }
                catch {
                    #expect(error.localizedDescription == expected)
                    throw error
                }
            }
        }
    }
}

extension ComponentExecutionContractTests {
    @Test
    func sdkAndHostCallerMatrix() throws {
        let path = URL(fileURLWithPath:#filePath).deletingLastPathComponent().deletingLastPathComponent().appending(path:"Fixtures/ComponentContract/eligibility.json").path
        let vectors = try JSONDecoder().decode([CJ].self,from:Data(contentsOf:URL(fileURLWithPath:path)))
        let base = try JSONDecoder().decode(CJ.self,from:Data(#"{"connections":[{"id":"account","origin":"https://example.org"}],"resources":[{"id":"station"}],"datasets":[{"id":"items","version":1,"collections":[{"id":"items","schema":{"type":"object"}}]}]}"#.utf8))
        for sample in vectors {
            let original = try #require(sample["operation"])
            for caller in try original.packageArray("availability","") {
                let expected = sample["allowed"]?.strings.contains(caller) == true
                var fields = try #require(original.objectValue)
                let refresh = original["execution"]?["refresh"] == .bool(true)
                fields["availability"] = .array((refresh && caller != "automation" ? [caller,"automation"] : [caller]).map(CJ.string))
                let operation = CJ.object(fields)
                #expect(OperationEligibility.permits(operation,caller) == expected)
                do {
                    try ComponentExecutionContract.validate(operation,in:base,path:"test")
                    try OperationEligibility.validate(operation,connector:base,modern:true,path:"test")
                    #expect(expected)
                } catch { #expect(!expected) }
            }
        }
    }
}
