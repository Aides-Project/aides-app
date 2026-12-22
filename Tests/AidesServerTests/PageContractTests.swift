import Foundation
import AidesCore
import Testing
@testable import AidesServer

struct PageContractTests {
    @Test func portablePageContracts() throws {
        let file = URL(fileURLWithPath:#filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appending(path:"Fixtures/ComponentContract/page-contract.json")
        let cases = try JSONDecoder().decode([CJ].self,from:Data(contentsOf:file))
        #expect(cases.count >= 12)
        let contract = PackageContract(files:[:])
        let shape = CJ.object(["type":.string("object"),"properties":.object(["value":.object(["type":.string("string")])]),
                               "required":.array([.string("value")])])
        let operations = ["read","save","internal"].map { key in
            CJ.object(["id":.string(key),"availability":.array([.string(key == "internal" ? "script":"view")]),
                "input":shape,"output":shape,"effects":.array([.string(key == "save" ? "create":"read")]),
                "execution":.object(["adapter":.string(key == "save" ? "storage":"files")])])
        }
        let manifest = CJ.object(["connectors":.array([.object(["id":.string("source"),"entry":.string("connector/source.json")])])])
        for item in cases {
            let entry = CJ.object(["requires":.array(item["unbound"] == .bool(true) ? [] : [.string("connector:source")])])
            let ref = CJ.object(["id":.string("rows"),"operation":item["operation"] ?? .string("read"),
                "input":item["input"] ?? .object(["value":.string("$state.v")])])
            let node = CJ.object(["type":.string("text"),"source":.string("rows"),"fields":.array([item["field"] ?? .string("value")])])
            let page = CJ.object(["title":.string("Page"),"presentationVersion":.int(4),"layout":.array([node]),
                "dataSources":.array([ref]),"state":.object(["v":.string("text")])])
            let accepted = (try? contract.validatePage(page,path:"page",entry:entry,caller:"view",
                definitions:["connector/source.json":.object(["operations":.array(operations)])],manifest:manifest)) != nil
            #expect(accepted == item["ok"]?.boolValue)
        }
    }
}
