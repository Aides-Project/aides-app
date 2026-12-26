import AidesCore
import Foundation
import NIOCore
import Testing
@testable import AidesServer

struct EcoPublicEndpointTests {
    @Test func anonymousCannotInheritAConnectionOrChangeHost() throws {
        let route = ServiceRoute(profile: "worldbank", operation: "countries", action: "read",
            origin: "https://api.worldbank.org", endpoint: .publicAPI("https://api.worldbank.org/v2"),
            methods: [], scopes: [], callers: ["view"], inputs: [], requiresResource: false, uses: [.display])
        let target = try route.publicEndpoint(for: .object([:]))
        #expect(throws: ComponentAdapterError.denied) {
            try route.publicEndpoint(for: .object(["connection": .string("worldbank")]))
        }
        var changed = route
        changed.scopes = ["read"]
        #expect(throws: ComponentAdapterError.denied) { try changed.publicEndpoint(for: .object([:])) }
        let url = try target.url(segments: ["country"])
        let plan = try ServiceCommand.get.prepare(on: target, path: ["country"], action: "read", headers: [:])
        try PublicServiceAPI.check(plan, endpoint: target, url: url, limit: 1024)
        for query in ["key", "API_KEY", "_method", "access_token"] {
            let bad = try target.url(segments: ["country"], query: [.init(name: query, value: "fixture")])
            #expect(throws: ComponentAdapterError.denied) {
                try PublicServiceAPI.check(plan, endpoint: target, url: bad, limit: 1024)
            }
        }
        let injected = ServicePlan(method: "GET", headers: ["authorization": "fake"], body: nil, mutating: false)
        #expect(throws: ComponentAdapterError.denied) {
            try PublicServiceAPI.check(injected, endpoint: target, url: url, limit: 1024)
        }
    }

    @Test func secOnlyIdentifiedBoundedDisclosureReads() throws {
        let target = try ServiceEndpoint(official: "https://data.sec.gov")
        let url = try target.url(segments: ["submissions", "CIK0000000001.json"])
        let request = try ServiceCommand.get.prepare(on: target, path: [], action: "read",
            headers: ["User-Agent": "Aides/fixture operator@example.invalid"])
        try PublicServiceAPI.check(request, endpoint: target, url: url, limit: 16 << 20)
        #expect(throws: ComponentAdapterError.limit) {
            try PublicServiceAPI.check(request, endpoint: target, url: url, limit: (16 << 20) + 1)
        }
        #expect(throws: ComponentAdapterError.denied) {
            try PublicServiceAPI.check(request, endpoint: target, url: target.url(segments: ["other"]), limit: 12)
        }
        let unidentified = ServicePlan(method: "GET", headers: [:], body: nil, mutating: false)
        #expect(throws: ComponentAdapterError.denied) {
            try PublicServiceAPI.check(unidentified, endpoint: target, url: url, limit: 12)
        }
    }

    @Test func tenantPinSurvivesAuthorizationSteps() throws {
        let target = try ServiceEndpoint(bound: "https://home.test:8443/tenant", privateNetwork: true)
        let child = try target.sharingPeer(at: "https://home.test:8443/tenant/token")
        _ = try target.select([SocketAddress(ipAddress: "192.168.1.5", port: 8443)])
        let other = try SocketAddress(ipAddress: "192.168.1.6", port: 8443)
        #expect(throws: ServiceTransportError.address) { try child.select([other]) }
        for path in ["https://home.test:8443/other", "https://home.test/tenant", "https://else.test:8443/tenant"] {
            #expect(throws: ServiceTransportError.endpoint) { try target.sharingPeer(at: path) }
        }
    }
}
