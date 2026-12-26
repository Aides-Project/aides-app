import AidesCore
import Testing
@testable import AidesServer

struct EcoN04PolicyTests {
    @Test func everyRouteHasDistinctAuthorityAndPurpose() throws {
        let routes = EcoN04.routes
        #expect(routes.count == 8)
        #expect(Set(routes.map(\.operation)).count == routes.count)
        for route in routes {
            #expect(route.requiresResource)
            #expect(route.uses.isDisjoint(with: [.cloudModel,.index,.vector]))
            #expect(route.callers.contains("automation") == (route.action == "refresh"))
            #expect(route.uses.contains(.storage) == (route.action == "refresh"))
            #expect(route.callers.contains("widget") == (route.operation == "review"))
            if route.action == "update" || route.action == "create" {
                #expect(route.callers == ["view"])
                #expect(route.scopes == ["highlights.read","highlights.write"])
            }
            if route.profile == "readwiseagent" {
                #expect(route.methods == ["oauth"])
                #expect(route.callers == ["agent"])
                #expect(route.action == "read")
                #expect(route.inputs == ["query"])
            } else {
                #expect(route.origin == "https://readwise.io")
                #expect(route.methods == ["token"])
            }
        }
    }
}
