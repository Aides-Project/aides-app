import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct EcoN07QueryTests {
    let id = "00000000-0000-4000-8000-000000000001"
    func api(_ fields: [String:CJ]) throws -> LinearAPI {
        let scope = try LinearScope(subject:id+"/"+id, selector:id+"/"+id, input:.object([:]), writing:false)
        return .init(scope:scope, input:.object(fields), send:{ _ in throw ComponentAdapterError.denied })
    }

    @Test func filters() throws {
        let input = try api(["mode":.string("blocked"),"state":.string(id),"label":.string(id),
                             "from":.string("2026-12-21"), "through":.string("2026-12-27")])
        let filters = try input.filter(blockers:false)
        #expect(filters["hasBlockedByRelations"]?["eq"] == .bool(true))
        #expect(filters["labels"]?["some"]?["id"]?["eq"] == .string(id))
        #expect(filters["state"]?["type"]?["nin"] == .array([.string("completed"),.string("canceled")]))
        #expect(filters["state"]?["id"]?["eq"] == .string(id))
        #expect(filters["dueDate"]?["lte"] == .string("2026-12-27"))
        #expect(try input.filter(blockers:true)["cycle"]?["isActive"]?["eq"] == .bool(true))
        #expect(throws: ComponentAdapterError.invalid) {
            try api(["cycle":.string(id)]).filter(blockers:true)
        }
        #expect(throws: ComponentAdapterError.invalid) {
            try api(["from":.string("2026-02-29")]).filter(blockers:false)
        }
    }

    @Test func pagination() throws {
        let input = try api(["cursor":.string("abc")])
        let node = CJ.object(["id":.string(id)])
        func page(_ rows: [CJ], _ cursor: String) -> CJ {
            .object(["nodes":.array(rows),"pageInfo":.object(["hasNextPage":.bool(true),"endCursor":.string(cursor)])])
        }
        #expect(try input.page(page([node],"next"),maximum:12).1 == "next")
        #expect(throws: ComponentAdapterError.invalid) { try input.page(page([node],"abc"),maximum:12) }
        #expect(throws: ComponentAdapterError.invalid) { try input.page(page([node,node],"next"),maximum:12) }
        #expect(throws: ComponentAdapterError.invalid) { try input.page(page([],"next"),maximum:12) }
    }
}
