import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct GroupS15aWireTests {
    @Test func nativeAndAgentHaveDifferentGrants() throws {
        #expect(GroupS15a.routes.count == 3)
        for route in GroupS15a.routes {
            #expect(route.action == "read")
            #expect(route.methods == ["oauth"])
            #expect(route.scopes == ["read"])
            #expect(throws: ComponentAdapterError.denied) { try route.requirePurposes(nil) }
            if route.profile == "ga4agent" {
                #expect(route.callers == ["agent"])
                #expect(route.uses == [.display, .localModel])
                #expect(route.requiresResource)
            } else {
                #expect(route.profile == "ga4")
                #expect(route.uses == [.display])
                #expect(!route.callers.contains("agent"))
                #expect(route.requiresResource == (route.operation == "report"))
            }
        }
    }

    @Test func approvedReadOnlyPOSTAndAdminDiscovery() async throws {
        let data = try ServiceEndpoint(official: GA4Scope.origin)
        let admin = try ServiceEndpoint(official: "https://analyticsadmin.googleapis.com")
        let api = try GA4Sample.api("compare") { read in
            switch read {
            case .accounts(let query):
                let url = try ReportRead.accountURL(admin, property: nil, query: query)
                #expect(url.absoluteString == "https://analyticsadmin.googleapis.com/v1beta/accountSummaries?pageSize=100")
                return GA4Sample.response(GA4Sample.account)
            case .streams: throw ComponentAdapterError.denied
            case .report(let id, let payload):
                let path = ["v1beta", "properties", id + ":runReport"]
                let plan = try ServiceCommand.query(payload).prepare(on: data, path: path, action: "read", headers: [:],
                                                                      profile: "ga4agent")
                #expect(!plan.mutating)
                #expect(plan.method == "POST")
                let body = try #require(plan.body)
                #expect(try JSONDecoder().decode(CJ.self, from: body) == payload)
                return GA4Sample.response(#"{"metadata":{"timeZone":"Asia/Tokyo"},"metricHeaders":[{"name":"sessions"}]}"#)
            }
        }
        let result = try await api.execute()
        #expect(result["status"] == .string("empty"))
        #expect(result["resource"] == nil)
        for command in [ServiceCommand.post(.object([:])), .get, .query(.object(["mutation": .string("write")]))] {
            #expect(throws: ComponentAdapterError.self) {
                try command.prepare(on: data, path: ["v1beta", "properties", "2:runReport"],
                                    action: "read", headers: [:], profile: "ga4")
            }
        }
    }
}
