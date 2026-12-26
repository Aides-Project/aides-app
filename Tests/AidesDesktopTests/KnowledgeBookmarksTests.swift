import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

@MainActor
struct KnowledgeBookmarksTests {
    typealias J = ComponentJSON

    @Test(arguments: ["wikipedia", "wikidata", "met"])
    func refreshAndRevocation(_ entry: String) async throws {
        let detail = entry == "met" ? "object" : (entry == "wikipedia" ? "article" : "getentity")
        let search = entry == "wikidata" ? "searchentities" : "search"
        let area = UUID(), dataset = J.string(UUID().uuidString), installation = J.string(UUID().uuidString)
        let common = J.object(["area":.string(area.uuidString), "installation":installation, "entry":.string(entry),
                               "enabled":.bool(true), "version":.number(1)])
        let view = common.updating("id",.string("page")).updating("kind",.string("view"))
            .updating("connector",.string("source")).updating("connectorVersion",.number(1))
        let action = J.object(["id":.string("next"), "operation":.string(search)])
        let page = try ComponentPage(.object([
            "title":.string("Library"), "layout":.array([.object(["type":.string("text")])]),
            "actions":.array([action]),
            "dataSources":.array([.object(["id":.string("shelf"), "operation":.string("saved")])])
        ]))
        let spec = J.object(["id":.string(entry), "collections":.array([.object([
            "id":.string("bookmarks"), "schema":.object(["required":.array([.string("title"),.string("id")])])
        ])])])
        let set = common.updating("id",dataset).updating("definition",spec).updating("manager",installation)
        let saved = J.object(["id":.string("saved"), "availability":.array([.string("view"),.string("widget")]),
            "effects":.array([.string("read")]), "execution":.object(["adapter":.string("storage"),
                "action":.string("list"), "slot":.string(entry), "collection":.string("bookmarks")])])
        for mode in ["disabledSaved","noDetail","noSlot","wrongSlot","missingDataset","foreignOwner","noRead",
                     "displayOnly","storageOnly","wrongProfile","partialProjection","legacy","project","readOnly",
                     "granted","revoked"] {
            let reads = [search,detail].map { name in
                J.object(["id":.string(name), "availability":.array([.string("view")]),
                    "effects":.array([.string("read"),.string("outbound")]),
                    "execution":.object(["adapter":.string("host"),"version":.number(1),"capability":.string("service"),
                        "action":.string("read"),"profile":.object(["id":.string(mode == "wrongProfile" ? "other" : entry)])])])
            }
            let definition = J.object(["operations":.array(reads + [saved]), "datasets":.array([spec])])
            let package = J.object(["id":installation, "connectors":.object([entry:definition]),
                "manifest":.object(["id":.string(entry == "met" ? "art" : "encyclopedia")])])
            let names = [detail,search,"saved"].filter {
                !(mode == "disabledSaved" && $0 == "saved" || mode == "noDetail" && $0 == detail)
            }
            let purposes = ["display","storage"].filter {
                !(mode == "displayOnly" && $0 == "storage" || mode == "storageOnly" && $0 == "display")
            }
            var connector = common.updating("id",.string("source")).updating("kind",.string("connector"))
                .updating("operations",.array(names.map(J.string))).updating("dataPurposes",.array(purposes.map(J.string)))
            var slot = J.object(["dataset":dataset, "permissions":.array(mode == "noRead" ? [] : [.string("read"),.string("manage")])])
            if mode == "readOnly" || mode == "partialProjection" {
                let fields = mode == "readOnly" ? ["id","title"] : ["title"]
                slot = slot.updating("permissions",.array([.string("read")]))
                    .updating("fields",.object(["bookmarks":.array(fields.map(J.string))]))
            }
            if mode == "legacy" { connector = connector.updating("dataset",dataset) }
            else if mode != "noSlot" { connector = connector.updating("slots",.object([mode == "wrongSlot" ? "other" : entry:slot])) }
            let sets = mode == "missingDataset" || mode == "project" ? [] : [
                mode == "foreignOwner" ? set.updating("manager",.string(UUID().uuidString)) : set]
            let catalog = J.object(["revision":.number(1), "installations":.array([package]), "datasets":.array(sets),
                                    "bindings":.array([view,connector])])
            let client = ComponentClient(area:area,project:mode == "project" ? UUID() : nil) { _ in catalog }
            await client.refresh()
            let allowed = ["readOnly","granted","legacy","revoked","project"].contains(mode)
            let lookup = client.storageRead(action,page:view)
            #expect(lookup == (mode != "storageOnly" && mode != "wrongProfile"), "\(entry) / \(mode)")
            #expect(!client.storageRead(action.updating("operation",.string("saved")),page:view))
            var form = ComponentActionForm()
            let result = J.object(["source":.string(entry), "status":.string("ok")])
            form.result = result
            var requests = 0
            let batch = try await PageReadBatch.load(page,fields:form.fields,only:client.storageSources(page,binding:view),
                invoke:{ _ in
                    requests += 1
                    guard allowed && mode != "revoked" else { return .object(["status":.string("denied")]) }
                    return .object(["status":.string("ok"),"data":.object(["items":.array([])])])
                },accept:{ _ in true },purge:{ form.purge($0,on:page,inbox:false) })
            #expect(requests == (allowed ? 1 : 0), "\(entry) / \(mode)")
            #expect((batch.data["shelf"] != nil) == (allowed && mode != "revoked"))
            #expect(batch.failures.isEmpty == (mode != "revoked"))
            #expect(form.result == (mode == "revoked" ? nil : result))
            client.invalidate()
            #expect(!client.storageRead(action,page:view))
        }
    }
}
