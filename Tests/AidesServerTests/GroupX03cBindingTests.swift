import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct GroupX03cBindingTests {
    private let all = Set(GroupX03c.routes.flatMap(\.scopes))
    private let query = CJ.object(["query":.string("Alex"),"offset":.int(0)])

    @Test func checkExactOperationEvenWhenReadScopeIsShared() throws {
        let choose = GroupX03c.bindingScopes
        for operation in ["duplicates","update","phones","emails","lookup","status","refresh","create"] {
            #expect(throws:ComponentAdapterError.denied) { try choose(all,["search"],operation) }
        }
        #expect(throws:ComponentAdapterError.denied) { try choose(all,["create"],"create") }
        #expect(throws:ComponentAdapterError.denied) { try choose(["card.read"],["search","update"],"update") }
        #expect(try choose(all,["duplicates","create","update"],"create") == ["card.read","card.create","card.update"])
        #expect(try choose(["card.read"],["search","phones","update"],"search") == ["card.read"])
    }

    @Test(arguments:["search","phones","emails","update","revoked"])
    func projectOnlySelectedFieldsAndWriteGrant(_ mode:String) async throws {
        let store = ContactReplay()
        let chosen = ["search"] + (["update","revoked"].contains(mode) ? ["phones","emails","update"] : [mode])
        let account = mode == "revoked" ? all.subtracting(["card.update"]) : all
        let scopes = try GroupX03c.bindingScopes(account:account,operations:chosen,operation:"search")
        let service = CardOperations(book:store,refs:CardReferences(scope:["area",mode]),scopes:scopes)
        let result = try await service.run("search",query)
        let row = try #require(result["items"]?.arrayValue?.first)
        let id = try #require(row["id"])
        #expect(row["writable"] == .bool(mode == "update"))
        for field in ["phones","emails"] {
            let input = CJ.object(["id":id])
            if chosen.contains(field) {
                let detail = try await service.run(field,input)
                #expect(detail["writable"] == .bool(mode == "update"))
            } else {
                await #expect(throws:ComponentAdapterError.denied) { try await service.run(field,input) }
            }
        }
        if mode != "update" {
            let edit = CJ.object(["id":id,"selectedName":.string("Alex"),"field":.string("name"),"index":.int(0),
                                  "previous":.string("Alex"),"value":.string("Alec")])
            let before = await store.requests
            await #expect(throws:ComponentAdapterError.denied) { try await service.run("update",edit) }
            #expect(await store.requests == before)
        }
    }

    @Test func sharedAccountKeepsSummaryAndDraftPrivilegesLocalToEachBinding() async throws {
        for (field,value) in [("email","help@example.invalid"),("phone","+12025550100")] {
            let store = ContactReplay()
            await store.changeSummary(name:"Alex",organization:value)
            let base = ["search","duplicates","create","update"]
            let selected = base + [field + "s"]
            let other = base + [field == "phone" ? "emails" : "phones"]
            let draft = CJ.object(["name":.string("Alex"),"organization":.string("Lab"),
                                   "email":.string(field == "email" ? value : ""),"phone":.string(field == "phone" ? value : "")])
            for operations in [selected,base,other,selected] {
                let scopes = try GroupX03c.bindingScopes(account:all,operations:operations,operation:"search")
                let service = CardOperations(book:store,refs:CardReferences(scope:operations),scopes:scopes)
                if operations == selected {
                    let rows = try await service.run("search",query)
                    #expect(rows["items"]?.arrayValue?.first?["organization"] == .string(value))
                    _ = try await service.run("duplicates",draft)
                } else {
                    await #expect(throws:ComponentAdapterError.denied) { try await service.run("search",query) }
                    let before = await store.requests
                    await #expect(throws:ComponentAdapterError.denied) { try await service.run("duplicates",draft) }
                    #expect(await store.requests == before)
                }
            }
        }
    }
}
