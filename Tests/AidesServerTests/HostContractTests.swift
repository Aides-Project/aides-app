import Foundation
import AidesCore
import Testing
@testable import AidesServer

struct HostContractTests {
    @Test func hostConformance() throws {
        let path = URL(fileURLWithPath:#filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appending(path:"Fixtures/ComponentContract/host.json")
        let cases = try JSONDecoder().decode(CJ.self,from:Data(contentsOf:path)).list
        #expect(cases.count >= 58)
        for row in cases {
            let minimum = try row.field("minimum")
            let connector = try #require(row["connector"])
            let op = try #require(connector["operations"]?.list.first)
            let valid = row["valid"] == .bool(true)
            let name = try row.field("name")
            let ok = (try? ComponentExecutionContract.validate(op,in:connector,path:name,minimum:minimum)) != nil
            #expect(ok == valid, "\(name)")
            let manifest = #"""
            {"schemaVersion":1,"minAidesVersion":"\#(minimum)","id":"demo","name":"Demo","version":"1.0.0",
             "connectors":[{"id":"source","name":"Source","entry":"connector/source.json"}]}
            """#
            let contract = PackageContract(files:["component.json":Data(manifest.utf8),
                                                   "connector/source.json":try JSONEncoder().encode(connector)])
            let accepted = (try? contract.validate()) != nil
            let supported = try PackageContract.supports(minimum)
            #expect(accepted == (valid && supported), "\(name)")
        }
    }
}
