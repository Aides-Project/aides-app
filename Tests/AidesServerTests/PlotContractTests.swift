import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct PlotContractTests {
    private func json(_ text: String) throws -> CJ {
        try JSONDecoder().decode(CJ.self, from:Data(text.utf8))
    }
    private let manifest = #"""
    {"schemaVersion":1,"minAidesVersion":"0.8.1","id":"demo","name":"Demo","version":"1.0.0",
     "connectors":[{"id":"data","name":"Data","entry":"connector/data.json"}],
     "views":[{"id":"chart","name":"Chart","entry":"views/chart.json","requires":["connector:data"]}]}
    """#
    private let page = #"""
    {"title":"Dashboard","presentationVersion":4,"state":{"a":1},"layout":[
       {"type":"slider","title":"Value","id":"a","range":[-5,5,0.5]},
       {"type":"group","children":[{"type":"plot","title":"Balance","source":"read","fields":["graph"]}]},
       {"type":"formula","title":"Result","action":"go","fields":["latex"]}],
     "dataSources":[{"id":"read","operation":"sample"}],
     "actions":[{"id":"go","operation":"sample","input":{"parameter":"$state.a"}}]}
    """#

    @Test func outputShapeVersionAndStateTypesCheckedBeforeInstall() throws {
        let connector = #"""
        {"operations":[{"id":"sample","availability":["view"],"effects":["read"],
        "input":{"type":"object","properties":{"parameter":{"type":"number"}}},
        "output":{"type":"object","properties":{"graph":{"type":"object"},"latex":{"type":"string"},
        "items":{"type":"array","items":{"type":"object"}}}}}]}
        """#
        func validate(_ raw: String, minimum: String = "0.8.1") throws {
            let body = try json(manifest.replacingOccurrences(of:"0.8.1",with:minimum))
            let entry = try #require(body["views"]?.list.first)
            try PackageContract(files:[:]).validatePage(json(page), path:"view",entry:entry,caller:"view",
                definitions:["connector/data.json":json(raw)],manifest:body)
        }
        try validate(connector)
        for old in ["0.8.0","0.8.1-beta.1"] {
            #expect(throws:StorageError.self) { try validate(connector, minimum:old) }
        }
        for (a,b) in [("latex","code"),("string","number"),("number","integer"),("graph","missing")] {
            #expect(throws:StorageError.self) { try validate(connector.replacingOccurrences(of:a,with:b)) }
        }
    }

    @Test func peerSupportCheckedForNestedPagesAndWidgets() throws {
        for kind in ["views","widgets"] {
            let model = try JSONDecoder().decode(ComponentManifest.self, from:
                Data(manifest.replacingOccurrences(of:"views",with:kind).utf8))
            let item = InstalledComponent(manifest:model,source:"test",hashes:[:],
                definitions:[kind+"/chart.json":try json(page)])
            #expect(item.hostRequirements == .object(["plotView":.int(1)]))
            for caps in [CJ.null, HostCapability.capabilities(for:"0.8.0"), .object(["plotView":.int(2)])] {
                #expect(throws:StorageError.self) { try item.requireClient(.object(["hostCapabilities":caps])) }
            }
            try item.requireClient(.object(["hostCapabilities":HostCapability.advertisement]))
        }
    }
}
