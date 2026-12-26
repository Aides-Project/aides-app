import AidesCore
import Foundation
import Testing
@testable import AidesServer

enum TrelloFixture {
    static func id(_ i: Int) -> String { String(format:"%024x",i) }
    static let resource = "trello." + id(1) + "." + id(2)
    static func scope(_ op: String, _ fields: [String:String] = [:], caller: String = "view",
                      grants: Set<String> = ["read","write"], binding: String = "first",
                      settings: CJ = .object(["resources":.array([.string(resource)])])) throws -> TrelloScope {
        let values = ["resource":resource].merging(fields) { _, new in new }
        return try TrelloScope(op,input:.object(values.mapValues(CJ.string)),selector:resource,
            settings:settings,caller:caller,scopes:grants,subject:id(3),binding:binding)
    }
}

struct GroupS03bScopeTests {
    typealias F = TrelloFixture
    @Test func routesAndPermissions() throws {
        #expect(TrelloScope.routes.count == 14)
        for route in TrelloScope.routes {
            #expect(route.profile == "trello" && route.methods == ["token"] && route.uses == [.display])
            #expect(route.callers == (route.operation == "cards" ? ["view","widget"] : ["view"]))
            #expect(route.scopes == (route.action == "read" ? ["read"] : ["read","write"]))
        }
        _ = try F.scope("cards",caller:"widget",grants:["read"])
        #expect(throws:ComponentAdapterError.denied) { try F.scope("cards",caller:"agent") }
        #expect(throws:ComponentAdapterError.denied) { try F.scope("cards",["url":"https://example.invalid"]) }
        #expect(throws:ComponentAdapterError.denied) { try F.scope("cards",["resource":"trello.other"]) }
        #expect(throws:ComponentAdapterError.denied) { try F.scope("cards",settings:.object([:])) }
        #expect(throws:ComponentAdapterError.denied) { try F.scope("cards",settings:.object([
            "resources":.array([.string(F.resource)]),"resourcePurposes":.object([F.resource:.array([])])])) }
        #expect(throws:ComponentAdapterError.invalid) { try F.scope("detail",["id":"../cards"]) }
        let fields = ["id":F.id(5),"previous":"Review","version":String(repeating:"b",count:64)]
        #expect(throws:ComponentAdapterError.denied) { try F.scope("archive",fields,grants:["read"]) }
        #expect(throws:ComponentAdapterError.denied) { try F.scope("archive",fields,caller:"widget") }
        let first = try F.scope("detail",["id":F.id(5)]).version(.null)
        let second = try F.scope("detail",["id":F.id(5)],binding:"new").version(.null)
        #expect(first != second)
    }

    @Test func authorizationAndPUT() throws {
        let endpoint = try ServiceEndpoint(official:TrelloScope.origin)
        let credential = try GroupHTTP.trello("synthetic-key:synthetic-token")
        #expect(credential.authorization == #"OAuth oauth_consumer_key="synthetic-key", oauth_token="synthetic-token""#)
        #expect(throws:ComponentAdapterError.denied) { try GroupHTTP.trello("key:token\n") }
        let cmd = ServiceCommand.replace(.object(["dueComplete":.bool(true)]))
        let plan = try cmd.prepare(on:endpoint,path:["1","cards",F.id(7)],action:"update",headers:[:],profile:"trello")
        #expect(plan.method == "PUT" && plan.mutating)
        #expect(throws:ComponentAdapterError.denied) {
            try cmd.prepare(on:endpoint,path:["1","cards",F.id(7)],action:"read",headers:[:],profile:"trello")
        }
    }
}
