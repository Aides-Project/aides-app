import AidesCore
import Foundation
import Testing
@testable import AidesServer

enum AsanaFixture {
    static let resource = "asana.11.22"
    static func scope(_ op: String, _ fields: [String:String] = [:], caller: String = "view",
                      resource: String = resource, scopes: Set<String> = AsanaScope.allowed,
                      binding: String = "first") throws -> AsanaScope {
        var input = fields.mapValues(CJ.string)
        input["resource"] = .string(resource)
        return try AsanaScope(op,input:.object(input),selector:resource,
            settings:.object(["resources":.array([.string(resource)])]),caller:caller,
            scopes:scopes,subject:"42",binding:binding)
    }
}

struct GroupS03aTests {
    typealias F = AsanaFixture

    @Test func displayOnly() throws {
        #expect(AsanaScope.routes.count == 12)
        for route in AsanaScope.routes {
            #expect(route.profile == "asana" && route.methods == ["oauth"])
            #expect(route.uses == [.display])
            #expect(route.callers == (route.operation == "tasks" ? ["view","widget"] : ["view"]))
            #expect(route.inputs.contains("resource") && route.requiresResource)
            #expect(throws: ComponentAdapterError.denied) { try route.requirePurposes(nil) }
        }
        #expect(throws: ComponentAdapterError.denied) { try F.scope("tasks",caller:"agent") }
        #expect(throws: ComponentAdapterError.denied) { try F.scope("detail",["id":"1"],caller:"widget") }
        #expect(throws: ComponentAdapterError.denied) { try F.scope("comments",["id":"1"],scopes:AsanaScope.reading) }
        #expect(throws: ComponentAdapterError.denied) { try F.scope("tasks",["url":"https://example.invalid"]) }
    }

    @Test func bindingAndProjectIsolation() throws {
        for resource in ["jira.11.22","asana.11.22.33","asana.11.0","asana.11.02","asana.11.2/3","22"] {
            #expect(throws: ComponentAdapterError.self) { try F.scope("tasks",resource:resource) }
        }
        let original = try F.scope("tasks").version(.string("task"))
        #expect(try F.scope("tasks",binding:"next").version(.string("task")) != original)
        #expect(try F.scope("tasks",resource:"asana.11.23").version(.string("task")) != original)
        #expect(throws: ComponentAdapterError.denied) {
            try AsanaScope("tasks",input:.object(["resource":.string(F.resource)]),selector:F.resource,
                settings:.object(["resources":.array([.string("asana.11.24")])]),caller:"view",
                scopes:AsanaScope.reading,subject:"42",binding:"first")
        }
    }
}
