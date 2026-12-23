import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

@MainActor
struct DictionaryHistoryGrantTests {
    @Test func lookupSurvivesRefreshWithoutAnOptionalHistoryGrant() async throws {
        typealias J = ComponentJSON
        let area = UUID(), dataset = UUID()
        let page = try ComponentPage(.object([
            "title":.string("Words"),"layout":.array([.object(["type":.string("text")])]),
            "actions":.array([.object(["id":.string("lookup"),"operation":.string("lookup")])]),
            "dataSources":.array([.object(["id":.string("recent"),"operation":.string("history")])])
        ]))
        let row = J.object(["area":.string(area.uuidString),"installation":.string("package"),
                            "enabled":.bool(true),"version":.number(1)])
        let view = row.updating("id",.string("panel")).updating("kind",.string("view"))
            .updating("connector",.string("words")).updating("connectorVersion",.number(1))
        let definition = J.object(["operations":.array([
            .object(["id":.string("lookup"),"execution":.object(["adapter":.string("host"),"version":.number(1),
                "capability":.string("apple"),"profile":.object(["id":.string("apple.dictionary")])])]),
            .object(["id":.string("history"),"execution":.object(["adapter":.string("storage"),
                "slot":.string("vocabulary"),"collection":.string("history"),"action":.string("list")])])
        ])])
        let package = J.object(["id":.string("package"),"connectors":.object(["words":definition])])
        for mode in ["lookupOnly","noDataset","legacy","slot","restricted"] {
            var connector = row.updating("id",.string("words")).updating("kind",.string("connector"))
                .updating("entry",.string("words"))
                .updating("apple",.object(["profile":.string("apple.dictionary")]))
                .updating("operations",.array((mode == "lookupOnly" ? ["lookup"] : ["lookup","history"]).map(J.string)))
            if mode != "noDataset" { connector = connector.updating("dataset",.string(dataset.uuidString)) }
            if mode == "slot" || mode == "restricted" {
                var grant = J.object(["dataset":.string(dataset.uuidString),"permissions":.array([.string("read")])])
                if mode == "restricted" { grant = grant.updating("fields",.object(["entries":.array([.string("term")])])) }
                connector = connector.updating("slots",.object(["vocabulary":grant]))
            }
            let catalog = J.object(["revision":.number(1),"installations":.array([package]),
                "bindings":.array([view,connector])])
            let client = ComponentClient(area:area) { _ in catalog }
            await client.refresh()
            let allowed = mode == "legacy" || mode == "slot"
            let result = J.object(["term":.string("apple"),"source":.string("system")])
            var form = ComponentActionForm()
            form.result = result
            let batch = try await PageReadBatch.load(page,fields:form.fields,
                only:client.storageSources(page,binding:view),invoke:{ _ in
                    guard allowed else { throw ServerError.response(status:403,message:"Denied") }
                    return .object(["status":.string("ok"),"data":.object(["items":.array([])])])
                },accept:{ _ in true },purge:{ form.purge($0,on:page,inbox:false) })
            #expect(batch.failures.isEmpty && form.result == result, "Unexpected history read for \(mode)")
            #expect((batch.data["recent"] != nil) == allowed)
        }
    }
}
