import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct GroupS15bWireTests {
    @Test func authorizationAndGoogleTransportStayReadOnly() throws {
        let gateway = try ServiceEndpoint(official: ReportRead.console)
        #expect(GroupS15b.routes.count == 4)
        for route in GroupS15b.routes {
            #expect(route.action == "read" && route.methods == ["oauth"] && route.scopes == ["read"])
            #expect(route.requiresResource == (route.operation != "sites"))
            #expect(throws: ComponentAdapterError.denied) { try route.requirePurposes(nil) }
            if route.profile == "searchconsoleagent" {
                #expect(route.callers == ["agent"] && route.uses == [.display, .localModel])
                #expect(route.operation == "compare")
            } else {
                #expect(route.profile == "searchconsole" && route.uses == [.display])
                #expect(!route.callers.contains("agent"))
            }
            let path = ["webmasters", "v3", "sites"]
            let plan = try ServiceCommand.get.prepare(on: gateway, path: path, action: route.action,
                                                      headers: [:], profile: route.profile)
            #expect(plan.method == "GET" && plan.body == nil && !plan.mutating)
            for command in [ServiceCommand.post(.object([:])), .delete, .patch(.object([:]))] {
                #expect(throws: ComponentAdapterError.denied) {
                    try command.prepare(on: gateway, path: path, action: "read", headers: [:], profile: route.profile)
                }
            }
            #expect(throws: ComponentAdapterError.denied) {
                try ServiceCommand.get.prepare(on: gateway, path: ["drive", "v3", "files"], action: "read",
                                               headers: [:], profile: route.profile)
            }
        }
    }

    @Test func byteExactResourceSelection() throws {
        // Swift treats K and the Kelvin sign as canonically equivalent.
        // The property in an OAuth grant must match the actual UTF-8 bytes.
        let site = "https://www.example.org/K/"
        let alias = "https://www.example.org/\u{212A}/"
        #expect(site == alias)
        func scope(_ selected: String, _ allowed: String) throws -> SearchConsoleScope {
            try SearchConsoleScope(operation: "report", profile: "searchconsole", caller: "view", local: nil,
                input: .object(["resource": .string(selected)]), selector: site,
                settings: .object(["resources": .array([.string(allowed)])]), subject: "verified", scopes: ["read"])
        }
        _ = try scope(site, site)
        #expect(throws: ComponentAdapterError.denied) { try scope(alias, site) }
        #expect(throws: ComponentAdapterError.denied) { try scope(site, alias) }
    }
}
