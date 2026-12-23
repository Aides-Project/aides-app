import Foundation
import AidesCore
import Testing
@testable import AidesServer

struct PageContractTests {
    private func fixture(_ name: String) throws -> CJ {
        let file = URL(fileURLWithPath:#filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appending(path:"Fixtures/ComponentContract/" + name)
        return try JSONDecoder().decode(CJ.self,from:Data(contentsOf:file))
    }

    @Test func portablePageContracts() throws {
        let cases = try fixture("page-contract.json").list
        #expect(cases.count >= 12)
        check(cases)
    }

    @Test func scalarHeadersAndRowScope() throws {
        let mixed = try fixture("page-fields.json")
        let cases = try #require(mixed["cases"]?.arrayValue)
        let output = try #require(mixed["output"])
        #expect(cases.count >= 16)
        check(cases,output:output)
    }

    private func check(_ cases:[CJ], output:CJ? = nil) {
        let contract = PackageContract(files:[:])
        let shape = CJ.object(["type":.string("object"),"properties":.object(["value":.object(["type":.string("string")])]),
                               "required":.array([.string("value")])])
        let operations = ["read","save","internal"].map { key in
            CJ.object(["id":.string(key),"availability":.array([.string(key == "internal" ? "script":"view")]),
                "input":shape,"output":output ?? shape,"effects":.array([.string(key == "save" ? "create":"read")]),
                "execution":.object(["adapter":.string(key == "save" ? "storage":"files")])])
        }
        let manifest = CJ.object(["connectors":.array([.object(["id":.string("source"),"entry":.string("connector/source.json")])])])
        for item in cases {
            let entry = CJ.object(["requires":.array(item["unbound"] == .bool(true) ? [] : [.string("connector:source")])])
            let ref = CJ.object(["id":.string("rows"),"operation":item["operation"] ?? .string("read"),
                "input":item["input"] ?? .object(["value":.string("$state.v")])])
            let node = CJ.object(["type":.string("text"),"source":.string("rows"),"fields":.array([item["field"] ?? .string("value")])])
            let page = CJ.object(["title":.string("Page"),"presentationVersion":item["version"] ?? .int(4),
                "layout":item["layout"] ?? .array([node]),"actions":item["actions"] ?? .array([]),
                "dataSources":.array([ref]),"state":.object(["v":.string("text")])])
            let name = item["name"]?.text ?? "unnamed"
            do {
                try contract.validatePage(page,path:"page",entry:entry,caller:"view",
                    definitions:["connector/source.json":.object(["operations":.array(operations)])],manifest:manifest)
                #expect(item["ok"] == .bool(true), "Unexpectedly accepted \(name)")
            } catch {
                #expect(item["ok"] == .bool(false), "Rejected \(name) with \(error)")
                #expect(error.localizedDescription.hasPrefix("dependency: page/"), "Unexpected diagnostic for \(name)")
            }
        }
    }
}
