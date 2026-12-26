import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct EcoN06ScopeTests {
    private func scope(_ op: String, _ permissions: Set<String>, _ caller: String = "view",
                       target: String? = nil, settings: CJ = .object(["resources":.array([.string("p1"),.string("p2")])])) throws -> TodoistScope {
        var fields: [String:CJ] = ["resource":.string("p1")]
        if let target { fields["destination"] = .string(target) }
        return try TodoistScope(operation:op,input:.object(fields),caller:caller,selector:"p1",settings:settings,
                                subject:"12345",generation:UUID(),scopes:permissions)
    }

    @Test func narrowScopes() throws {
        _ = try scope("tasks",["read"],"widget")
        _ = try scope("create",["read","add"],"agent")
        _ = try scope("move",["read","write"],target:"p2")
        #expect(throws: ComponentAdapterError.denied) { try scope("create",["add"]) }
        #expect(throws: ComponentAdapterError.denied) { try scope("edit",["read","add"]) }
        #expect(throws: ComponentAdapterError.denied) { try scope("edit",["read","write"],"widget") }
        #expect(throws: ComponentAdapterError.denied) { try scope("tasks",["read","delete"]) }
        #expect(throws: ComponentAdapterError.denied) { try scope("tasks",["read"],"automation") }
        #expect(throws: ComponentAdapterError.denied) { try scope("comments",["read"],"agent") }
        #expect(throws: ComponentAdapterError.denied) { try scope("move",["read","write"],target:"other") }
        #expect(throws: ComponentAdapterError.denied) {
            try scope("move",["read","write"],target:"p2",settings:.object([
                "resources":.array([.string("p1"),.string("p2")]),
                "resourcePurposes":.object(["p1":.array([.string("display")])])]))
        }
        for id in ["", "a/b", "%2f", ".", "same name", "3?x"] {
            #expect(throws: ComponentAdapterError.invalid) { try TodoistScope.identifier(id) }
        }
    }
}
