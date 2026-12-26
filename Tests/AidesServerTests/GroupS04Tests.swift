import AidesCore
import Foundation
import Testing
@testable import AidesServer

enum ConfluenceFixture {
    static let site = "aaaaaaaa-aaaa-4aaa-aaaa-aaaaaaaaaaaa"
    static let grant = "confluence." + site + ".22.33"
    static func scope(_ op: String, _ values: [String:String] = [:], caller: String = "view",
                      resource: String = grant, selector: String = grant, binding: String = "one",
                      scopes: Set<String> = Set(ConfluenceScope.permissions.keys)) throws -> ConfluenceScope {
        var fields = values.mapValues(CJ.string)
        fields["resource"] = .string(resource)
        return try ConfluenceScope(op,input:.object(fields),selector:selector,
            settings:.object(["resources":.array([.string(resource)])]),caller:caller,
            scopes:scopes,subject:"user:123",binding:binding)
    }
}

struct GroupS04Tests {
    typealias F = ConfluenceFixture

    @Test func routesAndAuthorization() throws {
        #expect(ConfluenceScope.routes.count == 10)
        for route in ConfluenceScope.routes {
            #expect(route.profile == "confluence" && route.methods == ["oauth"] && route.requiresResource)
            #expect(route.uses == [.display])
            #expect(route.callers == (route.operation == "recent" ? ["widget","view"] : ["view"]))
            #expect(route.scopes.contains("write") == (route.action != "read"))
            #expect(throws:ComponentAdapterError.denied) { try route.requirePurposes(nil) }
        }
        #expect(try F.scope("recent",caller:"widget").id == "33")
        for caller in ["agent","automation","widget"] {
            #expect(throws:ComponentAdapterError.denied) { try F.scope("tree",caller:caller) }
        }
        #expect(throws:ComponentAdapterError.denied) { try F.scope("save",scopes:["read","tree","space"]) }
        #expect(throws:ComponentAdapterError.denied) { try F.scope("tree",scopes:["read","tree","space","jira"]) }
        #expect(throws:ComponentAdapterError.denied) { try F.scope("tree",selector:F.grant + "4") }
        for raw in ["jira." + F.site + ".22.33",F.grant.uppercased(),F.grant + "/../44",F.grant + ".44"] {
            #expect(throws:ComponentAdapterError.self) { try F.scope("tree",resource:raw,selector:raw) }
        }
    }

    @Test func invalidQueriesCannotAlterScope() throws {
        for q in ["", "a\" OR space = X", "x*","(title = a)", "review\n"] {
            #expect(throws:ComponentAdapterError.invalid) { try F.scope("search",["query":q]) }
        }
        #expect(try F.scope("search",["query":"2026 评审"]).page == 1)
        #expect(throws:ComponentAdapterError.invalid) { try F.scope("diff",["id":"44"]) }
        #expect(throws:ComponentAdapterError.invalid) { try F.scope("tree",["id":"01"]) }
        #expect(throws:ComponentAdapterError.invalid) { try F.scope("recent",["page":"11"]) }
        #expect(throws:ComponentAdapterError.denied) { try F.scope("tree",["url":"https://example.org"]) }
    }
}
